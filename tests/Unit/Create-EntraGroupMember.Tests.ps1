#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The runbook requires the Microsoft.Graph modules, which CI does not have, so its body is
# taken from the AST (tests/Helpers/RunbookBody.ps1) and run against stand-ins for the
# three Graph cmdlets it calls. ServiceNow is a mock of Invoke-RmaRestMethod that answers
# as /entraidgroupmember/insertMultiple does.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Create-EntraGroupMember.ps1'
    $script:Body = Get-RunbookBody -Path $path
    $script:Command = Get-RunbookCommand -Path $path

    function global:Get-MgGroup {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stand-in for a cmdlet this runner does not have installed. The parameters exist so the mock can bind them.')]
        [CmdletBinding()]
        param($GroupId, $Property)
    }
    function global:Get-MgUser {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stand-in for a cmdlet this runner does not have installed. The parameters exist so the mock can bind them.')]
        [CmdletBinding()]
        param($UserId, $Property)
    }
    function global:New-MgGroupMemberByRef {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stand-in for a cmdlet this runner does not have installed. The parameters exist so the mock can bind them.')]
        [CmdletBinding(SupportsShouldProcess)]
        param($GroupId, $OdataId)
        $null = $PSCmdlet.ShouldProcess("$GroupId", 'Add member')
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
    Remove-Item -Path Function:\Get-MgGroup, Function:\Get-MgUser, Function:\New-MgGroupMemberByRef -ErrorAction SilentlyContinue
}

Describe 'Create-EntraGroupMember' -Tag 'Unit' {

    BeforeEach {
        $script:GroupId = '33333333-3333-3333-3333-333333333333'
        $script:UserId = '44444444-4444-4444-4444-444444444444'
        $script:MemberRef = 'https://graph.microsoft.com/v1.0/directoryObjects/44444444-4444-4444-4444-444444444444'
        $script:Job = [pscustomobject]@{ sys_id = 'f' * 32 }
        $script:DomainId = 'd' * 32
        $script:context = [pscustomobject]@{ BaseUri = 'https://contoso.service-now.com'; Headers = @{ Authorization = 'Basic x' } }

        $script:Logged = [System.Collections.Generic.List[object]]::new()
        Mock Write-RmaLog { $script:Logged.Add([pscustomobject]@{ Level = $Level; Message = $Message; Data = $Data }) }
        Mock New-MgGroupMemberByRef {}
        Mock Get-MgGroup {
            [pscustomobject]@{ Id = '33333333-3333-3333-3333-333333333333'; DisplayName = 'Sales'; GroupTypes = @() }
        }
        Mock Get-MgUser {
            [pscustomobject]@{ Id = '44444444-4444-4444-4444-444444444444'; UserPrincipalName = 'jdoe@contoso.com'; DisplayName = 'John Doe' }
        }

        $script:WriteStatus = 'inserted'
        $script:Calls = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-RmaRestMethod {
            $sent = [Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json -NoEnumerate
            $script:Calls.Add([pscustomobject]@{ Method = $Method; Uri = $Uri; Body = $sent })
            [pscustomobject]@{ result = [pscustomobject]@{
                    inserted = 1; updated = 0
                    results = @([pscustomobject]@{ index = 0; status = $script:WriteStatus; message = 'Group not found in this domain' })
                }
            }
        }
    }

    It 'handles the Create-EntraGroupMember command' {
        $script:Command | Should -Be 'Create-EntraGroupMember'
    }

    It 'adds the member by the object ids it looked up, then records the membership in ServiceNow' {
        & $script:Body $script:Job ([pscustomobject]@{ action = 'Create-EntraGroupMember'; group = " $script:GroupId "; user = ' jdoe@contoso.com ' })

        Should -Invoke Get-MgGroup -Times 1 -Exactly -ParameterFilter { $GroupId -eq $script:GroupId -and $Property -contains 'groupTypes' }
        Should -Invoke Get-MgUser -Times 1 -Exactly -ParameterFilter { $UserId -eq 'jdoe@contoso.com' }
        Should -Invoke New-MgGroupMemberByRef -Times 1 -Exactly -ParameterFilter {
            $GroupId -eq $script:GroupId -and $OdataId -eq $script:MemberRef
        }

        $script:Calls.Count | Should -Be 1
        $script:Calls[0].Method | Should -Be 'PUT'
        $script:Calls[0].Uri | Should -Be "https://contoso.service-now.com/api/x_autps_active_dir/domain/$('d' * 32)/entraidgroupmember/insertMultiple"
        $script:Calls[0].Body[0].groupguid | Should -Be $script:GroupId
        $script:Calls[0].Body[0].objectid | Should -Be $script:UserId
        $script:Calls[0].Body[0].name | Should -Be 'John Doe'

        $script:Logged[-1].Message | Should -Be 'Entra group member added'
        $script:Logged[-1].Data.upn | Should -Be 'jdoe@contoso.com'
    }

    It 'completes, and still records the membership, when the user is already a member' {
        Mock New-MgGroupMemberByRef {
            throw (New-GraphError 'Request_BadRequest' 'NewMgGroupMemberByRef_CreateExpanded' 'One or more added object references already exist for the following modified properties: members.')
        }

        & $script:Body $script:Job ([pscustomobject]@{ group = $script:GroupId; user = $script:UserId })

        $script:Calls.Count | Should -Be 1
        $script:Logged[-1].Message | Should -Be 'Entra user is already a member of the group; recorded in ServiceNow'
    }

    It 'rethrows any other bad request' {
        Mock New-MgGroupMemberByRef {
            throw (New-GraphError 'Request_BadRequest' 'NewMgGroupMemberByRef_CreateExpanded' 'Something else')
        }

        { & $script:Body $script:Job ([pscustomobject]@{ group = $script:GroupId; user = $script:UserId }) } | Should -Throw '*Something else*'
        $script:Calls.Count | Should -Be 0
    }

    It 'refuses a group with dynamic membership, without adding' {
        Mock Get-MgGroup { [pscustomobject]@{ Id = '33333333-3333-3333-3333-333333333333'; DisplayName = 'All staff'; GroupTypes = @('DynamicMembership') } }

        { & $script:Body $script:Job ([pscustomobject]@{ group = $script:GroupId; user = $script:UserId }) } | Should -Throw '*dynamic membership*'
        Should -Invoke New-MgGroupMemberByRef -Times 0 -Exactly
    }

    It 'asks the loop to retry when the group is not found' {
        Mock Get-MgGroup { throw (New-GraphError 'Request_ResourceNotFound' 'GetMgGroup_Get') }

        { & $script:Body $script:Job ([pscustomobject]@{ group = $script:GroupId; user = $script:UserId }) } |
        Should -Throw "No Entra ID group '$script:GroupId'. Correct the ServiceNow record." -ErrorId 'RmaJobRetry,*'
        Should -Invoke New-MgGroupMemberByRef -Times 0 -Exactly
    }

    It 'asks the loop to retry when the user is not found' {
        Mock Get-MgUser { throw (New-GraphError 'Request_ResourceNotFound' 'GetMgUser_Get') }

        { & $script:Body $script:Job ([pscustomobject]@{ group = $script:GroupId; user = $script:UserId }) } |
        Should -Throw "No Entra ID user '$script:UserId'. Correct the ServiceNow record." -ErrorId 'RmaJobRetry,*'
        Should -Invoke New-MgGroupMemberByRef -Times 0 -Exactly
    }

    It 'refuses a payload whose group is not an object id, before calling Graph' {
        { & $script:Body $script:Job ([pscustomobject]@{ group = 'Sales'; user = $script:UserId }) } | Should -Throw "Payload field 'group'*"
        { & $script:Body $script:Job ([pscustomobject]@{ group = $script:GroupId; user = 'not a user' }) } | Should -Throw "Payload field 'user'*"
        Should -Invoke Get-MgGroup -Times 0 -Exactly
    }

    It 'fails, saying the user is a member, when ServiceNow does not record the membership' {
        $script:WriteStatus = 'error'

        { & $script:Body $script:Job ([pscustomobject]@{ group = $script:GroupId; user = $script:UserId }) } |
            Should -Throw 'The user is a member of the Entra ID group, but ServiceNow did not record it (error: Group not found in this domain)*'
        Should -Invoke New-MgGroupMemberByRef -Times 1 -Exactly
    }
}
