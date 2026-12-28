#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks';                   RequiredVersion = '2.6.0'  }
#Requires -Modules @{ ModuleName = 'Microsoft.Graph.Authentication'; RequiredVersion = '2.39.0' }

<#
.SYNOPSIS
    Imports every Entra ID group, and the members of those ServiceNow syncs, into ServiceNow
    from the ServiceNow command queue, then marks the groups and members that are gone.
.DESCRIPTION
    Built on Import-EntraGroups, the hourly import, and Initial-Import-EntraUsers, the full
    import for users, which it follows. The app registration needs to read every group and
    its members (Group.Read.All and GroupMember.Read.All).

    One job is one full import. It runs at installation and weekly, like the user imports
    (docs/DECISIONS.md D12), so a group changed or deleted in Entra ID is found.
      - The domain's sync state is set to 'updating', and to 'ready' through
        /syncstate/ready when the import ends, also when it fails.
      - Groups are read from Graph a page of ImportBatchSize at a time, renewing the Graph
        connection between pages, and each page is written to /entraidgroup/insertMultiple,
        which upserts on objectguid and stamps last_imported.
      - For every group the endpoint answers with a sync_policy above 0, every direct member
        is written to /entraidgroupmember/insertMultiple, then /entraidgroupmember/cleanup
        is sent the group and started_at and marks the members who left it. Only when
        every member of that group was written. The member table links users only, so a
        nested group or a device is answered 'skipped', which is counted, not failed.
      - When every group and member was written and at least one group was read,
        /entraidgroup/cleanup is sent started_at and marks as Obsolete the domain's groups
        this import did not write: the groups deleted in Entra ID. After a partial import
        it is skipped, since it would mark good groups.
      - A page Graph or the endpoint refuses fails the job at once, after the retries of
        the Graph SDK and of Invoke-RmaRestMethod. A record the endpoint reports as failed
        is logged, the import continues, and the job fails at the end.
      - The import holds the job for as long as it runs. Invoke-RmaQueueLoop's heartbeat
        keeps the claim, so the watchdog does not requeue it.

    Against 1.0: the members of synced groups were read but never written (the call was
    commented out as not working), only the first 100 members of a group were read, and
    the cleanup it called marked groups by sync state, not by whether this import saw them.

    The fields are 1.0's, as Import-EntraGroups sends them, plus source: 'Windows Server AD'
    for a group synchronised from on-premises AD (it has an onPremisesDomainName), else
    'Cloud', as 1.0 sent it. Every empty value is sent as an empty string, never as null.
.PARAMETER ImportBatchSize
    Groups per Graph page and per /entraidgroup/insertMultiple request, and members per
    /entraidgroupmember/insertMultiple request. Graph returns at most 999 a page. A request
    must finish within Invoke-RmaRestMethod's 60-second timeout.
.NOTES
    Payload: none besides action. The job imports every group in the tenant.
#>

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

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Initial-Import-EntraGroups' -Body {
    # The payload carries nothing but the action, which the loop has already checked.
    param($job)

    $domainUri = "$($context.BaseUri)/api/x_autps_active_dir/domain/$DomainId"
    $select = @(
        'description', 'displayName', 'groupTypes', 'id', 'isAssignableToRole', 'mailEnabled', 'mailNickname',
        'membershipRule', 'onPremisesDomainName', 'securityEnabled'
    ) -join ','
    # Cleanup marks what ServiceNow has not received since this time. Five minutes early,
    # so a worker clock ahead of ServiceNow's cannot mark records this import wrote.
    $startedAt = [datetime]::UtcNow.AddMinutes(-5).ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)

    # 1.0's values, which are ServiceNow choices.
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

    # Writes one batch and counts what the endpoint wrote. Returns the endpoint's results
    # and how many records of the batch it did not write.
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
        [pscustomobject]@{ Entries = $entries; Failed = $batchFailed }
    }

    Invoke-RmaRestMethod -Method PATCH -Headers $context.Headers -Uri "$domainUri/syncstate/updating" | Out-Null

    $groups = 0; $synced = 0; $members = 0; $membersMarked = 0
    try {
        $uri = "v1.0/groups?`$select=$select&`$top=$ImportBatchSize"
        while ($uri) {
            Update-RmaConnection
            # -ErrorAction Stop: the runbook's preference does not reach the Graph cmdlets.
            $page = Invoke-MgGraphRequest -Method GET -Uri $uri -OutputType Hashtable -ErrorAction Stop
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

            $written = & $write 'entraidgroup' $batch 'group' { param($r) @{ name = $r['name']; objectId = $r['objectguid'] } }

            # Members only for the groups ServiceNow syncs, as 1.0 meant to.
            foreach ($entry in $written.Entries) {
                $policy = $entry.PSObject.Properties['sync_policy']?.Value
                if ($null -eq $policy -or "$policy" -eq '' -or [int] "$policy" -le 0) { continue }
                $index = $entry.PSObject.Properties['index']?.Value
                if (-not ($index -is [ValueType] -and $index -ge 0 -and $index -lt $batch.Count)) { continue }
                $groupId = $batch[[int] $index]['objectguid']
                $synced++

                $groupFailed = 0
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
                    $groupFailed += (& $write 'entraidgroupmember' $memberBatch 'group member' {
                            param($r) @{ groupId = $r['groupguid']; objectId = $r['objectid'] }
                        }).Failed
                }

                # A group with no members is cleaned up too, so its last members are marked.
                if ($groupFailed -eq 0) {
                    $memberCleanup = Invoke-RmaRestMethod -Method PATCH -Headers $context.Headers -Uri "$domainUri/entraidgroupmember/cleanup" `
                        -Body ([Text.Encoding]::UTF8.GetBytes((@{ groupguid = $groupId; started_at = $startedAt } | ConvertTo-Json -Compress)))
                    $marked = if ($null -ne $memberCleanup) { $memberCleanup.PSObject.Properties['result']?.Value }
                    $marked = if ($null -ne $marked) { $marked.PSObject.Properties['marked']?.Value }
                    if ($null -ne $marked) { $membersMarked += [int] $marked }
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
        groups = $groups; syncedGroups = $synced; members = $members; membersMarkedObsolete = $membersMarked
        inserted = $counts.inserted; updated = $counts.updated; skipped = $counts.skipped; failed = $counts.failed
        batches = $counts.batches; queueSysId = $job.sys_id
    }
    if ($counts.failed -gt 0) {
        Write-RmaLog -Level Error -Message 'Entra ID group import incomplete; cleanup skipped' -Data $fields
        throw "$($counts.failed) Entra ID group or member record(s) were not written to ServiceNow. Group cleanup was skipped, so no group was marked."
    }
    if ($groups -eq 0) {
        throw 'No Entra ID groups were read, so nothing was imported and cleanup was skipped. Check the app registration''s Group.Read.All.'
    }

    $cleanup = Invoke-RmaRestMethod -Method PATCH -Headers $context.Headers -Uri "$domainUri/entraidgroup/cleanup" `
        -Body ([Text.Encoding]::UTF8.GetBytes((@{ started_at = $startedAt } | ConvertTo-Json -Compress)))
    $cleaned = if ($null -ne $cleanup) { $cleanup.PSObject.Properties['result']?.Value }
    $fields['markedObsolete'] = if ($null -ne $cleaned) { $cleaned.PSObject.Properties['marked']?.Value }
    Write-RmaLog -Level Information -Message 'Entra ID groups imported' -Data $fields
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
