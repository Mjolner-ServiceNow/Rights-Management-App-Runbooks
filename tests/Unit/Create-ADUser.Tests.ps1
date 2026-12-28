#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The runbook requires the ActiveDirectory module, which CI does not have, so its body is
# taken from the AST (tests/Helpers/RunbookBody.ps1) and run against the stand-ins in
# tests/Helpers/AdStubs.ps1. ServiceNow is a mock of Invoke-RmaRestMethod that answers as
# the insertMultiple endpoints do.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    . (Join-Path $PSScriptRoot '../Helpers/AdStubs.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Create-ADUser.ps1'
    $script:Body = Get-RunbookBody -Path $path
    $script:Command = Get-RunbookCommand -Path $path

    function script:New-NotFound { [RmaTest.ADIdentityNotFoundException]::new('Cannot find an object with identity.') }
}

AfterAll {
    Remove-RmaAdStub
}

Describe 'Create-ADUser' -Tag 'Unit' {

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
        Mock Get-ADDomain { [pscustomobject]@{ DNSRoot = 'contoso.com'; UsersContainer = 'CN=Users,DC=contoso,DC=com'; DistinguishedName = 'DC=contoso,DC=com' } }
        Mock Get-ADObject { [pscustomobject]@{ DistinguishedName = 'OU=Staff,DC=contoso,DC=com' } } -ParameterFilter { $Identity }
        Mock Get-ADObject {} -ParameterFilter { $LDAPFilter }
        Mock Get-ADUser { [pscustomobject]@{ DistinguishedName = 'CN=Boss,OU=Staff,DC=contoso,DC=com' } } -ParameterFilter { $Identity -eq 'boss' }
        Mock Get-ADUser { $script:UserObject } -ParameterFilter { $Identity -eq $script:UserGuid }
        $script:Created = $null
        Mock New-ADUser { $script:Created = $PesterBoundParameters; [pscustomobject]@{ ObjectGUID = $script:UserGuid } }

        $script:Payload = [pscustomobject]@{
            action = 'Create-ADUser'; username = 'jdoe'; password = 'S3cret! pass'; givenname = 'Jane'; surname = 'Doe'
            path = 'OU=Staff,DC=contoso,DC=com'; manager = 'boss'; title = 'Engineer'; city = ''; country = 'dk'
            englishname = 'Denmark'; iso = '208'; preferredlanguage = 'da-DK'; expirationdate = '2027-06-30'
            extensionattribute3 = 'cost-42'; usersysid = 'a' * 32
        }
    }

    It 'handles the Create-ADUser command' {
        $script:Command | Should -Be 'Create-ADUser'
    }

    It 'creates the user with all its attributes in one call and writes it back with the sys_id' {
        & $script:Body $script:Job $script:Payload

        Should -Invoke New-ADUser -Times 1 -Exactly
        $c = $script:Created
        $c.Name | Should -Be 'Jane Doe'
        $c.DisplayName | Should -Be 'Jane Doe'
        $c.SamAccountName | Should -Be 'jdoe'
        $c.UserPrincipalName | Should -Be 'jdoe@contoso.com'
        $c.Path | Should -Be 'OU=Staff,DC=contoso,DC=com'
        $c.Manager | Should -Be 'CN=Boss,OU=Staff,DC=contoso,DC=com'
        $c.Title | Should -Be 'Engineer'
        $c.Keys | Should -Not -Contain 'City' -Because 'an empty field is not passed'
        $c.Enabled | Should -BeTrue
        $c.AccountExpirationDate | Should -Be ([datetime] '2027-06-30')
        $c.OtherAttributes['c'] | Should -Be 'DK'
        $c.OtherAttributes['co'] | Should -Be 'Denmark'
        $c.OtherAttributes['countryCode'] | Should -Be 208
        $c.OtherAttributes['preferredLanguage'] | Should -Be 'da-DK'
        $c.OtherAttributes['extensionAttribute3'] | Should -Be 'cost-42'
        $c.AccountPassword | Should -BeOfType [securestring]
        [pscredential]::new('x', $c.AccountPassword).GetNetworkCredential().Password | Should -Be 'S3cret! pass'
        $c.Server | Should -Be 'dc01.contoso.com'

        $script:Calls.Count | Should -Be 1
        $script:Calls[0].Uri | Should -Be "https://contoso.service-now.com/api/x_autps_active_dir/domain/$('d' * 32)/aduser/insertMultiple"
        $back = $script:Calls[0].Body[0]
        $back.sysid | Should -Be ('a' * 32)
        $back.objectguid | Should -Be "$script:UserGuid"
        $back.samaccountname | Should -Be 'jdoe'
        $back.manager | Should -Be 'CN=Boss,OU=Staff,DC=contoso,DC=com'
        $back.lastlogon | Should -Be ''
        $script:Logged[-1].Message | Should -Be 'AD user created'
        ($script:Logged | ConvertTo-Json -Depth 5) | Should -Not -Match 'S3cret' -Because 'the password is never logged'
    }

    It 'uses the Users container and the given UPN suffix when the payload says so' {
        & $script:Body $script:Job ([pscustomobject]@{ username = 'jdoe'; password = 'x'; domainname = 'corp.contoso.com' })

        $script:Created.Path | Should -Be 'CN=Users,DC=contoso,DC=com'
        $script:Created.UserPrincipalName | Should -Be 'jdoe@corp.contoso.com'
        $script:Created.Name | Should -Be 'jdoe' -Because 'without a given name or surname the username is the name'
        $script:Created.Keys | Should -Not -Contain 'OtherAttributes'
        $script:Calls[0].Body[0].PSObject.Properties.Name | Should -Not -Contain 'sysid'
    }

    It 'adds the username to the name when the OU already holds that name' {
        Mock Get-ADObject { [pscustomobject]@{ DistinguishedName = 'CN=Jane Doe,OU=Staff,DC=contoso,DC=com' } } -ParameterFilter { $LDAPFilter -eq '(cn=Jane Doe)' }

        & $script:Body $script:Job $script:Payload

        Should -Invoke Get-ADObject -Times 1 -Exactly -ParameterFilter { $LDAPFilter -eq '(cn=Jane Doe)' -and $SearchBase -eq 'OU=Staff,DC=contoso,DC=com' -and $SearchScope -eq 'OneLevel' }
        $script:Created.Name | Should -Be 'Jane Doe (jdoe)'
        $script:Created.DisplayName | Should -Be 'Jane Doe'
    }

    It 'fails, without creating, when the sAMAccountName or UPN is taken' {
        Mock Get-ADObject { [pscustomobject]@{ DistinguishedName = 'CN=Other,DC=contoso,DC=com' } } -ParameterFilter { $LDAPFilter -like '(|(sAMAccountName=*' }

        { & $script:Body $script:Job $script:Payload } | Should -Throw "The sAMAccountName 'jdoe' or the user principal name 'jdoe@contoso.com' is already used by CN=Other,DC=contoso,DC=com*"
        Should -Invoke New-ADUser -Times 0 -Exactly
    }

    It 'escapes the name in the LDAP filters' {
        & $script:Body $script:Job ([pscustomobject]@{ username = 'jdoe'; password = 'x'; givenname = 'Jane (*)' })

        Should -Invoke Get-ADObject -Times 1 -Exactly -ParameterFilter { $LDAPFilter -eq '(cn=Jane \28\2a\29)' }
    }

    It 'fails, without creating, when the manager does not exist' {
        Mock Get-ADUser { throw (New-NotFound) } -ParameterFilter { $Identity -eq 'boss' }

        { & $script:Body $script:Job $script:Payload } | Should -Throw "No Active Directory user 'boss' to be the manager*"
        Should -Invoke New-ADUser -Times 0 -Exactly
    }

    It 'fails, without asking the directory, on a payload it cannot create a user from' -ForEach @(
        @{ Change = @{ username = '' }; Field = 'username' }
        @{ Change = @{ username = 'averyveryverylongusername' }; Field = 'username' }
        @{ Change = @{ username = 'j/doe' }; Field = 'username' }
        @{ Change = @{ password = '' }; Field = 'password' }
        @{ Change = @{ country = 'DNK' }; Field = 'country' }
        @{ Change = @{ iso = 'DK' }; Field = 'iso' }
        @{ Change = @{ expirationdate = '30/06/2027' }; Field = 'expirationdate' }
        @{ Change = @{ domainname = 'contoso com' }; Field = 'domainname' }
    ) {
        foreach ($key in $Change.Keys) { $script:Payload | Add-Member -NotePropertyName $key -NotePropertyValue $Change[$key] -Force }

        { & $script:Body $script:Job $script:Payload } | Should -Throw "Payload field '$Field'*"
        Should -Invoke Get-ADDomain -Times 0 -Exactly
    }

    It 'says so when AD made the account and then refused it' {
        Mock New-ADUser { throw 'The password does not meet the length, complexity, or history requirement of the domain.' }
        Mock Get-ADObject { [pscustomobject]@{ DistinguishedName = 'CN=Jane Doe,OU=Staff,DC=contoso,DC=com' } } -ParameterFilter { $LDAPFilter -eq '(sAMAccountName=jdoe)' }

        $thrown = { & $script:Body $script:Job $script:Payload } | Should -Throw "AD created 'jdoe' (CN=Jane Doe,OU=Staff,DC=contoso,DC=com) but then refused it: The password does not meet*" -PassThru
        $thrown.Exception.Message | Should -Not -Match 'S3cret'
        $script:Calls.Count | Should -Be 0
    }

    It 'passes the directory error on when nothing was created' {
        Mock New-ADUser { throw 'The server is unwilling to process the request.' }

        { & $script:Body $script:Job $script:Payload } | Should -Throw 'The server is unwilling to process the request.'
    }

    It 'fails, naming the created user, when ServiceNow does not record it' {
        $script:WriteStatus = 'error'

        { & $script:Body $script:Job $script:Payload } | Should -Throw "AD user 'jdoe' was created (11111111-1111-1111-1111-111111111111), but ServiceNow did not record it. Do not run the job again*"
    }
}
