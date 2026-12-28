#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks'; RequiredVersion = '2.6.0' }
#Requires -Modules ActiveDirectory

<#
.SYNOPSIS
    Imports every Active Directory group, and the members of those ServiceNow syncs, into
    ServiceNow from the ServiceNow command queue, then marks the groups and members that
    are gone.
.DESCRIPTION
    Built on Initial-Import-ADUsers, the full import for AD users, which it follows. The
    service account needs read access to groups and their members only.

    One job is one full import. It runs at installation and weekly, like the user imports
    (docs/DECISIONS.md D12), so a group changed or deleted in AD is found.
      - The domain's sync state is set to 'updating', and to 'ready' through
        /syncstate/ready when the import ends, also when it fails.
      - Every group is read from the directory first, then written in batches of
        ImportBatchSize to /adgroup/insertMultiple, which upserts on objectguid and stamps
        last_imported. Reading first keeps the directory enumeration short, as
        Initial-Import-ADUsers does.
      - For every group the endpoint answers with a sync_policy above 0, its direct members
        are read with Get-ADGroupMember and written to /adgroupmember/insertMultiple, then
        /adgroupmember/cleanup is sent the group and started_at and marks the members who
        left it. Only when every member of that group was written. A member ServiceNow has
        no record type for, such as a computer or a nested group, is answered 'skipped',
        which is counted, not failed.
      - When every group and member was written and at least one group was read,
        /adgroup/cleanup is sent started_at and marks as Obsolete the domain's groups this
        import did not write: the groups deleted in AD. After a partial import it is
        skipped, since it would mark good groups.
      - A batch the endpoint refuses fails the job at once, after Invoke-RmaRestMethod's
        retries. A record the endpoint reports as failed is logged, the import continues,
        and the job fails at the end.
      - The import holds the job for as long as it runs. Invoke-RmaQueueLoop's heartbeat
        keeps the claim, so the watchdog does not requeue it.

    Against 1.0: the members of synced groups were read but never written (the call was
    commented out as not working), and the cleanup it called was 1.0's /adgroup/cleanup,
    which in 1.0 meant Entra ID groups, so AD groups were never cleaned up (D14).

    The fields are 1.0's, with one change: the manager is sent as managedby, the
    distinguished name, which the endpoint resolves to the AD user, as 1.0's group endpoint
    did. 1.0 sent the distinguished name in managedbyaduser, a reference field, so it was
    never set. Every empty value is sent as an empty string, never as null.

    Get-ADGroupMember fails for a group with more than 5,000 members unless the domain
    controller's MaxGroupOrMemberEntries is raised. Such a group fails the job with the
    directory's own error, and its members are not written.
.PARAMETER DomainController
    Host name or IP address of a domain controller for the domain.
.PARAMETER AdUserName
    The AD service account the runbook acts as.
.PARAMETER AdSecretName
    The Key Vault secret holding that account's password.
.PARAMETER ImportBatchSize
    Groups per /adgroup/insertMultiple request, and members per
    /adgroupmember/insertMultiple request. A request must finish within
    Invoke-RmaRestMethod's 60-second timeout.
.NOTES
    Payload: none besides action. The job imports every group in the domain.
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
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()]            [string] $DomainController,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()]            [string] $AdUserName,
    [ValidateNotNullOrEmpty()]                                  [string] $AdSecretName = 'ad-service-account-password',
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

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Initial-Import-ADGroups' -Body {
    # The payload carries nothing but the action, which the loop has already checked.
    param($job)

    $domainUri = "$($context.BaseUri)/api/x_autps_active_dir/domain/$DomainId"
    # Cleanup marks what ServiceNow has not received since this time. Five minutes early,
    # so a worker clock ahead of ServiceNow's cannot mark records this import wrote.
    $startedAt = [datetime]::UtcNow.AddMinutes(-5).ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)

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
        Get-ADGroup -Filter * -Properties Description, ManagedBy @server | ForEach-Object {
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
        Write-RmaLog -Level Information -Message 'AD groups read' -Data @{ groups = $read; queueSysId = $job.sys_id }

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
        batches = $counts.batches; queueSysId = $job.sys_id
    }
    if ($counts.failed -gt 0) {
        Write-RmaLog -Level Error -Message 'AD group import incomplete; cleanup skipped' -Data $fields
        throw "$($counts.failed) AD group or member record(s) were not written to ServiceNow. Group cleanup was skipped, so no group was marked."
    }
    if ($read -eq 0) {
        throw 'No AD groups were read, so nothing was imported and cleanup was skipped. Check the service account''s read access.'
    }

    $cleanup = Invoke-RmaRestMethod -Method PATCH -Headers $context.Headers -Uri "$domainUri/adgroup/cleanup" `
        -Body ([Text.Encoding]::UTF8.GetBytes((@{ started_at = $startedAt } | ConvertTo-Json -Compress)))
    $cleaned = if ($null -ne $cleanup) { $cleanup.PSObject.Properties['result']?.Value }
    $fields['markedObsolete'] = if ($null -ne $cleaned) { $cleaned.PSObject.Properties['marked']?.Value }
    Write-RmaLog -Level Information -Message 'AD groups imported' -Data $fields
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
