#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks';                   RequiredVersion = '2.7.0'  }
#Requires -Modules @{ ModuleName = 'Microsoft.Graph.Authentication'; RequiredVersion = '2.39.0' }

<#
.SYNOPSIS
    Imports the Entra ID groups created in the last day, and the members of those ServiceNow
    syncs, into ServiceNow from the ServiceNow command queue.
.DESCRIPTION
    Built on Import-EntraUsers, the hourly import for users, which it follows. The app
    registration needs to read every group and its members (Group.Read.All and
    GroupMember.Read.All, which Group.ReadWrite.All includes).

    The ServiceNow application sends this command every hour. One job is one incremental
    import, as 1.0 did it: the groups Entra ID created in the last CreatedWithinHours hours,
    24 by default, so a run that is missed or fails is caught up by the next.
      - The domain's sync state is set to 'updating', and to 'ready' through
        /syncstate/ready when the import ends, also when it fails. 1.0 left it at
        'updating' after a failure.
      - Groups are read from Graph a page of ImportBatchSize at a time, with an advanced
        query (ConsistencyLevel: eventual), since Graph filters groups on createdDateTime
        only that way. 1.0 read every group in the tenant each hour and filtered them
        itself. Each page is written to /entraidgroup/insertMultiple as one batch, which
        upserts on objectguid, the group's Graph object id. 1.0 wrote one PUT per group to
        /adgroup, the 1.0 name (docs/DECISIONS.md D14).
      - For every group the endpoint answers with a sync_policy above 0, as 1.0 did, its
        direct members are read from Graph and written to
        /entraidgroupmember/insertMultiple, which upserts on groupguid and objectid. The
        member table links users only, so the endpoint answers 'skipped' for a nested group
        or a device; those are counted, not failed. 1.0's endpoint answered them with an
        error.
      - A page Graph or the endpoint refuses fails the job at once, after the retries of
        the Graph SDK and of Invoke-RmaRestMethod. A group or member the endpoint reports
        as failed is logged, the import continues, and the job fails at the end.
      - No cleanup. 1.0 called /adgroup/cleanup after writing only the new groups, which
        would remove every older group. Cleanup belongs to Initial-Import-EntraGroups.
      - No group created in the window is a normal outcome: the job completes.

    The fields are 1.0's. grouptype and membershiptype keep 1.0's values, since they are
    ServiceNow choices: 'microsoft365', 'Distribution', 'security' or 'Unknown', and
    'assigned', 'dynamicuser' or 'dynamicdevice'. A mail-enabled security group is
    'Unknown', as in 1.0. source is 'Windows Server AD' for a group synchronised from
    on-premises AD, else 'Cloud', as Initial-Import-EntraGroups sends it.

    Every value that is empty in Entra ID is sent as an empty string, never as null. The
    user endpoints clear a field given an empty string and leave a field given null as it
    was (#106); the group endpoints are to behave the same.
.PARAMETER CreatedWithinHours
    How far back a group's creation counts as new. The default overlaps the hourly cadence,
    so the groups of a missed run are imported by a later one; writing a group twice
    updates the same record.
.PARAMETER ImportBatchSize
    Groups per Graph page and per /entraidgroup/insertMultiple request, and members per
    /entraidgroupmember/insertMultiple request. Graph returns at most 999 a page. A request
    must finish within Invoke-RmaRestMethod's 60-second timeout.
.NOTES
    Payload: none besides action. The job imports the tenant's new groups.
#>

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'CreatedWithinHours',
    Justification = 'Used inside the Invoke-RmaQueueLoop body. PSScriptAnalyzer does not resolve variable use across a scriptblock closure.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'ImportBatchSize',
    Justification = 'Used inside the Invoke-RmaQueueLoop body. PSScriptAnalyzer does not resolve variable use across a scriptblock closure.')]
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{32}$')]  [string] $DomainId,
    [Parameter(Mandatory)][ValidatePattern('^[a-z0-9-]{2,40}$')][string] $Instance,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()]            [string] $VaultName,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-fA-F-]{36}$')][string] $ManagedIdentityClientId,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()]            [string] $ServiceNowUserName,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-fA-F-]{36}$')][string] $TenantId,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-fA-F-]{36}$')][string] $ApplicationId,
    [ValidateRange(1, 8760)]                                    [int]    $CreatedWithinHours = 24,
    [ValidateRange(1, 999)]                                     [int]    $ImportBatchSize = 200
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
# The Automation job pane prints ANSI escape codes literally, which buries the text of
# every error record under colour sequences.
$PSStyle.OutputRendering = 'PlainText'

$context = Test-RmaPrerequisite -Instance $Instance -VaultName $VaultName `
    -ManagedIdentityClientId $ManagedIdentityClientId -ServiceNowUserName $ServiceNowUserName

Connect-RmaGraph -Context $context -TenantId $TenantId -ApplicationId $ApplicationId

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Import-EntraGroups' -Body {
    # The payload carries nothing but the action, which the loop has already checked.
    param($job)

    $domainUri = "$($context.BaseUri)/api/x_autps_active_dir/domain/$DomainId"
    $select = @(
        'description', 'displayName', 'groupTypes', 'id', 'isAssignableToRole', 'mailEnabled', 'mailNickname',
        'membershipRule', 'onPremisesDomainName', 'securityEnabled'
    ) -join ','
    $since = [datetime]::UtcNow.AddHours(-$CreatedWithinHours).ToString('yyyy-MM-ddTHH:mm:ssZ', [Globalization.CultureInfo]::InvariantCulture)

    # 1.0's values, which are ServiceNow choices. See the help.
    $groupType = {
        param($group)
        $types = @($group['groupTypes'])
        if ($types -contains 'Unified') { return 'microsoft365' }
        if ($group['mailEnabled'] -and -not $group['securityEnabled']) { return 'Distribution' }
        if ($group['securityEnabled'] -and -not $group['mailEnabled']) { return 'security' }
        'Unknown'
    }
    $membershipType = {
        param($group)
        if (@($group['groupTypes']) -notcontains 'DynamicMembership') { return 'assigned' }
        if ("$($group['membershipRule'])" -match '(?i)^\(\s*device\.') { return 'dynamicdevice' }
        'dynamicuser'
    }

    # Writes one batch and counts what the endpoint wrote. Returns the endpoint's results,
    # so the caller can read sync_policy. $label names the records in the log.
    $counts = @{ inserted = 0; updated = 0; skipped = 0; failed = 0; batches = 0 }
    $write = {
        param([string] $resource, [object[]] $batch, [string] $label, [scriptblock] $describe)
        $body = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $batch -Depth 3 -Compress))
        # PUT is safe to retry: the endpoint upserts.
        $answer = Invoke-RmaRestMethod -Method PUT -Headers $context.Headers -Body $body -Uri "$domainUri/$resource/insertMultiple"
        $counts.batches++

        $result = if ($null -ne $answer) { $answer.PSObject.Properties['result']?.Value }
        $counted = if ($null -ne $result) { $result.PSObject.Properties['inserted']?.Value }
        if ($null -eq $counted) {
            throw "/$resource/insertMultiple answered without result.inserted. The endpoint has changed or does not exist yet; check it against #106."
        }
        $counts.inserted += [int] $counted
        $counts.updated += [int] $result.PSObject.Properties['updated']?.Value

        $entries = @($result.PSObject.Properties['results']?.Value | Where-Object { $null -ne $_ })
        # 'skipped' is a member ServiceNow has no record type for, such as a nested group or
        # a device: the member table links users only. Counted, not failed.
        $counts.skipped += @($entries | Where-Object { $_.PSObject.Properties['status']?.Value -eq 'skipped' }).Count
        $notWritten = @($entries | Where-Object { $_.PSObject.Properties['status']?.Value -notin 'inserted', 'updated', 'skipped' })
        $batchFailed = $batch.Count - ($entries.Count - $notWritten.Count)
        if ($batchFailed -gt 0) {
            $counts.failed += $batchFailed
            foreach ($entry in $notWritten) {
                $index = $entry.PSObject.Properties['index']?.Value
                $record = if ($index -is [ValueType] -and $index -ge 0 -and $index -lt $batch.Count) { $batch[[int] $index] } else { @{} }
                $data = & $describe $record
                $data['status'] = $entry.PSObject.Properties['status']?.Value
                $data['error'] = $entry.PSObject.Properties['error']?.Value ?? $entry.PSObject.Properties['message']?.Value
                Write-RmaLog -Level Warning -Message "ServiceNow did not write an Entra ID $label" -Data $data
            }
            if ($notWritten.Count -lt $batchFailed) {
                Write-RmaLog -Level Warning -Message "ServiceNow answered for fewer Entra ID $label records than were sent" -Data @{
                    sent = $batch.Count; answered = $entries.Count
                }
            }
        }
        $entries
    }

    Invoke-RmaRestMethod -Method PATCH -Headers $context.Headers -Uri "$domainUri/syncstate/updating" | Out-Null

    $groups = 0; $synced = 0; $members = 0
    try {
        $filter = [uri]::EscapeDataString("createdDateTime ge $since")
        $uri = "v1.0/groups?`$filter=$filter&`$select=$select&`$top=$ImportBatchSize&`$count=true"
        while ($uri) {
            # -ErrorAction Stop: the runbook's preference does not reach the Graph cmdlets.
            $page = Invoke-MgGraphRequest -Method GET -Uri $uri -OutputType Hashtable `
                -Headers @{ ConsistencyLevel = 'eventual' } -ErrorAction Stop
            $uri = $page['@odata.nextLink']

            $batch = @(foreach ($group in @($page['value'])) {
                    $record = [ordered]@{
                        description        = $group['description']
                        domain             = $DomainId
                        grouptype          = & $groupType $group
                        isassignabletorole = $group['isAssignableToRole']
                        mailenabled        = $group['mailEnabled']
                        mailnickname       = $group['mailNickname']
                        membershiptype     = & $membershipType $group
                        name               = $group['displayName']
                        objectguid         = "$($group['id'])"
                        securityenabled    = $group['securityEnabled']
                        source             = [string]::IsNullOrWhiteSpace("$($group['onPremisesDomainName'])") ? 'Cloud' : 'Windows Server AD'
                    }
                    # An empty string clears the field in ServiceNow; null would leave it as it was.
                    foreach ($key in @($record.Keys)) { if ($null -eq $record[$key]) { $record[$key] = '' } }
                    $record
                })
            if ($batch.Count -eq 0) { continue }
            $groups += $batch.Count

            $results = & $write 'entraidgroup' $batch 'group' { param($r) @{ name = $r['name']; objectId = $r['objectguid'] } }

            # Members only for the groups ServiceNow syncs, as 1.0 did.
            foreach ($entry in $results) {
                $policy = $entry.PSObject.Properties['sync_policy']?.Value
                if ($null -eq $policy -or "$policy" -eq '' -or [int] "$policy" -le 0) { continue }
                $index = $entry.PSObject.Properties['index']?.Value
                if (-not ($index -is [ValueType] -and $index -ge 0 -and $index -lt $batch.Count)) { continue }
                $groupId = $batch[[int] $index]['objectguid']
                $synced++

                $memberUri = "v1.0/groups/$groupId/members?`$select=id,displayName&`$top=$ImportBatchSize"
                while ($memberUri) {
                    $memberPage = Invoke-MgGraphRequest -Method GET -Uri $memberUri -OutputType Hashtable -ErrorAction Stop
                    $memberUri = $memberPage['@odata.nextLink']
                    $memberBatch = @(foreach ($member in @($memberPage['value'])) {
                            [ordered]@{
                                domain    = $DomainId
                                groupguid = $groupId
                                name      = "$($member['displayName'])"
                                objectid  = "$($member['id'])"
                            }
                        })
                    if ($memberBatch.Count -eq 0) { continue }
                    $members += $memberBatch.Count
                    & $write 'entraidgroupmember' $memberBatch 'group member' {
                        param($r) @{ groupId = $r['groupguid']; objectId = $r['objectid'] }
                    } | Out-Null
                }
            }
        }
    } finally {
        # Back to 'ready' even after a failure, so the domain is not shown as updating for
        # ever. A failure here is logged, not thrown, so it cannot hide the import's own.
        try {
            Invoke-RmaRestMethod -Method PATCH -Headers $context.Headers -Uri "$domainUri/syncstate/ready" | Out-Null
        } catch {
            Write-RmaLog -Level Error -Message 'Could not set the domain sync state back to ready' -Data @{ error = $_.Exception.Message }
        }
    }

    $fields = @{
        groups = $groups; syncedGroups = $synced; members = $members
        inserted = $counts.inserted; updated = $counts.updated; skipped = $counts.skipped; failed = $counts.failed; batches = $counts.batches
        createdSince = $since; queueSysId = $job.sys_id
    }
    if ($counts.failed -gt 0) {
        Write-RmaLog -Level Error -Message 'Entra ID group import incomplete' -Data $fields
        throw "$($counts.failed) Entra ID group or member record(s) were not written to ServiceNow."
    }
    Write-RmaLog -Level Information -Message 'New Entra ID groups imported' -Data $fields
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
