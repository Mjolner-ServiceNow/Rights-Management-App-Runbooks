#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks'; RequiredVersion = '2.6.0' }
#Requires -Modules ActiveDirectory

<#
.SYNOPSIS
    Imports the Active Directory groups created or changed in the last day, and the members
    of those ServiceNow syncs, into ServiceNow from the ServiceNow command queue.
.DESCRIPTION
    Built on Initial-Import-ADGroups, the full import, which it follows field for field, and
    on Import-ADUsers, which picks changed users the same way. The service account needs
    read access to groups and their members only.

    The ServiceNow application sends this command every hour. One job is one incremental
    import:
      - The groups whose whenChanged is within the last ChangedWithinHours hours, 24 by
        default, so a run that is missed or fails is caught up by the next. whenChanged is
        set when a group is created as well, and when its members change, so new groups and
        changed memberships both come. whenChanged is kept by each domain controller for
        itself, so the job asks the same DomainController every time.
      - The domain's sync state is set to 'updating', and to 'ready' through
        /syncstate/ready when the import ends, also when it fails.
      - The changed groups are written in batches of ImportBatchSize to
        /adgroup/insertMultiple. For every group the endpoint answers with a sync_policy
        above 0, every direct member is written to /adgroupmember/insertMultiple, then
        /adgroupmember/cleanup marks the members who left that group, only when every
        member of it was written. A member ServiceNow has no record type for is answered
        'skipped', which is counted, not failed.
      - No group cleanup. A cleanup after writing only the changed groups would mark every
        other group. Group cleanup belongs to Initial-Import-ADGroups, which runs weekly.
      - No group changed in the window is a normal outcome: the job completes.

    Against 1.0: 1.0 imported the groups created since the start of the previous day, so a
    changed group or a changed membership was never imported, and it then called 1.0's
    /adgroup/cleanup, the cleanup of Entra ID groups (D14).

    The fields are those Initial-Import-ADGroups sends. Get-ADGroupMember fails for a group
    with more than 5,000 members, as in Initial-Import-ADGroups.
.PARAMETER DomainController
    Host name or IP address of a domain controller for the domain. Always the same one:
    see whenChanged above.
.PARAMETER AdUserName
    The AD service account the runbook acts as.
.PARAMETER AdSecretName
    The Key Vault secret holding that account's password.
.PARAMETER ChangedWithinHours
    How far back a group's last change counts. The default overlaps the hourly cadence.
.PARAMETER ImportBatchSize
    Groups per /adgroup/insertMultiple request, and members per
    /adgroupmember/insertMultiple request.
.NOTES
    Payload: none besides action. The job imports the domain's changed groups.
#>

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'ChangedWithinHours',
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
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()]            [string] $DomainController,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()]            [string] $AdUserName,
    [ValidateNotNullOrEmpty()]                                  [string] $AdSecretName = 'ad-service-account-password',
    [ValidateRange(1, 8760)]                                    [int]    $ChangedWithinHours = 24,
    [ValidateRange(1, 1000)]                                    [int]    $ImportBatchSize = 200
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
# The Automation job pane prints ANSI escape codes literally, which buries the text of
# every error record under colour sequences.
$PSStyle.OutputRendering = 'PlainText'

$context = Test-RmaPrerequisite -Instance $Instance -VaultName $VaultName `
    -ManagedIdentityClientId $ManagedIdentityClientId -ServiceNowUserName $ServiceNowUserName

# Every AD cmdlet goes to this domain controller as the service account. The job runs as
# SYSTEM, whose own identity is not the service account.
$server = @{
    Server     = $DomainController
    Credential = Get-RmaSecret -VaultName $VaultName -Name $AdSecretName `
        -ManagedIdentityClientId $ManagedIdentityClientId -AsCredential -UserName $AdUserName
}

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Import-ADGroups' -Body {
    # The payload carries nothing but the action, which the loop has already checked.
    param($job)

    $domainUri = "$($context.BaseUri)/api/x_autps_active_dir/domain/$DomainId"
    # Member cleanup marks what ServiceNow has not received since this time. Five minutes
    # early, so a worker clock ahead of ServiceNow's cannot mark members this import wrote.
    $startedAt = [datetime]::UtcNow.AddMinutes(-5).ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
    # whenChanged as LDAP generalized time, in UTC. A string filter would have to reach a
    # variable of this scriptblock, which the AD cmdlets resolve in their own scope.
    $sinceTime = [datetime]::UtcNow.AddHours(-$ChangedWithinHours)
    $since = $sinceTime.ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
    $ldapFilter = '(whenChanged>={0})' -f $sinceTime.ToString('yyyyMMddHHmmss.0Z', [Globalization.CultureInfo]::InvariantCulture)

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
                Write-RmaLog -Level Warning -Message "ServiceNow did not write an AD $label" -Data $data
            }
            if ($notWritten.Count -lt $batchFailed) {
                Write-RmaLog -Level Warning -Message "ServiceNow answered for fewer AD $label records than were sent" -Data @{
                    sent = $batch.Count; answered = $entries.Count
                }
            }
        }
        [pscustomobject]@{ Entries = $entries; Failed = $batchFailed }
    }

    Invoke-RmaRestMethod -Method PATCH -Headers $context.Headers -Uri "$domainUri/syncstate/updating" | Out-Null

    $read = 0; $synced = 0; $members = 0; $membersMarked = 0
    try {
        # Read everything first, as compact records, so the enumeration is not held open
        # while ServiceNow is written to.
        $records = [System.Collections.Generic.List[object]]::new()
        Get-ADGroup -LDAPFilter $ldapFilter -Properties Description, ManagedBy @server | ForEach-Object {
            $record = [ordered]@{
                description       = $_.Description
                distinguishedname = $_.DistinguishedName
                domain            = $DomainId
                groupcategory     = "$($_.GroupCategory)"
                groupscope        = "$($_.GroupScope)"
                managedby         = $_.ManagedBy
                name              = $_.Name
                objectclass       = $_.ObjectClass
                objectguid        = "$($_.ObjectGUID)"
                path              = $_.DistinguishedName
            }
            # An empty string clears the field in ServiceNow; null would leave it as it was.
            foreach ($key in @($record.Keys)) { if ($null -eq $record[$key]) { $record[$key] = '' } }
            $records.Add($record)
        }
        $read = $records.Count
        Write-RmaLog -Level Information -Message 'Changed AD groups read' -Data @{ groups = $read; changedSince = $since; queueSysId = $job.sys_id }

        for ($offset = 0; $offset -lt $read; $offset += $ImportBatchSize) {
            $batch = $records.GetRange($offset, [math]::Min($ImportBatchSize, $read - $offset)).ToArray()
            $written = & $write 'adgroup' $batch 'group' { param($r) @{ name = $r['name']; objectGuid = $r['objectguid'] } }

            # Members only for the groups ServiceNow syncs, as 1.0 meant to.
            foreach ($entry in $written.Entries) {
                $policy = $entry.PSObject.Properties['sync_policy']?.Value
                if ($null -eq $policy -or "$policy" -eq '' -or [int] "$policy" -le 0) { continue }
                $index = $entry.PSObject.Properties['index']?.Value
                if (-not ($index -is [ValueType] -and $index -ge 0 -and $index -lt $batch.Count)) { continue }
                $groupGuid = $batch[[int] $index]['objectguid']
                $synced++

                $memberRecords = @(Get-ADGroupMember -Identity $groupGuid @server | ForEach-Object {
                        [ordered]@{
                            domain      = $DomainId
                            groupguid   = $groupGuid
                            name        = "$($_.Name)"
                            objectclass = "$($_.objectClass)"
                            objectguid  = "$($_.ObjectGUID)"
                        }
                    })
                $members += $memberRecords.Count

                $groupFailed = 0
                for ($m = 0; $m -lt $memberRecords.Count; $m += $ImportBatchSize) {
                    $memberBatch = $memberRecords[$m..([math]::Min($m + $ImportBatchSize, $memberRecords.Count) - 1)]
                    $groupFailed += (& $write 'adgroupmember' $memberBatch 'group member' {
                            param($r) @{ groupGuid = $r['groupguid']; objectGuid = $r['objectguid'] }
                        }).Failed
                }

                # A group with no members is cleaned up too, so its last members are marked.
                if ($groupFailed -eq 0) {
                    $memberCleanup = Invoke-RmaRestMethod -Method PATCH -Headers $context.Headers -Uri "$domainUri/adgroupmember/cleanup" `
                        -Body ([Text.Encoding]::UTF8.GetBytes((@{ groupguid = $groupGuid; started_at = $startedAt } | ConvertTo-Json -Compress)))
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
        groups = $read; syncedGroups = $synced; members = $members; membersMarkedObsolete = $membersMarked
        inserted = $counts.inserted; updated = $counts.updated; skipped = $counts.skipped; failed = $counts.failed
        batches = $counts.batches; changedSince = $since; queueSysId = $job.sys_id
    }
    if ($counts.failed -gt 0) {
        Write-RmaLog -Level Error -Message 'AD group import incomplete' -Data $fields
        throw "$($counts.failed) changed AD group or member record(s) were not written to ServiceNow."
    }
    Write-RmaLog -Level Information -Message 'Changed AD groups imported' -Data $fields
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
