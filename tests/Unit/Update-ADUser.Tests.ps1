#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The runbook requires the ActiveDirectory module, which CI does not have, so its body is
# taken from the AST (tests/Helpers/RunbookBody.ps1) and run against the stand-ins in
# tests/Helpers/AdStubs.ps1. ServiceNow is a mock of Invoke-RmaRestMethod that answers as
# the insertMultiple endpoints do.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    . (Join-Path $PSScriptRoot '../Helpers/AdStubs.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Update-ADUser.ps1'
    $script:Body = Get-RunbookBody -Path $path
    $script:Command = Get-RunbookCommand -Path $path

    function script:New-NotFound { [RmaTest.ADIdentityNotFoundException]::new('Cannot find an object with identity.') }
}

AfterAll {
    Remove-RmaAdStub
}

Describe 'Update-ADUser' -Tag 'Unit' {

    BeforeEach {
        # The script-scope variables the body reads, as the runbook sets them before the loop.
        $script:server = @{
            Server     = 'dc01.contoso.com'
            Credential = [pscredential]::new('CONTOSO\svc-rma', [securestring]::new())
        }
        $script:context = [pscustomobject]@{ BaseUri = 'https://contoso.service-now.com'; Headers = @{ Authorization = 'Basic x' } }
        $script:DomainId = 'd' * 32
        $script:Job = [pscustomobject]@{ sys_id = 'f' * 32 }

        $script:Logged = [System.Collections.Generic.List[object]]::new()
        Mock Write-RmaLog { $script:Logged.Add([pscustomobject]@{ Level = $Level; Message = $Message; Data = $Data }) }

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
        $script:UserGuid = [guid]'11111111-1111-1111-1111-111111111111'
        $script:UserObject = [pscustomobject]@{
            ObjectGUID = $script:UserGuid; SamAccountName = 'jdoe'; Name = 'Jane Doe'; DisplayName = 'Jane Doe'
            DistinguishedName = 'CN=Jane Doe,OU=Staff,DC=contoso,DC=com'; ObjectClass = 'user'; Enabled = $true
            GivenName = 'Jane'; Surname = 'Doe'; UserPrincipalName = 'jdoe@contoso.com'; lastLogon = 0
            Manager = 'CN=Boss,OU=Staff,DC=contoso,DC=com'; Title = 'Engineer'
        }
        Mock Get-ADUser { $script:UserObject } -ParameterFilter { $Identity -in 'jdoe', $script:UserGuid }
        Mock Get-ADUser { [pscustomobject]@{ DistinguishedName = 'CN=New Boss,OU=Staff,DC=contoso,DC=com' } } -ParameterFilter { $Identity -eq 'newboss' }
        Mock Get-ADRootDSE { [pscustomobject]@{ schemaNamingContext = 'CN=Schema,CN=Configuration,DC=contoso,DC=com' } }
        Mock Get-ADObject { 1..10 | ForEach-Object { [pscustomobject]@{ lDAPDisplayName = "extensionAttribute$_" } } }
        $script:Change = $null
        Mock Set-ADUser { $script:Change = $PesterBoundParameters }
    }

    It 'handles the Update-ADUser command' {
        $script:Command | Should -Be 'Update-ADUser'
    }

    It 'sets, clears and leaves attributes in one call, and writes the user back with the sys_id' {
        & $script:Body $script:Job ([pscustomobject]@{
                action = 'Update-ADUser'; user = 'jdoe'; title = 'Lead'; department = ''; country = 'dk'; englishname = 'Denmark'
                iso = '208'; passwordneverexpires = 'false'; manager = 'newboss'; extensionattribute2 = 'x'; extensionattribute4 = ''
                extensionattribute12 = 'not in schema'; samaccountname = 'ignored'; usersysid = 'a' * 32
            })

        Should -Invoke Set-ADUser -Times 1 -Exactly
        $c = $script:Change
        $c.Identity | Should -Be $script:UserGuid
        $c.Replace['title'] | Should -Be 'Lead'
        $c.Replace['c'] | Should -Be 'DK'
        $c.Replace['co'] | Should -Be 'Denmark'
        $c.Replace['countryCode'] | Should -Be 208
        $c.Replace['extensionAttribute2'] | Should -Be 'x'
        $c.Replace.Keys | Should -Not -Contain 'extensionAttribute12' -Because 'the schema does not have it'
        $c.Clear | Should -Be @('department', 'extensionAttribute4')
        $c.PasswordNeverExpires | Should -BeFalse
        $c.Manager | Should -Be 'CN=New Boss,OU=Staff,DC=contoso,DC=com'
        $c.Keys | Should -Not -Contain 'SamAccountName'

        $script:Logged[-1].Data.ignored | Should -Be 'samaccountname'
        $script:Logged[-1].Data.notInSchema | Should -Be 'extensionAttribute12'
        $script:Calls[0].Uri | Should -Be "https://contoso.service-now.com/api/x_autps_active_dir/domain/$('d' * 32)/aduser/insertMultiple"
        $script:Calls[0].Body[0].sysid | Should -Be ('a' * 32)
        $script:Calls[0].Body[0].objectguid | Should -Be "$script:UserGuid"
    }

    It 'clears the country, its name and its code together' {
        & $script:Body $script:Job ([pscustomobject]@{ user = 'jdoe'; country = '' })

        $script:Change.Clear | Should -Be @('c', 'co', 'countryCode')
    }

    It 'never clears the manager or the user principal name' {
        & $script:Body $script:Job ([pscustomobject]@{ user = 'jdoe'; manager = ''; userprincipalname = ''; title = 'Lead' })

        $script:Change.Keys | Should -Not -Contain 'Manager'
        $script:Change.Keys | Should -Not -Contain 'UserPrincipalName'
        $script:Change.Keys | Should -Not -Contain 'Clear'
    }

    It 'changes nothing, and still writes back, when no listed field is in the payload' {
        & $script:Body $script:Job ([pscustomobject]@{ user = 'jdoe'; enabled = 'false' })

        Should -Invoke Set-ADUser -Times 0 -Exactly
        Should -Invoke Get-ADRootDSE -Times 0 -Exactly
        $script:Logged[-1].Message | Should -Be 'AD user update asked for no change'
        $script:Calls.Count | Should -Be 1
    }

    It 'fails, without changing anything, when the <What> does not exist' -ForEach @(
        @{ What = 'user'; Identity = 'jdoe' }
        @{ What = 'manager'; Identity = 'newboss' }
    ) {
        Mock Get-ADUser { throw (New-NotFound) } -ParameterFilter { $Identity -eq $script:Missing }
        $script:Missing = $Identity

        { & $script:Body $script:Job ([pscustomobject]@{ user = 'jdoe'; manager = 'newboss' }) } | Should -Throw "No Active Directory user '$Identity' ($What)*"
        Should -Invoke Set-ADUser -Times 0 -Exactly
    }

    It 'refuses a value it cannot set' -ForEach @(
        @{ Payload = @{ title = 'x' }; Field = 'user' }
        @{ Payload = @{ user = 'jdoe'; country = 'Denmark' }; Field = 'country' }
        @{ Payload = @{ user = 'jdoe'; country = 'DK'; iso = 'DNK' }; Field = 'iso' }
        @{ Payload = @{ user = 'jdoe'; cannotchangepassword = 'yes' }; Field = 'cannotchangepassword' }
        @{ Payload = @{ user = 'jdoe'; userprincipalname = 'jdoe' }; Field = 'userprincipalname' }
    ) {
        { & $script:Body $script:Job ([pscustomobject] $Payload) } | Should -Throw "Payload field '$Field'*"
        Should -Invoke Set-ADUser -Times 0 -Exactly
    }

    It 'fails, saying a rerun is safe, when ServiceNow does not record it' {
        $script:WriteStatus = 'error'

        { & $script:Body $script:Job ([pscustomobject]@{ user = 'jdoe'; title = 'Lead' }) } |
        Should -Throw "AD user 'jdoe' was updated, but ServiceNow did not record it. Running the job again is safe*"
    }
}
