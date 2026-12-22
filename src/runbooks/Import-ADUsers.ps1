#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks'; RequiredVersion = '2.6.0' }
#Requires -Modules ActiveDirectory

<#
.SYNOPSIS
    Imports the Active Directory users created or changed in the last day into ServiceNow
    from the ServiceNow command queue.
.DESCRIPTION
    Built on Initial-Import-ADUsers, the full import, which it follows field for field, and
    on Import-EntraUsers, the hourly import for Entra ID. The service account needs read
    access to the users only; no delegation scope is needed.

    Migrated from 1.0, which meant to import the users created since the start of the
    previous day but read whenCreated without asking Get-ADUser for it, so the filter never
    matched and nothing was imported. It also called the AD user cleanup afterwards, which
    would have removed every user not created that day. The ServiceNow application sends
    this command every hour. One job is one incremental import:
      - The users whose whenChanged is within the last ChangedWithinHours hours, 24 by
        default, so a run that is missed or fails is caught up by the next. whenChanged
        is set when a user is created as well, so new users come with it. Unlike
        Import-EntraUsers, which can only ask Graph for new users, a change to an existing
        user is imported too.
      - whenChanged is kept by each domain controller for itself, so the job asks the
        same DomainController every time; another one may hold a slightly different time.
        A change that touches only lastLogon does not move whenChanged, so the last logon
        of a user is brought up to date by the weekly full import.
      - The domain's sync state is set to 'updating', and back to 'ready' with the domain
        and forest modes and whether PAM is enabled when the import ends, also when it
        fails, as Initial-Import-ADUsers does.
      - Every changed user is read first, then written in batches of ImportBatchSize to
        /aduser/insertMultiple, which upserts on objectguid.
      - A batch the endpoint refuses fails the job at once, after Invoke-RmaRestMethod's
        retries. A user the endpoint reports as failed is logged, the import continues,
        and the job fails at the end.
      - No cleanup. A cleanup after writing only the changed users would mark every other
        user Obsolete. Cleanup belongs to Initial-Import-ADUsers, which runs weekly; it
        also finds the users deleted from the directory, which this import cannot see.
      - No user changed in the window is a normal outcome: the job completes.

    The fields are those Initial-Import-ADUsers sends, extension attributes included, so a
    user reads the same whichever import wrote it last. Every value that is empty in AD is
    sent as an empty string, never as null, for the same reason (#186).
.PARAMETER DomainController
    Host name or IP address of a domain controller for the domain. Always the same one:
    see whenChanged above.
.PARAMETER AdUserName
    The AD service account the runbook acts as.
.PARAMETER AdSecretName
    The Key Vault secret holding that account's password.
.PARAMETER ChangedWithinHours
    How far back a user's last change counts. The default overlaps the hourly cadence, so
    the users of a missed run are imported by a later one; writing a user twice updates
    the same record.
.PARAMETER ImportBatchSize
    Users per /aduser/insertMultiple request. The endpoint's own limit is not yet known
    (#106); a request must finish within Invoke-RmaRestMethod's 60-second timeout.
.NOTES
    Payload: none besides action. The job imports the domain's changed users.
#>

[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'ChangedWithinHours',
    Justification = 'Used inside the Invoke-RmaQueueLoop body. PSScriptAnalyzer does not resolve variable use across a scriptblock closure.')]
[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', 'ImportBatchSize',
    Justification = 'Used inside the Invoke-RmaQueueLoop body. PSScriptAnalyzer does not resolve variable use across a scriptblock closure.')]
[CmdletBinding()]
param(
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{32}$')]  [string] $DomainId,
    [Parameter(Mandatory)][ValidatePattern('^[a-z0-9-]{2,40}$')][string] $Instance,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()]            [string] $VaultName,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-fA-F-]{36}$')][string] $ManagedIdentityClientId,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()]            [string] $ServiceNowUserName,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()]            [string] $DomainController,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()]            [string] $AdUserName,
    [ValidateNotNullOrEmpty()]                                  [string] $AdSecretName = 'ad-service-account-password',
    [ValidateRange(1, 8760)]                                    [int]    $ChangedWithinHours = 24,
    [ValidateRange(1, 1000)]                                    [int]    $ImportBatchSize = 200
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

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Import-ADUsers' -Body {
    # The payload carries nothing but the action, which the loop has already checked.
    param($job)

    $domainUri = "$($context.BaseUri)/api/x_autps_active_dir/domain/$DomainId"
    $properties = @(
        'AccountExpirationDate', 'AccountLockoutTime', 'CannotChangePassword', 'City', 'Company', 'Country',
        'Department', 'Description', 'DisplayName', 'EmployeeID', 'EmployeeNumber', 'EmployeeType', 'lastLogon',
        'LockedOut', 'mail', 'MobilePhone', 'Office', 'OfficePhone', 'PasswordExpired', 'PasswordNeverExpires',
        'PostalCode', 'PreferredLanguage', 'StreetAddress', 'Title'
    )

    # ServiceNow Date/Time: UTC, 'yyyy-MM-dd HH:mm:ss'. ISO 8601 would be stored as midnight.
    $glide = {
        param($date)
        if ($null -eq $date) { return $null }
        ([datetime] $date).ToUniversalTime().ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
    }
    # lastLogon is a FILETIME: 0 for never, and the largest value for never as well.
    $maxFileTime = [datetime]::MaxValue.ToFileTimeUtc()
    $fromFileTime = {
        param($fileTime)
        if ($null -eq $fileTime -or $fileTime -le 0 -or $fileTime -gt $maxFileTime) { return $null }
        & $glide ([datetime]::FromFileTimeUtc($fileTime))
    }

    # whenChanged as LDAP generalized time, in UTC. A string filter would have to reach a
    # variable of this scriptblock, which the AD cmdlets resolve in their own scope.
    $sinceTime = [datetime]::UtcNow.AddHours(-$ChangedWithinHours)
    $since = $sinceTime.ToString('yyyy-MM-dd HH:mm:ss', [Globalization.CultureInfo]::InvariantCulture)
    $ldapFilter = '(whenChanged>={0})' -f $sinceTime.ToString('yyyyMMddHHmmss.0Z', [Globalization.CultureInfo]::InvariantCulture)
    Invoke-RmaRestMethod -Method PATCH -Headers $context.Headers -Uri "$domainUri/syncstate/updating" | Out-Null

    $read = 0; $inserted = 0; $updated = 0; $failed = 0; $batches = 0
    $domainFields = $null
    try {
        $domain = Get-ADDomain @server
        $forest = Get-ADForest @server
        $pam = Get-ADOptionalFeature -Filter "Name -like 'Privileged*'" @server
        $domainFields = [ordered]@{
            domain_mode = "$($domain.DomainMode)"
            name        = $domain.Name
            forest_mode = "$($forest.ForestMode)"
            forest_name = $forest.Name
            pam_enabled = [bool] @($pam | Where-Object { @($_.PSObject.Properties['EnabledScopes']?.Value).Count -gt 0 }).Count
        }

        # Only the extension attributes this forest's schema has. See the help.
        $schema = (Get-ADRootDSE @server).schemaNamingContext
        $extensions = @(Get-ADObject -SearchBase $schema -LDAPFilter '(lDAPDisplayName=extensionAttribute*)' `
                -Properties lDAPDisplayName @server |
            ForEach-Object { $_.lDAPDisplayName } |
            Where-Object { $_ -match '^extensionAttribute([1-9]|1[0-5])$' } |
            Sort-Object { [int] ($_ -replace '\D') })
        Write-RmaLog -Level Information -Message 'Extension attributes in the schema' -Data @{ count = $extensions.Count }

        # Read everything first, as compact records, so the enumeration is not held open
        # while ServiceNow is written to. See the help.
        $records = [System.Collections.Generic.List[object]]::new()
        Get-ADUser -LDAPFilter $ldapFilter -Properties ($properties + $extensions) @server | ForEach-Object {
            $record = [ordered]@{
                accountexpirationdate = & $glide $_.AccountExpirationDate
                accountlockouttime    = & $glide $_.AccountLockoutTime
                cannotchangepassword  = $_.CannotChangePassword
                city                  = $_.City
                company               = $_.Company
                country               = $_.Country
                department            = $_.Department
                description           = $_.Description
                distinguishedname     = $_.DistinguishedName
                domain                = $DomainId
                emailaddress          = $_.mail
                employeeid            = $_.EmployeeID
                employeenumber        = $_.EmployeeNumber
                employeetype          = $_.EmployeeType
                enabled               = $_.Enabled
                givenname             = $_.GivenName
                lastlogon             = & $fromFileTime $_.lastLogon
                lockedout             = $_.LockedOut
                mobilephone           = $_.MobilePhone
                name                  = [string]::IsNullOrWhiteSpace($_.DisplayName) ? $_.Name : $_.DisplayName
                objectclass           = $_.ObjectClass
                objectguid            = "$($_.ObjectGUID)"
                office                = $_.Office
                officephone           = $_.OfficePhone
                passwordexpired       = $_.PasswordExpired
                passwordneverexpires  = $_.PasswordNeverExpires
                postalcode            = $_.PostalCode
                preferredlanguage     = $_.PreferredLanguage
                samaccountname        = $_.SamAccountName
                streetaddress         = $_.StreetAddress
                surname               = $_.Surname
                title                 = $_.Title
                userprincipalname     = $_.UserPrincipalName
            }
            foreach ($name in $extensions) { $record[$name.ToLowerInvariant()] = $_.$name }
            # An empty string clears the field in ServiceNow; null would leave it as it was.
            foreach ($key in @($record.Keys)) { if ($null -eq $record[$key]) { $record[$key] = '' } }
            $records.Add($record)
        }
        $read = $records.Count
        Write-RmaLog -Level Information -Message 'Changed AD users read' -Data @{ users = $read; changedSince = $since; queueSysId = $job.sys_id }

        for ($offset = 0; $offset -lt $read; $offset += $ImportBatchSize) {
            $batch = $records.GetRange($offset, [math]::Min($ImportBatchSize, $read - $offset))
            $body = [Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $batch.ToArray() -Depth 3 -Compress))

            # PUT is safe to retry: the endpoint upserts on objectguid.
            $answer = Invoke-RmaRestMethod -Method PUT -Headers $context.Headers -Body $body `
                -Uri "$domainUri/aduser/insertMultiple"
            $batches++

            $result = if ($null -ne $answer) { $answer.PSObject.Properties['result']?.Value }
            $counted = if ($null -ne $result) { $result.PSObject.Properties['inserted']?.Value }
            if ($null -eq $counted) {
                throw "/aduser/insertMultiple answered without result.inserted for the batch at user $offset. " +
                'The endpoint has changed; check it against #106.'
            }
            $inserted += [int] $counted
            $updated += [int] $result.PSObject.Properties['updated']?.Value

            # A user the endpoint does not report as written counts as failed, whether it
            # is listed as failed or missing from the answer.
            $entries = @($result.PSObject.Properties['results']?.Value | Where-Object { $null -ne $_ })
            $notWritten = @($entries | Where-Object { $_.PSObject.Properties['status']?.Value -notin 'inserted', 'updated' })
            $batchFailed = $batch.Count - ($entries.Count - $notWritten.Count)
            if ($batchFailed -gt 0) {
                $failed += $batchFailed
                foreach ($entry in $notWritten) {
                    $index = $entry.PSObject.Properties['index']?.Value
                    $user = if ($index -is [ValueType] -and $index -ge 0 -and $index -lt $batch.Count) { $batch[[int] $index] } else { @{} }
                    Write-RmaLog -Level Warning -Message 'ServiceNow did not write an AD user' -Data @{
                        samAccountName = $user['samaccountname']; objectGuid = $user['objectguid']
                        status         = $entry.PSObject.Properties['status']?.Value
                        error          = $entry.PSObject.Properties['error']?.Value ?? $entry.PSObject.Properties['message']?.Value
                    }
                }
                if ($notWritten.Count -lt $batchFailed) {
                    Write-RmaLog -Level Warning -Message 'ServiceNow answered for fewer AD users than were sent' -Data @{
                        sent = $batch.Count; answered = $entries.Count; firstUser = $offset
                    }
                }
            }

            if ($batches % 25 -eq 0) {
                Write-RmaLog -Level Information -Message 'AD user import in progress' -Data @{
                    sent = $offset + $batch.Count; users = $read; failed = $failed
                }
            }
        }
    } finally {
        # Back to 'ready' even after a failure, so the domain is not shown as updating for
        # ever. A failure here is logged, not thrown, so it cannot hide the import's own.
        try {
            $ready = [ordered]@{ sync_state = 'ready' }
            if ($null -ne $domainFields) {
                foreach ($key in $domainFields.Keys) { $ready[$key] = $domainFields[$key] }
            }
            Invoke-RmaRestMethod -Method PATCH -Headers $context.Headers -Uri $domainUri `
                -Body ([Text.Encoding]::UTF8.GetBytes((ConvertTo-Json -InputObject $ready -Compress))) | Out-Null
        } catch {
            Write-RmaLog -Level Error -Message 'Could not set the domain sync state back to ready' -Data @{ error = $_.Exception.Message }
        }
    }

    $fields = @{
        users = $read; inserted = $inserted; updated = $updated; failed = $failed; batches = $batches
        changedSince = $since; queueSysId = $job.sys_id
    }
    if ($failed -gt 0) {
        Write-RmaLog -Level Error -Message 'AD user import incomplete' -Data $fields
        throw "$failed of $read changed AD user(s) were not written to ServiceNow."
    }
    Write-RmaLog -Level Information -Message 'Changed AD users imported' -Data $fields
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) {
    throw "$($summary.Failed) of $($summary.Processed) job(s) failed. Individual reasons are on the ServiceNow records."
}
