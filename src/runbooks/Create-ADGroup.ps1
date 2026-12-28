#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks'; RequiredVersion = '2.7.0' }
#Requires -Modules ActiveDirectory

<#
.SYNOPSIS
    Creates an Active Directory group from the ServiceNow command queue.
.DESCRIPTION
    Built on Unlock-ADUser, the reference for Active Directory runbooks. The service
    account needs the Groups scope of scripts/Grant-RmaAdDelegation.ps1 on the target OU.

    Everything the payload must get right is checked before anything is created, and the
    group is created with its notes in the same New-ADGroup call. 1.0 set the notes in a
    second call, after the group existed.
      - The scope and category are checked against the values AD has, by name or number,
        as 1.0's casts accepted them. The category is Security when empty.
      - A group whose sAMAccountName (the name) is taken fails the job.
      - The target OU, if given, must exist.
      - The new group is written back to ServiceNow through /adgroup/insertMultiple with the
        ServiceNow record's sys_id, so the record gets the objectGUID. 1.0 wrote to /group,
        took any answer as success, and on any failure patched the record to Failed, which
        the job state already says. A write-back that fails fails the job.
.PARAMETER DomainController
    Host name or IP address of a domain controller for the domain.
.PARAMETER AdUserName
    The AD service account the runbook acts as.
.PARAMETER AdSecretName
    The Key Vault secret holding that account's password.
.NOTES
    Payload (the field names of 1.0):
      name            required; the name and sAMAccountName, at most 64 characters
      groupscope      required; DomainLocal, Global or Universal (or 0, 1, 2)
      groupcategory   Security (the default) or Distribution (or 1, 0)
      description     optional
      path            optional; the OU, as a distinguished name. AD's default when empty
      managedby       optional; any identity New-ADGroup accepts for -ManagedBy
      notes           optional; the info attribute
      groupsysid      the ServiceNow group record, written back with the objectGUID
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

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Create-ADGroup' -Body {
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
    if ($name.Length -gt 64 -or $name -match '["/\\\[\]:;|=,+*?<>]') {
        throw "Payload field 'name' is longer than 64 characters or holds one of `"/\[]:;|=,+*?<>, which a sAMAccountName cannot. Correct the ServiceNow record."
    }
    $scope = switch -Regex (& $optional 'groupscope') {
        '^(?i:domainlocal|0)$' { 'DomainLocal' }
        '^(?i:global|1)$' { 'Global' }
        '^(?i:universal|2)$' { 'Universal' }
        default { throw "Payload field 'groupscope' must be DomainLocal, Global or Universal. Correct the ServiceNow record." }
    }
    $category = switch -Regex (& $optional 'groupcategory') {
        '^(?i:security|1)?$' { 'Security' }
        '^(?i:distribution|0)$' { 'Distribution' }
        default { throw "Payload field 'groupcategory' must be Security or Distribution. Correct the ServiceNow record." }
    }

    $newGroup = @{ Name = $name; SamAccountName = $name; GroupScope = $scope; GroupCategory = $category; PassThru = $true }
    $description = & $optional 'description'
    if ($description) { $newGroup['Description'] = $description }
    $managedBy = & $optional 'managedby'
    if ($managedBy) { $newGroup['ManagedBy'] = $managedBy }
    $notes = & $optional 'notes'
    if ($notes) { $newGroup['OtherAttributes'] = @{ info = $notes } }
    $path = & $optional 'path'
    if ($path) {
        try {
            $newGroup['Path'] = (Get-ADObject -Identity $path @server).DistinguishedName
        } catch {
            if (-not (& $isNotFound $_)) { throw }
            throw "No organizational unit '$path' on $($server.Server). Correct the ServiceNow record."
        }
    }

    $taken = @(Get-ADObject -LDAPFilter "(sAMAccountName=$(& $ldapEscape $name))" @server)
    if ($taken.Count -gt 0) {
        throw "The sAMAccountName '$name' is already used by $($taken[0].DistinguishedName). Correct the ServiceNow record."
    }

    $created = New-ADGroup @newGroup @server

    $fields = @{ group = $name; objectGuid = "$($created.ObjectGUID)"; scope = $scope; category = $category; queueSysId = $job.sys_id }
    Write-RmaLog -Level Information -Message 'AD group created' -Data $fields

    # Write the new group back, as Import-ADGroups writes groups, so the record gets its objectGUID.
    $group = Get-ADGroup -Identity $created.ObjectGUID -Properties Description, ManagedBy @server
    $record = [ordered]@{
        description       = $group.PSObject.Properties['Description']?.Value
        distinguishedname = $group.DistinguishedName
        domain            = $DomainId
        groupcategory     = "$($group.GroupCategory)"
        groupscope        = "$($group.GroupScope)"
        managedby         = $group.PSObject.Properties['ManagedBy']?.Value
        name              = $group.Name
        objectclass       = $group.ObjectClass
        objectguid        = "$($group.ObjectGUID)"
        path              = $group.DistinguishedName
    }
    foreach ($key in @($record.Keys)) { if ($null -eq $record[$key]) { $record[$key] = '' } }
    $groupSysId = & $optional 'groupsysid'
    if ($groupSysId) { $record['sysid'] = $groupSysId }
    & $writeBack 'adgroup' $record `
        "AD group '$name' was created ($($created.ObjectGUID)), but ServiceNow did not record it. Do not run the job again: it would fail on the name"
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
