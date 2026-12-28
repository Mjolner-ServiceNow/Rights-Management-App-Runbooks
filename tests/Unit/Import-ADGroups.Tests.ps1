#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The runbook requires the ActiveDirectory module, which CI does not have, so its body is
# taken from the AST (tests/Helpers/RunbookBody.ps1) and run against stand-ins for the AD
# cmdlets it calls. ServiceNow is a mock of Invoke-RmaRestMethod that answers as the
# insertMultiple endpoints do (#106), with each group's sync_policy added.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Import-ADGroups.ps1'
    $script:Body = Get-RunbookBody -Path $path
    $script:Command = Get-RunbookCommand -Path $path

    function global:Get-ADGroup {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stand-in for a cmdlet this runner does not have installed. The parameters exist so the mock can bind them.')]
        param($Filter, $LDAPFilter, $Properties, $Server, [pscredential] $Credential)
    }
    function global:Get-ADGroupMember {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stand-in for a cmdlet this runner does not have installed. The parameters exist so the mock can bind them.')]
        param($Identity, $Server, [pscredential] $Credential)
    }

    function New-TestGroup {
        param([string] $Name, [hashtable] $Override = @{})
        $group = [ordered]@{
            Description = $null; DistinguishedName = "CN=$Name,OU=Groups,DC=contoso,DC=com"; GroupCategory = 'Security'
            GroupScope = 'Global'; ManagedBy = $null; Name = $Name; ObjectClass = 'group'; ObjectGUID = [guid]::NewGuid()
        }
        foreach ($key in $Override.Keys) { $group[$key] = $Override[$key] }
        [pscustomobject] $group
    }
}

AfterAll {
    Remove-Item -Path Function:\Get-ADGroup, Function:\Get-ADGroupMember -ErrorAction SilentlyContinue
}

Describe 'Import-ADGroups' -Tag 'Unit' {

    BeforeEach {
        Set-StrictMode -Version Latest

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

        $script:Groups = @(
            New-TestGroup -Name 'admins' -Override @{ ManagedBy = 'CN=Boss,OU=Users,DC=contoso,DC=com'; Description = 'private note' }
            New-TestGroup -Name 'synced'
            New-TestGroup -Name 'other'
        )
        $script:Members = @(
            [pscustomobject]@{ Name = 'adam'; objectClass = 'user'; ObjectGUID = [guid]::NewGuid() }
            [pscustomobject]@{ Name = 'PC01'; objectClass = 'computer'; ObjectGUID = [guid]::NewGuid() }
            [pscustomobject]@{ Name = 'carl'; objectClass = 'user'; ObjectGUID = [guid]::NewGuid() }
        )
        Mock Get-ADGroup { $script:Groups }
        Mock Get-ADGroupMember { $script:Members }

        # Every record inserted; computers skipped; sync_policy 1 for the groups in $script:Synced.
        $script:Synced = @('synced')
        $script:Status = @{}
        $script:Calls = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-RmaRestMethod {
            $sent = if ($null -ne $Body) { [Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json -NoEnumerate }
            $script:Calls.Add([pscustomobject]@{ Method = $Method; Uri = $Uri; Body = $sent })
            if ($Uri -like '*/cleanup') { return [pscustomobject]@{ result = [pscustomobject]@{ marked = 1 } } }
            if ($Method -ne 'PUT') { return }
            $results = for ($i = 0; $i -lt $sent.Count; $i++) {
                $name = $sent[$i].name
                $default = if ($sent[$i].objectclass -eq 'computer') { 'skipped' } else { 'inserted' }
                [pscustomobject]@{
                    index = $i; sys_id = '0' * 32; status = $script:Status[$name] ?? $default
                    sync_policy = if ($name -in $script:Synced) { '1' } else { '0' }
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

    It 'handles the Import-ADGroups command' {
        $script:Command | Should -Be 'Import-ADGroups'
    }

    It 'writes the changed groups and the synced group''s members, cleans up its members, and no groups' {
        & $script:Body $script:Job ([pscustomobject]@{ action = 'Import-ADGroups' })

        $script:Calls.Uri | Should -Be @(
            "$($script:DomainUri)/syncstate/updating"
            "$($script:DomainUri)/adgroup/insertMultiple"
            "$($script:DomainUri)/adgroupmember/insertMultiple"
            "$($script:DomainUri)/adgroupmember/insertMultiple"
            "$($script:DomainUri)/adgroupmember/cleanup"
            "$($script:DomainUri)/adgroup/insertMultiple"
            "$($script:DomainUri)/syncstate/ready"
        ) -Because 'a group cleanup after importing only the changed groups would mark every other one'
        $script:Calls[4].Body.groupguid | Should -Be "$($script:Groups[1].ObjectGUID)"
        $script:Logged[-1].Message | Should -Be 'Changed AD groups imported'
        $script:Logged[-1].Data.groups | Should -Be 3
        $script:Logged[-1].Data.skipped | Should -Be 1
    }

    It 'asks the domain controller only for the groups changed in the last ChangedWithinHours hours' {
        $script:ChangedWithinHours = 6
        $script:Filters = [System.Collections.Generic.List[string]]::new()
        Mock Get-ADGroup { $script:Filters.Add($LDAPFilter); $script:Groups }

        & $script:Body $script:Job ([pscustomobject]@{})

        $script:Filters[0] | Should -Match '^\(whenChanged>=\d{14}\.0Z\)$'
        $since = [datetime]::ParseExact(($script:Filters[0] -replace '^\(whenChanged>=(\d{14})\.0Z\)$', '$1'),
            'yyyyMMddHHmmss', [cultureinfo]::InvariantCulture)
        ([datetime]::UtcNow - $since).TotalHours | Should -BeGreaterThan 5.99
        ([datetime]::UtcNow - $since).TotalHours | Should -BeLessThan 6.01
        Should -Invoke Get-ADGroup -Times 1 -Exactly -ParameterFilter { $null -eq $Filter -and $Server -eq 'dc01.contoso.com' }
    }

    It 'completes without writing when no group changed' {
        Mock Get-ADGroup {}

        & $script:Body $script:Job ([pscustomobject]@{})

        $script:Calls.Method | Should -Not -Contain 'PUT'
        $script:Logged[-1].Data.groups | Should -Be 0
    }

    It 'skips that group''s member cleanup and fails at the end when a member fails' {
        $script:Status['carl'] = 'error'

        { & $script:Body $script:Job ([pscustomobject]@{}) } | Should -Throw '1 changed AD group or member record(s)*'
        $script:Calls.Uri | Should -Not -Contain "$($script:DomainUri)/adgroupmember/cleanup"
        $script:Calls.Uri | Should -Contain "$($script:DomainUri)/syncstate/ready"
    }
}
