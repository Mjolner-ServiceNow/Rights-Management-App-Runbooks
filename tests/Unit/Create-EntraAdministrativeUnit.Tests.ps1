#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The runbook requires the Microsoft.Graph modules, which CI does not have, so its body is
# taken from the AST (tests/Helpers/RunbookBody.ps1) and run against stand-ins for the
# Graph cmdlets it calls. ServiceNow is a mock of Invoke-RmaRestMethod that answers as
# /entraidadministrativeunit/insertMultiple does.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Create-EntraAdministrativeUnit.ps1'
    $script:Body = Get-RunbookBody -Path $path
    $script:Command = Get-RunbookCommand -Path $path

    function global:Get-MgDirectoryAdministrativeUnit {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stand-in for a cmdlet this runner does not have installed. The parameters exist so the mock can bind them.')]
        [CmdletBinding()]
        param($Filter, $Property)
    }
    function global:New-MgDirectoryAdministrativeUnit {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stand-in for a cmdlet this runner does not have installed. The parameters exist so the mock can bind them.')]
        [CmdletBinding()]
        param($BodyParameter)
    }
}

AfterAll {
    Remove-Item -Path Function:\Get-MgDirectoryAdministrativeUnit, Function:\New-MgDirectoryAdministrativeUnit -ErrorAction SilentlyContinue
}

Describe 'Create-EntraAdministrativeUnit' -Tag 'Unit' {

    BeforeEach {
        $script:Job = [pscustomobject]@{ sys_id = 'f' * 32 }
        $script:DomainId = 'd' * 32
        $script:context = [pscustomobject]@{ BaseUri = 'https://contoso.service-now.com'; Headers = @{ Authorization = 'Basic x' } }
        $script:NewId = '77777777-7777-7777-7777-777777777777'

        $script:Logged = [System.Collections.Generic.List[object]]::new()
        Mock Write-RmaLog { $script:Logged.Add([pscustomobject]@{ Level = $Level; Message = $Message; Data = $Data }) }
        Mock Get-MgDirectoryAdministrativeUnit {}
        $script:Created = $null
        Mock New-MgDirectoryAdministrativeUnit { $script:Created = $BodyParameter; [pscustomobject]@{ Id = $script:NewId } }

        $script:WriteStatus = 'updated'
        $script:Calls = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-RmaRestMethod {
            $sent = [Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json -NoEnumerate
            $script:Calls.Add([pscustomobject]@{ Method = $Method; Uri = $Uri; Body = $sent })
            [pscustomobject]@{ result = [pscustomobject]@{
                    inserted = 0; updated = 1
                    results = @([pscustomobject]@{ index = 0; status = $script:WriteStatus; message = 'Update failed (ACL or data policy)' })
                }
            }
        }
    }

    It 'handles the Create-EntraAdministrativeUnit command' {
        $script:Command | Should -Be 'Create-EntraAdministrativeUnit'
    }

    It 'creates an assigned unit and writes it back with the ServiceNow sys_id' {
        & $script:Body $script:Job ([pscustomobject]@{
                action = 'Create-EntraAdministrativeUnit'; displayname = 'Sales'; description = 'Sales team'
                membershiptype = 'Assigned'; membershiprule = '(user.department -eq "Sales")'
                membershipruleprocessingstate = 'On'; sysid = 'a' * 32
            })

        $script:Created.displayName | Should -Be 'Sales'
        $script:Created.description | Should -Be 'Sales team'
        $script:Created.membershipType | Should -Be 'Assigned'
        $script:Created.Keys | Should -Not -Contain 'membershipRule' -Because 'an assigned unit has no rule'
        $script:Created.Keys | Should -Not -Contain 'membershipRuleProcessingState'

        $script:Calls.Count | Should -Be 1
        $script:Calls[0].Method | Should -Be 'PUT'
        $script:Calls[0].Uri | Should -Be "https://contoso.service-now.com/api/x_autps_active_dir/domain/$('d' * 32)/entraidadministrativeunit/insertMultiple"
        $back = $script:Calls[0].Body[0]
        $back.sysid | Should -Be ('a' * 32)
        $back.id | Should -Be $script:NewId
        $back.name | Should -Be 'Sales'
        $back.membershiptype | Should -Be 'Assigned'
        $back.membershiprule | Should -Be ''
        $script:Logged[-1].Message | Should -Be 'Entra administrative unit created'
    }

    It 'creates an assigned unit when the membership type is empty' {
        & $script:Body $script:Job ([pscustomobject]@{ displayname = 'Sales' })

        $script:Created.membershipType | Should -Be 'Assigned'
        $script:Calls[0].Body[0].PSObject.Properties.Name | Should -Not -Contain 'sysid'
    }

    It 'creates a dynamic unit with its rule, processing <Expected> for <State>' -ForEach @(
        @{ State = 'On'; Expected = 'On' }
        @{ State = 'Paused'; Expected = 'Paused' }
        @{ State = ''; Expected = 'Paused' }
    ) {
        & $script:Body $script:Job ([pscustomobject]@{
                displayname = 'Sales'; membershiptype = 'Dynamic'; membershiprule = '(user.department -eq "Sales")'
                membershipruleprocessingstate = $State
            })

        $script:Created.membershipType | Should -Be 'Dynamic'
        $script:Created.membershipRule | Should -Be '(user.department -eq "Sales")'
        $script:Created.membershipRuleProcessingState | Should -Be $Expected
        $script:Calls[0].Body[0].membershipruleprocessingstate | Should -Be $Expected
    }

    It 'escapes an apostrophe in the name for the existence check' {
        & $script:Body $script:Job ([pscustomobject]@{ displayname = "O'Brien unit" })

        Should -Invoke Get-MgDirectoryAdministrativeUnit -Times 1 -Exactly -ParameterFilter { $Filter -eq "displayName eq 'O''Brien unit'" }
    }

    It 'fails, without creating, when a unit of that name exists' {
        Mock Get-MgDirectoryAdministrativeUnit { [pscustomobject]@{ Id = '88888888-8888-8888-8888-888888888888'; DisplayName = 'Sales' } }

        { & $script:Body $script:Job ([pscustomobject]@{ displayname = 'Sales' }) } |
        Should -Throw "An Entra ID administrative unit named 'Sales' already exists (88888888-8888-8888-8888-888888888888)*"
        Should -Invoke New-MgDirectoryAdministrativeUnit -Times 0 -Exactly
    }

    It 'refuses a payload it cannot create a unit from, before calling Graph' -ForEach @(
        @{ Payload = @{ description = 'x' }; Field = 'displayname' }
        @{ Payload = @{ displayname = 'x' * 257 }; Field = 'displayname' }
        @{ Payload = @{ displayname = 'Sales'; membershiptype = 'Hybrid' }; Field = 'membershiptype' }
        @{ Payload = @{ displayname = 'Sales'; membershiptype = 'Dynamic' }; Field = 'membershiprule' }
    ) {
        { & $script:Body $script:Job ([pscustomobject] $Payload) } | Should -Throw "Payload field '$Field'*"
        Should -Invoke Get-MgDirectoryAdministrativeUnit -Times 0 -Exactly
    }

    It 'fails, naming the created unit, when ServiceNow does not record it' {
        $script:WriteStatus = 'error'

        { & $script:Body $script:Job ([pscustomobject]@{ displayname = 'Sales' }) } |
        Should -Throw "Entra ID administrative unit 'Sales' was created (77777777-7777-7777-7777-777777777777), but ServiceNow did not record it*"
    }
}
