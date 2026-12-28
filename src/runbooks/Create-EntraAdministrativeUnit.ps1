#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks';                                 RequiredVersion = '2.6.0'  }
#Requires -Modules @{ ModuleName = 'Microsoft.Graph.Authentication';               RequiredVersion = '2.39.0' }
#Requires -Modules @{ ModuleName = 'Microsoft.Graph.Identity.DirectoryManagement'; RequiredVersion = '2.39.0' }

<#
.SYNOPSIS
    Creates an Entra ID administrative unit from the ServiceNow command queue.
.DESCRIPTION
    Built on Create-EntraUser, the reference for Entra ID runbooks. The app registration
    needs the AdministrativeUnit.ReadWrite.All application permission.

    Everything the payload must get right is checked before Graph is asked anything. Then:
      - A unit with the same display name fails the job, as in 1.0. The name is escaped in
        the filter; 1.0 put it in as it came, so a name with an apostrophe broke the check.
      - An assigned unit is created without a membership rule or processing state. A
        dynamic unit needs its rule; processing is On when the payload says On and Paused
        otherwise, as in 1.0. 1.0 sent the processing state and any rule for an assigned
        unit too, and sent a dynamic unit with no rule on to Graph, which refuses it.
      - The new unit is written back to ServiceNow through
        /entraidadministrativeunit/insertMultiple with the ServiceNow record's sys_id, so
        that record gets the unit's object id. 1.0 wrote to /aadou and took any answer
        as success. A write-back that fails fails the job; the unit exists in Entra ID, and
        its name and id are in the message.
.NOTES
    Payload (the field names of 1.0):
      displayname                    required; at most 256 characters
      description                    optional
      membershiptype                 'Assigned' (the default when empty) or 'Dynamic'
      membershiprule                 required when Dynamic
      membershipruleprocessingstate  'On' or 'Paused'; only for Dynamic, Paused unless On
      sysid                          the ServiceNow unit record, written back with the new id
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{32}$')]  [string] $DomainId,
    [Parameter(Mandatory)][ValidatePattern('^[a-z0-9-]{2,40}$')][string] $Instance,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()]            [string] $VaultName,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-fA-F-]{36}$')][string] $ManagedIdentityClientId,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()]            [string] $ServiceNowUserName,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-fA-F-]{36}$')][string] $TenantId,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-fA-F-]{36}$')][string] $ApplicationId
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
# The Automation job pane prints ANSI escape codes literally, which buries the text of
# every error record under colour sequences.
$PSStyle.OutputRendering = 'PlainText'

$context = Test-RmaPrerequisite -Instance $Instance -VaultName $VaultName `
    -ManagedIdentityClientId $ManagedIdentityClientId -ServiceNowUserName $ServiceNowUserName

Connect-RmaGraph -Context $context -TenantId $TenantId -ApplicationId $ApplicationId

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Create-EntraAdministrativeUnit' -Body {
    param($job, $p)

    # Every field is read through PSObject. Under StrictMode a missing field would otherwise
    # throw a property-not-found that names no ServiceNow field; read this way, a missing
    # field is empty.
    $field = {
        param($Payload, [string] $Name)
        "$($Payload.PSObject.Properties[$Name]?.Value)".Trim()
    }

    # Everything the payload must get right is checked before Graph is asked anything.
    $name = & $field $p 'displayname'
    if (-not $name -or $name.Length -gt 256) {
        throw "Payload field 'displayname' is empty or longer than 256 characters. Correct the ServiceNow record."
    }
    $membershipType = & $field $p 'membershiptype'
    $dynamic = switch -Regex ($membershipType) {
        '^(?i:assigned)?$' { $false }
        '^(?i:dynamic)$' { $true }
        default { throw "Payload field 'membershiptype' must be 'Assigned' or 'Dynamic'. Correct the ServiceNow record." }
    }
    $rule = & $field $p 'membershiprule'
    if ($dynamic -and -not $rule) {
        throw "Payload field 'membershiprule' is empty for a dynamic administrative unit. Correct the ServiceNow record."
    }
    # As 1.0: processing is On only when the payload says so.
    $processing = if ((& $field $p 'membershipruleprocessingstate') -eq 'On') { 'On' } else { 'Paused' }
    $description = & $field $p 'description'
    # Passed back to ServiceNow as it came.
    $unitSysId = & $field $p 'sysid'

    # An OData string literal escapes a single quote by doubling it.
    $nameFilter = $name -replace "'", "''"
    $existing = @(Get-MgDirectoryAdministrativeUnit -Filter "displayName eq '$nameFilter'" -Property 'id', 'displayName' -ErrorAction Stop)
    if ($existing.Count -gt 0) {
        throw "An Entra ID administrative unit named '$name' already exists ($($existing[0].Id)). Correct the ServiceNow record."
    }

    $body = @{
        displayName    = $name
        membershipType = if ($dynamic) { 'Dynamic' } else { 'Assigned' }
    }
    if ($description) { $body['description'] = $description }
    if ($dynamic) {
        $body['membershipRule'] = $rule
        $body['membershipRuleProcessingState'] = $processing
    }

    $created = New-MgDirectoryAdministrativeUnit -BodyParameter $body -ErrorAction Stop

    $fields = @{ unit = $name; unitId = $created.Id; dynamic = $dynamic; queueSysId = $job.sys_id }
    Write-RmaLog -Level Information -Message 'Entra administrative unit created' -Data $fields

    # Write the new unit back, so the ServiceNow record gets its object id. The values are
    # Graph's, as Import-EntraAdministrativeUnit writes them.
    $record = [ordered]@{
        description                   = "$description"
        domain                        = $DomainId
        id                            = "$($created.Id)"
        membershiprule                = if ($dynamic) { $rule } else { '' }
        membershipruleprocessingstate = if ($dynamic) { $processing } else { '' }
        membershiptype                = $body.membershipType
        name                          = $name
    }
    if ($unitSysId) { $record['sysid'] = $unitSysId }
    $answer = Invoke-RmaRestMethod -Method PUT -Headers $context.Headers `
        -Body ([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject @($record) -Depth 3 -Compress))) `
        -Uri "$($context.BaseUri)/api/x_autps_active_dir/domain/$DomainId/entraidadministrativeunit/insertMultiple"
    $result = if ($null -ne $answer) { $answer.PSObject.Properties['result']?.Value }
    $entry = if ($null -ne $result) { @($result.PSObject.Properties['results']?.Value)[0] }
    $status = if ($null -ne $entry) { $entry.PSObject.Properties['status']?.Value }
    if ($status -notin 'inserted', 'updated') {
        $reason = if ($null -ne $entry) { $entry.PSObject.Properties['message']?.Value ?? $entry.PSObject.Properties['error']?.Value }
        throw "Entra ID administrative unit '$name' was created ($($created.Id)), but ServiceNow did not record it ($status$(if ($reason) { ": $reason" })). Do not run the job again: it would fail on the name."
    }
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
