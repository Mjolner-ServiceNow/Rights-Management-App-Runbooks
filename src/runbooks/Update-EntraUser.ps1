#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks';                   RequiredVersion = '2.6.0'  }
#Requires -Modules @{ ModuleName = 'Microsoft.Graph.Authentication'; RequiredVersion = '2.39.0' }

<#
.SYNOPSIS
    Updates an Entra ID user from the ServiceNow command queue.
.DESCRIPTION
    Built on Create-EntraUser, the reference for Entra ID runbooks. The app registration
    needs User.ReadWrite.All, User.ManageIdentities.All for a sponsor, and
    UserAuthenticationMethod.ReadWrite.All for the mobile authentication method.

    Only the properties in the payload help below are changed. 1.0 sent every payload field
    it did not exclude to Graph as a property of the same name, so a field ServiceNow
    added later failed the whole update. Other fields are ignored now, and their names are
    logged. A field that is empty leaves the property as it is, as in 1.0.
      - The city and the country are set. 1.0 excluded both: it looked the country's code
        up and then did nothing with it, and never set the city.
      - The preferred language is resolved to a culture name, as in 1.0: 'da-DK' as it is,
        or a language's English name ('Danish') to a culture of that language, in the
        payload's country when there is one.
      - The manager is set when given. The sponsor, when given, becomes the user's only
        sponsor: added if missing, and any other sponsor removed. 1.0 removed one existing
        sponsor, which failed when there were two.
      - mfa, when given, becomes the user's mobile phone authentication method, as
        Set-EntraUserAuthenticationPhoneMethod sets it. 1.0 updated a method by a fixed id,
        which failed for a user who had none. The number is never logged.
      - The properties go to Graph in one request, so a refused value changes none of them.
      - The user is written back through /entraiduser/insertMultiple, as Import-EntraUsers
        writes it, with the ServiceNow record's sys_id. 1.0 wrote the Entra user to /aduser,
        the AD user table, and took any answer as success. A write-back that fails fails
        the job; the change is in Entra ID, and running the job again is safe.
.NOTES
    Payload (the field names of 1.0, and the ServiceNow field names where they differ):
      user          required; the user, as an object id or user principal name
      givenname, surname, displayname, jobtitle (or title), department, companyname (or
      company), officelocation (or office), streetaddress, city, state, postalcode,
      country, mobilephone (or mobile), officephone (or office_phone), employeeid,
      employeetype, usagelocation, mail (or email), mailnickname, userprincipalname
                    set when not empty
      preferredlanguage
                    a culture name or a language's English name; set when not empty
      manager, sponsor
                    as an object id or user principal name; set when not empty
      mfa           the mobile phone authentication method; set when not empty
      usersysid     the ServiceNow user record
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

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Update-EntraUser' -Body {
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

    # An identity goes into a request path, so it is held to an object id or a user
    # principal name in the characters Entra accepts, and escaped all the same.
    $checkUser = {
        param([string] $Identity, [string] $Field)
        if ($Identity -notmatch $objectIdPattern -and $Identity -notmatch '^[A-Za-z0-9._!#^~''-]{1,113}@[A-Za-z0-9.-]{1,255}$') {
            throw "Payload field '$Field' is neither an object id nor a user principal name. Correct the ServiceNow record."
        }
        $Identity
    }
    $findUser = {
        param([string] $Identity, [string] $What, [switch] $Retry)
        try {
            & $graph GET "v1.0/users/$([uri]::EscapeDataString($Identity))?`$select=id,userPrincipalName,userType"
        } catch {
            if (-not (& $isNotFound $_)) { throw }
            # A user created moments ago may not have reached Graph yet (D18).
            if ($Retry) { Request-RmaJobRetry -Reason "No Entra ID user '$Identity' ($What). Correct the ServiceNow record." }
            throw "No Entra ID user '$Identity' ($What). Correct the ServiceNow record."
        }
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

    # The user as Import-EntraUsers writes it, read again after the change.
    $readUserRecord = {
        param([string] $UserId, [string] $SysId)
        $select = @(
            'accountEnabled', 'businessPhones', 'city', 'companyName', 'country', 'department', 'displayName',
            'employeeHireDate', 'employeeId', 'employeeType', 'givenName', 'id', 'jobTitle', 'mail', 'mailNickname',
            'mobilePhone', 'officeLocation', 'postalCode', 'preferredLanguage', 'streetAddress', 'surname',
            'userPrincipalName', 'userType'
        ) -join ','
        $user = & $graph GET "v1.0/users/$UserId`?`$select=$select"
        $hire = $user['employeeHireDate']
        $upn = "$($user['userPrincipalName'])"
        $record = [ordered]@{
            city              = $user['city']
            company           = $user['companyName']
            country           = $user['country']
            department        = $user['department']
            domain            = $DomainId
            email             = $user['mail']
            employeehiredate  = if ($null -ne $hire -and "$hire" -ne '') {
                ([datetime] $hire).ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
            }
            employeeid        = $user['employeeId']
            employeetype      = $user['employeeType']
            enabled           = $user['accountEnabled']
            givenname         = $user['givenName']
            mailnickname      = $user['mailNickname']
            mobile            = $user['mobilePhone']
            name              = $user['displayName']
            objectguid        = "$($user['id'])"
            officelocation    = $user['officeLocation']
            # Select-Object, not [0]: under StrictMode [0] of an empty array throws.
            office_phone      = @($user['businessPhones']) | Select-Object -First 1
            postalcode        = $user['postalCode']
            preferredlanguage = $user['preferredLanguage']
            streetaddress     = $user['streetAddress']
            surname           = $user['surname']
            title             = $user['jobTitle']
            userprincipalname = $upn
            username          = $upn.Split('@')[0]
            usertype          = $user['userType']
        }
        if ($SysId) { $record['sysid'] = $SysId }
        # An empty string clears the field in ServiceNow; null would leave it as it was.
        foreach ($key in @($record.Keys)) { if ($null -eq $record[$key]) { $record[$key] = '' } }
        $record
    }

    $identity = & $checkUser (& $required 'user') 'user'

    # Payload field to Graph property; the second names are ServiceNow's own.
    $properties = [ordered]@{
        givenname = 'givenName'; surname = 'surname'; displayname = 'displayName'; jobtitle = 'jobTitle'
        title = 'jobTitle'; department = 'department'; companyname = 'companyName'; company = 'companyName'
        officelocation = 'officeLocation'; office = 'officeLocation'; streetaddress = 'streetAddress'
        city = 'city'; state = 'state'; postalcode = 'postalCode'; country = 'country'
        mobilephone = 'mobilePhone'; mobile = 'mobilePhone'; employeeid = 'employeeId'
        employeetype = 'employeeType'; usagelocation = 'usageLocation'; mail = 'mail'; email = 'mail'
        mailnickname = 'mailNickname'; userprincipalname = 'userPrincipalName'
    }
    $handled = @('user', 'usersysid', 'action', 'officephone', 'office_phone', 'preferredlanguage', 'manager', 'sponsor', 'mfa') + @($properties.Keys)

    $body = @{}
    foreach ($key in $properties.Keys) {
        $value = & $optional $key
        if ($value) { $body[$properties[$key]] = $value }
    }
    $officePhone = & $optional 'officephone'
    if (-not $officePhone) { $officePhone = & $optional 'office_phone' }
    if ($officePhone) { $body['businessPhones'] = @($officePhone) }
    if ($body.ContainsKey('usageLocation') -and $body['usageLocation'] -notmatch '^[A-Za-z]{2}$') {
        throw "Payload field 'usagelocation' is not a two-letter country code. Correct the ServiceNow record."
    }
    if ($body.ContainsKey('userPrincipalName') -and $body['userPrincipalName'] -notmatch '^[^@\s]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)*$') {
        throw "Payload field 'userprincipalname' is not a user principal name. Correct the ServiceNow record."
    }

    # As 1.0: a culture name as it is, or a language's English name to a culture of it.
    $language = & $optional 'preferredlanguage'
    if ($language) {
        $cultures = [Globalization.CultureInfo]::GetCultures([Globalization.CultureTypes]::SpecificCultures)
        $culture = $cultures | Where-Object { $_.Name -eq $language } | Select-Object -First 1
        if (-not $culture) {
            $neutral = [Globalization.CultureInfo]::GetCultures([Globalization.CultureTypes]::NeutralCultures) |
            Where-Object { $_.EnglishName -eq $language -or $_.Name -eq $language } | Select-Object -First 1
            if (-not $neutral) {
                throw "Payload field 'preferredlanguage' is neither a culture name nor a language's English name. Correct the ServiceNow record."
            }
            $ofLanguage = @($cultures | Where-Object { $_.TwoLetterISOLanguageName -eq $neutral.TwoLetterISOLanguageName })
            $country = & $optional 'country'
            $culture = $ofLanguage | Where-Object {
                $country -and ([Globalization.RegionInfo]::new($_.Name).EnglishName -eq $country -or [Globalization.RegionInfo]::new($_.Name).TwoLetterISORegionName -eq $country)
            } | Select-Object -First 1
            if (-not $culture) { $culture = $ofLanguage | Select-Object -First 1 }
        }
        $body['preferredLanguage'] = $culture.Name
    }

    $mfa = "$($payload.PSObject.Properties['mfa']?.Value)".Trim()
    if ($mfa -match '[\x00-\x1F]') { throw "Payload field 'mfa' contains control characters. Correct the ServiceNow record." }

    $user = & $findUser $identity 'user' -Retry
    $userId = "$($user['id'])"
    $managerIdentity = & $optional 'manager'
    $manager = if ($managerIdentity) { & $findUser (& $checkUser $managerIdentity 'manager') 'manager' }
    $sponsorIdentity = & $optional 'sponsor'
    $sponsor = if ($sponsorIdentity) { & $findUser (& $checkUser $sponsorIdentity 'sponsor') 'sponsor' }

    $ignored = @($payload.PSObject.Properties.Name | Where-Object { $_ -notin $handled })
    $fields = @{
        user = "$($user['userPrincipalName'])"; id = $userId; queueSysId = $job.sys_id
        properties = @($body.Keys | Sort-Object) -join ','; manager = $null -ne $manager; sponsor = $null -ne $sponsor
        mfa = [bool] $mfa; ignored = $ignored -join ','
    }

    if ($body.Count -gt 0) { & $graph PATCH "v1.0/users/$userId" $body | Out-Null }
    if ($null -ne $manager) {
        & $graph PUT "v1.0/users/$userId/manager/`$ref" @{ '@odata.id' = "https://graph.microsoft.com/v1.0/users/$($manager['id'])" } | Out-Null
    }
    if ($null -ne $sponsor) {
        # The sponsor in the payload becomes the only one.
        $sponsorId = "$($sponsor['id'])"
        $current = @((& $graph GET "v1.0/users/$userId/sponsors?`$select=id")['value'] | Where-Object { $_ } | ForEach-Object { "$($_['id'])" })
        if ($current -notcontains $sponsorId) {
            & $graph POST "v1.0/users/$userId/sponsors/`$ref" @{ '@odata.id' = "https://graph.microsoft.com/v1.0/users/$sponsorId" } | Out-Null
        }
        foreach ($other in @($current | Where-Object { $_ -ne $sponsorId })) {
            & $graph DELETE "v1.0/users/$userId/sponsors/$other/`$ref" | Out-Null
        }
    }
    if ($mfa) {
        # Personal data: no message quotes the number, and Graph's refusals are cut if they do.
        try {
            $methods = & $graph GET "v1.0/users/$userId/authentication/phoneMethods"
            $mobile = @($methods['value'] | Where-Object { $_ -and $_['phoneType'] -eq 'mobile' }) | Select-Object -First 1
            # Graph stores its own spelling, so both sides are reduced before they are compared.
            $normalise = { param([string] $Value) $Value.ToLowerInvariant() -replace '[^+0-9x]', '' }
            if (-not $mobile) {
                & $graph POST "v1.0/users/$userId/authentication/phoneMethods" @{ phoneType = 'mobile'; phoneNumber = $mfa } | Out-Null
            } elseif ((& $normalise "$($mobile['phoneNumber'])") -ne (& $normalise $mfa)) {
                & $graph PATCH "v1.0/users/$userId/authentication/phoneMethods/$($mobile['id'])" @{ phoneType = 'mobile'; phoneNumber = $mfa } | Out-Null
            }
        } catch {
            if (-not $_.Exception.Message.Contains($mfa)) { throw }
            throw $_.Exception.Message.Replace($mfa, '<mfa>')
        }
    }
    $message = if ($body.Count -gt 0 -or $null -ne $manager -or $null -ne $sponsor -or $mfa) { 'Entra user updated' } else { 'Entra user update asked for no change' }
    Write-RmaLog -Level Information -Message $message -Data $fields

    & $writeBack 'entraiduser' (& $readUserRecord $userId (& $optional 'usersysid')) `
        "Entra ID user '$($user['userPrincipalName'])' was updated, but ServiceNow did not record it. Running the job again is safe"
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
