#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks'; RequiredVersion = '2.7.0' }
#Requires -Modules ActiveDirectory

<#
.SYNOPSIS
    Writes every Active Directory user's manager to ServiceNow from the ServiceNow command
    queue.
.DESCRIPTION
    Built on Import-EntraManagers, the same job for Entra ID. The service account needs
    read access to users only.

    One job reads every user with one directory search and writes objectguid and manager to
    /aduser/insertMultiple in update mode ({ "mode": "update", "users": [...] }), in batches
    of ImportBatchSize:
      - manager is the manager's distinguished name, which the endpoint resolves to the
        manager's record, as it already does for the full import. A user with no manager is
        sent an empty string, which clears the field, so a manager removed in AD is removed
        in ServiceNow.
      - A user ServiceNow does not have yet is answered 'skipped', not created: which users
        exist is the user imports' business. Counted, not failed.
      - A user the endpoint reports as failed is logged, the import continues, and the job
        fails at the end. A batch the endpoint refuses fails the job at once.
      - The domain's sync state is left alone, and no cleanup is called.

    Against 1.0: 1.0 read every property of every user, looked each manager up with its own
    directory call, wrote one PUT per user to /usermanager, sent nothing for a user without
    a manager, so a removed manager stayed in ServiceNow, and then called /user/cleanup.
.PARAMETER DomainController
    Host name or IP address of a domain controller for the domain.
.PARAMETER AdUserName
    The AD service account the runbook acts as.
.PARAMETER AdSecretName
    The Key Vault secret holding that account's password.
.PARAMETER ImportBatchSize
    Users per /aduser/insertMultiple request. The endpoint takes at most 200.
.NOTES
    Payload: none besides action. The job writes the manager of every user in the domain.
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
    [ValidateRange(1, 200)]                                     [int]    $ImportBatchSize = 200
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

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Import-ADManagers' -Body {
    # The payload carries nothing but the action, which the loop has already checked.
    param($job)

    $domainUri = "$($context.BaseUri)/api/x_autps_active_dir/domain/$DomainId"

    # Read everything first, so the enumeration is not held open while ServiceNow is written to.
    $records = @(Get-ADUser -Filter * -Properties Manager @server | ForEach-Object {
            # An empty string clears the manager in ServiceNow.
            [ordered]@{ objectguid = "$($_.ObjectGUID)"; manager = "$($_.Manager)" }
        })
    $withManager = @($records | Where-Object { $_['manager'] }).Count

    $read = $records.Count; $updated = 0; $skipped = 0; $failed = 0; $batches = 0
    for ($offset = 0; $offset -lt $read; $offset += $ImportBatchSize) {
        $batch = @($records[$offset..([math]::Min($offset + $ImportBatchSize, $read) - 1)])
        $body = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject @{ mode = 'update'; users = $batch } -Depth 4 -Compress))
        # PUT is safe to retry: the endpoint only updates.
        $answer = Invoke-RmaRestMethod -Method PUT -Headers $context.Headers -Body $body `
            -Uri "$domainUri/aduser/insertMultiple"
        $batches++

        $result = if ($null -ne $answer) { $answer.PSObject.Properties['result']?.Value }
        $counted = if ($null -ne $result) { $result.PSObject.Properties['updated']?.Value }
        if ($null -eq $counted) {
            throw "/aduser/insertMultiple answered without result.updated for the batch at user $offset. " +
            'The endpoint has changed; check it against #106.'
        }
        $entries = @($result.PSObject.Properties['results']?.Value | Where-Object { $null -ne $_ })
        $updated += @($entries | Where-Object { $_.PSObject.Properties['status']?.Value -eq 'updated' }).Count
        $skipped += @($entries | Where-Object { $_.PSObject.Properties['status']?.Value -eq 'skipped' }).Count
        # Update mode never inserts. An 'inserted' would mean the endpoint ignored the mode
        # and created a user from nothing but an objectGUID.
        $inserted = @($entries | Where-Object { $_.PSObject.Properties['status']?.Value -eq 'inserted' })
        if ($inserted.Count -gt 0) {
            throw "/aduser/insertMultiple created $($inserted.Count) user(s) although the request asked for update mode. " +
            'Add update mode to the endpoint before running this runbook.'
        }
        $notWritten = @($entries | Where-Object { $_.PSObject.Properties['status']?.Value -notin 'updated', 'skipped' })
        $batchFailed = $batch.Count - ($entries.Count - $notWritten.Count)
        if ($batchFailed -gt 0) {
            $failed += $batchFailed
            foreach ($entry in $notWritten) {
                Write-RmaLog -Level Warning -Message 'ServiceNow did not write an AD user''s manager' -Data @{
                    objectGuid = $entry.PSObject.Properties['objectguid']?.Value
                    status     = $entry.PSObject.Properties['status']?.Value
                    error      = $entry.PSObject.Properties['error']?.Value ?? $entry.PSObject.Properties['message']?.Value
                }
            }
            if ($notWritten.Count -lt $batchFailed) {
                Write-RmaLog -Level Warning -Message 'ServiceNow answered for fewer AD users than were sent' -Data @{
                    sent = $batch.Count; answered = $entries.Count; firstUser = $offset
                }
            }
        }
        # A manager the endpoint could not resolve is a warning on the user, not a failure.
        foreach ($entry in @($entries | Where-Object { $_.PSObject.Properties['warning']?.Value })) {
            Write-RmaLog -Level Warning -Message 'ServiceNow could not set an AD user''s manager' -Data @{
                objectGuid = $entry.PSObject.Properties['objectguid']?.Value; warning = $entry.warning
            }
        }
    }

    $fields = @{
        users = $read; withManager = $withManager; updated = $updated; skipped = $skipped; failed = $failed
        batches = $batches; queueSysId = $job.sys_id
    }
    if ($failed -gt 0) {
        Write-RmaLog -Level Error -Message 'AD manager import incomplete' -Data $fields
        throw "$failed of $read AD user(s) did not get their manager written to ServiceNow."
    }
    Write-RmaLog -Level Information -Message 'AD managers imported' -Data $fields
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
