#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The runbook requires the Microsoft.Graph modules, which CI does not have, so its body is
# taken from the AST (tests/Helpers/RunbookBody.ps1) and run against a stand-in for
# Invoke-MgGraphRequest that answers from the routes each test sets. ServiceNow is a mock
# of Invoke-RmaRestMethod that answers as the insertMultiple endpoints do.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Update-EntraUser.ps1'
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

Describe 'Update-EntraUser' -Tag 'Unit' {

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
        $script:UserId = '11111111-1111-1111-1111-111111111111'
        $script:BossId = '22222222-2222-2222-2222-222222222222'
        $script:SponsorId = '33333333-3333-3333-3333-333333333333'
        & $script:Route GET "^v1\.0/users/(boss%40contoso\.com|$script:BossId)\?" { @{ id = $script:BossId; userPrincipalName = 'boss@contoso.com' } }
        & $script:Route GET "^v1\.0/users/(sponsor%40contoso\.com|$script:SponsorId)\?" { @{ id = $script:SponsorId; userPrincipalName = 'sponsor@contoso.com' } }
        & $script:Route GET "/sponsors\?" { @{ value = @() } }
        & $script:Route GET "/authentication/phoneMethods$" { @{ value = @() } }
        & $script:Route GET "^v1\.0/users/(jdoe%40contoso\.com|$script:UserId)\?\`$select=id," { @{ id = $script:UserId; userPrincipalName = 'jdoe@contoso.com'; userType = 'Member' } }
        & $script:Route GET "^v1\.0/users/$script:UserId\?\`$select=accountEnabled" {
            @{ id = $script:UserId; userPrincipalName = 'jdoe@contoso.com'; displayName = 'Jane Doe'; jobTitle = 'Lead'; businessPhones = @(); accountEnabled = $true; userType = 'Member' }
        }
    }

    It 'handles the Update-EntraUser command' {
        $script:Command | Should -Be 'Update-EntraUser'
    }

    It 'sends the listed properties in one request, sets manager, sponsor and mfa, and writes the user back' {
        & $script:Body $script:Job ([pscustomobject]@{
                action = 'Update-EntraUser'; user = $script:UserId; title = 'Lead'; department = ''; city = 'Odense'; country = 'Denmark'
                officephone = '+45 1234'; preferredlanguage = 'Danish'; manager = 'boss@contoso.com'; sponsor = $script:SponsorId
                mfa = '+45 5555 0100'; enabled = 'true'; usersysid = 'a' * 32
            })

        $patch = @(& $script:Sent PATCH "users/$script:UserId$")
        $patch.Count | Should -Be 1
        $body = $patch[0].Body
        $body.jobTitle | Should -Be 'Lead'
        $body.city | Should -Be 'Odense'
        $body.country | Should -Be 'Denmark'
        $body.businessPhones | Should -Be @('+45 1234')
        $body.preferredLanguage | Should -Be 'da-DK'
        $body.Keys | Should -Not -Contain 'department' -Because 'an empty field leaves the property, as in 1.0'

        (& $script:Sent PUT 'manager/\$ref$')[0].Body['@odata.id'] | Should -Be "https://graph.microsoft.com/v1.0/users/$script:BossId"
        (& $script:Sent POST 'sponsors/\$ref$').Count | Should -Be 1
        (& $script:Sent POST 'phoneMethods$')[0].Body.phoneNumber | Should -Be '+45 5555 0100'

        $script:Logged[-1].Message | Should -Be 'Entra user updated'
        $script:Logged[-1].Data.ignored | Should -Be 'enabled'
        ($script:Logged | ConvertTo-Json -Depth 5) | Should -Not -Match '5555' -Because 'the number is never logged'
        $script:Calls[0].Uri | Should -Be "https://contoso.service-now.com/api/x_autps_active_dir/domain/$('d' * 32)/entraiduser/insertMultiple"
        $script:Calls[0].Body[0].sysid | Should -Be ('a' * 32)
        $script:Calls[0].Body[0].title | Should -Be 'Lead'
    }

    It 'resolves the preferred language <Language> with country <Country> to <Expected>' -ForEach @(
        @{ Language = 'de-AT'; Country = ''; Expected = 'de-AT' }
        @{ Language = 'German'; Country = 'Switzerland'; Expected = 'de-CH' }
        @{ Language = 'French'; Country = 'BE'; Expected = 'fr-BE' }
    ) {
        & $script:Body $script:Job ([pscustomobject]@{ user = $script:UserId; preferredlanguage = $Language; country = $Country })

        (& $script:Sent PATCH "users/$script:UserId$")[0].Body.preferredLanguage | Should -Be $Expected
    }

    It 'makes the sponsor in the payload the only one' {
        $script:Routes.Insert(0, [pscustomobject]@{ Method = 'GET'; Uri = '/sponsors\?'; Reply = { @{ value = @(@{ id = $script:SponsorId }, @{ id = '55555555-5555-5555-5555-555555555555' }) } } })

        & $script:Body $script:Job ([pscustomobject]@{ user = $script:UserId; sponsor = $script:SponsorId })

        (& $script:Sent POST 'sponsors').Count | Should -Be 0
        @(& $script:Sent DELETE 'sponsors/55555555-5555-5555-5555-555555555555/\$ref$').Count | Should -Be 1
    }

    It 'changes the mobile method by its id, and leaves one that already has the number' -ForEach @(
        @{ Stored = '+45 5555 0199'; Patches = 1 }
        @{ Stored = '+45 55550100'; Patches = 0 }
    ) {
        $script:Stored = $Stored
        $script:Routes.Insert(0, [pscustomobject]@{ Method = 'GET'; Uri = 'phoneMethods$'; Reply = { @{ value = @(@{ id = 'm1'; phoneType = 'mobile'; phoneNumber = $script:Stored }) } } })

        & $script:Body $script:Job ([pscustomobject]@{ user = $script:UserId; mfa = '+45 5555 0100' })

        @(& $script:Sent PATCH 'phoneMethods/m1$').Count | Should -Be $Patches
        @(& $script:Sent POST 'phoneMethods').Count | Should -Be 0
    }

    It 'keeps the number out of a refusal from Graph' {
        $script:Routes.Insert(0, [pscustomobject]@{ Method = 'POST'; Uri = 'phoneMethods$'; Reply = { throw [System.Exception]::new('Invalid phone number +45 5555 0100.') } })

        $thrown = { & $script:Body $script:Job ([pscustomobject]@{ user = $script:UserId; mfa = '+45 5555 0100' }) } | Should -Throw -PassThru
        $thrown.Exception.Message | Should -Be 'Invalid phone number <mfa>.'
    }

    It 'changes nothing, and still writes back, when no listed field has a value' {
        & $script:Body $script:Job ([pscustomobject]@{ user = $script:UserId; title = ''; accountenabled = 'false' })

        (& $script:Sent PATCH '.').Count | Should -Be 0
        $script:Logged[-1].Message | Should -Be 'Entra user update asked for no change'
        $script:Calls.Count | Should -Be 1
    }

    It 'asks the loop to retry when Graph does not know the user yet' {
        $script:Routes.Insert(0, [pscustomobject]@{ Method = 'GET'; Uri = "users/$script:UserId\?"; Reply = { throw (New-NotFound) } })

        { & $script:Body $script:Job ([pscustomobject]@{ user = $script:UserId; title = 'Lead' }) } | Should -Throw "No Entra ID user '$script:UserId' (user)*" -ErrorId 'RmaJobRetry,*'
    }

    It 'fails, without changing anything, when the manager does not exist' {
        $script:Routes.Insert(0, [pscustomobject]@{ Method = 'GET'; Uri = 'boss'; Reply = { throw (New-NotFound) } })

        { & $script:Body $script:Job ([pscustomobject]@{ user = $script:UserId; title = 'Lead'; manager = 'boss@contoso.com' }) } | Should -Throw "No Entra ID user 'boss@contoso.com' (manager)*"
        (& $script:Sent PATCH '.').Count | Should -Be 0
    }

    It 'refuses a value it cannot set' -ForEach @(
        @{ Payload = @{ title = 'Lead' }; Field = 'user' }
        @{ Payload = @{ user = 'not a user' }; Field = 'user' }
        @{ Payload = @{ user = '11111111-1111-1111-1111-111111111111'; usagelocation = 'Denmark' }; Field = 'usagelocation' }
        @{ Payload = @{ user = '11111111-1111-1111-1111-111111111111'; userprincipalname = 'jdoe' }; Field = 'userprincipalname' }
        @{ Payload = @{ user = '11111111-1111-1111-1111-111111111111'; preferredlanguage = 'Klingon' }; Field = 'preferredlanguage' }
    ) {
        { & $script:Body $script:Job ([pscustomobject] $Payload) } | Should -Throw "Payload field '$Field'*"
        $script:Graph.Count | Should -Be 0
    }

    It 'fails, saying a rerun is safe, when ServiceNow does not record it' {
        $script:WriteStatus = 'error'

        { & $script:Body $script:Job ([pscustomobject]@{ user = $script:UserId; title = 'Lead' }) } |
        Should -Throw "Entra ID user 'jdoe@contoso.com' was updated, but ServiceNow did not record it. Running the job again is safe*"
    }
}
