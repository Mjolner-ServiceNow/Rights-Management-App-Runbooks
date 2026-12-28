#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks'; RequiredVersion = '2.6.0' }
#Requires -Modules ActiveDirectory

<#
.SYNOPSIS
    Imports every Active Directory organizational unit into ServiceNow from the ServiceNow
    command queue, then marks the ones that are gone.
.DESCRIPTION
    Built on Import-EntraAdministrativeUnit, which imports Entra ID's counterpart the same
    way. The service account needs read access to organizational units only.

    One job reads every organizational unit in the domain and is a full import. A domain has
    few of them, so reading all of them each run costs little, and it is the only import of
    OUs there is: 1.0 had no initial OU import, and its hourly import took only the OUs
    created since the previous day, so the OUs that existed at installation never reached
    ServiceNow.
      - The domain's sync state is set to 'updating', and to 'ready' through
        /syncstate/ready when the import ends, also when it fails.
      - Every OU is read first, then written in batches of ImportBatchSize to
        /adorganizationalunit/insertMultiple, which upserts on id, the OU's objectGUID, and
        stamps last_imported.
      - When every OU was written and at least one was read,
        /adorganizationalunit/cleanup is sent started_at and marks as Obsolete the domain's
        OUs this import did not write: the OUs deleted in AD. After a partial import it is
        skipped, since it would mark good OUs.
      - An OU the endpoint reports as failed is logged, the import continues, and the job
        fails at the end. A batch the endpoint refuses fails the job at once.

    The fields are 1.0's, id being the objectGUID as 1.0 sent it. Every empty value is sent
    as an empty string, never as null.
.PARAMETER DomainController
    Host name or IP address of a domain controller for the domain.
.PARAMETER AdUserName
    The AD service account the runbook acts as.
.PARAMETER AdSecretName
    The Key Vault secret holding that account's password.
.PARAMETER ImportBatchSize
    OUs per /adorganizationalunit/insertMultiple request.
.NOTES
    Payload: none besides action. The job imports every OU in the domain.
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

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Import-ADOrganizationalUnits' -Body {
    # The payload carries nothing but the action, which the loop has already checked.
    param($job)

    $domainUri = "$($context.BaseUri)/api/x_autps_active_dir/domain/$DomainId"
    # Cleanup marks what ServiceNow has not received since this time. Five minutes early,
    # so a worker clock ahead of ServiceNow's cannot mark OUs this import wrote.
    $startedAt = [datetime]::UtcNow.AddMinutes(-5).ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)

    Invoke-RmaRestMethod -Method PATCH -Headers $context.Headers -Uri "$domainUri/syncstate/updating" | Out-Null

    $read = 0; $inserted = 0; $updated = 0; $failed = 0; $batches = 0
    try {
        $records = @(Get-ADOrganizationalUnit -Filter * -Properties Description @server | ForEach-Object {
                $record = [ordered]@{
                    description       = $_.Description
                    distinguishedname = $_.DistinguishedName
                    domain            = $DomainId
                    id                = "$($_.ObjectGUID)"
                    name              = $_.Name
                }
                # An empty string clears the field in ServiceNow; null would leave it as it was.
                foreach ($key in @($record.Keys)) { if ($null -eq $record[$key]) { $record[$key] = '' } }
                $record
            })
        $read = $records.Count

        for ($offset = 0; $offset -lt $read; $offset += $ImportBatchSize) {
            $batch = @($records[$offset..([math]::Min($offset + $ImportBatchSize, $read) - 1)])
            $body = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $batch -Depth 3 -Compress))
            # PUT is safe to retry: the endpoint upserts on id.
            $answer = Invoke-RmaRestMethod -Method PUT -Headers $context.Headers -Body $body `
                -Uri "$domainUri/adorganizationalunit/insertMultiple"
            $batches++

            $result = if ($null -ne $answer) { $answer.PSObject.Properties['result']?.Value }
            $counted = if ($null -ne $result) { $result.PSObject.Properties['inserted']?.Value }
            if ($null -eq $counted) {
                throw "/adorganizationalunit/insertMultiple answered without result.inserted for the batch at OU $offset. " +
                'The endpoint has changed or does not exist yet; check it against #106.'
            }
            $inserted += [int] $counted
            $updated += [int] $result.PSObject.Properties['updated']?.Value

            $entries = @($result.PSObject.Properties['results']?.Value | Where-Object { $null -ne $_ })
            $notWritten = @($entries | Where-Object { $_.PSObject.Properties['status']?.Value -notin 'inserted', 'updated' })
            $batchFailed = $batch.Count - ($entries.Count - $notWritten.Count)
            if ($batchFailed -gt 0) {
                $failed += $batchFailed
                foreach ($entry in $notWritten) {
                    $index = $entry.PSObject.Properties['index']?.Value
                    $ou = if ($index -is [ValueType] -and $index -ge 0 -and $index -lt $batch.Count) { $batch[[int] $index] } else { @{} }
                    Write-RmaLog -Level Warning -Message 'ServiceNow did not write an AD organizational unit' -Data @{
                        name   = $ou['name']; id = $ou['id']
                        status = $entry.PSObject.Properties['status']?.Value
                        error  = $entry.PSObject.Properties['error']?.Value ?? $entry.PSObject.Properties['message']?.Value
                    }
                }
                if ($notWritten.Count -lt $batchFailed) {
                    Write-RmaLog -Level Warning -Message 'ServiceNow answered for fewer OUs than were sent' -Data @{
                        sent = $batch.Count; answered = $entries.Count; firstOu = $offset
                    }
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
        ous = $read; inserted = $inserted; updated = $updated; failed = $failed; batches = $batches
        queueSysId = $job.sys_id
    }
    if ($failed -gt 0) {
        Write-RmaLog -Level Error -Message 'AD organizational unit import incomplete; cleanup skipped' -Data $fields
        throw "$failed of $read organizational unit(s) were not written to ServiceNow. Cleanup was skipped, so no OU was marked."
    }
    if ($read -eq 0) {
        throw 'No organizational units were read, so nothing was imported and cleanup was skipped. Check the service account''s read access.'
    }

    $cleanup = Invoke-RmaRestMethod -Method PATCH -Headers $context.Headers -Uri "$domainUri/adorganizationalunit/cleanup" `
        -Body ([Text.Encoding]::UTF8.GetBytes((@{ started_at = $startedAt } | ConvertTo-Json -Compress)))
    $cleaned = if ($null -ne $cleanup) { $cleanup.PSObject.Properties['result']?.Value }
    $fields['markedObsolete'] = if ($null -ne $cleaned) { $cleaned.PSObject.Properties['marked']?.Value }
    Write-RmaLog -Level Information -Message 'AD organizational units imported' -Data $fields
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
