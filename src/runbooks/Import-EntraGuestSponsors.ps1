#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks';                   RequiredVersion = '2.6.0'  }
#Requires -Modules @{ ModuleName = 'Microsoft.Graph.Authentication'; RequiredVersion = '2.39.0' }

<#
.SYNOPSIS
    Writes every Entra ID guest user's sponsor to ServiceNow from the ServiceNow command
    queue.
.DESCRIPTION
    Built on Import-EntraManagers, which writes the manager the same way. The app
    registration needs to read every user and their sponsors (User.Read.All).

    One job reads every guest user in the tenant (userType eq 'Guest'), a Graph page of
    ImportBatchSize at a time, renewing the Graph connection between pages, reads each
    guest's sponsors, and writes objectguid and sponsor for each page to
    /entraiduser/insertMultiple in update mode ({ "mode": "update", "users": [...] }):
      - A guest ServiceNow does not have yet is answered 'skipped', not created. Counted,
        not failed.
      - sponsor is the first sponsor's object id, which the endpoint resolves to their
        record in ServiceNow; the ServiceNow field holds one sponsor. A guest with no
        sponsor is sent an empty string, which clears the field.
      - A guest the endpoint reports as failed is logged, the import continues, and the
        job fails at the end. A page Graph or the endpoint refuses fails the job at once.
      - The domain's sync state is left alone, and no cleanup is called.

    Against 1.0: 1.0 read only the first page of guests (100), wrote one PATCH per guest to
    /useradsponsors, sent nothing for a guest without a sponsor, so a removed sponsor
    stayed in ServiceNow, and then called /user/cleanup, 1.0's cleanup of Active Directory
    users.
.PARAMETER ImportBatchSize
    Guests per Graph page and per /entraiduser/insertMultiple request. Each guest costs one
    more Graph call for its sponsors. A request must finish within Invoke-RmaRestMethod's
    60-second timeout.
.NOTES
    Payload: none besides action. The job writes the sponsor of every guest in the tenant.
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
    [ValidateRange(1, 999)]                                     [int]    $ImportBatchSize = 100
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
# The Automation job pane prints ANSI escape codes literally, which buries the text of
# every error record under colour sequences.
$PSStyle.OutputRendering = 'PlainText'

$context = Test-RmaPrerequisite -Instance $Instance -VaultName $VaultName `
    -ManagedIdentityClientId $ManagedIdentityClientId -ServiceNowUserName $ServiceNowUserName

Connect-RmaGraph -Context $context -TenantId $TenantId -ApplicationId $ApplicationId

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Import-EntraGuestSponsors' -Body {
    # The payload carries nothing but the action, which the loop has already checked.
    param($job)

    $domainUri = "$($context.BaseUri)/api/x_autps_active_dir/domain/$DomainId"
    $read = 0; $updated = 0; $skipped = 0; $failed = 0; $batches = 0; $withSponsor = 0

    $filter = [uri]::EscapeDataString("userType eq 'Guest'")
    $uri = "v1.0/users?`$filter=$filter&`$select=id&`$top=$ImportBatchSize"
    while ($uri) {
        Update-RmaConnection
        # -ErrorAction Stop: the runbook's preference does not reach the Graph cmdlets.
        $page = Invoke-MgGraphRequest -Method GET -Uri $uri -OutputType Hashtable -ErrorAction Stop
        $uri = $page['@odata.nextLink']

        $batch = @(foreach ($user in @($page['value'])) {
                $userId = "$($user['id'])"
                $sponsors = Invoke-MgGraphRequest -Method GET -Uri "v1.0/users/$userId/sponsors?`$select=id" `
                    -OutputType Hashtable -ErrorAction Stop
                $sponsorId = "$(@($sponsors['value'] | Where-Object { $_ }) | Select-Object -First 1 | ForEach-Object { $_['id'] })"
                if ($sponsorId) { $withSponsor++ }
                # An empty string clears the sponsor in ServiceNow.
                [ordered]@{ objectguid = $userId; sponsor = $sponsorId }
            })
        if ($batch.Count -eq 0) { continue }
        $offset = $read
        $read += $batch.Count

        $body = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject @{ mode = 'update'; users = $batch } -Depth 4 -Compress))
        # PUT is safe to retry: the endpoint only updates.
        $answer = Invoke-RmaRestMethod -Method PUT -Headers $context.Headers -Body $body `
            -Uri "$domainUri/entraiduser/insertMultiple"
        $batches++

        $result = if ($null -ne $answer) { $answer.PSObject.Properties['result']?.Value }
        $counted = if ($null -ne $result) { $result.PSObject.Properties['updated']?.Value }
        if ($null -eq $counted) {
            throw "/entraiduser/insertMultiple answered without result.updated for the batch at user $offset. " +
            'The endpoint has changed; check it against #106.'
        }
        $entries = @($result.PSObject.Properties['results']?.Value | Where-Object { $null -ne $_ })
        $updated += @($entries | Where-Object { $_.PSObject.Properties['status']?.Value -eq 'updated' }).Count
        $skipped += @($entries | Where-Object { $_.PSObject.Properties['status']?.Value -eq 'skipped' }).Count
        # Update mode never inserts. An 'inserted' would mean the endpoint ignored the mode
        # and created a user from nothing but an object id.
        $inserted = @($entries | Where-Object { $_.PSObject.Properties['status']?.Value -eq 'inserted' })
        if ($inserted.Count -gt 0) {
            throw "/entraiduser/insertMultiple created $($inserted.Count) user(s) although the request asked for update mode. " +
            'Add update mode to the endpoint before running this runbook.'
        }
        $notWritten = @($entries | Where-Object { $_.PSObject.Properties['status']?.Value -notin 'updated', 'skipped' })
        $batchFailed = $batch.Count - ($entries.Count - $notWritten.Count)
        if ($batchFailed -gt 0) {
            $failed += $batchFailed
            foreach ($entry in $notWritten) {
                Write-RmaLog -Level Warning -Message 'ServiceNow did not write an Entra ID guest''s sponsor' -Data @{
                    objectId = $entry.PSObject.Properties['objectguid']?.Value
                    status   = $entry.PSObject.Properties['status']?.Value
                    error    = $entry.PSObject.Properties['error']?.Value ?? $entry.PSObject.Properties['message']?.Value
                }
            }
            if ($notWritten.Count -lt $batchFailed) {
                Write-RmaLog -Level Warning -Message 'ServiceNow answered for fewer Entra ID users than were sent' -Data @{
                    sent = $batch.Count; answered = $entries.Count; firstUser = $offset
                }
            }
        }
        # A sponsor the endpoint could not resolve is a warning on the user, not a failure.
        foreach ($entry in @($entries | Where-Object { $_.PSObject.Properties['warning']?.Value })) {
            Write-RmaLog -Level Warning -Message 'ServiceNow could not set an Entra ID guest''s sponsor' -Data @{
                objectId = $entry.PSObject.Properties['objectguid']?.Value; warning = $entry.warning
            }
        }
    }

    $fields = @{
        guests = $read; withSponsor = $withSponsor; updated = $updated; skipped = $skipped; failed = $failed
        batches = $batches; queueSysId = $job.sys_id
    }
    if ($failed -gt 0) {
        Write-RmaLog -Level Error -Message 'Entra ID sponsor import incomplete' -Data $fields
        throw "$failed of $read Entra ID guest(s) did not get their sponsor written to ServiceNow."
    }
    Write-RmaLog -Level Information -Message 'Entra ID guest sponsors imported' -Data $fields
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
