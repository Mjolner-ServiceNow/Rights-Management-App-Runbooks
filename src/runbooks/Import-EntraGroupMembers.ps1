#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks';                   RequiredVersion = '2.7.0'  }
#Requires -Modules @{ ModuleName = 'Microsoft.Graph.Authentication'; RequiredVersion = '2.39.0' }

<#
.SYNOPSIS
    Imports every member of one Entra ID group into ServiceNow, and marks the members that
    left it, from the ServiceNow command queue.
.DESCRIPTION
    Built on Import-EntraGroups, which writes members the same way. The app registration
    needs to read groups and their members (Group.Read.All and GroupMember.Read.All).

    ServiceNow sends this command for one group, named by object id in the payload field
    'group'. One job is one group:
      - The group is read from Graph first. One that is not found and is in deleted items
        was deleted: the job completes with a warning. One that is not found otherwise may
        not have replicated yet (D19): the loop runs the job again, and completes it once
        its retries are used.
      - Every direct member, every page of them, is written to
        /entraidgroupmember/insertMultiple in batches of ImportBatchSize. The member table
        links users only, so the endpoint answers 'skipped' for a nested group or a
        device; those are counted, not failed.
      - When every member was written, /entraidgroupmember/cleanup is sent the group and
        started_at, when the import began, and marks as Obsolete the group's members it
        did not receive since then: the users who left the group in Entra ID. A group with
        no members is sent too, so its last members are marked. After a partial import
        cleanup is skipped, since it would mark members that are still there.
      - A member the endpoint reports as failed is logged, the import continues, and the
        job fails at the end. A batch the endpoint refuses fails the job at once.

    Against 1.0: 1.0 wrote the members one PUT each, in parallel, and swallowed every
    failure, so a job always completed even when no member was written. It then called
    /adgroup/cleanup, the cleanup of every Entra ID group in the domain, after importing
    one group's members, and never marked a member who had left. It set the whole domain
    to 'updating' and back for the one group; 2.0 leaves the domain's sync state alone, as
    Import-EntraMFA does for one user. 1.0's Get-EntraGroupMembers was the same file
    under another name and handled the same command, so this runbook replaces both.
.PARAMETER ImportBatchSize
    Members per Graph page and per /entraidgroupmember/insertMultiple request. Graph returns
    at most 999 a page. A request must finish within Invoke-RmaRestMethod's 60-second
    timeout.
.NOTES
    Payload: group (required), the group's Entra ID object id.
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

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Import-EntraGroupMembers' -Body {
    param($job, $p)

    # The group id becomes a segment of Graph URLs, so it must be an object id and nothing
    # else. Read through PSObject: under StrictMode a missing field would otherwise throw a
    # property-not-found that says nothing about the payload.
    $groupId = "$($p.PSObject.Properties['group']?.Value)".Trim()
    if ($groupId -notmatch '^[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\z') {
        throw "Payload field 'group' is empty or is not an object id. Correct the ServiceNow record."
    }

    $domainUri = "$($context.BaseUri)/api/x_autps_active_dir/domain/$DomainId"
    # Cleanup marks the members ServiceNow has not received since this time. Five minutes
    # early, so a worker clock ahead of ServiceNow's cannot mark members this import wrote.
    $startedAt = [datetime]::UtcNow.AddMinutes(-5).ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)

    try {
        # -ErrorAction Stop: the runbook's preference does not reach the Graph cmdlets.
        $group = Invoke-MgGraphRequest -Method GET -Uri "v1.0/groups/$($groupId)?`$select=id,displayName" `
            -OutputType Hashtable -ErrorAction Stop
    } catch {
        if ("$($_.Exception.Message) $($_.FullyQualifiedErrorId)" -notmatch 'Request_ResourceNotFound|NotFound|404') { throw }
        # Not found is either gone or not replicated yet (D19).
        if (Test-RmaDeletedDirectoryObject -Id $groupId) {
            Write-RmaLog -Level Warning -Message 'Entra group not found; it was deleted' -Data @{
                group = $groupId; inDeletedItems = $true; queueSysId = $job.sys_id
            }
            return
        }
        Request-RmaJobRetry -CompleteWhenExhausted -Reason "Entra group '$groupId' not found"
    }
    if ("$($group['id'])" -ne $groupId) {
        throw "Graph returned a group other than the one payload field 'group' names; nothing was imported."
    }

    $read = 0; $inserted = 0; $updated = 0; $skipped = 0; $failed = 0; $batches = 0
    $uri = "v1.0/groups/$groupId/members?`$select=id,displayName&`$top=$ImportBatchSize"
    while ($uri) {
        Update-RmaConnection
        $page = Invoke-MgGraphRequest -Method GET -Uri $uri -OutputType Hashtable -ErrorAction Stop
        $uri = $page['@odata.nextLink']

        $batch = @(foreach ($member in @($page['value'])) {
                [ordered]@{
                    domain    = $DomainId
                    groupguid = $groupId
                    name      = "$($member['displayName'])"
                    objectid  = "$($member['id'])"
                }
            })
        if ($batch.Count -eq 0) { continue }
        $offset = $read
        $read += $batch.Count

        $body = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $batch -Depth 3 -Compress))
        # PUT is safe to retry: the endpoint upserts on the group and the member.
        $answer = Invoke-RmaRestMethod -Method PUT -Headers $context.Headers -Body $body `
            -Uri "$domainUri/entraidgroupmember/insertMultiple"
        $batches++

        $result = if ($null -ne $answer) { $answer.PSObject.Properties['result']?.Value }
        $counted = if ($null -ne $result) { $result.PSObject.Properties['inserted']?.Value }
        if ($null -eq $counted) {
            throw "/entraidgroupmember/insertMultiple answered without result.inserted for the batch at member $offset. " +
            'The endpoint has changed or does not exist yet; check it against #106.'
        }
        $inserted += [int] $counted
        $updated += [int] $result.PSObject.Properties['updated']?.Value

        $entries = @($result.PSObject.Properties['results']?.Value | Where-Object { $null -ne $_ })
        $skipped += @($entries | Where-Object { $_.PSObject.Properties['status']?.Value -eq 'skipped' }).Count
        $notWritten = @($entries | Where-Object { $_.PSObject.Properties['status']?.Value -notin 'inserted', 'updated', 'skipped' })
        $batchFailed = $batch.Count - ($entries.Count - $notWritten.Count)
        if ($batchFailed -gt 0) {
            $failed += $batchFailed
            foreach ($entry in $notWritten) {
                Write-RmaLog -Level Warning -Message 'ServiceNow did not write an Entra ID group member' -Data @{
                    groupId  = $groupId; objectId = $entry.PSObject.Properties['objectid']?.Value
                    status   = $entry.PSObject.Properties['status']?.Value
                    error    = $entry.PSObject.Properties['error']?.Value ?? $entry.PSObject.Properties['message']?.Value
                }
            }
            if ($notWritten.Count -lt $batchFailed) {
                Write-RmaLog -Level Warning -Message 'ServiceNow answered for fewer Entra ID group members than were sent' -Data @{
                    sent = $batch.Count; answered = $entries.Count; firstMember = $offset
                }
            }
        }
    }

    $fields = @{
        group = "$($group['displayName'])"; groupId = $groupId
        members = $read; inserted = $inserted; updated = $updated; skipped = $skipped; failed = $failed; batches = $batches
        queueSysId = $job.sys_id
    }
    if ($failed -gt 0) {
        Write-RmaLog -Level Error -Message 'Entra ID group member import incomplete; cleanup skipped' -Data $fields
        throw "$failed of $read member(s) of Entra group '$groupId' were not written to ServiceNow. Cleanup was skipped, so no member was marked."
    }

    $cleanupBody = @{ groupguid = $groupId; started_at = $startedAt } | ConvertTo-Json -Compress
    $cleanup = Invoke-RmaRestMethod -Method PATCH -Headers $context.Headers -Uri "$domainUri/entraidgroupmember/cleanup" `
        -Body ([Text.Encoding]::UTF8.GetBytes($cleanupBody))
    $cleaned = if ($null -ne $cleanup) { $cleanup.PSObject.Properties['result']?.Value }
    $fields['markedObsolete'] = if ($null -ne $cleaned) { $cleaned.PSObject.Properties['marked']?.Value }
    Write-RmaLog -Level Information -Message 'Entra ID group members imported' -Data $fields
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
