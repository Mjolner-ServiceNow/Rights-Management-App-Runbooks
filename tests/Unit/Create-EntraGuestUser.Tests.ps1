#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The runbook requires the Microsoft.Graph modules, which CI does not have, so its body is
# taken from the AST (tests/Helpers/RunbookBody.ps1) and run against a stand-in for
# Invoke-MgGraphRequest that answers from the routes each test sets. ServiceNow is a mock
# of Invoke-RmaRestMethod that answers as the insertMultiple endpoints do.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Create-EntraGuestUser.ps1'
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

Describe 'Create-EntraGuestUser' -Tag 'Unit' {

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
        $script:GuestId = '44444444-4444-4444-4444-444444444444'
        & $script:Route POST '^v1\.0/invitations$' { @{ invitedUser = @{ id = $script:GuestId } } }
        & $script:Route GET "^v1\.0/users/$script:GuestId\?\`$select=accountEnabled" {
            @{ id = $script:GuestId; userPrincipalName = 'ann_fabrikam.com#EXT#@contoso.onmicrosoft.com'; displayName = 'Ann'; userType = 'Guest'; businessPhones = @() }
        }
        Mock Start-Sleep {}
        $script:Payload = [pscustomobject]@{
            action = 'Create-EntraGuestUser'; email = 'ann@fabrikam.com'; url = 'https://contoso.sharepoint.com'; username = 'Ann'
            message = 'Welcome'; companyname = 'Fabrikam'; manager = 'boss@contoso.com'; sponsor = $script:SponsorId; usersysid = 'a' * 32
        }
    }

    It 'handles the Create-EntraGuestUser command' {
        $script:Command | Should -Be 'Create-EntraGuestUser'
    }

    It 'invites the guest with the message, sets company, manager and sponsor, and writes it back' {
        & $script:Body $script:Job $script:Payload

        $invite = (& $script:Sent POST 'invitations')[0].Body
        $invite.invitedUserEmailAddress | Should -Be 'ann@fabrikam.com'
        $invite.inviteRedirectUrl | Should -Be 'https://contoso.sharepoint.com'
        $invite.invitedUserDisplayName | Should -Be 'Ann'
        $invite.sendInvitationMessage | Should -BeTrue
        $invite.invitedUserMessageInfo.customizedMessageBody | Should -Be 'Welcome'

        (& $script:Sent PATCH "users/$script:GuestId$")[0].Body.companyName | Should -Be 'Fabrikam'
        (& $script:Sent PUT 'manager/\$ref$')[0].Body['@odata.id'] | Should -Be "https://graph.microsoft.com/v1.0/users/$script:BossId"
        (& $script:Sent POST 'sponsors/\$ref$')[0].Body['@odata.id'] | Should -Be "https://graph.microsoft.com/v1.0/users/$script:SponsorId"

        $script:Calls[0].Uri | Should -Be "https://contoso.service-now.com/api/x_autps_active_dir/domain/$('d' * 32)/entraiduser/insertMultiple"
        $script:Calls[0].Body[0].sysid | Should -Be ('a' * 32)
        $script:Calls[0].Body[0].objectguid | Should -Be $script:GuestId
        $script:Calls[0].Body[0].usertype | Should -Be 'Guest'
    }

    It 'sends no e-mail, uses the default landing page and writes nothing back for a bare payload' {
        & $script:Body $script:Job ([pscustomobject]@{ email = 'ann@fabrikam.com' })

        $invite = (& $script:Sent POST 'invitations')[0].Body
        $invite.sendInvitationMessage | Should -BeFalse
        $invite.inviteRedirectUrl | Should -Be 'https://myapps.microsoft.com'
        $invite.Keys | Should -Not -Contain 'invitedUserMessageInfo'
        (& $script:Sent PATCH '.').Count | Should -Be 0
        $script:Calls.Count | Should -Be 0 -Because 'without usersysid Import-EntraUsers brings the guest in'
    }

    It 'does not add a sponsor the guest already has' {
        $script:Routes.Insert(0, [pscustomobject]@{ Method = 'GET'; Uri = '/sponsors\?'; Reply = { @{ value = @(@{ id = $script:SponsorId }) } } })

        & $script:Body $script:Job $script:Payload

        (& $script:Sent POST 'sponsors').Count | Should -Be 0
    }

    It 'tries again while Graph does not know the new guest yet' {
        $script:Tries = 0
        $script:Routes.Insert(0, [pscustomobject]@{ Method = 'PATCH'; Uri = "users/$script:GuestId$"; Reply = { $script:Tries++; if ($script:Tries -lt 3) { throw (New-NotFound) } } })

        & $script:Body $script:Job $script:Payload

        $script:Tries | Should -Be 3
        Should -Invoke Start-Sleep -Times 2 -Exactly
    }

    It 'fails, saying the guest exists, when a step keeps failing' {
        $script:Routes.Insert(0, [pscustomobject]@{ Method = 'PUT'; Uri = 'manager'; Reply = { throw (New-NotFound) } })

        { & $script:Body $script:Job $script:Payload } | Should -Throw "Entra ID guest $script:GuestId was invited, but setting the manager failed*Running the job again is safe."
        Should -Invoke Start-Sleep -Times 5 -Exactly
    }

    It 'fails, without inviting, when the <What> does not exist' -ForEach @(
        @{ What = 'manager'; Pattern = 'boss' }
        @{ What = 'sponsor'; Pattern = '33333333' }
    ) {
        $script:Routes.Insert(0, [pscustomobject]@{ Method = 'GET'; Uri = $Pattern; Reply = { throw (New-NotFound) } })

        { & $script:Body $script:Job $script:Payload } | Should -Throw "No Entra ID user * ($What)*"
        (& $script:Sent POST 'invitations').Count | Should -Be 0
    }

    It 'refuses a payload it cannot invite from' -ForEach @(
        @{ Change = @{ email = '' }; Field = 'email' }
        @{ Change = @{ email = 'not-an-address' }; Field = 'email' }
        @{ Change = @{ url = 'http://contoso.com' }; Field = 'url' }
        @{ Change = @{ manager = 'not a user' }; Field = 'manager' }
    ) {
        foreach ($key in $Change.Keys) { $script:Payload.$key = $Change[$key] }

        { & $script:Body $script:Job $script:Payload } | Should -Throw "Payload field '$Field'*"
        $script:Graph.Count | Should -Be 0
    }

    It 'fails when Graph does not say which user it made' {
        $script:Routes.Insert(0, [pscustomobject]@{ Method = 'POST'; Uri = 'invitations'; Reply = { @{ status = 'PendingAcceptance' } } })

        { & $script:Body $script:Job $script:Payload } | Should -Throw "Graph accepted the invitation for 'ann@fabrikam.com' but did not say*"
    }

    It 'fails, saying a rerun is safe, when ServiceNow does not record it' {
        $script:WriteStatus = 'error'

        { & $script:Body $script:Job $script:Payload } | Should -Throw "Entra ID guest $script:GuestId was invited, but ServiceNow did not record it. Running the job again is safe*"
    }
}
