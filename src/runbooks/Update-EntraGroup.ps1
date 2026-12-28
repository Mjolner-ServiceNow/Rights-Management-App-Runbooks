#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks';                   RequiredVersion = '2.7.0'  }
#Requires -Modules @{ ModuleName = 'Microsoft.Graph.Authentication'; RequiredVersion = '2.39.0' }

<#
.SYNOPSIS
    Updates an Entra ID group's name, mail nickname and description from the ServiceNow command queue.
.DESCRIPTION
    Built on Create-EntraUser, the reference for Entra ID runbooks. The app registration
    needs Group.ReadWrite.All.

    A field that is empty leaves the property as it is. 1.0 passed all three whether or not
    they were empty.
      - A new display name another group already has fails the job, as Create-EntraGroup
        does on create. The name is escaped in the filter.
      - The mail nickname is checked against the characters Graph accepts.
      - The properties go to Graph in one request. 1.0 wrote ServiceNow first and Entra ID
        second, so a refused change still showed as made in ServiceNow.
      - The group is written back through /entraidgroup/insertMultiple, as Import-EntraGroups
        writes it, with the ServiceNow record's sys_id. 1.0 patched /adgroup. A write-back
        that fails fails the job; the change is in Entra ID, and running the job again is
        safe.
      - A group Graph does not know yet is retried (D18).
.NOTES
    Payload (the field names of 1.0):
      group          required; the group's object id
      displayname    the new display name, at most 256 characters
      mailnickname   letters, digits, '.', '_' and '-', at most 64
      description    the new description
      groupsysid     the ServiceNow group record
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

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Update-EntraGroup' -Body {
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

    $groupId = & $required 'group'
    if ($groupId -notmatch $objectIdPattern) {
        throw "Payload field 'group' is not an object id. Correct the ServiceNow record."
    }
    $body = @{}
    $name = & $optional 'displayname'
    if ($name) {
        if ($name.Length -gt 256) { throw "Payload field 'displayname' is longer than 256 characters. Correct the ServiceNow record." }
        $body['displayName'] = $name
    }
    $nickname = & $optional 'mailnickname'
    if ($nickname) {
        if ($nickname -notmatch '^[A-Za-z0-9._-]{1,64}$') {
            throw "Payload field 'mailnickname' may hold only letters, digits, '.', '_' and '-', at most 64. Correct the ServiceNow record."
        }
        $body['mailNickname'] = $nickname
    }
    $description = & $optional 'description'
    if ($description) { $body['description'] = $description }

    $select = 'description,displayName,groupTypes,id,isAssignableToRole,mailEnabled,mailNickname,membershipRule,onPremisesDomainName,securityEnabled'
    try {
        $group = & $graph GET "v1.0/groups/$groupId`?`$select=$select"
    } catch {
        if (-not (& $isNotFound $_)) { throw }
        # A group created moments ago may not have reached Graph yet (D18).
        Request-RmaJobRetry -Reason "No Entra ID group '$groupId'. Correct the ServiceNow record."
    }

    if ($name -and $name -cne "$($group['displayName'])") {
        # An OData string literal escapes a single quote by doubling it.
        $filter = [uri]::EscapeDataString("displayName eq '$($name -replace "'", "''")'")
        $same = @((& $graph GET "v1.0/groups?`$filter=$filter&`$select=id")['value'] | Where-Object { $_ -and "$($_['id'])" -ne $groupId })
        if ($same.Count -gt 0) {
            throw "An Entra ID group named '$name' already exists ($($same[0]['id'])). Correct the ServiceNow record."
        }
    }

    $fields = @{ group = "$($group['displayName'])"; groupId = $groupId; properties = @($body.Keys | Sort-Object) -join ','; queueSysId = $job.sys_id }
    if ($body.Count -gt 0) {
        & $graph PATCH "v1.0/groups/$groupId" $body | Out-Null
        Write-RmaLog -Level Information -Message 'Entra group updated' -Data $fields
        $group = & $graph GET "v1.0/groups/$groupId`?`$select=$select"
    } else {
        Write-RmaLog -Level Information -Message 'Entra group update asked for no change' -Data $fields
    }

    # 1.0's values, which are ServiceNow choices, as Import-EntraGroups writes them.
    $types = @($group['groupTypes'])
    $groupType = if ($types -contains 'Unified') { 'microsoft365' }
    elseif ($group['mailEnabled'] -and -not $group['securityEnabled']) { 'Distribution' }
    elseif ($group['securityEnabled'] -and -not $group['mailEnabled']) { 'security' }
    else { 'Unknown' }
    $membershipType = if ($types -notcontains 'DynamicMembership') { 'assigned' }
    elseif ("$($group['membershipRule'])" -match '(?i)^\(\s*device\.') { 'dynamicdevice' }
    else { 'dynamicuser' }
    $record = [ordered]@{
        description        = $group['description']
        domain             = $DomainId
        grouptype          = $groupType
        isassignabletorole = $group['isAssignableToRole']
        mailenabled        = $group['mailEnabled']
        mailnickname       = $group['mailNickname']
        membershiptype     = $membershipType
        name               = $group['displayName']
        objectguid         = "$($group['id'])"
        securityenabled    = $group['securityEnabled']
        source             = [string]::IsNullOrWhiteSpace("$($group['onPremisesDomainName'])") ? 'Cloud' : 'Windows Server AD'
    }
    foreach ($key in @($record.Keys)) { if ($null -eq $record[$key]) { $record[$key] = '' } }
    $groupSysId = & $optional 'groupsysid'
    if ($groupSysId) { $record['sysid'] = $groupSysId }
    & $writeBack 'entraidgroup' $record `
        "Entra ID group '$($group['displayName'])' was updated, but ServiceNow did not record it. Running the job again is safe"
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
