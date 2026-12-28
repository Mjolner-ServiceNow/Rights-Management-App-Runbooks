#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks'; RequiredVersion = '2.7.0' }
#Requires -Modules ActiveDirectory

<#
.SYNOPSIS
    Updates an Active Directory organizational unit from the ServiceNow command queue.
.DESCRIPTION
    Built on Unlock-ADUser, the reference for Active Directory runbooks. The service
    account needs the right to write the OU's attributes.

    A field that is present sets the attribute, present and empty clears it, and absent
    leaves it. 1.0 passed every field to Set-ADOrganizationalUnit whether or not it was in
    the payload. As in 1.0, 'name' sets the display name, not the OU's own name (its RDN),
    which this runbook does not rename. All changes go to AD in one call, so a refused
    value changes nothing.

    The OU is written back to ServiceNow through /adorganizationalunit/insertMultiple, as
    Import-ADOrganizationalUnits writes it, with the ServiceNow record's sys_id. 1.0 wrote
    to /ou and took any answer as success. A write-back that fails fails the job; the
    change is in AD, and running the job again is safe.
.PARAMETER DomainController
    Host name or IP address of a domain controller for the domain.
.PARAMETER AdUserName
    The AD service account the runbook acts as.
.PARAMETER AdSecretName
    The Key Vault secret holding that account's password.
.NOTES
    Payload (the field names of 1.0):
      identity      required; the OU, as a distinguished name or objectGUID
      name          the display name; set, cleared when empty
      description   set, cleared when empty
      city          set, cleared when empty
      country       a two-letter country code; set, cleared when empty
      sysid         the ServiceNow OU record
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{32}$')]  [string] $DomainId,
    [Parameter(Mandatory)][ValidatePattern('^[a-z0-9-]{2,40}$')][string] $Instance,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()]            [string] $VaultName,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-fA-F-]{36}$')][string] $ManagedIdentityClientId,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()]            [string] $ServiceNowUserName,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()]            [string] $DomainController,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()]            [string] $AdUserName,
    [ValidateNotNullOrEmpty()]                                  [string] $AdSecretName = 'ad-service-account-password'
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

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Update-ADOrganizationalUnit' -Body {
    param($job, $p)

    # Every field is read through PSObject: under StrictMode a missing field would otherwise
    # throw a property-not-found that names no ServiceNow field. A missing field is empty.
    # Values go to -Identity or into an escaped LDAP filter, never into a string filter.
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

    # A field that is present but empty clears the attribute; a field that is absent leaves it.
    $has = { param([string] $Name) $null -ne $payload.PSObject.Properties[$Name] }

    # Matched by name: a typed catch needs the ActiveDirectory assembly loaded to resolve.
    $isNotFound = { param($ErrorRecord) $ErrorRecord.Exception.GetType().Name -eq 'ADIdentityNotFoundException' }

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

    $identity = & $required 'identity'
    $country = & $optional 'country'
    if ($country -and $country -notmatch '^[A-Za-z]{2}$') {
        throw "Payload field 'country' is not a two-letter country code. Correct the ServiceNow record."
    }

    try {
        $ou = Get-ADOrganizationalUnit -Identity $identity @server
    } catch {
        if (-not (& $isNotFound $_)) { throw }
        throw "No organizational unit '$identity' on $($server.Server). Correct the ServiceNow record."
    }

    # Payload field to LDAP attribute.
    $replace = @{}
    $clear = [System.Collections.Generic.List[string]]::new()
    foreach ($key in @{ name = 'displayName'; description = 'description'; city = 'l'; country = 'c' }.GetEnumerator()) {
        if (-not (& $has $key.Key)) { continue }
        $value = & $optional $key.Key
        if ($key.Key -eq 'country') { $value = $value.ToUpperInvariant() }
        if ($value) { $replace[$key.Value] = $value } else { $clear.Add($key.Value) }
    }

    $fields = @{
        ou = $ou.DistinguishedName; objectGuid = "$($ou.ObjectGUID)"; queueSysId = $job.sys_id
        replaced = @($replace.Keys) -join ','; cleared = $clear -join ','
    }
    if ($replace.Count -gt 0 -or $clear.Count -gt 0) {
        $change = @{ Identity = $ou.ObjectGUID }
        if ($replace.Count -gt 0) { $change['Replace'] = $replace }
        if ($clear.Count -gt 0) { $change['Clear'] = $clear.ToArray() }
        Set-ADOrganizationalUnit @change @server
        Write-RmaLog -Level Information -Message 'AD organizational unit updated' -Data $fields
    } else {
        Write-RmaLog -Level Information -Message 'AD organizational unit update asked for no change' -Data $fields
    }

    # Write the OU back, as Import-ADOrganizationalUnits writes OUs.
    $updated = Get-ADOrganizationalUnit -Identity $ou.ObjectGUID -Properties Description @server
    $record = [ordered]@{
        description       = "$($updated.PSObject.Properties['Description']?.Value)"
        distinguishedname = $updated.DistinguishedName
        domain            = $DomainId
        id                = "$($updated.ObjectGUID)"
        name              = $updated.Name
    }
    $ouSysId = & $optional 'sysid'
    if ($ouSysId) { $record['sysid'] = $ouSysId }
    & $writeBack 'adorganizationalunit' $record `
        "AD organizational unit '$($ou.DistinguishedName)' was updated, but ServiceNow did not record it. Running the job again is safe"
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
