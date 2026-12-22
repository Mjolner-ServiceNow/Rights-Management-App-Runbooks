#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The runbook requires the ActiveDirectory module, which CI does not have, so its body is
# taken from the AST (tests/Helpers/RunbookBody.ps1) and run against stand-ins for the AD
# cmdlets it calls. ServiceNow is a mock of Invoke-RmaRestMethod that answers as
# /aduser/insertMultiple did on the test instance (#106).

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Import-ADUsers.ps1'
    $script:Body = Get-RunbookBody -Path $path
    $script:Command = Get-RunbookCommand -Path $path

    function global:Get-ADUser {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stand-in for a cmdlet this runner does not have installed. The parameters exist so the mock can bind them.')]
        param($Filter, $LDAPFilter, $Properties, $Server, [pscredential] $Credential)
    }
    function global:Get-ADDomain {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stand-in for a cmdlet this runner does not have installed. The parameters exist so the mock can bind them.')]
        param($Server, [pscredential] $Credential)
    }
    function global:Get-ADForest {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stand-in for a cmdlet this runner does not have installed. The parameters exist so the mock can bind them.')]
        param($Server, [pscredential] $Credential)
    }
    function global:Get-ADRootDSE {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stand-in for a cmdlet this runner does not have installed. The parameters exist so the mock can bind them.')]
        param($Server, [pscredential] $Credential)
    }
    function global:Get-ADObject {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stand-in for a cmdlet this runner does not have installed. The parameters exist so the mock can bind them.')]
        param($SearchBase, $LDAPFilter, $Properties, $Server, [pscredential] $Credential)
    }
    function global:Get-ADOptionalFeature {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stand-in for a cmdlet this runner does not have installed. The parameters exist so the mock can bind them.')]
        param($Filter, $Server, [pscredential] $Credential)
    }

    # Every property the runbook reads, as Get-ADUser returns them when they are requested.
    function New-TestUser {
        param([string] $Sam, [hashtable] $Override = @{})
        $user = [ordered]@{
            AccountExpirationDate = $null; AccountLockoutTime = $null; CannotChangePassword = $false
            City = 'Aarhus'; Company = 'Contoso'; Country = 'DK'; Department = 'IT'; Description = $null
            DisplayName = "User $Sam"; DistinguishedName = "CN=$Sam,OU=Users,DC=contoso,DC=com"
            EmployeeID = $null; EmployeeNumber = $null; EmployeeType = $null; Enabled = $true
            GivenName = 'Test'; lastLogon = 0; LockedOut = $false; mail = "$Sam@contoso.com"
            MobilePhone = $null; Name = $Sam; ObjectClass = 'user'
            ObjectGUID = [guid]::NewGuid(); Office = $null; OfficePhone = $null; PasswordExpired = $false
            PasswordNeverExpires = $false; PostalCode = '8000'; PreferredLanguage = $null
            SamAccountName = $Sam; StreetAddress = $null; Surname = $Sam; Title = $null
            UserPrincipalName = "$Sam@contoso.com"
        }
        foreach ($key in $Override.Keys) { $user[$key] = $Override[$key] }
        [pscustomobject] $user
    }
}

AfterAll {
    Remove-Item -Path Function:\Get-ADUser, Function:\Get-ADDomain, Function:\Get-ADForest, Function:\Get-ADRootDSE, Function:\Get-ADObject,
    Function:\Get-ADOptionalFeature -ErrorAction SilentlyContinue
}

Describe 'Import-ADUsers' -Tag 'Unit' {

    BeforeEach {
        # The runbook runs under StrictMode Latest. BeforeEach shares the scope of each It.
        Set-StrictMode -Version Latest

        # The script-scope variables the body reads, as the runbook sets them before the loop.
        $script:server = @{
            Server     = 'dc01.contoso.com'
            Credential = [pscredential]::new('CONTOSO\svc-rma', [securestring]::new())
        }
        $script:context = [pscustomobject]@{ BaseUri = 'https://contoso.service-now.com'; Headers = @{ Authorization = 'Basic x' } }
        $script:DomainId = 'd' * 32
        $script:ImportBatchSize = 2
        $script:ChangedWithinHours = 24
        $script:Job = [pscustomobject]@{ sys_id = 'f' * 32 }
        $script:DomainUri = "https://contoso.service-now.com/api/x_autps_active_dir/domain/$('d' * 32)"

        $script:Users = @(
            New-TestUser -Sam 'adam' -Override @{
                AccountExpirationDate = [datetime]::new(2027, 1, 31, 23, 0, 0, [DateTimeKind]::Utc)
                lastLogon             = [datetime]::new(2026, 10, 1, 8, 30, 0, [DateTimeKind]::Utc).ToFileTimeUtc()
                Description           = 'private note'
            }
            New-TestUser -Sam 'bertha'
            New-TestUser -Sam 'carl' -Override @{ lastLogon = [long]::MaxValue }
        )
        Mock Get-ADUser { $script:Users }
        Mock Get-ADDomain { [pscustomobject]@{ DomainMode = 'Windows2016Domain'; Name = 'contoso' } }
        Mock Get-ADForest { [pscustomobject]@{ ForestMode = 'Windows2016Forest'; Name = 'contoso.com' } }
        Mock Get-ADOptionalFeature { [pscustomobject]@{ Name = 'Privileged Access Management Feature'; EnabledScopes = @() } }
        # A forest without the Exchange schema: no extensionAttribute* at all.
        Mock Get-ADRootDSE { [pscustomobject]@{ schemaNamingContext = 'CN=Schema,CN=Configuration,DC=contoso,DC=com' } }
        Mock Get-ADObject {}

        # Answers each PUT the way the endpoint does: every user inserted. $script:Status
        # overrides the status per samaccountname.
        $script:Status = @{}
        $script:Calls = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-RmaRestMethod {
            $sent = if ($null -ne $Body) { [Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json -NoEnumerate }
            $script:Calls.Add([pscustomobject]@{ Method = $Method; Uri = $Uri; Body = $sent })
            if ($Method -ne 'PUT') { return }
            $results = for ($i = 0; $i -lt $sent.Count; $i++) {
                [pscustomobject]@{
                    index = $i; objectguid = $sent[$i].objectguid; sys_id = '0' * 32
                    status = $script:Status[$sent[$i].samaccountname] ?? 'inserted'
                }
            }
            [pscustomobject]@{ result = [pscustomobject]@{
                    total = [double] $sent.Count; inserted = @($results | Where-Object status -EQ 'inserted').Count
                    updated = @($results | Where-Object status -EQ 'updated').Count
                    failed = @($results | Where-Object status -EQ 'failed').Count; results = @($results)
                }
            }
        }

        $script:Logged = [System.Collections.Generic.List[object]]::new()
        Mock Write-RmaLog { $script:Logged.Add([pscustomobject]@{ Level = $Level; Message = $Message; Data = $Data }) }
    }

    It 'handles the Import-ADUsers command' {
        $script:Command | Should -Be 'Import-ADUsers'
    }

    It 'sets the domain updating, writes the changed users in batches, and sets it ready, without cleanup' {
        & $script:Body $script:Job ([pscustomobject]@{ action = 'Import-ADUsers' })

        $script:Calls.Method | Should -Be @('PATCH', 'PUT', 'PUT', 'PATCH')
        $script:Calls.Uri | Should -Be @(
            "$($script:DomainUri)/syncstate/updating"
            "$($script:DomainUri)/aduser/insertMultiple"
            "$($script:DomainUri)/aduser/insertMultiple"
            $script:DomainUri
        ) -Because 'a cleanup after importing only the changed users would mark every other one Obsolete'
        $script:Calls[1].Body.samaccountname | Should -Be @('adam', 'bertha')
        $script:Calls[2].Body.samaccountname | Should -Be @('carl')
        $script:Calls[3].Body.sync_state | Should -Be 'ready'
        $script:Calls[3].Body.domain_mode | Should -Be 'Windows2016Domain'

        $script:Logged[-1].Message | Should -Be 'Changed AD users imported'
        $script:Logged[-1].Data.users | Should -Be 3
        $script:Logged[-1].Data.inserted | Should -Be 3
        $script:Logged[-1].Data.queueSysId | Should -Be ('f' * 32)
    }

    It 'asks the domain controller only for the users changed in the last ChangedWithinHours hours' {
        $script:ChangedWithinHours = 6
        $script:Filters = [System.Collections.Generic.List[string]]::new()
        Mock Get-ADUser { $script:Filters.Add($LDAPFilter); $script:Users }

        & $script:Body $script:Job ([pscustomobject]@{})

        Should -Invoke Get-ADUser -Times 1 -Exactly -ParameterFilter {
            $null -eq $Filter -and $Server -eq 'dc01.contoso.com' -and $Credential.UserName -eq 'CONTOSO\svc-rma'
        }
        $script:Filters[0] | Should -Match '^\(whenChanged>=\d{14}\.0Z\)$'
        $since = [datetime]::ParseExact(($script:Filters[0] -replace '^\(whenChanged>=(\d{14})\.0Z\)$', '$1'),
            'yyyyMMddHHmmss', [cultureinfo]::InvariantCulture)
        ([datetime]::UtcNow - $since).TotalHours | Should -BeGreaterThan 5.99
        ([datetime]::UtcNow - $since).TotalHours | Should -BeLessThan 6.01
        $script:Logged[-1].Data.changedSince | Should -Match '^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d$'
    }

    It 'sends the fields Initial-Import-ADUsers sends' {
        & $script:Body $script:Job ([pscustomobject]@{})

        $adam = $script:Calls[1].Body[0]
        $adam.PSObject.Properties.Name.Count | Should -Be 33
        $adam.objectguid | Should -Be "$($script:Users[0].ObjectGUID)"
        $adam.accountexpirationdate | Should -Be '2027-01-31 23:00:00'
        $adam.lastlogon | Should -Be '2026-10-01 08:30:00'
        $adam.name | Should -Be 'User adam'
        foreach ($record in @($script:Calls | Where-Object Method -EQ 'PUT' | ForEach-Object { $_.Body })) {
            @($record.PSObject.Properties | Where-Object { $null -eq $_.Value } | ForEach-Object Name) | Should -BeNullOrEmpty
        }
    }

    It 'completes without writing when no user changed' {
        Mock Get-ADUser {}

        & $script:Body $script:Job ([pscustomobject]@{})

        $script:Calls.Method | Should -Not -Contain 'PUT'
        $script:Calls.Uri | Should -Contain $script:DomainUri -Because 'the domain goes back to ready'
        $script:Logged[-1].Message | Should -Be 'Changed AD users imported'
        $script:Logged[-1].Data.users | Should -Be 0
    }

    It 'fails when ServiceNow reports a user as failed, and names the user' {
        $script:Status['bertha'] = 'failed'

        { & $script:Body $script:Job ([pscustomobject]@{}) } | Should -Throw '1 of 3 changed AD user(s) were not written*'

        @($script:Calls | Where-Object Method -EQ 'PUT').Count | Should -Be 2 -Because 'the import goes on past a failed user'
        ($script:Logged | Where-Object Message -EQ 'ServiceNow did not write an AD user').Data.samAccountName | Should -Be 'bertha'
        ($script:Calls | Where-Object Uri -EQ $script:DomainUri).Body.sync_state | Should -Be 'ready'
    }

    It 'fails at once when a batch is refused, and sets the domain ready' {
        Mock Invoke-RmaRestMethod {
            $script:Calls.Add([pscustomobject]@{ Method = $Method; Uri = $Uri })
            if ($Method -eq 'PUT') { throw 'PUT insertMultiple failed after 1 attempt(s) (HTTP 400): Bad Request' }
        }

        { & $script:Body $script:Job ([pscustomobject]@{}) } | Should -Throw '*HTTP 400*'
        @($script:Calls | Where-Object Method -EQ 'PUT').Count | Should -Be 1
        $script:Calls.Uri | Should -Contain $script:DomainUri
    }

    It 'never logs user attributes beyond the account name and objectGUID' {
        $script:Status['adam'] = 'failed'

        { & $script:Body $script:Job ([pscustomobject]@{}) } | Should -Throw
        ($script:Logged | ConvertTo-Json -Depth 5) | Should -Not -Match 'private note|Aarhus|adam@contoso.com'
    }
}
