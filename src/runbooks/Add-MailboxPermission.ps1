#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks';                   RequiredVersion = '2.7.0'  }
#Requires -Modules @{ ModuleName = 'Microsoft.Graph.Authentication'; RequiredVersion = '2.39.0' }
#Requires -Modules @{ ModuleName = 'ExchangeOnlineManagement';       RequiredVersion = '3.10.1' }

<#
.SYNOPSIS
    Gives a user Full Access to another user's Exchange Online mailbox, from the ServiceNow command queue.
.DESCRIPTION
    Built on Update-EntraUserHideMailbox, the reference for Exchange Online runbooks. The
    app registration needs Exchange.ManageAsApp and an Exchange role that may change
    mailbox permissions, as well as what Connect-RmaExchange needs from Graph (D20).

    usertogrant gets Full Access to mailboxuser's mailbox. 1.0 had the two the other way
    round, and before that turned the mailbox in mailboxName into a shared mailbox; neither
    is done now. mailboxName is read only when mailboxuser is empty, as the mailbox.

    Granting is idempotent: a user who already has Full Access is logged and the job
    completes. A mailbox Exchange Online does not know yet is retried (D18); a grantee it
    does not know fails the job.
.NOTES
    Payload (the field names of 1.0):
      mailboxuser   the mailbox, as an object id, user principal name or address
      mailboxName   the mailbox, when mailboxuser is empty
      usertogrant   who gets Full Access, the same way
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

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Add-MailboxPermission' -Body {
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

    $mailboxIdentity = & $field 'mailboxuser'
    if (-not $mailboxIdentity) { $mailboxIdentity = & $field 'mailboxName' }
    $mailboxIdentity = & $checkIdentity $mailboxIdentity 'mailboxuser'
    $granteeIdentity = & $checkIdentity (& $field 'usertogrant') 'usertogrant'

    $mailbox = & $findMailbox $mailboxIdentity 'mailboxuser'
    try {
        $grantee = Get-EXORecipient -Identity $granteeIdentity -ErrorAction Stop
    } catch {
        if (-not (& $isNotFound $_)) { throw }
        throw "No Exchange Online recipient for '$granteeIdentity' (usertogrant). Correct the ServiceNow record."
    }
    $address = "$($mailbox.PrimarySmtpAddress)"
    $granteeAddress = "$($grantee.PrimarySmtpAddress)"
    if ($address -eq $granteeAddress) {
        throw "usertogrant and mailboxuser are the same mailbox ($address). Correct the ServiceNow record."
    }

    $fields = @{ mailbox = $address; grantee = $granteeAddress; queueSysId = $job.sys_id }
    $existing = @(Get-EXOMailboxPermission -Identity $address -User $granteeAddress -ErrorAction SilentlyContinue |
        Where-Object { @($_.AccessRights) -contains 'FullAccess' -and -not $_.Deny })
    if ($existing.Count -gt 0) {
        Write-RmaLog -Level Information -Message 'User already has Full Access to the mailbox; nothing to do' -Data $fields
        return
    }

    Add-MailboxPermission -Identity $address -User $granteeAddress -AccessRights FullAccess -InheritanceType All -ErrorAction Stop | Out-Null
    Write-RmaLog -Level Information -Message 'Full Access to the mailbox granted' -Data $fields
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
