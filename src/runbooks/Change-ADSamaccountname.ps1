#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks'; RequiredVersion = '2.7.0' }
#Requires -Modules ActiveDirectory

<#
.SYNOPSIS
    Changes an Active Directory user's sAMAccountName from the ServiceNow command queue.
.DESCRIPTION
    Built on Unlock-ADUser, the reference for Active Directory runbooks. The service
    account needs the Users scope of scripts/Grant-RmaAdDelegation.ps1.

    The new name is checked against AD's rules for a sAMAccountName and against every
    other object in the domain before it is set; one that is taken fails the job with the
    object that has it. Changing is idempotent: a user who already has the name completes
    the job unchanged. The user principal name is not changed, as in 1.0.

    1.0 read the new name from the field 'newsamaccoutname' (sic). That spelling is still
    read, and 'newsamaccountname' too.

    The user is written back to ServiceNow through /aduser/insertMultiple with the
    ServiceNow record's sys_id. 1.0 patched the record to Failed on any error, which the job
    state already says. A write-back that fails fails the job; the change is done, and
    running the job again is safe.
.PARAMETER DomainController
    Host name or IP address of a domain controller for the domain.
.PARAMETER AdUserName
    The AD service account the runbook acts as.
.PARAMETER AdSecretName
    The Key Vault secret holding that account's password.
.NOTES
    Payload (the field names of 1.0):
      user               required; the user, as any identity Get-ADUser accepts
      newsamaccoutname   required (or newsamaccountname); the new sAMAccountName
      usersysid          the ServiceNow user record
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

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Change-ADSamaccountname' -Body {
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

    # The record Import-ADUsers writes, plus the manager's distinguished name, which the
    # endpoint looks up in this domain. Read through PSObject, so a property the directory
    # did not return is empty rather than a StrictMode error.
    $userProperties = @(
        'AccountExpirationDate', 'AccountLockoutTime', 'CannotChangePassword', 'City', 'Company', 'Country',
        'Department', 'Description', 'DisplayName', 'EmployeeID', 'EmployeeNumber', 'EmployeeType', 'lastLogon',
        'LockedOut', 'mail', 'Manager', 'MobilePhone', 'Office', 'OfficePhone', 'PasswordExpired',
        'PasswordNeverExpires', 'PostalCode', 'PreferredLanguage', 'StreetAddress', 'Title'
    )
    $userRecord = {
        param($User, [string] $SysId)
        $properties = $User.PSObject.Properties
        $get = { param([string] $Name) $properties[$Name]?.Value }
        # ServiceNow Date/Time: UTC, 'yyyy-MM-dd HH:mm:ss'.
        $glide = {
            param($Date)
            if ($null -eq $Date) { return $null }
            ([datetime] $Date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
        }
        # lastLogon is a FILETIME: 0 for never, and the largest value for never as well.
        $fileTime = & $get 'lastLogon'
        $lastLogon = if ($null -ne $fileTime -and $fileTime -gt 0 -and $fileTime -le [datetime]::MaxValue.ToFileTimeUtc()) {
            & $glide ([datetime]::FromFileTimeUtc($fileTime))
        }
        $displayName = & $get 'DisplayName'
        $record = [ordered]@{
            accountexpirationdate = & $glide (& $get 'AccountExpirationDate')
            accountlockouttime    = & $glide (& $get 'AccountLockoutTime')
            cannotchangepassword  = & $get 'CannotChangePassword'
            city                  = & $get 'City'
            company               = & $get 'Company'
            country               = & $get 'Country'
            department            = & $get 'Department'
            description           = & $get 'Description'
            distinguishedname     = & $get 'DistinguishedName'
            domain                = $DomainId
            emailaddress          = & $get 'mail'
            employeeid            = & $get 'EmployeeID'
            employeenumber        = & $get 'EmployeeNumber'
            employeetype          = & $get 'EmployeeType'
            enabled               = & $get 'Enabled'
            givenname             = & $get 'GivenName'
            lastlogon             = $lastLogon
            lockedout             = & $get 'LockedOut'
            manager               = & $get 'Manager'
            mobilephone           = & $get 'MobilePhone'
            name                  = [string]::IsNullOrWhiteSpace($displayName) ? (& $get 'Name') : $displayName
            objectclass           = & $get 'ObjectClass'
            objectguid            = "$(& $get 'ObjectGUID')"
            office                = & $get 'Office'
            officephone           = & $get 'OfficePhone'
            passwordexpired       = & $get 'PasswordExpired'
            passwordneverexpires  = & $get 'PasswordNeverExpires'
            postalcode            = & $get 'PostalCode'
            preferredlanguage     = & $get 'PreferredLanguage'
            samaccountname        = & $get 'SamAccountName'
            streetaddress         = & $get 'StreetAddress'
            surname               = & $get 'Surname'
            title                 = & $get 'Title'
            userprincipalname     = & $get 'UserPrincipalName'
        }
        if ($SysId) { $record['sysid'] = $SysId }
        # An empty string clears the field in ServiceNow; null would leave it as it was.
        foreach ($key in @($record.Keys)) { if ($null -eq $record[$key]) { $record[$key] = '' } }
        $record
    }

    $findUser = {
        param([string] $Identity, [string] $Field)
        try {
            Get-ADUser -Identity $Identity -Properties $userProperties @server
        } catch {
            if (-not (& $isNotFound $_)) { throw }
            throw "No Active Directory user '$Identity' ($Field) on $($server.Server). Correct the ServiceNow record."
        }
    }

    $identity = & $required 'user'
    $newName = & $optional 'newsamaccountname'
    if (-not $newName) { $newName = & $required 'newsamaccoutname' }
    if ($newName.Length -gt 20 -or $newName -match '["/\\\[\]:;|=,+*?<>@\s]' -or $newName -match '\.$') {
        throw "The new sAMAccountName '$newName' is not valid: at most 20 characters, no spaces, none of `"/\[]:;|=,+*?<>@, not ending in '.'. Correct the ServiceNow record."
    }

    $user = & $findUser $identity 'user'
    $fields = @{ objectGuid = "$($user.ObjectGUID)"; from = $user.SamAccountName; to = $newName; queueSysId = $job.sys_id }
    if ($user.SamAccountName -ceq $newName) {
        Write-RmaLog -Level Information -Message 'AD user already has the sAMAccountName; nothing to change' -Data $fields
    } else {
        $taken = @(Get-ADObject -LDAPFilter "(sAMAccountName=$(& $ldapEscape $newName))" @server |
            Where-Object { $_.ObjectGUID -ne $user.ObjectGUID })
        if ($taken.Count -gt 0) {
            throw "The sAMAccountName '$newName' is already used by $($taken[0].DistinguishedName). Correct the ServiceNow record."
        }
        Set-ADUser -Identity $user.ObjectGUID -SamAccountName $newName @server
        Write-RmaLog -Level Information -Message 'AD user sAMAccountName changed' -Data $fields
    }

    $updated = Get-ADUser -Identity $user.ObjectGUID -Properties $userProperties @server
    & $writeBack 'aduser' (& $userRecord $updated (& $optional 'usersysid')) `
        "AD user '$newName' has the new sAMAccountName, but ServiceNow did not record it. Running the job again is safe"
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
