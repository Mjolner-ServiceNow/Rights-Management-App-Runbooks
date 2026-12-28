#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The body is taken from the runbook's AST (tests/Helpers/RunbookBody.ps1) and run against
# a stand-in for Invoke-MgGraphRequest, which pages groups and members as Graph does.
# ServiceNow is a mock of Invoke-RmaRestMethod that answers as the user insertMultiple
# endpoints do (#106), with each group's sync_policy added.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Initial-Import-EntraGroups.ps1'
    $script:Body = Get-RunbookBody -Path $path
    $script:Command = Get-RunbookCommand -Path $path

    function global:Invoke-MgGraphRequest {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stand-in for a cmdlet this runner does not have installed. The parameters exist so the mock can bind them.')]
        param($Method, $Uri, $OutputType, $Headers)
    }

    # A group as Graph returns it with -OutputType Hashtable and the runbook's $select.
    function New-TestGroup {
        param([string] $Name, [hashtable] $Override = @{})
        $group = @{
            id = [guid]::NewGuid().ToString(); displayName = $Name; description = $null; groupTypes = @()
            isAssignableToRole = $false; mailEnabled = $false; mailNickname = $Name; membershipRule = $null
            securityEnabled = $true
        }
        foreach ($key in $Override.Keys) { $group[$key] = $Override[$key] }
        $group
    }

    # Pages a list by the $top in the request, as Graph does.
    function Get-TestPage {
        param([object[]] $Items, [string] $Uri)
        $top = if ($Uri -match '\$top=(\d+)') { [int] $Matches[1] } else { 100 }
        $skip = if ($Uri -match 'skip=(\d+)') { [int] $Matches[1] } else { 0 }
        $page = @{ value = @($Items | Select-Object -Skip $skip -First $top) }
        if ($skip + $top -lt $Items.Count) { $page['@odata.nextLink'] = (($Uri -replace '&skip=\d+', '') + "&skip=$($skip + $top)") }
        $page
    }
}

AfterAll {
    Remove-Item -Path Function:\Invoke-MgGraphRequest -ErrorAction SilentlyContinue
}

Describe 'Initial-Import-EntraGroups' -Tag 'Unit' {

    BeforeEach {
        Set-StrictMode -Version Latest

        $script:context = [pscustomobject]@{ BaseUri = 'https://contoso.service-now.com'; Headers = @{ Authorization = 'Basic x' } }
        $script:DomainId = 'd' * 32
        $script:ImportBatchSize = 2
        $script:Job = [pscustomobject]@{ sys_id = 'f' * 32 }
        $script:DomainUri = "https://contoso.service-now.com/api/x_autps_active_dir/domain/$('d' * 32)"

        $script:Groups = @(
            New-TestGroup -Name 'm365' -Override @{ groupTypes = @('Unified'); mailEnabled = $true; securityEnabled = $false; description = 'private text' }
            New-TestGroup -Name 'synced'
            New-TestGroup -Name 'devices' -Override @{ groupTypes = @('DynamicMembership'); membershipRule = '(device.deviceOSType -eq "Windows")' }
        )
        $script:Members = @(
            @{ id = 'u1'; displayName = 'Adam' }
            @{ id = 'u2'; displayName = $null }
            @{ id = 'u3'; displayName = 'Carl' }
        )

        $script:GraphCalls = [System.Collections.Generic.List[object]]::new()
        Mock Update-RmaConnection {}
        Mock Invoke-MgGraphRequest {
            $script:GraphCalls.Add([pscustomobject]@{ Uri = $Uri; Headers = $Headers })
            if ($Uri -match '/members\?') { return Get-TestPage -Items $script:Members -Uri $Uri }
            Get-TestPage -Items $script:Groups -Uri $Uri
        }

        # Every record inserted; sync_policy 1 for the groups named in $script:Synced.
        $script:Synced = @('synced')
        $script:Status = @{}
        $script:Calls = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-RmaRestMethod {
            $sent = if ($null -ne $Body) { [Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json -NoEnumerate }
            $script:Calls.Add([pscustomobject]@{ Method = $Method; Uri = $Uri; Body = $sent })
            if ($Uri -like '*/cleanup') { return [pscustomobject]@{ result = [pscustomobject]@{ marked = 1 } } }
            if ($Method -ne 'PUT') { return }
            $results = for ($i = 0; $i -lt $sent.Count; $i++) {
                $key = if ($sent[$i].PSObject.Properties['mailnickname']) { $sent[$i].mailnickname } else { $sent[$i].objectid }
                [pscustomobject]@{
                    index = $i; sys_id = '0' * 32; status = $script:Status[$key] ?? 'inserted'
                    sync_policy = if ($key -in $script:Synced) { '1' } else { '0' }
                }
            }
            [pscustomobject]@{ result = [pscustomobject]@{
                    inserted = @($results | Where-Object status -EQ 'inserted').Count
                    updated = @($results | Where-Object status -EQ 'updated').Count; results = @($results)
                }
            }
        }

        $script:Logged = [System.Collections.Generic.List[object]]::new()
        Mock Write-RmaLog { $script:Logged.Add([pscustomobject]@{ Level = $Level; Message = $Message; Data = $Data }) }
    }

    It 'handles the Initial-Import-EntraGroups command' {
        $script:Command | Should -Be 'Initial-Import-EntraGroups'
    }

    It 'writes every group, the members of the synced ones, cleans up their members, then the groups' {
        & $script:Body $script:Job ([pscustomobject]@{ action = 'Initial-Import-EntraGroups' })

        $script:Calls.Uri | Should -Be @(
            "$($script:DomainUri)/syncstate/updating"
            "$($script:DomainUri)/entraidgroup/insertMultiple"
            "$($script:DomainUri)/entraidgroupmember/insertMultiple"
            "$($script:DomainUri)/entraidgroupmember/insertMultiple"
            "$($script:DomainUri)/entraidgroupmember/cleanup"
            "$($script:DomainUri)/entraidgroup/insertMultiple"
            "$($script:DomainUri)/syncstate/ready"
            "$($script:DomainUri)/entraidgroup/cleanup"
        )
        $script:Calls[4].Body.groupguid | Should -Be $script:Groups[1].id
        $since = [datetime]::ParseExact($script:Calls[7].Body.started_at, 'yyyy-MM-dd HH:mm:ss', [cultureinfo]::InvariantCulture)
        ([datetime]::UtcNow - $since).TotalMinutes | Should -BeGreaterThan 4
        ([datetime]::UtcNow - $since).TotalMinutes | Should -BeLessThan 10
        $script:Calls[4].Body.started_at | Should -Be $script:Calls[7].Body.started_at

        $script:Logged[-1].Message | Should -Be 'Entra ID groups imported'
        $script:Logged[-1].Data.groups | Should -Be 3
        $script:Logged[-1].Data.members | Should -Be 3
        $script:Logged[-1].Data.markedObsolete | Should -Be 1
    }

    It 'asks Graph for every group, without a filter' {
        & $script:Body $script:Job ([pscustomobject]@{})

        $script:GraphCalls[0].Uri | Should -Match '^v1\.0/groups\?\$select=[^&]*onPremisesDomainName[^&]*&\$top=2$'
    }

    It 'sends source as 1.0 did' {
        $script:Groups[0]['onPremisesDomainName'] = 'corp.contoso.com'

        & $script:Body $script:Job ([pscustomobject]@{})

        $script:Calls[1].Body[0].source | Should -Be 'Windows Server AD'
        $script:Calls[1].Body[1].source | Should -Be 'Cloud'
    }

    It 'skips the group cleanup, and that group''s member cleanup, when a member fails' {
        $script:Status['u3'] = 'error'

        { & $script:Body $script:Job ([pscustomobject]@{}) } | Should -Throw '1 Entra ID group or member record(s)*Group cleanup was skipped*'

        $script:Calls.Uri | Should -Not -Contain "$($script:DomainUri)/entraidgroupmember/cleanup"
        $script:Calls.Uri | Should -Not -Contain "$($script:DomainUri)/entraidgroup/cleanup"
        $script:Calls.Uri | Should -Contain "$($script:DomainUri)/syncstate/ready"
    }

    It 'counts skipped members without failing' {
        $script:Status['u2'] = 'skipped'

        & $script:Body $script:Job ([pscustomobject]@{})

        $script:Logged[-1].Data.skipped | Should -Be 1
        $script:Calls.Uri | Should -Contain "$($script:DomainUri)/entraidgroup/cleanup"
    }

    It 'fails without cleanup when no group is read' {
        $script:Groups = @()

        { & $script:Body $script:Job ([pscustomobject]@{}) } | Should -Throw 'No Entra ID groups were read*'
        $script:Calls.Uri | Should -Not -Contain "$($script:DomainUri)/entraidgroup/cleanup"
    }
}
