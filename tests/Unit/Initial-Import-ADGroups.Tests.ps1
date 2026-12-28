#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The runbook requires the ActiveDirectory module, which CI does not have, so its body is
# taken from the AST (tests/Helpers/RunbookBody.ps1) and run against stand-ins for the AD
# cmdlets it calls. ServiceNow is a mock of Invoke-RmaRestMethod that answers as the
# insertMultiple endpoints do (#106), with each group's sync_policy added.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Initial-Import-ADGroups.ps1'
    $script:Body = Get-RunbookBody -Path $path
    $script:Command = Get-RunbookCommand -Path $path

    function global:Get-ADGroup {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stand-in for a cmdlet this runner does not have installed. The parameters exist so the mock can bind them.')]
        param($Filter, $Properties, $Server, [pscredential] $Credential)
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

Describe 'Initial-Import-ADGroups' -Tag 'Unit' {

    BeforeEach {
        Set-StrictMode -Version Latest

        $script:server = @{
            Server     = 'dc01.contoso.com'
            Credential = [pscredential]::new('CONTOSO\svc-rma', [securestring]::new())
        }
        $script:context = [pscustomobject]@{ BaseUri = 'https://contoso.service-now.com'; Headers = @{ Authorization = 'Basic x' } }
        $script:DomainId = 'd' * 32
        $script:ImportBatchSize = 2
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

    It 'handles the Initial-Import-ADGroups command' {
        $script:Command | Should -Be 'Initial-Import-ADGroups'
    }

    It 'writes every group, the members of the synced ones, cleans up their members, then the groups' {
        & $script:Body $script:Job ([pscustomobject]@{ action = 'Initial-Import-ADGroups' })

        $script:Calls.Uri | Should -Be @(
            "$($script:DomainUri)/syncstate/updating"
            "$($script:DomainUri)/adgroup/insertMultiple"
            "$($script:DomainUri)/adgroupmember/insertMultiple"
            "$($script:DomainUri)/adgroupmember/insertMultiple"
            "$($script:DomainUri)/adgroupmember/cleanup"
            "$($script:DomainUri)/adgroup/insertMultiple"
            "$($script:DomainUri)/syncstate/ready"
            "$($script:DomainUri)/adgroup/cleanup"
        ) -Because 'the AD group cleanup is /adgroup/cleanup in 2.0, not 1.0''s Entra one'
        $script:Calls[1].Body.name | Should -Be @('admins', 'synced')
        $script:Calls[2].Body.name | Should -Be @('adam', 'PC01')
        $script:Calls[3].Body.name | Should -Be @('carl')
        $script:Calls[4].Body.groupguid | Should -Be "$($script:Groups[1].ObjectGUID)"
        $script:Calls[4].Body.started_at | Should -Be $script:Calls[7].Body.started_at

        $script:Logged[-1].Message | Should -Be 'AD groups imported'
        $script:Logged[-1].Data.groups | Should -Be 3
        $script:Logged[-1].Data.syncedGroups | Should -Be 1
        $script:Logged[-1].Data.members | Should -Be 3
        $script:Logged[-1].Data.skipped | Should -Be 1
    }

    It 'reads every group through the given domain controller and credential' {
        & $script:Body $script:Job ([pscustomobject]@{})

        Should -Invoke Get-ADGroup -Times 1 -Exactly -ParameterFilter {
            $Filter -eq '*' -and $Server -eq 'dc01.contoso.com' -and $Credential.UserName -eq 'CONTOSO\svc-rma' -and $Properties -contains 'ManagedBy'
        }
        Should -Invoke Get-ADGroupMember -Times 1 -Exactly -ParameterFilter { $Server -eq 'dc01.contoso.com' }
    }

    It 'sends 1.0''s fields, the manager as managedby, and empty values as empty strings' {
        & $script:Body $script:Job ([pscustomobject]@{})

        $admins, $synced = $script:Calls[1].Body
        $admins.managedby | Should -Be 'CN=Boss,OU=Users,DC=contoso,DC=com'
        $admins.PSObject.Properties.Name | Should -Not -Contain 'managedbyaduser'
        $admins.groupcategory | Should -Be 'Security'
        $admins.path | Should -Be $admins.distinguishedname
        $synced.managedby | Should -BeExactly ''
        $synced.description | Should -BeExactly ''
        foreach ($record in @($script:Calls | Where-Object Method -EQ 'PUT' | ForEach-Object { $_.Body })) {
            @($record.PSObject.Properties | Where-Object { $null -eq $_.Value } | ForEach-Object Name) | Should -BeNullOrEmpty
        }
    }

    It 'skips the group cleanup, and that group''s member cleanup, when a member fails' {
        $script:Status['carl'] = 'error'

        { & $script:Body $script:Job ([pscustomobject]@{}) } | Should -Throw '1 AD group or member record(s)*Group cleanup was skipped*'

        $script:Calls.Uri | Should -Not -Contain "$($script:DomainUri)/adgroupmember/cleanup"
        $script:Calls.Uri | Should -Not -Contain "$($script:DomainUri)/adgroup/cleanup"
        $script:Calls.Uri | Should -Contain "$($script:DomainUri)/syncstate/ready"
    }

    It 'fails without cleanup when no group is read' {
        Mock Get-ADGroup {}

        { & $script:Body $script:Job ([pscustomobject]@{}) } | Should -Throw 'No AD groups were read*'
        $script:Calls.Method | Should -Not -Contain 'PUT'
        $script:Calls.Uri | Should -Contain "$($script:DomainUri)/syncstate/ready"
    }

    It 'sets the domain ready when the directory cannot be read' {
        Mock Get-ADGroup { throw 'The server is not operational.' }

        { & $script:Body $script:Job ([pscustomobject]@{}) } | Should -Throw 'The server is not operational.'
        $script:Calls[-1].Uri | Should -Be "$($script:DomainUri)/syncstate/ready"
    }

    It 'never logs a group''s description' {
        $script:Status['admins'] = 'error'

        { & $script:Body $script:Job ([pscustomobject]@{}) } | Should -Throw
        ($script:Logged | ConvertTo-Json -Depth 5) | Should -Not -Match 'private note'
    }
}
