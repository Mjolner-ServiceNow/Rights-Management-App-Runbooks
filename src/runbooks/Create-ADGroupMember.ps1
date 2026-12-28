#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks'; RequiredVersion = '2.6.0' }
#Requires -Modules ActiveDirectory

<#
.SYNOPSIS
    Adds an Active Directory user to a group, from the ServiceNow command queue.
.DESCRIPTION
    Built on Unlock-ADUser, the reference for Active Directory runbooks. The service
    account needs the Groups scope of scripts/Grant-RmaAdDelegation.ps1 on the group's OU.

    Adding is idempotent: a user who is already a member is not added again, and the job
    completes. 1.0 called Add-ADGroupMember regardless. A group or user that does not
    exist fails the job with its name. 1.0 read both with SilentlyContinue and then failed
    on a null identity.

    A time to live, if given, makes the membership expire. It needs the Privileged Access
    Management feature in the forest, as in 1.0.

    The membership is written back through /adgroupmember/insertMultiple, which matches
    the ServiceNow membership record on the group and the user. A write-back that fails
    fails the job; the user is in the group, and running the job again is safe.
.PARAMETER DomainController
    Host name or IP address of a domain controller for the domain.
.PARAMETER AdUserName
    The AD service account the runbook acts as.
.PARAMETER AdSecretName
    The Key Vault secret holding that account's password.
.NOTES
    Payload (the field names of 1.0):
      group   the group, as any identity Get-ADGroup accepts
      user    the user, as any identity Get-ADUser accepts
      ttl     optional; the time to live, as a .NET TimeSpan ('d.hh:mm:ss'), as 1.0 passed it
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

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Create-ADGroupMember' -Body {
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

    $groupIdentity = & $required 'group'
    $userIdentity = & $required 'user'
    $ttlText = & $optional 'ttl'
    $ttl = $null
    if ($ttlText) {
        $parsed = [timespan]::Zero
        if (-not [timespan]::TryParse($ttlText, [Globalization.CultureInfo]::InvariantCulture, [ref] $parsed) -or $parsed -le [timespan]::Zero) {
            throw "Payload field 'ttl' is not a positive time span ('d.hh:mm:ss'). Correct the ServiceNow record."
        }
        $ttl = $parsed
    }

    try {
        $group = Get-ADGroup -Identity $groupIdentity @server
    } catch {
        if (-not (& $isNotFound $_)) { throw }
        throw "No Active Directory group '$groupIdentity' on $($server.Server). Correct the ServiceNow record."
    }
    try {
        $user = Get-ADUser -Identity $userIdentity -Properties MemberOf @server
    } catch {
        if (-not (& $isNotFound $_)) { throw }
        throw "No Active Directory user '$userIdentity' on $($server.Server). Correct the ServiceNow record."
    }

    $fields = @{ group = $group.SamAccountName; user = $user.SamAccountName; ttl = "$ttl"; queueSysId = $job.sys_id }
    # memberOf holds the direct memberships, as distinguished names; not the primary group.
    if (@($user.PSObject.Properties['MemberOf']?.Value) -contains $group.DistinguishedName) {
        Write-RmaLog -Level Information -Message 'AD user is already a member of the group; nothing to add' -Data $fields
    } else {
        $add = @{ Identity = $group.ObjectGUID; Members = $user.ObjectGUID }
        if ($null -ne $ttl) { $add['MemberTimeToLive'] = $ttl }
        Add-ADGroupMember @add @server
        Write-RmaLog -Level Information -Message 'AD user added to group' -Data $fields
    }

    $record = [ordered]@{
        domain      = $DomainId
        groupguid   = "$($group.ObjectGUID)"
        name        = "$($user.Name)"
        objectclass = "$($user.ObjectClass)"
        objectguid  = "$($user.ObjectGUID)"
    }
    & $writeBack 'adgroupmember' $record `
        "'$($user.SamAccountName)' is a member of AD group '$($group.SamAccountName)', but ServiceNow did not record it. Running the job again is safe"
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
