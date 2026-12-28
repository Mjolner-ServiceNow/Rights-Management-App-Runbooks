#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The runbook requires the Microsoft.Graph modules, which CI does not have, so its body is
# taken from the AST (tests/Helpers/RunbookBody.ps1) and run against a stand-in for
# Invoke-MgGraphRequest that answers from the routes each test sets. ServiceNow is a mock
# of Invoke-RmaRestMethod that answers as the insertMultiple endpoints do.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Update-EntraGroup.ps1'
    $script:Body = Get-RunbookBody -Path $path
    $script:Command = Get-RunbookCommand -Path $path

    function global:Invoke-MgGraphRequest {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stand-in for a cmdlet this runner does not have installed.')]
        [CmdletBinding()]
        param($Method, $Uri, $Body, $ContentType, $OutputType, $Headers)
    }
    function script:New-NotFound { [System.Exception]::new('[Request_ResourceNotFound] : Resource does not exist or one of its queried reference-property objects are not present.') }
}

AfterAll {
    Remove-Item -Path Function:\Invoke-MgGraphRequest -ErrorAction SilentlyContinue
}

Describe 'Update-EntraGroup' -Tag 'Unit' {

    BeforeEach {
        $script:context = [pscustomobject]@{ BaseUri = 'https://contoso.service-now.com'; Headers = @{ Authorization = 'Basic x' } }
        $script:DomainId = 'd' * 32
        $script:Job = [pscustomobject]@{ sys_id = 'f' * 32 }

        $script:Logged = [System.Collections.Generic.List[object]]::new()
        Mock Write-RmaLog { $script:Logged.Add([pscustomobject]@{ Level = $Level; Message = $Message; Data = $Data }) }

        # Graph: the first route whose method and pattern match answers. A test puts its own
        # route first with $script:Routes.Insert(0, ...).
        $script:Graph = [System.Collections.Generic.List[object]]::new()
        $script:Routes = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-MgGraphRequest {
            $sent = if ($Body) { $Body | ConvertFrom-Json -AsHashtable } else { $null }
            $script:Graph.Add([pscustomobject]@{ Method = $Method; Uri = $Uri; Body = $sent })
            foreach ($route in $script:Routes) {
                if ($Method -eq $route.Method -and $Uri -match $route.Uri) { return (& $route.Reply $Uri $sent) }
            }
            @{}
        }
        $script:Route = { param($Method, $Uri, $Reply) $script:Routes.Add([pscustomobject]@{ Method = $Method; Uri = $Uri; Reply = $Reply }) }
        $script:Sent = { param($Method, $Pattern) @($script:Graph | Where-Object { $_.Method -eq $Method -and $_.Uri -match $Pattern }) }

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
        $script:GroupId = '66666666-6666-6666-6666-666666666666'
        $script:Current = @{
            id = $script:GroupId; displayName = 'Sales'; mailNickname = 'sales'; description = 'Sales team'; groupTypes = @()
            mailEnabled = $false; securityEnabled = $true; isAssignableToRole = $false; membershipRule = $null; onPremisesDomainName = $null
        }
        & $script:Route GET "^v1\.0/groups/$script:GroupId\?" { $script:Current }
        & $script:Route GET '^v1\.0/groups\?\$filter=' { @{ value = @() } }
        & $script:Route PATCH "^v1\.0/groups/$script:GroupId$" { $sent = $args[1]; foreach ($k in $sent.Keys) { $script:Current[$k] = $sent[$k] } }
    }

    It 'handles the Update-EntraGroup command' {
        $script:Command | Should -Be 'Update-EntraGroup'
    }

    It 'sends the changes in one request and writes the group back with the sys_id' {
        & $script:Body $script:Job ([pscustomobject]@{
                action = 'Update-EntraGroup'; group = $script:GroupId; displayName = "Sales EU"; mailnickname = 'sales-eu'
                description = 'EU'; groupsysid = 'b' * 32
            })

        $patch = @(& $script:Sent PATCH "groups/$script:GroupId$")
        $patch.Count | Should -Be 1
        $patch[0].Body.displayName | Should -Be 'Sales EU'
        $patch[0].Body.mailNickname | Should -Be 'sales-eu'
        $patch[0].Body.description | Should -Be 'EU'
        @(& $script:Sent GET 'groups\?\$filter=').Count | Should -Be 1

        $script:Calls[0].Uri | Should -Be "https://contoso.service-now.com/api/x_autps_active_dir/domain/$('d' * 32)/entraidgroup/insertMultiple"
        $back = $script:Calls[0].Body[0]
        $back.sysid | Should -Be ('b' * 32)
        $back.name | Should -Be 'Sales EU'
        $back.grouptype | Should -Be 'security'
        $back.membershiptype | Should -Be 'assigned'
        $back.source | Should -Be 'Cloud'
    }

    It 'escapes an apostrophe in the name for the existence check' {
        & $script:Body $script:Job ([pscustomobject]@{ group = $script:GroupId; displayname = "O'Brien team" })

        (& $script:Sent GET 'groups\?\$filter=')[0].Uri | Should -BeLike "*$([uri]::EscapeDataString("displayName eq 'O''Brien team'"))*"
    }

    It 'fails, without changing, when another group has the new name' {
        $script:Routes.Insert(0, [pscustomobject]@{ Method = 'GET'; Uri = '\$filter='; Reply = { @{ value = @(@{ id = '77777777-7777-7777-7777-777777777777' }) } } })

        { & $script:Body $script:Job ([pscustomobject]@{ group = $script:GroupId; displayname = 'Marketing' }) } |
        Should -Throw "An Entra ID group named 'Marketing' already exists (77777777-7777-7777-7777-777777777777)*"
        (& $script:Sent PATCH '.').Count | Should -Be 0
    }

    It 'does not look for duplicates when the name is unchanged' {
        & $script:Body $script:Job ([pscustomobject]@{ group = $script:GroupId; displayname = 'Sales'; description = 'x' })

        (& $script:Sent GET '\$filter=').Count | Should -Be 0
    }

    It 'changes nothing, and still writes back, when every field is empty' {
        & $script:Body $script:Job ([pscustomobject]@{ group = $script:GroupId; displayname = ''; description = '' })

        (& $script:Sent PATCH '.').Count | Should -Be 0
        $script:Logged[-1].Message | Should -Be 'Entra group update asked for no change'
        $script:Calls.Count | Should -Be 1
    }

    It 'asks the loop to retry when Graph does not know the group yet' {
        $script:Routes.Insert(0, [pscustomobject]@{ Method = 'GET'; Uri = "groups/$script:GroupId\?"; Reply = { throw (New-NotFound) } })

        { & $script:Body $script:Job ([pscustomobject]@{ group = $script:GroupId; description = 'x' }) } | Should -Throw "No Entra ID group*" -ErrorId 'RmaJobRetry,*'
    }

    It 'refuses a payload it cannot update from' -ForEach @(
        @{ Payload = @{ description = 'x' }; Field = 'group' }
        @{ Payload = @{ group = 'Sales' }; Field = 'group' }
        @{ Payload = @{ group = '66666666-6666-6666-6666-666666666666'; mailnickname = 'sales team' }; Field = 'mailnickname' }
        @{ Payload = @{ group = '66666666-6666-6666-6666-666666666666'; displayname = 'x' * 257 }; Field = 'displayname' }
    ) {
        { & $script:Body $script:Job ([pscustomobject] $Payload) } | Should -Throw "Payload field '$Field'*"
        $script:Graph.Count | Should -Be 0
    }

    It 'fails, saying a rerun is safe, when ServiceNow does not record it' {
        $script:WriteStatus = 'error'

        { & $script:Body $script:Job ([pscustomobject]@{ group = $script:GroupId; description = 'x' }) } | Should -Throw '*Running the job again is safe*'
    }
}
