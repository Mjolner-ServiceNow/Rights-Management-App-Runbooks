#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks';                   RequiredVersion = '2.7.0'  }
#Requires -Modules @{ ModuleName = 'Microsoft.Graph.Authentication'; RequiredVersion = '2.39.0' }

<#
.SYNOPSIS
    Updates an Entra ID administrative unit from the ServiceNow command queue.
.DESCRIPTION
    Built on Create-EntraUser, the reference for Entra ID runbooks. The app registration
    needs AdministrativeUnit.ReadWrite.All.

    The same checks as Create-EntraAdministrativeUnit: a dynamic unit needs its rule, and
    processing is On when the payload says On and Paused otherwise, as in 1.0.
      - The display name is set when not empty; a new one another unit already has fails
        the job. The description is set when present, and cleared when present and empty.
      - The membership type is changed only when the payload has one. A unit made
        assigned loses its rule. 1.0 sent the rule and the processing state for an
        assigned unit too.
      - The changes go to Graph in one request.
      - The unit is written back through /entraidadministrativeunit/insertMultiple, as
        Import-EntraAdministrativeUnit writes it, with the ServiceNow record's sys_id. 1.0
        wrote to /aadou with an id it never set, so the record lost its id. A write-back
        that fails fails the job; the change is in Entra ID, and running the job again is
        safe.
      - A unit Graph does not know yet is retried (D18).
.NOTES
    Payload (the field names of 1.0):
      organizationalunit             required; the unit's object id
      displayname                    the new display name, at most 256 characters
      description                    set; cleared when present and empty
      membershiptype                 'Assigned' or 'Dynamic'; unchanged when empty
      membershiprule                 required when Dynamic
      membershipruleprocessingstate  'On' or 'Paused'; only for Dynamic, Paused unless On
      sysid                          the ServiceNow unit record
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

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Update-EntraAdministrativeUnit' -Body {
    param($job, $p)

    # Every field is read through PSObject: under StrictMode a missing field would otherwise
    # throw a property-not-found that names no ServiceNow field. A missing field is empty.
    $payload = $p
    $optional = {
        param([string] $Name)
        $value = "$($payload.PSObject.Properties[$Name]?.Value)".Trim()
        if ($value -match '[\x00-\x08\x0B\x0C\x0E-\x1F]') {
            throw "Payload field '$Name' contains control characters. Correct the ServiceNow record."
        }
        $value
    }
    $required = {
        param([string] $Name)
        $value = & $optional $Name
        if (-not $value -or $value -match '[\r\n\t]') {
            throw "Payload field '$Name' is empty or not a single line. Correct the ServiceNow record."
        }
        $value
    }

    $has = { param([string] $Name) $null -ne $payload.PSObject.Properties[$Name] }

    # Graph is called through Invoke-MgGraphRequest, with the body as JSON, so that a null
    # reaches Graph as null and clears the property. -ErrorAction Stop: the runbook's
    # preference does not reach the Graph cmdlets.
    $graph = {
        param([string] $Method, [string] $Uri, $Body)
        $request = @{ Method = $Method; Uri = $Uri; OutputType = 'Hashtable'; ErrorAction = 'Stop' }
        if ($null -ne $Body) {
            $request['Body'] = ConvertTo-Json -InputObject $Body -Depth 5 -Compress
            $request['ContentType'] = 'application/json'
        }
        Invoke-MgGraphRequest @request
    }
    $isNotFound = {
        param($ErrorRecord)
        "$($ErrorRecord.Exception.Message) $($ErrorRecord.FullyQualifiedErrorId)" -match 'Request_ResourceNotFound|ResourceNotFound|NotFound|\b404\b'
    }
    $objectIdPattern = '^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$'

    # Writes one record through an insertMultiple endpoint. Anything but inserted or updated
    # throws $Failure with ServiceNow's reason.
    $writeBack = {
        param([string] $Resource, $Record, [string] $Failure)
        $answer = Invoke-RmaRestMethod -Method PUT -Headers $context.Headers `
            -Body ([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject @($Record) -Depth 3 -Compress))) `
            -Uri "$($context.BaseUri)/api/x_autps_active_dir/domain/$DomainId/$Resource/insertMultiple"
        $result = if ($null -ne $answer) { $answer.PSObject.Properties['result']?.Value }
        $entries = @(if ($null -ne $result) { $result.PSObject.Properties['results']?.Value })
        $entry = if ($entries.Count -gt 0) { $entries[0] }
        $status = if ($null -ne $entry) { $entry.PSObject.Properties['status']?.Value }
        if ($status -notin 'inserted', 'updated') {
            $reason = if ($null -ne $entry) { $entry.PSObject.Properties['message']?.Value ?? $entry.PSObject.Properties['error']?.Value }
            throw "$Failure ($status$(if ($reason) { ": $reason" }))."
        }
    }

    $unitId = & $required 'organizationalunit'
    if ($unitId -notmatch $objectIdPattern) {
        throw "Payload field 'organizationalunit' is not an object id. Correct the ServiceNow record."
    }
    $body = @{}
    $name = & $optional 'displayname'
    if ($name) {
        if ($name.Length -gt 256) { throw "Payload field 'displayname' is longer than 256 characters. Correct the ServiceNow record." }
        $body['displayName'] = $name
    }
    if (& $has 'description') {
        $description = & $optional 'description'
        $body['description'] = if ($description) { $description } else { $null }
    }
    $membershipType = & $optional 'membershiptype'
    switch -Regex ($membershipType) {
        '^$' { break }
        '^(?i:assigned)$' {
            $body['membershipType'] = 'Assigned'
            $body['membershipRule'] = $null
            $body['membershipRuleProcessingState'] = $null
        }
        '^(?i:dynamic)$' {
            $rule = & $optional 'membershiprule'
            if (-not $rule) {
                throw "Payload field 'membershiprule' is empty for a dynamic administrative unit. Correct the ServiceNow record."
            }
            $body['membershipType'] = 'Dynamic'
            $body['membershipRule'] = $rule
            # As 1.0: processing is On only when the payload says so.
            $body['membershipRuleProcessingState'] = if ((& $optional 'membershipruleprocessingstate') -eq 'On') { 'On' } else { 'Paused' }
        }
        default { throw "Payload field 'membershiptype' must be 'Assigned' or 'Dynamic'. Correct the ServiceNow record." }
    }

    $select = 'description,displayName,id,membershipRule,membershipRuleProcessingState,membershipType'
    try {
        $unit = & $graph GET "v1.0/directory/administrativeUnits/$unitId`?`$select=$select"
    } catch {
        if (-not (& $isNotFound $_)) { throw }
        # A unit created moments ago may not have reached Graph yet (D18).
        Request-RmaJobRetry -Reason "No Entra ID administrative unit '$unitId'. Correct the ServiceNow record."
    }

    if ($name -and $name -cne "$($unit['displayName'])") {
        # An OData string literal escapes a single quote by doubling it.
        $filter = [uri]::EscapeDataString("displayName eq '$($name -replace "'", "''")'")
        $same = @((& $graph GET "v1.0/directory/administrativeUnits?`$filter=$filter&`$select=id")['value'] |
            Where-Object { $_ -and "$($_['id'])" -ne $unitId })
        if ($same.Count -gt 0) {
            throw "An Entra ID administrative unit named '$name' already exists ($($same[0]['id'])). Correct the ServiceNow record."
        }
    }

    $fields = @{ unit = "$($unit['displayName'])"; unitId = $unitId; properties = @($body.Keys | Sort-Object) -join ','; queueSysId = $job.sys_id }
    if ($body.Count -gt 0) {
        & $graph PATCH "v1.0/directory/administrativeUnits/$unitId" $body | Out-Null
        Write-RmaLog -Level Information -Message 'Entra administrative unit updated' -Data $fields
        $unit = & $graph GET "v1.0/directory/administrativeUnits/$unitId`?`$select=$select"
    } else {
        Write-RmaLog -Level Information -Message 'Entra administrative unit update asked for no change' -Data $fields
    }

    # As Import-EntraAdministrativeUnit writes units: Graph's values.
    $record = [ordered]@{
        description                   = $unit['description']
        domain                        = $DomainId
        id                            = "$($unit['id'])"
        membershiprule                = $unit['membershipRule']
        membershipruleprocessingstate = $unit['membershipRuleProcessingState']
        membershiptype                = $unit['membershipType']
        name                          = $unit['displayName']
    }
    foreach ($key in @($record.Keys)) { if ($null -eq $record[$key]) { $record[$key] = '' } }
    $unitSysId = & $optional 'sysid'
    if ($unitSysId) { $record['sysid'] = $unitSysId }
    & $writeBack 'entraidadministrativeunit' $record `
        "Entra ID administrative unit '$($unit['displayName'])' was updated, but ServiceNow did not record it. Running the job again is safe"
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
