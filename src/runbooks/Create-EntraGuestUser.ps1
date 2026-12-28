#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks';                   RequiredVersion = '2.7.0'  }
#Requires -Modules @{ ModuleName = 'Microsoft.Graph.Authentication'; RequiredVersion = '2.39.0' }

<#
.SYNOPSIS
    Invites an Entra ID guest user from the ServiceNow command queue.
.DESCRIPTION
    Built on Create-EntraUser, the reference for Entra ID runbooks. The app registration
    needs User.Invite.All and User.ReadWrite.All, and User.ManageIdentities.All or
    Directory.ReadWrite.All to set a sponsor.

    Everything the payload must get right is checked before the invitation is sent: the
    address, the redirect URL, and the manager and sponsor, which must exist. 1.0 sent the
    invitation first and only warned when the manager or sponsor was not found.
      - The invitation e-mail is sent only when the payload has a message, as in 1.0. 1.0
        put the message where Graph does not read it; it goes in invitedUserMessageInfo now.
      - The guest's id comes from Graph's answer to the invitation. 1.0 searched for the
        guest by e-mail up to ten times, ten seconds apart.
      - Inviting an address that already has a guest returns that guest, so running the job
        again does not make a second one. It sends the e-mail again if there is a message.
      - The company, the manager and the sponsor are set right after. A guest created
        moments ago can be unknown to Graph for a few seconds, so each of these is tried up
        to six times, five seconds apart. One that still fails fails the job; 1.0 only
        warned.
      - When the payload carries the ServiceNow record (usersysid), the guest is written
        back through /entraiduser/insertMultiple with it. Without it, nothing is written
        back, as in 1.0, and Import-EntraUsers brings the guest in. 1.0 also called the
        group cleanup endpoint, which has nothing to do with guests; that is gone.
.NOTES
    Payload (the field names of 1.0):
      email         required; the address the invitation goes to
      url           where the guest lands after redeeming; https://myapps.microsoft.com when empty
      username      optional; the display name
      message       optional; when given, the invitation e-mail is sent with this text
      companyname   optional
      manager       optional; the manager, as an object id or user principal name
      sponsor       optional; the sponsor, as an object id or user principal name
      usersysid     optional; the ServiceNow user record, written back with the guest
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

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Create-EntraGuestUser' -Body {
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

    # Everything the payload must get right is checked before the invitation is sent.
    $email = & $required 'email'
    if ($email -notmatch '^[^@\s]+@[^@\s]+\.[^@\s]+$') {
        throw "Payload field 'email' is not an e-mail address. Correct the ServiceNow record."
    }
    $redirect = & $optional 'url'
    if (-not $redirect) { $redirect = 'https://myapps.microsoft.com' }
    if ($redirect -notmatch '^https://[^\s]+$') {
        throw "Payload field 'url' is not an https address. Correct the ServiceNow record."
    }
    $displayName = & $optional 'username'
    $message = & $optional 'message'
    $company = & $optional 'companyname'
    $managerIdentity = & $optional 'manager'
    $sponsorIdentity = & $optional 'sponsor'
    $manager = if ($managerIdentity) { & $findUser (& $checkUser $managerIdentity 'manager') 'manager' }
    $sponsor = if ($sponsorIdentity) { & $findUser (& $checkUser $sponsorIdentity 'sponsor') 'sponsor' }

    $invitation = @{ invitedUserEmailAddress = $email; inviteRedirectUrl = $redirect; sendInvitationMessage = [bool] $message }
    if ($displayName) { $invitation['invitedUserDisplayName'] = $displayName }
    if ($message) { $invitation['invitedUserMessageInfo'] = @{ customizedMessageBody = $message } }
    $answer = & $graph POST 'v1.0/invitations' $invitation
    $invited = if ($null -ne $answer) { $answer['invitedUser'] }
    $guestId = if ($null -ne $invited) { "$($invited['id'])" } else { '' }
    if ($guestId -notmatch $objectIdPattern) {
        throw "Graph accepted the invitation for '$email' but did not say which user it made. Look the guest up in Entra ID."
    }

    $fields = @{ guestId = $guestId; mailSent = [bool] $message; queueSysId = $job.sys_id }
    Write-RmaLog -Level Information -Message 'Entra guest user invited' -Data $fields

    # A guest made moments ago can be unknown to Graph for a few seconds.
    $soon = {
        param([string] $Step, [scriptblock] $Action)
        for ($attempt = 1; ; $attempt++) {
            try { return (& $Action) } catch {
                if (-not (& $isNotFound $_) -or $attempt -ge 6) {
                    throw "Entra ID guest $guestId was invited, but setting the $Step failed: $($_.Exception.Message) Running the job again is safe."
                }
                Start-Sleep -Seconds 5
            }
        }
    }
    if ($company) {
        & $soon 'company' { & $graph PATCH "v1.0/users/$guestId" @{ companyName = $company } } | Out-Null
    }
    if ($null -ne $manager) {
        & $soon 'manager' {
            & $graph PUT "v1.0/users/$guestId/manager/`$ref" @{ '@odata.id' = "https://graph.microsoft.com/v1.0/users/$($manager['id'])" }
        } | Out-Null
    }
    if ($null -ne $sponsor) {
        & $soon 'sponsor' {
            $current = & $graph GET "v1.0/users/$guestId/sponsors?`$select=id"
            if (@($current['value'] | Where-Object { $_ } | ForEach-Object { "$($_['id'])" }) -notcontains "$($sponsor['id'])") {
                & $graph POST "v1.0/users/$guestId/sponsors/`$ref" @{ '@odata.id' = "https://graph.microsoft.com/v1.0/users/$($sponsor['id'])" }
            }
        } | Out-Null
    }

    $userSysId = & $optional 'usersysid'
    if ($userSysId) {
        & $writeBack 'entraiduser' (& $readUserRecord $guestId $userSysId) `
            "Entra ID guest $guestId was invited, but ServiceNow did not record it. Running the job again is safe"
    }
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
