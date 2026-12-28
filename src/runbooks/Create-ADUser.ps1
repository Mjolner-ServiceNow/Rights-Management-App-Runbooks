#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks'; RequiredVersion = '2.7.0' }
#Requires -Modules ActiveDirectory

<#
.SYNOPSIS
    Creates an Active Directory user from the ServiceNow command queue.
.DESCRIPTION
    Built on Unlock-ADUser, the reference for Active Directory runbooks. The service
    account needs the Users scope of scripts/Grant-RmaAdDelegation.ps1 on the target OU.

    Everything the payload must get right is checked before anything is created, and the
    user is created with all its attributes in one New-ADUser call, so that a refused
    attribute leaves no half-made account. 1.0 created the account first and then set the
    country, the language, the expiration and each extension attribute one call at a time.
      - A sAMAccountName or user principal name that is taken fails the job.
      - The name (the CN) is "given name surname", as in 1.0. When the target OU already
        holds an object of that name, the username is added: "Jane Doe (jdoe)". 1.0 looked
        for a sAMAccountName equal to the full name instead, which never matched.
      - The display name is set to the same name; 1.0 left it empty.
      - The manager, if given, must exist. 1.0 created the user without one when the
        manager was not found.
      - The password goes from the payload into a SecureString and is never logged. A
        password the domain refuses fails the job with the directory's own reason; if AD
        made the account before refusing the password, the message says so, because the
        account then exists disabled and running the job again fails on the name.
      - The new user is written back to ServiceNow through /aduser/insertMultiple with the
        ServiceNow record's sys_id, so the record gets the objectGUID. 1.0 wrote to /user
        and took any answer as success. A write-back that fails fails the job.
.PARAMETER DomainController
    Host name or IP address of a domain controller for the domain.
.PARAMETER AdUserName
    The AD service account the runbook acts as.
.PARAMETER AdSecretName
    The Key Vault secret holding that account's password.
.NOTES
    Payload (the field names of 1.0):
      username            required; the sAMAccountName
      password            required; the initial password
      givenname, surname  the name; at least one of them, or the username is the name
      domainname          the UPN suffix; the domain's DNS name when empty
      path                the OU, as a distinguished name; the Users container when empty
      manager             optional; any identity Get-ADUser accepts
      title, office, postalcode, city, company, emailaddress, officephone, mobilephone,
      department, employeeid, employeenumber, description, streetaddress
                          optional; set as given
      country, englishname, iso
                          optional; c, co and countryCode, as in 1.0
      preferredlanguage   optional
      expirationdate      optional; 'yyyy-MM-dd' or 'yyyy-MM-dd HH:mm:ss'
      extensionattribute1 to extensionattribute15
                          optional; the forest's schema must have them
      usersysid           the ServiceNow user record, written back with the objectGUID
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

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Create-ADUser' -Body {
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

    # Everything the payload must get right is checked before the directory is asked anything.
    $userName = & $required 'username'
    if ($userName.Length -gt 20 -or $userName -match '["/\\\[\]:;|=,+*?<>@]' -or $userName -match '^[. ]+$|\.$') {
        throw "Payload field 'username' is not a valid sAMAccountName: at most 20 characters, none of `"/\[]:;|=,+*?<>@, not ending in '.'. Correct the ServiceNow record."
    }
    # The password goes straight into a SecureString, character by character, and the plain
    # copy is dropped. It is not trimmed: spaces are characters of the password.
    $plain = "$($p.PSObject.Properties['password']?.Value)"
    if (-not $plain -or $plain -match '[\x00-\x1F]') {
        throw "Payload field 'password' is empty or contains control characters. Correct the ServiceNow record."
    }
    $password = [securestring]::new()
    foreach ($character in $plain.ToCharArray()) { $password.AppendChar($character) }
    $password.MakeReadOnly()
    $plain = $null

    $givenName = & $optional 'givenname'
    $surname = & $optional 'surname'
    $baseName = (@($givenName, $surname) | Where-Object { $_ }) -join ' '
    if (-not $baseName) { $baseName = $userName }

    $suffix = & $optional 'domainname'
    if ($suffix -and $suffix -notmatch '^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*$') {
        throw "Payload field 'domainname' is not a DNS name. Correct the ServiceNow record."
    }
    $country = & $optional 'country'
    if ($country -and $country -notmatch '^[A-Za-z]{2}$') {
        throw "Payload field 'country' is not a two-letter country code. Correct the ServiceNow record."
    }
    $iso = & $optional 'iso'
    if ($country -and $iso -and $iso -notmatch '^\d{1,3}$') {
        throw "Payload field 'iso' is not a numeric country code. Correct the ServiceNow record."
    }
    $expirationText = & $optional 'expirationdate'
    $expiration = $null
    if ($expirationText) {
        $parsed = [datetime]::MinValue
        if (-not [datetime]::TryParseExact($expirationText, [string[]] @('yyyy-MM-dd', 'yyyy-MM-dd HH:mm:ss'),
                [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::None, [ref] $parsed)) {
            throw "Payload field 'expirationdate' is not 'yyyy-MM-dd' or 'yyyy-MM-dd HH:mm:ss'. Correct the ServiceNow record."
        }
        $expiration = $parsed
    }

    # Attributes New-ADUser has no parameter for go in -OtherAttributes, so that a forest
    # without one of them refuses the whole user, not the attribute after the user exists.
    $other = @{}
    if ($country) {
        $other['c'] = $country.ToUpperInvariant()
        $englishName = & $optional 'englishname'
        if ($englishName) { $other['co'] = $englishName }
        if ($iso) { $other['countryCode'] = [int] $iso }
    }
    $language = & $optional 'preferredlanguage'
    if ($language) { $other['preferredLanguage'] = $language }
    foreach ($i in 1..15) {
        $value = & $optional "extensionattribute$i"
        if ($value) { $other["extensionAttribute$i"] = $value }
    }

    $domain = Get-ADDomain @server
    $path = & $optional 'path'
    if ($path) {
        try {
            $path = (Get-ADObject -Identity $path @server).DistinguishedName
        } catch {
            if (-not (& $isNotFound $_)) { throw }
            throw "No organizational unit '$path' on $($server.Server). Correct the ServiceNow record."
        }
    } else {
        $path = $domain.UsersContainer
    }
    $upn = "$userName@$(if ($suffix) { $suffix } else { $domain.DNSRoot })"

    $taken = @(Get-ADObject -LDAPFilter "(|(sAMAccountName=$(& $ldapEscape $userName))(userPrincipalName=$(& $ldapEscape $upn)))" @server)
    if ($taken.Count -gt 0) {
        throw "The sAMAccountName '$userName' or the user principal name '$upn' is already used by $($taken[0].DistinguishedName). Correct the ServiceNow record."
    }

    # As 1.0: a name that is taken in the OU gets the username added.
    $name = $baseName
    $sameName = @(Get-ADObject -LDAPFilter "(cn=$(& $ldapEscape $name))" -SearchBase $path -SearchScope OneLevel @server)
    if ($sameName.Count -gt 0) { $name = "$baseName ($userName)" }
    if ($name.Length -gt 64) {
        throw "The name '$name' is longer than the 64 characters AD allows. Correct the ServiceNow record."
    }

    $managerIdentity = & $optional 'manager'
    $manager = $null
    if ($managerIdentity) {
        try {
            $manager = (Get-ADUser -Identity $managerIdentity @server).DistinguishedName
        } catch {
            if (-not (& $isNotFound $_)) { throw }
            throw "No Active Directory user '$managerIdentity' to be the manager. Correct the ServiceNow record."
        }
    }

    $newUser = @{
        Name                  = $name
        DisplayName           = $baseName
        SamAccountName        = $userName
        UserPrincipalName     = $upn
        Path                  = $path
        AccountPassword       = $password
        Enabled               = $true
        ChangePasswordAtLogon = $false
        PassThru              = $true
    }
    if ($givenName) { $newUser['GivenName'] = $givenName }
    if ($surname) { $newUser['Surname'] = $surname }
    if ($manager) { $newUser['Manager'] = $manager }
    if ($null -ne $expiration) { $newUser['AccountExpirationDate'] = $expiration }
    if ($other.Count -gt 0) { $newUser['OtherAttributes'] = $other }
    $plainFields = @{
        title = 'Title'; office = 'Office'; postalcode = 'PostalCode'; city = 'City'; company = 'Company'
        emailaddress = 'EmailAddress'; officephone = 'OfficePhone'; mobilephone = 'MobilePhone'
        department = 'Department'; employeeid = 'EmployeeID'; employeenumber = 'EmployeeNumber'
        description = 'Description'; streetaddress = 'StreetAddress'
    }
    foreach ($key in $plainFields.Keys) {
        $value = & $optional $key
        if ($value) { $newUser[$plainFields[$key]] = $value }
    }

    try {
        $created = New-ADUser @newUser @server
    } catch {
        # AD can make the account and then refuse the password, leaving it disabled.
        $reason = $_.Exception.Message
        $left = @(Get-ADObject -LDAPFilter "(sAMAccountName=$(& $ldapEscape $userName))" @server)
        if ($left.Count -gt 0) {
            throw "AD created '$userName' ($($left[0].DistinguishedName)) but then refused it: $reason The account exists without that setting and may be disabled; correct it in AD, or remove it before running the job again."
        }
        throw
    }

    $fields = @{ user = $userName; objectGuid = "$($created.ObjectGUID)"; path = $path; queueSysId = $job.sys_id }
    Write-RmaLog -Level Information -Message 'AD user created' -Data $fields

    # Write the new user back, so the ServiceNow record gets its objectGUID.
    $user = Get-ADUser -Identity $created.ObjectGUID -Properties $userProperties @server
    & $writeBack 'aduser' (& $userRecord $user (& $optional 'usersysid')) `
        "AD user '$userName' was created ($($created.ObjectGUID)), but ServiceNow did not record it. Do not run the job again: it would fail on the name"
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
