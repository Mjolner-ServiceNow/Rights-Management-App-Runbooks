#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks';                   RequiredVersion = '2.7.0'  }
#Requires -Modules @{ ModuleName = 'Microsoft.Graph.Authentication'; RequiredVersion = '2.39.0' }
#Requires -Modules @{ ModuleName = 'Microsoft.Graph.Users';          RequiredVersion = '2.39.0' }
#Requires -Modules @{ ModuleName = 'Microsoft.Graph.Groups';         RequiredVersion = '2.39.0' }

<#
.SYNOPSIS
    Creates an Entra ID group from the ServiceNow command queue.
.DESCRIPTION
    Built on Create-EntraUser, the reference for Entra ID runbooks. The app registration
    needs the Group.Create (or Group.ReadWrite.All) and User.Read.All application
    permissions, and RoleManagement.ReadWrite.Directory to create a group that can be
    assigned to a role.

    Everything the payload must get right is checked before Graph is asked anything. Then:
      - A group with the same display name fails the job, as in 1.0: Entra does not keep
        display names unique, so a second group of the same name is almost always a
        mistake. The name is escaped in the filter; 1.0 put it in as it came, so a name
        with an apostrophe broke the check.
      - The owner, if given, is looked up first and the group is created with the owner in
        the same request. 1.0 created the group first and then tried five times, sleeping,
        to add the owner; when that failed, the group existed without an owner and running
        the job again failed on the name.
      - A Microsoft 365 group is created mail-enabled, which Graph requires. 1.0 created
        every group with mailEnabled false, which Graph refuses for a Microsoft 365 group.
      - A dynamic group gets the membership rule and processing On, as in 1.0.
      - The new group is written back to ServiceNow through /entraidgroup/insertMultiple,
        with the ServiceNow record's sys_id, so that record gets the group's object id. A
        write-back that fails fails the job; the group exists in Entra ID, and its name is
        in the message so it can be found.
.NOTES
    Payload:
      name                 required; the display name, at most 256 characters
      grouptype            required; 'microsoft365' or 'security'
      dynamic              'true' for dynamic membership, else assigned
      membershiprule       required when dynamic
      description          optional
      mailnickname         optional; letters, digits, '.', '_' and '-'. When absent, one is
                           made from the name and a random suffix, as in 1.0
      isassignabletorole   'true' to allow role assignment; the group is then a security-
                           enabled group
      securityenabled      'true' to make a Microsoft 365 group security-enabled too; a
                           security group always is
      owner                optional; the owner, as an object id or a user principal name
      groupsysid           the ServiceNow group record, written back with the new object id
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

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Create-EntraGroup' -Body {
    param($job, $p)

    # Every field is read through PSObject. Under StrictMode a missing field would otherwise
    # throw a property-not-found that names no ServiceNow field; read this way, a missing
    # field is empty.
    $field = {
        param($Payload, [string] $Name)
        "$($Payload.PSObject.Properties[$Name]?.Value)".Trim()
    }
    $isTrue = { param([string] $Value) $Value -eq 'true' }

    # Everything the payload must get right is checked before Graph is asked anything.
    $name = & $field $p 'name'
    if (-not $name -or $name.Length -gt 256) {
        throw "Payload field 'name' is empty or longer than 256 characters. Correct the ServiceNow record."
    }
    $groupType = (& $field $p 'grouptype').ToLowerInvariant()
    if ($groupType -notin 'microsoft365', 'security') {
        throw "Payload field 'grouptype' must be 'microsoft365' or 'security'. Correct the ServiceNow record."
    }
    $dynamic = & $isTrue (& $field $p 'dynamic')
    $rule = & $field $p 'membershiprule'
    if ($dynamic -and -not $rule) {
        throw "Payload field 'membershiprule' is empty for a dynamic group. Correct the ServiceNow record."
    }
    $nickname = & $field $p 'mailnickname'
    if ($nickname -and $nickname -notmatch '^[A-Za-z0-9._-]{1,64}$') {
        throw "Payload field 'mailnickname' may hold only letters, digits, '.', '_' and '-', at most 64. Correct the ServiceNow record."
    }
    if (-not $nickname) {
        # As 1.0: the name without what a nickname cannot hold, and a random suffix.
        $base = ($name -replace '[^A-Za-z0-9._-]', '')
        if ($base.Length -gt 50) { $base = $base.Substring(0, 50) }
        if (-not $base) { $base = 'group' }
        $nickname = $base + [guid]::NewGuid().ToString('N').Substring(0, 10)
    }
    $roleAssignable = & $isTrue (& $field $p 'isassignabletorole')
    $securityEnabled = $groupType -eq 'security' -or $roleAssignable -or (& $isTrue (& $field $p 'securityenabled'))
    $ownerIdentity = & $field $p 'owner'
    $objectId = '[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}'
    if ($ownerIdentity -and $ownerIdentity -notmatch ('^(?:' + $objectId + '|[A-Za-z0-9._!#^~''-]{1,64}@[A-Za-z0-9.-]{1,255})\z')) {
        throw "Payload field 'owner' is not an object id or a user principal name. Correct the ServiceNow record."
    }
    # Passed back to ServiceNow as it came.
    $groupSysId = & $field $p 'groupsysid'

    # An OData string literal escapes a single quote by doubling it.
    $nameFilter = $name -replace "'", "''"
    $existing = @(Get-MgGroup -Filter "displayName eq '$nameFilter'" -Property 'id', 'displayName' -ErrorAction Stop)
    if ($existing.Count -gt 0) {
        throw "An Entra ID group named '$name' already exists ($($existing[0].Id)). Correct the ServiceNow record."
    }

    $body = @{
        displayName     = $name
        mailNickname    = $nickname
        # Graph requires a Microsoft 365 group to be mail-enabled, and a security group not to be.
        mailEnabled     = $groupType -eq 'microsoft365'
        securityEnabled = $securityEnabled
        groupTypes      = @(@(if ($groupType -eq 'microsoft365') { 'Unified' }) + @(if ($dynamic) { 'DynamicMembership' }))
    }
    $description = & $field $p 'description'
    if ($description) { $body['description'] = $description }
    if ($roleAssignable) { $body['isAssignableToRole'] = $true }
    if ($dynamic) {
        $body['membershipRule'] = $rule
        $body['membershipRuleProcessingState'] = 'On'
    }

    if ($ownerIdentity) {
        try {
            $owner = Get-MgUser -UserId $ownerIdentity -Property 'id', 'userPrincipalName' -ErrorAction Stop
        } catch {
            if ($_.FullyQualifiedErrorId -notlike 'Request_ResourceNotFound,*') { throw }
            # A user created moments ago may not have reached Graph yet (D18).
            Request-RmaJobRetry -Reason "No Entra ID user '$ownerIdentity' to own the group. Correct the ServiceNow record."
        }
        $body['owners@odata.bind'] = @("https://graph.microsoft.com/v1.0/users/$($owner.Id)")
    }

    $created = New-MgGroup -BodyParameter $body -ErrorAction Stop

    $fields = @{ group = $name; groupId = $created.Id; groupType = $groupType; dynamic = $dynamic; queueSysId = $job.sys_id }
    Write-RmaLog -Level Information -Message 'Entra group created' -Data $fields

    # Write the new group back, so the ServiceNow record gets its object id.
    $record = [ordered]@{
        description        = "$description"
        domain             = $DomainId
        grouptype          = $groupType
        isassignabletorole = $roleAssignable
        mailenabled        = $body.mailEnabled
        mailnickname       = $nickname
        membershiptype     = if ($dynamic) { 'dynamicuser' } else { 'assigned' }
        name               = $name
        objectguid         = "$($created.Id)"
        securityenabled    = $securityEnabled
        source             = 'Cloud'
    }
    if ($dynamic -and $rule -match '(?i)^\(\s*device\.') { $record['membershiptype'] = 'dynamicdevice' }
    if ($groupSysId) { $record['sysid'] = $groupSysId }
    $answer = Invoke-RmaRestMethod -Method PUT -Headers $context.Headers `
        -Body ([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject @($record) -Depth 3 -Compress))) `
        -Uri "$($context.BaseUri)/api/x_autps_active_dir/domain/$DomainId/entraidgroup/insertMultiple"
    $result = if ($null -ne $answer) { $answer.PSObject.Properties['result']?.Value }
    $entry = if ($null -ne $result) { @($result.PSObject.Properties['results']?.Value)[0] }
    $status = if ($null -ne $entry) { $entry.PSObject.Properties['status']?.Value }
    if ($status -notin 'inserted', 'updated') {
        $reason = if ($null -ne $entry) { $entry.PSObject.Properties['message']?.Value ?? $entry.PSObject.Properties['error']?.Value }
        throw "Entra ID group '$name' was created ($($created.Id)), but ServiceNow did not record it ($status$(if ($reason) { ": $reason" })). Do not run the job again: it would fail on the name."
    }
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
