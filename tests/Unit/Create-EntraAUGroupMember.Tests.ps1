#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The runbook requires the Microsoft.Graph modules, which CI does not have, so its body is
# taken from the AST (tests/Helpers/RunbookBody.ps1) and run against stand-ins for the
# three Graph cmdlets it calls.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Create-EntraAUGroupMember.ps1'
    $script:Body = Get-RunbookBody -Path $path
    $script:Command = Get-RunbookCommand -Path $path

    function global:Get-MgDirectoryAdministrativeUnit {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stand-in for a cmdlet this runner does not have installed. The parameters exist so the mock can bind them.')]
        [CmdletBinding()]
        param($AdministrativeUnitId, $Property)
    }
    function global:Get-MgGroup {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stand-in for a cmdlet this runner does not have installed. The parameters exist so the mock can bind them.')]
        [CmdletBinding()]
        param($GroupId, $Property)
    }
    function global:New-MgDirectoryAdministrativeUnitMemberByRef {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stand-in for a cmdlet this runner does not have installed. The parameters exist so the mock can bind them.')]
        [CmdletBinding(SupportsShouldProcess)]
        param($AdministrativeUnitId, $OdataId)
        $null = $PSCmdlet.ShouldProcess("$AdministrativeUnitId", 'Add member')
    }

    # What the Graph SDK writes for a failed request: a plain exception, with the reason
    # only in the error id and the message.
    function script:New-GraphError {
        param(
            [string] $Code,
            [string] $Cmdlet,
            [string] $Message = 'Resource does not exist or one of its queried reference-property objects are not present.'
        )
        [System.Management.Automation.ErrorRecord]::new(
            [System.Exception]::new("[$Code] : $Message"),
            "$Code,Microsoft.Graph.PowerShell.Cmdlets.$Cmdlet",
            [System.Management.Automation.ErrorCategory]::InvalidOperation,
            $null)
    }
}

AfterAll {
    Remove-Item -Path Function:\Get-MgDirectoryAdministrativeUnit, Function:\Get-MgGroup, Function:\New-MgDirectoryAdministrativeUnitMemberByRef -ErrorAction SilentlyContinue
}

Describe 'Create-EntraAUGroupMember' -Tag 'Unit' {

    BeforeEach {
        $script:UnitId = '33333333-3333-3333-3333-333333333333'
        $script:GroupId = '55555555-5555-5555-5555-555555555555'
        $script:MemberRef = 'https://graph.microsoft.com/v1.0/directoryObjects/55555555-5555-5555-5555-555555555555'
        $script:Job = [pscustomobject]@{ sys_id = 'f' * 32 }

        $script:Logged = [System.Collections.Generic.List[object]]::new()
        Mock Write-RmaLog { $script:Logged.Add([pscustomobject]@{ Level = $Level; Message = $Message; Data = $Data }) }
        Mock New-MgDirectoryAdministrativeUnitMemberByRef {}
        Mock Get-MgDirectoryAdministrativeUnit {
            [pscustomobject]@{ Id = '33333333-3333-3333-3333-333333333333'; DisplayName = 'Sales'; MembershipType = $null }
        }
        Mock Get-MgGroup {
            [pscustomobject]@{ Id = '55555555-5555-5555-5555-555555555555'; DisplayName = 'Sales team' }
        }
    }

    It 'handles the Create-EntraAUGroupMember command' {
        $script:Command | Should -Be 'Create-EntraAUGroupMember'
    }

    It 'adds the group by the object ids it looked up' {
        & $script:Body $script:Job ([pscustomobject]@{ action = 'Create-EntraAUGroupMember'; ou = " $script:UnitId "; group = " $script:GroupId " })

        Should -Invoke Get-MgDirectoryAdministrativeUnit -Times 1 -Exactly -ParameterFilter {
            $AdministrativeUnitId -eq $script:UnitId -and $Property -contains 'membershipType'
        }
        Should -Invoke Get-MgGroup -Times 1 -Exactly -ParameterFilter { $GroupId -eq $script:GroupId }
        Should -Invoke New-MgDirectoryAdministrativeUnitMemberByRef -Times 1 -Exactly -ParameterFilter {
            $AdministrativeUnitId -eq $script:UnitId -and $OdataId -eq $script:MemberRef
        }
        $script:Logged[-1].Message | Should -Be 'Entra administrative unit group member added'
        $script:Logged[-1].Data.administrativeUnit | Should -Be 'Sales'
        $script:Logged[-1].Data.group | Should -Be 'Sales team'
        $script:Logged[-1].Data.groupId | Should -Be $script:GroupId
        $script:Logged[-1].Data.queueSysId | Should -Be ('f' * 32)
    }

    It 'completes when the group is already a member' {
        Mock New-MgDirectoryAdministrativeUnitMemberByRef {
            throw (New-GraphError 'Request_BadRequest' 'NewMgDirectoryAdministrativeUnitMemberByRef_CreateExpanded' 'A conflicting object with one or more of the specified property values is present in the directory.')
        }

        { & $script:Body $script:Job ([pscustomobject]@{ ou = $script:UnitId; group = $script:GroupId }) } | Should -Not -Throw
        $script:Logged[-1].Message | Should -Be 'Entra group is already a member of the administrative unit; nothing to do'
    }

    It 'fails with Graph''s reason on any other bad request' {
        Mock New-MgDirectoryAdministrativeUnitMemberByRef {
            throw (New-GraphError 'Request_BadRequest' 'NewMgDirectoryAdministrativeUnitMemberByRef_CreateExpanded' 'Invalid object identifier.')
        }

        { & $script:Body $script:Job ([pscustomobject]@{ ou = $script:UnitId; group = $script:GroupId }) } | Should -Throw '*Request_BadRequest*Invalid object identifier*'
        Should -Invoke Write-RmaLog -Times 0 -Exactly
    }

    It 'refuses a unit with dynamic membership before adding anything' {
        Mock Get-MgDirectoryAdministrativeUnit { [pscustomobject]@{ Id = '33333333-3333-3333-3333-333333333333'; DisplayName = 'Sales'; MembershipType = 'Dynamic' } }

        { & $script:Body $script:Job ([pscustomobject]@{ ou = $script:UnitId; group = $script:GroupId }) } |
        Should -Throw "*'Sales' has dynamic membership*Correct the ServiceNow record."
        Should -Invoke New-MgDirectoryAdministrativeUnitMemberByRef -Times 0 -Exactly
    }

    It 'asks the loop to run it again when the administrative unit is not found' {
        Mock Get-MgDirectoryAdministrativeUnit { throw (New-GraphError 'Request_ResourceNotFound' 'GetMgDirectoryAdministrativeUnit_Get') }

        { & $script:Body $script:Job ([pscustomobject]@{ ou = $script:UnitId; group = $script:GroupId }) } |
        Should -Throw "No Entra ID administrative unit '$script:UnitId'. Correct the ServiceNow record." -ErrorId 'RmaJobRetry,*'
        Should -Invoke Get-MgGroup -Times 0 -Exactly
    }

    It 'asks the loop to run it again when the group is not found' {
        Mock Get-MgGroup { throw (New-GraphError 'Request_ResourceNotFound' 'GetMgGroup_Get') }

        { & $script:Body $script:Job ([pscustomobject]@{ ou = $script:UnitId; group = $script:GroupId }) } |
        Should -Throw "No Entra ID group '$script:GroupId'. Correct the ServiceNow record." -ErrorId 'RmaJobRetry,*'
        Should -Invoke New-MgDirectoryAdministrativeUnitMemberByRef -Times 0 -Exactly
    }

    It 'refuses a payload whose group or unit is not an object id, before calling Graph' {
        { & $script:Body $script:Job ([pscustomobject]@{ ou = $script:UnitId; group = 'Sales team' }) } | Should -Throw "Payload field 'group'*"
        { & $script:Body $script:Job ([pscustomobject]@{ ou = "$script:UnitId/members"; group = $script:GroupId }) } | Should -Throw "Payload field 'ou'*"
        Should -Invoke Get-MgDirectoryAdministrativeUnit -Times 0 -Exactly
    }

    It 'refuses a group Graph returned under another id' {
        Mock Get-MgGroup { [pscustomobject]@{ Id = '66666666-6666-6666-6666-666666666666'; DisplayName = 'Other' } }

        { & $script:Body $script:Job ([pscustomobject]@{ ou = $script:UnitId; group = $script:GroupId }) } | Should -Throw "*other than the one payload field 'group' names*"
        Should -Invoke New-MgDirectoryAdministrativeUnitMemberByRef -Times 0 -Exactly
    }
}
