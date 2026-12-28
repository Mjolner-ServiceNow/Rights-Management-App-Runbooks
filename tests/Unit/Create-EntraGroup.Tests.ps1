#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The runbook requires the Microsoft.Graph modules, which CI does not have, so its body is
# taken from the AST (tests/Helpers/RunbookBody.ps1) and run against stand-ins for the
# Graph cmdlets it calls. ServiceNow is a mock of Invoke-RmaRestMethod that answers as
# /entraidgroup/insertMultiple does.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Create-EntraGroup.ps1'
    $script:Body = Get-RunbookBody -Path $path
    $script:Command = Get-RunbookCommand -Path $path

    function global:Get-MgGroup {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stand-in for a cmdlet this runner does not have installed. The parameters exist so the mock can bind them.')]
        [CmdletBinding()]
        param($Filter, $Property)
    }
    function global:Get-MgUser {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stand-in for a cmdlet this runner does not have installed. The parameters exist so the mock can bind them.')]
        [CmdletBinding()]
        param($UserId, $Property)
    }
    function global:New-MgGroup {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stand-in for a cmdlet this runner does not have installed. The parameters exist so the mock can bind them.')]
        [CmdletBinding()]
        param($BodyParameter)
    }

    function script:New-GraphError {
        param([string] $Code, [string] $Cmdlet, [string] $Message = 'Resource does not exist.')
        [System.Management.Automation.ErrorRecord]::new(
            [System.Exception]::new("[$Code] : $Message"),
            "$Code,Microsoft.Graph.PowerShell.Cmdlets.$Cmdlet",
            [System.Management.Automation.ErrorCategory]::InvalidOperation,
            $null)
    }
}

AfterAll {
    Remove-Item -Path Function:\Get-MgGroup, Function:\Get-MgUser, Function:\New-MgGroup -ErrorAction SilentlyContinue
}

Describe 'Create-EntraGroup' -Tag 'Unit' {

    BeforeEach {
        $script:Job = [pscustomobject]@{ sys_id = 'f' * 32 }
        $script:DomainId = 'd' * 32
        $script:context = [pscustomobject]@{ BaseUri = 'https://contoso.service-now.com'; Headers = @{ Authorization = 'Basic x' } }
        $script:NewId = '77777777-7777-7777-7777-777777777777'

        $script:Logged = [System.Collections.Generic.List[object]]::new()
        Mock Write-RmaLog { $script:Logged.Add([pscustomobject]@{ Level = $Level; Message = $Message; Data = $Data }) }
        Mock Get-MgGroup {}
        Mock Get-MgUser { [pscustomobject]@{ Id = '44444444-4444-4444-4444-444444444444'; UserPrincipalName = 'owner@contoso.com' } }
        $script:Created = $null
        Mock New-MgGroup { $script:Created = $BodyParameter; [pscustomobject]@{ Id = $script:NewId } }

        $script:WriteStatus = 'updated'
        $script:Calls = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-RmaRestMethod {
            $sent = [Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json -NoEnumerate
            $script:Calls.Add([pscustomobject]@{ Method = $Method; Uri = $Uri; Body = $sent })
            [pscustomobject]@{ result = [pscustomobject]@{
                    inserted = 0; updated = 1
                    results = @([pscustomobject]@{ index = 0; status = $script:WriteStatus; message = 'Insert failed (ACL or data policy)' })
                }
            }
        }
    }

    It 'handles the Create-EntraGroup command' {
        $script:Command | Should -Be 'Create-EntraGroup'
    }

    It 'creates an assigned security group and writes it back with the ServiceNow sys_id' {
        & $script:Body $script:Job ([pscustomobject]@{
                action = 'Create-EntraGroup'; name = 'Sales'; grouptype = 'security'; dynamic = 'false'
                description = 'Sales team'; mailnickname = 'sales'; groupsysid = 'a' * 32
            })

        $script:Created.displayName | Should -Be 'Sales'
        $script:Created.mailNickname | Should -Be 'sales'
        $script:Created.mailEnabled | Should -BeFalse
        $script:Created.securityEnabled | Should -BeTrue
        @($script:Created.groupTypes).Count | Should -Be 0
        $script:Created.Keys | Should -Not -Contain 'membershipRule'

        $script:Calls.Count | Should -Be 1
        $script:Calls[0].Uri | Should -Be "https://contoso.service-now.com/api/x_autps_active_dir/domain/$('d' * 32)/entraidgroup/insertMultiple"
        $back = $script:Calls[0].Body[0]
        $back.sysid | Should -Be ('a' * 32)
        $back.objectguid | Should -Be $script:NewId
        $back.grouptype | Should -Be 'security'
        $back.membershiptype | Should -Be 'assigned'
        $back.source | Should -Be 'Cloud'
        $script:Logged[-1].Message | Should -Be 'Entra group created'
    }

    It 'creates a Microsoft 365 group mail-enabled, as Graph requires' {
        & $script:Body $script:Job ([pscustomobject]@{ name = 'Project X'; grouptype = 'microsoft365'; dynamic = 'false' })

        $script:Created.mailEnabled | Should -BeTrue
        $script:Created.securityEnabled | Should -BeFalse
        $script:Created.groupTypes | Should -Be @('Unified')
        $script:Created.mailNickname | Should -Match '^ProjectX[0-9a-f]{10}$' -Because 'a nickname is made from the name when none is given'
    }

    It 'creates a dynamic group with its rule and processing on' {
        & $script:Body $script:Job ([pscustomobject]@{
                name = 'Windows devices'; grouptype = 'security'; dynamic = 'true'; membershiprule = '(device.deviceOSType -eq "Windows")'
            })

        $script:Created.groupTypes | Should -Be @('DynamicMembership')
        $script:Created.membershipRule | Should -Be '(device.deviceOSType -eq "Windows")'
        $script:Created.membershipRuleProcessingState | Should -Be 'On'
        $script:Calls[0].Body[0].membershiptype | Should -Be 'dynamicdevice'
    }

    It 'creates the group with its owner in the same request' {
        & $script:Body $script:Job ([pscustomobject]@{ name = 'Sales'; grouptype = 'security'; owner = 'owner@contoso.com' })

        Should -Invoke Get-MgUser -Times 1 -Exactly -ParameterFilter { $UserId -eq 'owner@contoso.com' }
        $script:Created['owners@odata.bind'] | Should -Be @('https://graph.microsoft.com/v1.0/users/44444444-4444-4444-4444-444444444444')
    }

    It 'asks the loop to retry, without creating, when the owner is not found' {
        Mock Get-MgUser { throw (New-GraphError 'Request_ResourceNotFound' 'GetMgUser_Get') }

        { & $script:Body $script:Job ([pscustomobject]@{ name = 'Sales'; grouptype = 'security'; owner = 'nobody@contoso.com' }) } |
        Should -Throw "No Entra ID user 'nobody@contoso.com' to own the group*" -ErrorId 'RmaJobRetry,*'
        Should -Invoke New-MgGroup -Times 0 -Exactly
    }

    It 'escapes an apostrophe in the name for the existence check' {
        & $script:Body $script:Job ([pscustomobject]@{ name = "O'Brien team"; grouptype = 'security' })

        Should -Invoke Get-MgGroup -Times 1 -Exactly -ParameterFilter { $Filter -eq "displayName eq 'O''Brien team'" }
    }

    It 'fails, without creating, when a group of that name exists' {
        Mock Get-MgGroup { [pscustomobject]@{ Id = '88888888-8888-8888-8888-888888888888'; DisplayName = 'Sales' } }

        { & $script:Body $script:Job ([pscustomobject]@{ name = 'Sales'; grouptype = 'security' }) } |
        Should -Throw "An Entra ID group named 'Sales' already exists (88888888-8888-8888-8888-888888888888)*"
        Should -Invoke New-MgGroup -Times 0 -Exactly
    }

    It 'refuses a payload it cannot create a group from, before calling Graph' -ForEach @(
        @{ Payload = @{ grouptype = 'security' }; Field = 'name' }
        @{ Payload = @{ name = 'Sales'; grouptype = 'distribution' }; Field = 'grouptype' }
        @{ Payload = @{ name = 'Sales'; grouptype = 'security'; dynamic = 'true' }; Field = 'membershiprule' }
        @{ Payload = @{ name = 'Sales'; grouptype = 'security'; mailnickname = 'sales team' }; Field = 'mailnickname' }
        @{ Payload = @{ name = 'Sales'; grouptype = 'security'; owner = 'not an owner' }; Field = 'owner' }
    ) {
        { & $script:Body $script:Job ([pscustomobject] $Payload) } | Should -Throw "Payload field '$Field'*"
        Should -Invoke Get-MgGroup -Times 0 -Exactly
    }

    It 'makes a role-assignable group security-enabled' {
        & $script:Body $script:Job ([pscustomobject]@{ name = 'Admins'; grouptype = 'microsoft365'; isassignabletorole = 'true' })

        $script:Created.isAssignableToRole | Should -BeTrue
        $script:Created.securityEnabled | Should -BeTrue
    }

    It 'fails, naming the created group, when ServiceNow does not record it' {
        $script:WriteStatus = 'error'

        { & $script:Body $script:Job ([pscustomobject]@{ name = 'Sales'; grouptype = 'security' }) } |
        Should -Throw "Entra ID group 'Sales' was created (77777777-7777-7777-7777-777777777777), but ServiceNow did not record it*"
    }
}
