#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks';                   RequiredVersion = '2.7.0'  }
#Requires -Modules @{ ModuleName = 'Microsoft.Graph.Authentication'; RequiredVersion = '2.39.0' }
#Requires -Modules @{ ModuleName = 'ExchangeOnlineManagement';       RequiredVersion = '3.10.1' }

<#
.SYNOPSIS
    Sets a user's permission on a folder of an Exchange Online mailbox, from the ServiceNow command queue.
.DESCRIPTION
    Built on Update-EntraUserHideMailbox, the reference for Exchange Online runbooks. The
    app registration needs Exchange.ManageAsApp and an Exchange role that may change
    mailbox folder permissions, as well as what Connect-RmaExchange needs from Graph (D20).

    userToGrant gets the role on mailboxName's folder of the given type, such as its
    calendar. 'default' is the entry for everyone in the organization.
      - A grantee without an entry gets one added. 1.0 only changed an existing entry,
        which failed for anyone but Default.
      - One that already has exactly the role completes the job unchanged.
      - The role is checked against the roles Exchange has before anything is asked.
      - 1.0 also put the mailbox on Litigation Hold for seven years. That has nothing to do
        with folder permissions and is not done now.
      - A mailbox Exchange Online does not know yet is retried (D18).
.NOTES
    Payload (the field names of 1.0):
      mailboxName           the mailbox, as an object id, user principal name or address
      folderType            the folder, by type: Calendar, Contacts, Tasks, Inbox, ...
      permissionRoleToSet   Reviewer, Editor, AvailabilityOnly, LimitedDetails, ...
      userToGrant           who gets it: 'default', or an object id, user principal name or address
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

# Graph first: Connect-RmaExchange reads the organization from it.
Connect-RmaGraph -Context $context -TenantId $TenantId -ApplicationId $ApplicationId
Connect-RmaExchange -Context $context -TenantId $TenantId -ApplicationId $ApplicationId

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Set-ExchangeOnlineFolderPermission' -Body {
    param($job, $p)

    # Every field is read through PSObject: under StrictMode a missing field would otherwise
    # throw a property-not-found that names no ServiceNow field. A missing field is empty.
    $payload = $p
    $field = {
        param([string] $Name)
        $value = "$($payload.PSObject.Properties[$Name]?.Value)".Trim()
        if ($value -match '[\x00-\x1F]') {
            throw "Payload field '$Name' contains control characters. Correct the ServiceNow record."
        }
        $value
    }
    # An identity is an Entra object id, a user principal name or an e-mail address.
    $checkIdentity = {
        param([string] $Value, [string] $Name)
        if ($Value -notmatch '^([0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}|[A-Za-z0-9._!#^~''+-]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+)$') {
            throw "Payload field '$Name' is empty or is neither an object id nor an address. Correct the ServiceNow record."
        }
        $Value
    }
    # Exchange raises its own exception types, which are matched by name and message: a
    # typed catch needs the ExchangeOnlineManagement assembly loaded to resolve.
    $isNotFound = {
        param($ErrorRecord)
        "$($ErrorRecord.Exception.GetType().Name) $($ErrorRecord.FullyQualifiedErrorId) $($ErrorRecord.Exception.Message)" -match
        'ManagementObjectNotFound|couldn''t be found|could not be found|UserNotFoundInPermissionEntry|no existing permission entry'
    }
    # A mailbox made moments ago can take a while to appear in Exchange Online (D18).
    $findMailbox = {
        param([string] $Identity, [string] $Name)
        try {
            Get-EXOMailbox -Identity $Identity -Properties 'ExternalDirectoryObjectId' -ErrorAction Stop
        } catch {
            if (-not (& $isNotFound $_)) { throw }
            Request-RmaJobRetry -Reason "No Exchange Online mailbox for '$Identity' ($Name). Correct the ServiceNow record."
        }
    }

    # The roles Exchange has for a folder, by the names Set-MailboxFolderPermission takes.
    $roles = @('None', 'Owner', 'PublishingEditor', 'Editor', 'PublishingAuthor', 'Author', 'NonEditingAuthor',
        'Reviewer', 'Contributor', 'AvailabilityOnly', 'LimitedDetails')
    $role = $roles | Where-Object { $_ -eq (& $field 'permissionRoleToSet') } | Select-Object -First 1
    if (-not $role) {
        throw "Payload field 'permissionRoleToSet' must be one of $($roles -join ', '). Correct the ServiceNow record."
    }
    $folderType = & $field 'folderType'
    if ($folderType -notmatch '^[A-Za-z]+$') {
        throw "Payload field 'folderType' is not a folder type such as Calendar. Correct the ServiceNow record."
    }

    # Sets the role for one grantee on the mailbox's folder of that type. The folder is
    # found by its type, because its name is in the mailbox's language. A grantee who has
    # no entry yet gets one added; 1.0 only ever changed an entry, which fails for them.
    $setFolderRole = {
        param($Mailbox, [string] $Grantee, [string] $QueueSysId)
        $address = "$($Mailbox.PrimarySmtpAddress)"
        $folder = @(Get-EXOMailboxFolderStatistics -Identity $address -ErrorAction Stop |
            Where-Object { "$($_.FolderType)" -eq $folderType }) | Select-Object -First 1
        if (-not $folder) {
            throw "Mailbox '$address' has no folder of type '$folderType'. Correct the ServiceNow record."
        }
        $folderIdentity = "$address`:$("$($folder.FolderPath)".Replace('/', '\'))"

        try {
            $entry = Get-MailboxFolderPermission -Identity $folderIdentity -User $Grantee -ErrorAction Stop
        } catch {
            if (-not (& $isNotFound $_)) { throw }
            $entry = $null
        }

        $fields = @{
            mailbox = $address; folderType = $folderType; grantee = $Grantee; role = $role
            from = if ($entry) { @($entry.AccessRights) -join ',' } else { '' }; queueSysId = $QueueSysId
        }
        if ($entry -and @($entry.AccessRights).Count -eq 1 -and "$(@($entry.AccessRights)[0])" -eq $role) {
            Write-RmaLog -Level Information -Message 'Folder permission already set; nothing to do' -Data $fields
        } elseif ($entry) {
            Set-MailboxFolderPermission -Identity $folderIdentity -User $Grantee -AccessRights $role -ErrorAction Stop | Out-Null
            Write-RmaLog -Level Information -Message 'Folder permission changed' -Data $fields
        } else {
            Add-MailboxFolderPermission -Identity $folderIdentity -User $Grantee -AccessRights $role -ErrorAction Stop | Out-Null
            Write-RmaLog -Level Information -Message 'Folder permission added' -Data $fields
        }
    }

    $mailboxIdentity = & $checkIdentity (& $field 'mailboxName') 'mailboxName'
    $granteeIdentity = & $field 'userToGrant'
    $isDefault = $granteeIdentity -eq 'default'
    if (-not $isDefault) { $granteeIdentity = & $checkIdentity $granteeIdentity 'userToGrant' }

    $mailbox = & $findMailbox $mailboxIdentity 'mailboxName'
    if ($isDefault) {
        $grantee = 'Default'
    } else {
        try {
            $grantee = "$((Get-EXORecipient -Identity $granteeIdentity -ErrorAction Stop).PrimarySmtpAddress)"
        } catch {
            if (-not (& $isNotFound $_)) { throw }
            throw "No Exchange Online recipient for '$granteeIdentity' (userToGrant). Correct the ServiceNow record."
        }
    }
    & $setFolderRole $mailbox $grantee $job.sys_id
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
