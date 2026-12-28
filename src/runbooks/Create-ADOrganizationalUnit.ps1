#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks'; RequiredVersion = '2.7.0' }
#Requires -Modules ActiveDirectory

<#
.SYNOPSIS
    Creates an Active Directory organizational unit from the ServiceNow command queue.
.DESCRIPTION
    Built on Unlock-ADUser, the reference for Active Directory runbooks. The service
    account needs the right to create organizational units in the parent.

    Everything the payload must get right is checked before anything is created.
      - Without a parent, the OU is created at the root of the domain. 1.0 built the root
        from the first two labels of the forest name, which is wrong for a domain whose
        name has more labels or that is not the forest root.
      - An OU of the same name under the same parent fails the job, as in 1.0. It is looked
        up by an escaped filter rather than a distinguished name built from the payload.
      - The OU is protected from accidental deletion, AD's default, as in 1.0.
      - The new OU is written back to ServiceNow through /adorganizationalunit/insertMultiple
        with the ServiceNow record's sys_id, so the record gets the objectGUID as its id.
        1.0 wrote to /ou and took any answer as success. A write-back that fails fails the
        job.
.PARAMETER DomainController
    Host name or IP address of a domain controller for the domain.
.PARAMETER AdUserName
    The AD service account the runbook acts as.
.PARAMETER AdSecretName
    The Key Vault secret holding that account's password.
.NOTES
    Payload (the field names of 1.0):
      name          required; at most 64 characters
      parent        optional; the parent, as a distinguished name or objectGUID
      description   optional
      city          optional
      country       optional; a two-letter country code
      sysid         the ServiceNow OU record, written back with the objectGUID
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

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Create-ADOrganizationalUnit' -Body {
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

    # Matched by name: a typed catch needs the ActiveDirectory assembly loaded to resolve.
    $isNotFound = { param($ErrorRecord) $ErrorRecord.Exception.GetType().Name -eq 'ADIdentityNotFoundException' }

    # RFC 4515: these characters must be escaped inside a filter value.
    $ldapEscape = {
        param([string] $Value)
        $Value -replace '\\', '\5c' -replace '\*', '\2a' -replace '\(', '\28' -replace '\)', '\29' -replace "`0", '\00'
    }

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

    # Everything the payload must get right is checked before the directory is asked anything.
    $name = & $required 'name'
    if ($name.Length -gt 64) {
        throw "Payload field 'name' is longer than the 64 characters AD allows. Correct the ServiceNow record."
    }
    $country = & $optional 'country'
    if ($country -and $country -notmatch '^[A-Za-z]{2}$') {
        throw "Payload field 'country' is not a two-letter country code. Correct the ServiceNow record."
    }

    $parentIdentity = & $optional 'parent'
    if ($parentIdentity) {
        try {
            $parent = (Get-ADObject -Identity $parentIdentity @server).DistinguishedName
        } catch {
            if (-not (& $isNotFound $_)) { throw }
            throw "No parent '$parentIdentity' on $($server.Server). Correct the ServiceNow record."
        }
    } else {
        $parent = (Get-ADDomain @server).DistinguishedName
    }

    $existing = @(Get-ADOrganizationalUnit -LDAPFilter "(ou=$(& $ldapEscape $name))" -SearchBase $parent -SearchScope OneLevel @server)
    if ($existing.Count -gt 0) {
        throw "Organizational unit '$($existing[0].DistinguishedName)' already exists. Correct the ServiceNow record."
    }

    $newOu = @{ Name = $name; Path = $parent; PassThru = $true }
    $description = & $optional 'description'
    if ($description) { $newOu['Description'] = $description }
    $city = & $optional 'city'
    if ($city) { $newOu['City'] = $city }
    if ($country) { $newOu['Country'] = $country.ToUpperInvariant() }
    $created = New-ADOrganizationalUnit @newOu @server

    $fields = @{ ou = $created.DistinguishedName; objectGuid = "$($created.ObjectGUID)"; queueSysId = $job.sys_id }
    Write-RmaLog -Level Information -Message 'AD organizational unit created' -Data $fields

    # Write the new OU back, as Import-ADOrganizationalUnits writes OUs.
    $record = [ordered]@{
        description       = "$description"
        distinguishedname = $created.DistinguishedName
        domain            = $DomainId
        id                = "$($created.ObjectGUID)"
        name              = $created.Name
    }
    $ouSysId = & $optional 'sysid'
    if ($ouSysId) { $record['sysid'] = $ouSysId }
    & $writeBack 'adorganizationalunit' $record `
        "AD organizational unit '$($created.DistinguishedName)' was created ($($created.ObjectGUID)), but ServiceNow did not record it. Do not run the job again: it would fail on the name"
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
