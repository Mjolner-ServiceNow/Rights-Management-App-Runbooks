#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks'; RequiredVersion = '2.7.0' }
#Requires -Modules ActiveDirectory

<#
.SYNOPSIS
    Updates an Active Directory group from the ServiceNow command queue.
.DESCRIPTION
    Built on Unlock-ADUser, the reference for Active Directory runbooks. The service
    account needs the Groups scope of scripts/Grant-RmaAdDelegation.ps1.

    Only the fields in the payload help below are changed. 1.0 copied every other payload
    field onto the group object; those are ignored now, and their names are logged.
      - The description and the notes are set when present and cleared when present and
        empty. 1.0 set the notes only when they were not empty.
      - The manager (managedBy) is set when given and never cleared, as in 1.0.
      - The scope and category are changed only when they differ, and not at all for a
        built-in group, as in 1.0. AD does not convert between Global and DomainLocal
        directly, so that change goes through Universal; 1.0 tried it in one step, which
        AD refuses. A conversion AD does not allow for this group's members fails with
        the directory's own reason.

    The group is written back to ServiceNow through /adgroup/insertMultiple, as
    Import-ADGroups writes it, with the ServiceNow record's sys_id. 1.0 also imported every
    member of a synced group again after each update; nothing here changes members, so
    that is left to Import-ADGroupMembers. A write-back that fails fails the job; the
    change is in AD, and running the job again is safe.
.PARAMETER DomainController
    Host name or IP address of a domain controller for the domain.
.PARAMETER AdUserName
    The AD service account the runbook acts as.
.PARAMETER AdSecretName
    The Key Vault secret holding that account's password.
.NOTES
    Payload (the field names of 1.0):
      group           required; the group, as any identity Get-ADGroup accepts
      description     set, cleared when empty
      notes           the info attribute; set, cleared when empty
      managedby       set when given; any identity Set-ADGroup accepts for -ManagedBy
      groupscope      DomainLocal, Global or Universal (or 0, 1, 2)
      groupcategory   Security or Distribution (or 1, 0)
      groupsysid      the ServiceNow group record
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

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Update-ADGroup' -Body {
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

    $identity = & $required 'group'
    $scope = switch -Regex (& $optional 'groupscope') {
        '^$' { $null }
        '^(?i:domainlocal|0)$' { 'DomainLocal' }
        '^(?i:global|1)$' { 'Global' }
        '^(?i:universal|2)$' { 'Universal' }
        default { throw "Payload field 'groupscope' must be DomainLocal, Global or Universal. Correct the ServiceNow record." }
    }
    $category = switch -Regex (& $optional 'groupcategory') {
        '^$' { $null }
        '^(?i:security|1)$' { 'Security' }
        '^(?i:distribution|0)$' { 'Distribution' }
        default { throw "Payload field 'groupcategory' must be Security or Distribution. Correct the ServiceNow record." }
    }

    try {
        $group = Get-ADGroup -Identity $identity -Properties groupType @server
    } catch {
        if (-not (& $isNotFound $_)) { throw }
        throw "No Active Directory group '$identity' on $($server.Server). Correct the ServiceNow record."
    }
    # groupType bit 0x1: a group the system created, whose scope and category are fixed.
    $builtin = ([int] "$($group.PSObject.Properties['groupType']?.Value)" -band 0x1) -ne 0

    $replace = @{}
    $clear = [System.Collections.Generic.List[string]]::new()
    foreach ($key in @{ description = 'description'; notes = 'info' }.GetEnumerator()) {
        if (-not (& $has $key.Key)) { continue }
        $value = & $optional $key.Key
        if ($value) { $replace[$key.Value] = $value } else { $clear.Add($key.Value) }
    }
    $change = @{ Identity = $group.ObjectGUID }
    if ($replace.Count -gt 0) { $change['Replace'] = $replace }
    if ($clear.Count -gt 0) { $change['Clear'] = $clear.ToArray() }
    $managedBy = & $optional 'managedby'
    if ($managedBy) { $change['ManagedBy'] = $managedBy }

    $currentScope = "$($group.GroupScope)"
    $currentCategory = "$($group.GroupCategory)"
    $scopeChange = $null -ne $scope -and $scope -ne $currentScope
    $categoryChange = $null -ne $category -and $category -ne $currentCategory
    if ($builtin -and ($scopeChange -or $categoryChange)) {
        throw "AD group '$($group.SamAccountName)' is a built-in group; its scope and category cannot be changed. Correct the ServiceNow record."
    }

    $ignored = @($p.PSObject.Properties.Name | Where-Object {
            $_ -notin 'group', 'groupsysid', 'action', 'description', 'notes', 'managedby', 'groupscope', 'groupcategory'
        })
    $fields = @{
        group = $group.SamAccountName; objectGuid = "$($group.ObjectGUID)"; queueSysId = $job.sys_id
        replaced = @($replace.Keys) -join ','; cleared = $clear -join ','; managedBy = [bool] $managedBy
        scope = if ($scopeChange) { "$currentScope>$scope" } else { '' }
        category = if ($categoryChange) { "$currentCategory>$category" } else { '' }
        ignored = $ignored -join ','
    }

    if ($change.Count -gt 1) { Set-ADGroup @change @server }
    if ($scopeChange) {
        # AD converts Global and DomainLocal into each other only through Universal.
        if ($currentScope -ne 'Universal' -and $scope -ne 'Universal') {
            Set-ADGroup -Identity $group.ObjectGUID -GroupScope Universal @server
        }
        Set-ADGroup -Identity $group.ObjectGUID -GroupScope $scope @server
    }
    if ($categoryChange) { Set-ADGroup -Identity $group.ObjectGUID -GroupCategory $category @server }
    $message = if ($change.Count -gt 1 -or $scopeChange -or $categoryChange) { 'AD group updated' } else { 'AD group update asked for no change' }
    Write-RmaLog -Level Information -Message $message -Data $fields

    # Write the group back, as Import-ADGroups writes groups.
    $updated = Get-ADGroup -Identity $group.ObjectGUID -Properties Description, ManagedBy @server
    $record = [ordered]@{
        description       = $updated.PSObject.Properties['Description']?.Value
        distinguishedname = $updated.DistinguishedName
        domain            = $DomainId
        groupcategory     = "$($updated.GroupCategory)"
        groupscope        = "$($updated.GroupScope)"
        managedby         = $updated.PSObject.Properties['ManagedBy']?.Value
        name              = $updated.Name
        objectclass       = $updated.ObjectClass
        objectguid        = "$($updated.ObjectGUID)"
        path              = $updated.DistinguishedName
    }
    foreach ($key in @($record.Keys)) { if ($null -eq $record[$key]) { $record[$key] = '' } }
    $groupSysId = & $optional 'groupsysid'
    if ($groupSysId) { $record['sysid'] = $groupSysId }
    & $writeBack 'adgroup' $record `
        "AD group '$($group.SamAccountName)' was updated, but ServiceNow did not record it. Running the job again is safe"
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
