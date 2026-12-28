#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks'; RequiredVersion = '2.7.0' }
#Requires -Modules ActiveDirectory

<#
.SYNOPSIS
    Imports every member of one Active Directory group into ServiceNow, and marks the
    members that left it, from the ServiceNow command queue.
.DESCRIPTION
    Built on Import-EntraGroupMembers, the same job for Entra ID. The service account needs
    read access to groups and their members only.

    ServiceNow sends this command for one group, named by objectGUID in the payload field
    'group'. One job is one group:
      - The group is read first. One that does not exist fails the job: ServiceNow asked
        for a group the directory does not have.
      - Its members are read with one search, (memberOf=<group DN>), instead of one lookup
        per member, and without the 5,000-member limit of Get-ADGroupMember. The search
        does not see members for whom the group is their primary group (usually Domain
        Users), as memberOf does not list it.
      - The members are written to /adgroupmember/insertMultiple in batches of
        ImportBatchSize. A member ServiceNow has no record type for, such as a computer or
        a nested group, is answered 'skipped', which is counted, not failed.
      - When every member was written, /adgroupmember/cleanup is sent the group and
        started_at and marks the members who left it. A group with no members is sent too,
        so its last members are marked. After a partial import cleanup is skipped.
      - The domain's sync state is left alone.

    Against 1.0: 1.0 resolved every member with its own directory lookup, wrote one PUT per
    member in parallel and swallowed every failure, so a job always completed even when no
    member was written. It then called 1.0's /adgroup/cleanup, the cleanup of every Entra
    ID group in the domain (D14), and never marked a member who had left.
.PARAMETER DomainController
    Host name or IP address of a domain controller for the domain.
.PARAMETER AdUserName
    The AD service account the runbook acts as.
.PARAMETER AdSecretName
    The Key Vault secret holding that account's password.
.PARAMETER ImportBatchSize
    Members per /adgroupmember/insertMultiple request.
.NOTES
    Payload: group (required), the group's objectGUID.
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

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Import-ADGroupMembers' -Body {
    param($job, $p)

    # Read through PSObject: under StrictMode a missing field would otherwise throw a
    # property-not-found that says nothing about the payload.
    $groupGuid = "$($p.PSObject.Properties['group']?.Value)".Trim()
    if ($groupGuid -notmatch '^[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}\z') {
        throw "Payload field 'group' is empty or is not an objectGUID. Correct the ServiceNow record."
    }

    $domainUri = "$($context.BaseUri)/api/x_autps_active_dir/domain/$DomainId"
    # Cleanup marks the members ServiceNow has not received since this time. Five minutes
    # early, so a worker clock ahead of ServiceNow's cannot mark members this import wrote.
    $startedAt = [datetime]::UtcNow.AddMinutes(-5).ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)

    $group = Get-ADGroup -Identity $groupGuid @server
    if ("$($group.ObjectGUID)" -ne $groupGuid) {
        throw "The directory returned a group other than the one payload field 'group' names; nothing was imported."
    }

    # RFC 4515: these characters must be escaped inside a filter value.
    $escaped = ($group.DistinguishedName -replace '\\', '\5c' -replace '\*', '\2a' -replace '\(', '\28' -replace '\)', '\29' -replace "`0", '\00')
    $records = @(Get-ADObject -LDAPFilter "(memberOf=$escaped)" -Properties objectGUID, objectClass @server | ForEach-Object {
            [ordered]@{
                domain      = $DomainId
                groupguid   = $groupGuid
                name        = "$($_.Name)"
                objectclass = "$($_.ObjectClass)"
                objectguid  = "$($_.ObjectGUID)"
            }
        })

    $read = $records.Count; $inserted = 0; $updated = 0; $skipped = 0; $failed = 0; $batches = 0
    for ($offset = 0; $offset -lt $read; $offset += $ImportBatchSize) {
        $batch = $records[$offset..([math]::Min($offset + $ImportBatchSize, $read) - 1)]
        $body = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject @($batch) -Depth 3 -Compress))
        # PUT is safe to retry: the endpoint upserts on the group and the member.
        $answer = Invoke-RmaRestMethod -Method PUT -Headers $context.Headers -Body $body `
            -Uri "$domainUri/adgroupmember/insertMultiple"
        $batches++

        $result = if ($null -ne $answer) { $answer.PSObject.Properties['result']?.Value }
        $counted = if ($null -ne $result) { $result.PSObject.Properties['inserted']?.Value }
        if ($null -eq $counted) {
            throw "/adgroupmember/insertMultiple answered without result.inserted for the batch at member $offset. " +
            'The endpoint has changed or does not exist yet; check it against #106.'
        }
        $inserted += [int] $counted
        $updated += [int] $result.PSObject.Properties['updated']?.Value

        $entries = @($result.PSObject.Properties['results']?.Value | Where-Object { $null -ne $_ })
        $skipped += @($entries | Where-Object { $_.PSObject.Properties['status']?.Value -eq 'skipped' }).Count
        $notWritten = @($entries | Where-Object { $_.PSObject.Properties['status']?.Value -notin 'inserted', 'updated', 'skipped' })
        $batchFailed = @($batch).Count - ($entries.Count - $notWritten.Count)
        if ($batchFailed -gt 0) {
            $failed += $batchFailed
            foreach ($entry in $notWritten) {
                Write-RmaLog -Level Warning -Message 'ServiceNow did not write an AD group member' -Data @{
                    groupGuid  = $groupGuid; objectGuid = $entry.PSObject.Properties['objectguid']?.Value
                    status     = $entry.PSObject.Properties['status']?.Value
                    error      = $entry.PSObject.Properties['error']?.Value ?? $entry.PSObject.Properties['message']?.Value
                }
            }
            if ($notWritten.Count -lt $batchFailed) {
                Write-RmaLog -Level Warning -Message 'ServiceNow answered for fewer AD group members than were sent' -Data @{
                    sent = @($batch).Count; answered = $entries.Count; firstMember = $offset
                }
            }
        }
    }

    $fields = @{
        group = "$($group.Name)"; groupGuid = $groupGuid
        members = $read; inserted = $inserted; updated = $updated; skipped = $skipped; failed = $failed; batches = $batches
        queueSysId = $job.sys_id
    }
    if ($failed -gt 0) {
        Write-RmaLog -Level Error -Message 'AD group member import incomplete; cleanup skipped' -Data $fields
        throw "$failed of $read member(s) of AD group '$groupGuid' were not written to ServiceNow. Cleanup was skipped, so no member was marked."
    }

    $cleanup = Invoke-RmaRestMethod -Method PATCH -Headers $context.Headers -Uri "$domainUri/adgroupmember/cleanup" `
        -Body ([Text.Encoding]::UTF8.GetBytes((@{ groupguid = $groupGuid; started_at = $startedAt } | ConvertTo-Json -Compress)))
    $cleaned = if ($null -ne $cleanup) { $cleanup.PSObject.Properties['result']?.Value }
    $fields['markedObsolete'] = if ($null -ne $cleaned) { $cleaned.PSObject.Properties['marked']?.Value }
    Write-RmaLog -Level Information -Message 'AD group members imported' -Data $fields
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
