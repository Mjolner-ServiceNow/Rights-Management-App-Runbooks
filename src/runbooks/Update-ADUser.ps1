#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks'; RequiredVersion = '2.7.0' }
#Requires -Modules ActiveDirectory

<#
.SYNOPSIS
    Updates an Active Directory user's attributes from the ServiceNow command queue.
.DESCRIPTION
    Built on Unlock-ADUser, the reference for Active Directory runbooks. The service
    account needs the Users scope of scripts/Grant-RmaAdDelegation.ps1.

    Only the attributes listed in the payload help below are changed. 1.0 copied every
    payload field it did not exclude onto the user object, so a field ServiceNow added
    later went to AD as an attribute of the same name. Other fields are ignored now, and
    their names are logged.

    A listed field that is present sets the attribute; present and empty clears it; absent
    leaves it. The manager and the user principal name are set when given and never
    cleared, as in 1.0. All changes go to AD in one Set-ADUser call, so a refused value
    changes nothing. An extension attribute the forest's schema does not have is skipped
    and logged, as in 1.0.

    The user is written back to ServiceNow through /aduser/insertMultiple, as Import-ADUsers
    writes it, with the ServiceNow record's sys_id. 1.0 wrote to /user and took any answer
    as success. A write-back that fails fails the job; the change is in AD, and running the
    job again is safe.
.PARAMETER DomainController
    Host name or IP address of a domain controller for the domain.
.PARAMETER AdUserName
    The AD service account the runbook acts as.
.PARAMETER AdSecretName
    The Key Vault secret holding that account's password.
.NOTES
    Payload (the field names of 1.0):
      user         required; the user, as any identity Get-ADUser accepts
      givenname, surname, title, office, postalcode, city, company, emailaddress,
      officephone, mobilephone, department, employeeid, employeenumber, employeetype,
      description, streetaddress, preferredlanguage
                   set, cleared when empty
      country      with englishname and iso: c, co and countryCode; all cleared when empty
      passwordneverexpires, cannotchangepassword
                   'true' or 'false'
      userprincipalname, manager
                   set when given; the manager as any identity Get-ADUser accepts
      extensionattribute1 to extensionattribute15
                   set, cleared when empty; skipped when not in the schema
      usersysid    the ServiceNow user record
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

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Update-ADUser' -Body {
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

    # Payload field to LDAP attribute.
    $attributes = [ordered]@{
        city = 'l'; company = 'company'; department = 'department'; description = 'description'
        emailaddress = 'mail'; employeeid = 'employeeID'; employeenumber = 'employeeNumber'
        employeetype = 'employeeType'; givenname = 'givenName'; mobilephone = 'mobile'
        office = 'physicalDeliveryOfficeName'; officephone = 'telephoneNumber'; postalcode = 'postalCode'
        preferredlanguage = 'preferredLanguage'; streetaddress = 'streetAddress'; surname = 'sn'; title = 'title'
    }
    $handled = @('user', 'usersysid', 'action', 'country', 'englishname', 'iso', 'passwordneverexpires',
        'cannotchangepassword', 'userprincipalname', 'manager') + @($attributes.Keys) + @(1..15 | ForEach-Object { "extensionattribute$_" })

    $replace = @{}
    $clear = [System.Collections.Generic.List[string]]::new()
    $set = @{}
    foreach ($key in $attributes.Keys) {
        if (-not (& $has $key)) { continue }
        $value = & $optional $key
        if ($value) { $replace[$attributes[$key]] = $value } else { $clear.Add($attributes[$key]) }
    }
    if (& $has 'country') {
        $country = & $optional 'country'
        if (-not $country) {
            $clear.AddRange([string[]] @('c', 'co', 'countryCode'))
        } else {
            if ($country -notmatch '^[A-Za-z]{2}$') {
                throw "Payload field 'country' is not a two-letter country code. Correct the ServiceNow record."
            }
            $replace['c'] = $country.ToUpperInvariant()
            $englishName = & $optional 'englishname'
            if ($englishName) { $replace['co'] = $englishName }
            $iso = & $optional 'iso'
            if ($iso -and $iso -notmatch '^\d{1,3}$') {
                throw "Payload field 'iso' is not a numeric country code. Correct the ServiceNow record."
            }
            if ($iso) { $replace['countryCode'] = [int] $iso }
        }
    }
    foreach ($flag in @{ passwordneverexpires = 'PasswordNeverExpires'; cannotchangepassword = 'CannotChangePassword' }.GetEnumerator()) {
        $value = & $optional $flag.Key
        if (-not $value) { continue }
        if ($value -notin 'true', 'false') {
            throw "Payload field '$($flag.Key)' must be 'true' or 'false'. Correct the ServiceNow record."
        }
        $set[$flag.Value] = $value -eq 'true'
    }
    $upn = & $optional 'userprincipalname'
    if ($upn) {
        if ($upn -notmatch '^[^@\s]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*$') {
            throw "Payload field 'userprincipalname' is not a user principal name. Correct the ServiceNow record."
        }
        $set['UserPrincipalName'] = $upn
    }

    $user = & $findUser $identity 'user'
    $managerIdentity = & $optional 'manager'
    if ($managerIdentity) { $set['Manager'] = (& $findUser $managerIdentity 'manager').DistinguishedName }

    # Extension attributes only when the forest's schema has them, as in 1.0.
    $extensions = @(1..15 | Where-Object { & $has "extensionattribute$_" })
    $skipped = @()
    if ($extensions.Count -gt 0) {
        $schema = (Get-ADRootDSE @server).schemaNamingContext
        $known = @(Get-ADObject -SearchBase $schema -LDAPFilter '(lDAPDisplayName=extensionAttribute*)' -Properties lDAPDisplayName @server |
            ForEach-Object { "$($_.lDAPDisplayName)".ToLowerInvariant() })
        foreach ($i in $extensions) {
            $attribute = "extensionAttribute$i"
            if ($known -notcontains $attribute.ToLowerInvariant()) { $skipped += $attribute; continue }
            $value = & $optional "extensionattribute$i"
            if ($value) { $replace[$attribute] = $value } else { $clear.Add($attribute) }
        }
    }

    $ignored = @($p.PSObject.Properties.Name | Where-Object { $_ -notin $handled })
    $fields = @{
        user = $user.SamAccountName; objectGuid = "$($user.ObjectGUID)"; queueSysId = $job.sys_id
        replaced = @($replace.Keys) -join ','; cleared = $clear -join ','; set = @($set.Keys) -join ','
        ignored = $ignored -join ','; notInSchema = $skipped -join ','
    }

    if ($replace.Count -gt 0 -or $clear.Count -gt 0 -or $set.Count -gt 0) {
        $change = @{ Identity = $user.ObjectGUID } + $set
        if ($replace.Count -gt 0) { $change['Replace'] = $replace }
        if ($clear.Count -gt 0) { $change['Clear'] = $clear.ToArray() }
        Set-ADUser @change @server
        Write-RmaLog -Level Information -Message 'AD user updated' -Data $fields
    } else {
        Write-RmaLog -Level Information -Message 'AD user update asked for no change' -Data $fields
    }

    $updated = Get-ADUser -Identity $user.ObjectGUID -Properties $userProperties @server
    & $writeBack 'aduser' (& $userRecord $updated (& $optional 'usersysid')) `
        "AD user '$($user.SamAccountName)' was updated, but ServiceNow did not record it. Running the job again is safe"
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
