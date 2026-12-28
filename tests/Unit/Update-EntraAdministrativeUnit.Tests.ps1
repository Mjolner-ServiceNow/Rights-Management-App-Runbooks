#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The runbook requires the Microsoft.Graph modules, which CI does not have, so its body is
# taken from the AST (tests/Helpers/RunbookBody.ps1) and run against a stand-in for
# Invoke-MgGraphRequest that answers from the routes each test sets. ServiceNow is a mock
# of Invoke-RmaRestMethod that answers as the insertMultiple endpoints do.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Update-EntraAdministrativeUnit.ps1'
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

Describe 'Update-EntraAdministrativeUnit' -Tag 'Unit' {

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
        $script:UnitId = '88888888-8888-8888-8888-888888888888'
        $script:Current = @{ id = $script:UnitId; displayName = 'Sales'; description = 'Sales people'; membershipType = 'Dynamic'; membershipRule = '(user.department -eq "Sales")'; membershipRuleProcessingState = 'On' }
        & $script:Route GET "^v1\.0/directory/administrativeUnits/$script:UnitId\?" { $script:Current }
        & $script:Route GET '^v1\.0/directory/administrativeUnits\?\$filter=' { @{ value = @() } }
        & $script:Route PATCH "^v1\.0/directory/administrativeUnits/$script:UnitId$" { $sent = $args[1]; foreach ($k in $sent.Keys) { $script:Current[$k] = $sent[$k] } }
    }

    It 'handles the Update-EntraAdministrativeUnit command' {
        $script:Command | Should -Be 'Update-EntraAdministrativeUnit'
    }

    It 'sends the changes in one request and writes the unit back with its id and the sys_id' {
        & $script:Body $script:Job ([pscustomobject]@{
                action = 'Update-EntraAdministrativeUnit'; organizationalunit = $script:UnitId; displayname = 'Sales EU'; description = ''
                membershiptype = 'Dynamic'; membershiprule = '(user.department -eq "EU Sales")'; membershipruleprocessingstate = 'Paused'; sysid = 'e' * 32
            })

        $body = @(& $script:Sent PATCH "administrativeUnits/$script:UnitId$")[0].Body
        $body.displayName | Should -Be 'Sales EU'
        $body.Keys | Should -Contain 'description'
        $body.description | Should -BeNullOrEmpty -Because 'present and empty clears it'
        $body.membershipRule | Should -Be '(user.department -eq "EU Sales")'
        $body.membershipRuleProcessingState | Should -Be 'Paused'

        $script:Calls[0].Uri | Should -Be "https://contoso.service-now.com/api/x_autps_active_dir/domain/$('d' * 32)/entraidadministrativeunit/insertMultiple"
        $back = $script:Calls[0].Body[0]
        $back.id | Should -Be $script:UnitId -Because '1.0 wrote back an id it never set'
        $back.sysid | Should -Be ('e' * 32)
        $back.name | Should -Be 'Sales EU'
    }

    It 'makes a unit assigned without its rule' {
        & $script:Body $script:Job ([pscustomobject]@{ organizationalunit = $script:UnitId; membershiptype = 'Assigned'; membershiprule = 'ignored' })

        $body = @(& $script:Sent PATCH '.')[0].Body
        $body.membershipType | Should -Be 'Assigned'
        $body.Keys | Should -Contain 'membershipRule'
        $body.membershipRule | Should -BeNullOrEmpty
    }

    It 'leaves the membership and the description when the payload has neither' {
        & $script:Body $script:Job ([pscustomobject]@{ organizationalunit = $script:UnitId; displayname = 'Sales EU' })

        $body = @(& $script:Sent PATCH '.')[0].Body
        @($body.Keys) | Should -Be @('displayName')
    }

    It 'fails, without changing, when another unit has the new name' {
        $script:Routes.Insert(0, [pscustomobject]@{ Method = 'GET'; Uri = '\$filter='; Reply = { @{ value = @(@{ id = '99999999-9999-9999-9999-999999999999' }) } } })

        { & $script:Body $script:Job ([pscustomobject]@{ organizationalunit = $script:UnitId; displayname = 'Marketing' }) } |
        Should -Throw "An Entra ID administrative unit named 'Marketing' already exists*"
        (& $script:Sent PATCH '.').Count | Should -Be 0
    }

    It 'asks the loop to retry when Graph does not know the unit yet' {
        $script:Routes.Insert(0, [pscustomobject]@{ Method = 'GET'; Uri = "administrativeUnits/$script:UnitId\?"; Reply = { throw (New-NotFound) } })

        { & $script:Body $script:Job ([pscustomobject]@{ organizationalunit = $script:UnitId; displayname = 'x' }) } | Should -Throw 'No Entra ID administrative unit*' -ErrorId 'RmaJobRetry,*'
    }

    It 'refuses a payload it cannot update from' -ForEach @(
        @{ Payload = @{ displayname = 'x' }; Field = 'organizationalunit' }
        @{ Payload = @{ organizationalunit = 'Sales' }; Field = 'organizationalunit' }
        @{ Payload = @{ organizationalunit = '88888888-8888-8888-8888-888888888888'; membershiptype = 'Hybrid' }; Field = 'membershiptype' }
        @{ Payload = @{ organizationalunit = '88888888-8888-8888-8888-888888888888'; membershiptype = 'Dynamic' }; Field = 'membershiprule' }
    ) {
        { & $script:Body $script:Job ([pscustomobject] $Payload) } | Should -Throw "Payload field '$Field'*"
        $script:Graph.Count | Should -Be 0
    }

    It 'fails, saying a rerun is safe, when ServiceNow does not record it' {
        $script:WriteStatus = 'error'

        { & $script:Body $script:Job ([pscustomobject]@{ organizationalunit = $script:UnitId; displayname = 'x' }) } | Should -Throw '*Running the job again is safe*'
    }
}
