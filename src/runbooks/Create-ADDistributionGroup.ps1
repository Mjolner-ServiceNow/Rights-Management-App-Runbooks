#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks';                   RequiredVersion = '2.6.0'  }
#Requires -Modules @{ ModuleName = 'Microsoft.Graph.Authentication'; RequiredVersion = '2.39.0' }
#Requires -Modules @{ ModuleName = 'ExchangeOnlineManagement';       RequiredVersion = '3.10.1' }

<#
.SYNOPSIS
    Creates an Exchange Online distribution group from the ServiceNow command queue.
.DESCRIPTION
    Built on Update-EntraUserHideMailbox, the reference for Exchange Online runbooks. The
    name is 1.0's: despite the AD in it, the group is made in Exchange Online with
    New-DistributionGroup, as in 1.0. The app registration needs Exchange.ManageAsApp and
    an Exchange role that may create distribution groups, as well as what Connect-RmaExchange
    needs from Graph (D20).

    Everything the payload must get right is checked before Exchange is asked anything.
      - A recipient of the same name fails the job. 1.0 left that to New-DistributionGroup,
        whose error does not say which recipient has the name.
      - The members are a list or a string separated by commas or semicolons, each an
        e-mail address or user principal name. One Exchange cannot resolve fails the whole
        create, so no group is left without some of its members.
      - The owners (managedby), if given, are set in the same call.
    Nothing is written back, as in 1.0: the group is synchronised to Entra ID, and
    Import-EntraGroups brings it in from there.
.NOTES
    Payload (the field names of 1.0):
      distributionName   required; the group's name, at most 64 characters
      members            optional; addresses, as a list or separated by ',' or ';'
      managedby          optional; owners, the same way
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

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Create-ADDistributionGroup' -Body {
    param($job, $p)

    # Read through PSObject: under StrictMode a missing field would otherwise throw a
    # property-not-found that says nothing about the payload.
    $name = "$($p.PSObject.Properties['distributionName']?.Value)".Trim()
    if (-not $name -or $name.Length -gt 64 -or $name -match '[\x00-\x1F]') {
        throw "Payload field 'distributionName' is empty, longer than 64 characters or contains control characters. Correct the ServiceNow record."
    }
    # A list, or one string separated by commas or semicolons, as ServiceNow may send either.
    $addresses = {
        param([string] $Field)
        $value = $p.PSObject.Properties[$Field]?.Value
        $items = @(@($value) | ForEach-Object { "$_" -split '[,;]' } | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -Unique)
        foreach ($item in $items) {
            if ($item -notmatch '^[^@\s''"]+@[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$') {
                throw "Payload field '$Field' holds '$item', which is not an e-mail address or user principal name. Correct the ServiceNow record."
            }
        }
        , $items
    }
    $members = & $addresses 'members'
    $owners = & $addresses 'managedby'

    # OPATH escapes a single quote by doubling it.
    $existing = @(Get-Recipient -Filter "Name -eq '$($name -replace "'", "''")'" -ErrorAction Stop)
    if ($existing.Count -gt 0) {
        throw "An Exchange Online recipient named '$name' already exists ($($existing[0].PrimarySmtpAddress)). Correct the ServiceNow record."
    }

    $newGroup = @{ Name = $name; Type = 'Distribution'; ErrorAction = 'Stop' }
    if ($members.Count -gt 0) { $newGroup['Members'] = $members }
    if ($owners.Count -gt 0) { $newGroup['ManagedBy'] = $owners }
    $created = New-DistributionGroup @newGroup

    $fields = @{
        group = $name; address = "$($created.PrimarySmtpAddress)"; members = $members.Count; owners = $owners.Count
        queueSysId = $job.sys_id
    }
    Write-RmaLog -Level Information -Message 'Exchange distribution group created' -Data $fields
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
