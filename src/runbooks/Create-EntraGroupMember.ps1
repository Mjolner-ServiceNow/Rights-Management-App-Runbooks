#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks';                   RequiredVersion = '2.7.0'  }
#Requires -Modules @{ ModuleName = 'Microsoft.Graph.Authentication'; RequiredVersion = '2.39.0' }
#Requires -Modules @{ ModuleName = 'Microsoft.Graph.Users';          RequiredVersion = '2.39.0' }
#Requires -Modules @{ ModuleName = 'Microsoft.Graph.Groups';         RequiredVersion = '2.39.0' }

<#
.SYNOPSIS
    Adds a user to an Entra ID group, from the ServiceNow command queue.
.DESCRIPTION
    Built on Create-EntraAUUserMember, the same job for administrative units, and on
    Remove-EntraGroupMember, its opposite. The app registration needs the
    GroupMember.ReadWrite.All and User.Read.All application permissions.

    Only a user is added, as in 1.0; the payload has no field for a group or a device
    member.

    Adding is idempotent: a user who is already a member is logged and the job completes,
    since the outcome ServiceNow asked for is already true. A group or a user that does not
    exist fails the job, as in 1.0, once the retries Invoke-RmaQueueLoop gives an object
    Graph may not have replicated yet are used (D18). So does a group with dynamic
    membership, as in 1.0: its members come from its rule.

    The group and the user are looked up first and the user is added by the two object ids
    that came back, so the addition cannot hit a different object that took the name in
    between.

    When the user is a member, the membership is written to ServiceNow through
    /entraidgroupmember/insertMultiple, which sets it Ready, as 1.0's callback to
    /adgroupmember did. A write-back that fails fails the job: the user is a member in
    Entra ID but ServiceNow does not show it yet, and running the job again adds nothing
    and writes it again.

    Against 1.0: 1.0 always ran its failure callback after a successful addition, which set
    the ServiceNow record Failed; and it sent the failure callback's group sys_id to the
    member endpoint.
.NOTES
    Payload:
      group   the group, as its object id
      user    the member to add, as its object id or its user principal name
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

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Create-EntraGroupMember' -Body {
    param($job, $p)

    # Both values become segments of Graph URLs, so each must be what Graph expects there
    # and nothing else: a '/' would address a different resource, and Graph decodes '%23'
    # to '#'. The UPN set is the one Entra accepts, guest '#EXT#' included. Read through
    # PSObject: under StrictMode a missing field would otherwise throw a property-not-found
    # that says nothing about the payload.
    $field = {
        param($Payload, [string] $Name, [string] $Pattern, [string] $Expected)
        $value = "$($Payload.PSObject.Properties[$Name]?.Value)".Trim()
        if ($value -notmatch $Pattern) {
            throw "Payload field '$Name' is empty or is not $Expected. Correct the ServiceNow record."
        }
        $value
    }
    $objectId = '[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}'
    $groupId = & $field $p 'group' ('^' + $objectId + '\z') 'an object id'
    $userIdentity = & $field $p 'user' ('^(?:' + $objectId + '|[A-Za-z0-9._!#^~''-]{1,64}@[A-Za-z0-9.-]{1,255})\z') `
        'an object id or a user principal name'

    # Graph reports a missing object as a plain System.Exception; only the error id names
    # the reason. Every other failure (throttling past the SDK's retries, access denied) is
    # rethrown as is.
    $isNotFound = { param($record) $record.FullyQualifiedErrorId -like 'Request_ResourceNotFound,*' }

    try {
        $group = Get-MgGroup -GroupId $groupId -Property 'id', 'displayName', 'groupTypes' -ErrorAction Stop
    } catch {
        if (-not (& $isNotFound $_)) { throw }
        # Not found is retried: a job queued straight after the group or the user was
        # created can be run before Graph knows it (D18). One that never arrives fails once
        # the retries are used.
        Request-RmaJobRetry -Reason "No Entra ID group '$groupId'. Correct the ServiceNow record."
    }

    # Graph refuses an addition to a dynamic group with an error that does not say why.
    if (@($group.GroupTypes) -contains 'DynamicMembership') {
        throw "Entra ID group '$($group.DisplayName)' has dynamic membership; its members come from its rule and cannot be added. Correct the ServiceNow record."
    }

    try {
        $user = Get-MgUser -UserId $userIdentity -Property 'id', 'userPrincipalName', 'displayName' -ErrorAction Stop
    } catch {
        if (-not (& $isNotFound $_)) { throw }
        Request-RmaJobRetry -Reason "No Entra ID user '$userIdentity'. Correct the ServiceNow record."
    }

    # The objects changed are the objects the payload named, not ones Graph resolved some
    # other way. PowerShell's -ne ignores case, as object ids and user principal names do.
    if ($group.Id -ne $groupId) {
        throw "Graph returned a group other than the one payload field 'group' names; nothing was added."
    }
    if ($user.Id -ne $userIdentity -and $user.UserPrincipalName -ne $userIdentity) {
        throw "Graph returned a user other than the one payload field 'user' names; nothing was added."
    }

    $fields = @{
        group = $group.DisplayName; groupId = $group.Id
        upn = $user.UserPrincipalName; userId = $user.Id; queueSysId = $job.sys_id
    }

    # A user who is already a member is a 400 Request_BadRequest whose message says the
    # added object references already exist. Any other bad request is rethrown.
    $isMember = {
        param($record)
        $record.FullyQualifiedErrorId -like 'Request_BadRequest,*' -and
        $record.Exception.Message -like '*added object references already exist*'
    }

    $already = $false
    try {
        New-MgGroupMemberByRef -GroupId $group.Id `
            -OdataId "https://graph.microsoft.com/v1.0/directoryObjects/$($user.Id)" -Confirm:$false -ErrorAction Stop
    } catch {
        if (-not (& $isMember $_)) { throw }
        $already = $true
    }

    # Write the membership back, so ServiceNow shows it Ready.
    $record = [ordered]@{ domain = $DomainId; groupguid = $group.Id; name = "$($user.DisplayName)"; objectid = $user.Id }
    $body = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject @($record) -Depth 3 -Compress))
    $answer = Invoke-RmaRestMethod -Method PUT -Headers $context.Headers -Body $body `
        -Uri "$($context.BaseUri)/api/x_autps_active_dir/domain/$DomainId/entraidgroupmember/insertMultiple"
    $result = if ($null -ne $answer) { $answer.PSObject.Properties['result']?.Value }
    $entry = if ($null -ne $result) { @($result.PSObject.Properties['results']?.Value)[0] }
    $status = if ($null -ne $entry) { $entry.PSObject.Properties['status']?.Value }
    if ($status -notin 'inserted', 'updated') {
        $reason = if ($null -ne $entry) { $entry.PSObject.Properties['message']?.Value ?? $entry.PSObject.Properties['error']?.Value }
        throw "The user is a member of the Entra ID group, but ServiceNow did not record it ($status$(if ($reason) { ": $reason" })). Run the job again once the user is imported."
    }

    $message = if ($already) { 'Entra user is already a member of the group; recorded in ServiceNow' } else { 'Entra group member added' }
    Write-RmaLog -Level Information -Message $message -Data $fields
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
