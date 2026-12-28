#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks';                   RequiredVersion = '2.7.0'  }
#Requires -Modules @{ ModuleName = 'Microsoft.Graph.Authentication'; RequiredVersion = '2.39.0' }

<#
.SYNOPSIS
    Imports every Entra ID administrative unit into ServiceNow from the ServiceNow command
    queue, then marks the ones that are gone.
.DESCRIPTION
    Built on Initial-Import-EntraGroups, which imports groups the same way. The app
    registration needs to read administrative units (AdministrativeUnit.Read.All).

    One job reads every administrative unit in the tenant and is a full import:
      - The domain's sync state is set to 'updating', and to 'ready' through
        /syncstate/ready when the import ends, also when it fails.
      - Administrative units are read from Graph a page of ImportBatchSize at a time and
        each page is written to /entraidadministrativeunit/insertMultiple, which upserts on
        id, the unit's Graph object id, and stamps last_imported.
      - When every unit was written and at least one was read,
        /entraidadministrativeunit/cleanup is sent started_at and marks as Obsolete the
        domain's units this import did not write: the units deleted in Entra ID. After a
        partial import it is skipped, since it would mark good units. A tenant with no
        administrative units completes without cleanup.
      - A unit the endpoint reports as failed is logged, the import continues, and the job
        fails at the end. A page Graph or the endpoint refuses fails the job at once.
      - Members are not imported, as in 1.0.

    Against 1.0: 1.0 read only the first page of units (100), wrote one PUT each to /aadou,
    and never marked a unit deleted in Entra ID.

    The fields are 1.0's. id, not objectguid, is the key, as the ServiceNow table has it.
    Every empty value is sent as an empty string, never as null.
.PARAMETER ImportBatchSize
    Administrative units per Graph page and per /entraidadministrativeunit/insertMultiple
    request. Graph returns at most 999 a page. A request must finish within
    Invoke-RmaRestMethod's 60-second timeout.
.NOTES
    Payload: none besides action. The job imports every administrative unit in the tenant.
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

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Import-EntraAdministrativeUnit' -Body {
    # The payload carries nothing but the action, which the loop has already checked.
    param($job)

    $domainUri = "$($context.BaseUri)/api/x_autps_active_dir/domain/$DomainId"
    $select = 'description,displayName,id,membershipRule,membershipRuleProcessingState,membershipType'
    # Cleanup marks what ServiceNow has not received since this time. Five minutes early,
    # so a worker clock ahead of ServiceNow's cannot mark units this import wrote.
    $startedAt = [datetime]::UtcNow.AddMinutes(-5).ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)

    Invoke-RmaRestMethod -Method PATCH -Headers $context.Headers -Uri "$domainUri/syncstate/updating" | Out-Null

    $read = 0; $inserted = 0; $updated = 0; $failed = 0; $batches = 0
    try {
        $uri = "v1.0/directory/administrativeUnits?`$select=$select&`$top=$ImportBatchSize"
        while ($uri) {
            Update-RmaConnection
            # -ErrorAction Stop: the runbook's preference does not reach the Graph cmdlets.
            $page = Invoke-MgGraphRequest -Method GET -Uri $uri -OutputType Hashtable -ErrorAction Stop
            $uri = $page['@odata.nextLink']

            $batch = @(foreach ($unit in @($page['value'])) {
                    $record = [ordered]@{
                        description                   = $unit['description']
                        domain                        = $DomainId
                        id                            = "$($unit['id'])"
                        membershiprule                = $unit['membershipRule']
                        membershipruleprocessingstate = $unit['membershipRuleProcessingState']
                        membershiptype                = $unit['membershipType']
                        name                          = $unit['displayName']
                    }
                    # An empty string clears the field in ServiceNow; null would leave it as it was.
                    foreach ($key in @($record.Keys)) { if ($null -eq $record[$key]) { $record[$key] = '' } }
                    $record
                })
            if ($batch.Count -eq 0) { continue }
            $offset = $read
            $read += $batch.Count

            $body = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $batch -Depth 3 -Compress))
            # PUT is safe to retry: the endpoint upserts on id.
            $answer = Invoke-RmaRestMethod -Method PUT -Headers $context.Headers -Body $body `
                -Uri "$domainUri/entraidadministrativeunit/insertMultiple"
            $batches++

            $result = if ($null -ne $answer) { $answer.PSObject.Properties['result']?.Value }
            $counted = if ($null -ne $result) { $result.PSObject.Properties['inserted']?.Value }
            if ($null -eq $counted) {
                throw "/entraidadministrativeunit/insertMultiple answered without result.inserted for the batch at unit $offset. " +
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
                    $unit = if ($index -is [ValueType] -and $index -ge 0 -and $index -lt $batch.Count) { $batch[[int] $index] } else { @{} }
                    Write-RmaLog -Level Warning -Message 'ServiceNow did not write an Entra ID administrative unit' -Data @{
                        name   = $unit['name']; id = $unit['id']
                        status = $entry.PSObject.Properties['status']?.Value
                        error  = $entry.PSObject.Properties['error']?.Value ?? $entry.PSObject.Properties['message']?.Value
                    }
                }
                if ($notWritten.Count -lt $batchFailed) {
                    Write-RmaLog -Level Warning -Message 'ServiceNow answered for fewer administrative units than were sent' -Data @{
                        sent = $batch.Count; answered = $entries.Count; firstUnit = $offset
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
        units = $read; inserted = $inserted; updated = $updated; failed = $failed; batches = $batches
        queueSysId = $job.sys_id
    }
    if ($failed -gt 0) {
        Write-RmaLog -Level Error -Message 'Entra ID administrative unit import incomplete; cleanup skipped' -Data $fields
        throw "$failed of $read administrative unit(s) were not written to ServiceNow. Cleanup was skipped, so no unit was marked."
    }
    # A tenant may have no administrative units at all. Without one read, cleanup would mark
    # every unit, so it is skipped and the job completes.
    if ($read -gt 0) {
        $cleanup = Invoke-RmaRestMethod -Method PATCH -Headers $context.Headers -Uri "$domainUri/entraidadministrativeunit/cleanup" `
            -Body ([Text.Encoding]::UTF8.GetBytes((@{ started_at = $startedAt } | ConvertTo-Json -Compress)))
        $cleaned = if ($null -ne $cleanup) { $cleanup.PSObject.Properties['result']?.Value }
        $fields['markedObsolete'] = if ($null -ne $cleaned) { $cleaned.PSObject.Properties['marked']?.Value }
    }
    Write-RmaLog -Level Information -Message 'Entra ID administrative units imported' -Data $fields
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
