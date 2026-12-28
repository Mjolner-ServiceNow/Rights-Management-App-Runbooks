#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The runbook requires the ActiveDirectory module, which CI does not have, so its body is
# taken from the AST (tests/Helpers/RunbookBody.ps1) and run against the stand-ins in
# tests/Helpers/AdStubs.ps1. ServiceNow is a mock of Invoke-RmaRestMethod that answers as
# the insertMultiple endpoints do.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    . (Join-Path $PSScriptRoot '../Helpers/AdStubs.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Update-ADUserName.ps1'
    $script:Body = Get-RunbookBody -Path $path
    $script:Command = Get-RunbookCommand -Path $path

    function script:New-NotFound { [RmaTest.ADIdentityNotFoundException]::new('Cannot find an object with identity.') }
}

AfterAll {
    Remove-RmaAdStub
}

Describe 'Update-ADUserName' -Tag 'Unit' {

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
        Mock Get-ADUser { $script:UserObject }
        Mock Rename-ADObject {}
    }

    It 'handles the Update-ADUserName command' {
        $script:Command | Should -Be 'Update-ADUserName'
    }

    It 'renames the user by objectGUID and writes it back with the sys_id' {
        & $script:Body $script:Job ([pscustomobject]@{ action = 'Update-ADUserName'; objectguid = "$script:UserGuid"; displayName = 'Jane Smith'; usersysid = 'a' * 32 })

        Should -Invoke Rename-ADObject -Times 1 -Exactly -ParameterFilter { $Identity -eq $script:UserGuid -and $NewName -eq 'Jane Smith' -and $Server -eq 'dc01.contoso.com' }
        $script:Calls[0].Uri | Should -Match '/aduser/insertMultiple$'
        $script:Calls[0].Body[0].sysid | Should -Be ('a' * 32)
        $script:Logged[-1].Message | Should -Be 'AD user renamed'
    }

    It 'reads user and fullname, as the ServiceNow application sends them' {
        & $script:Body $script:Job ([pscustomobject]@{ action = 'Update-ADUserName'; user = 'jdoe'; fullname = 'Jane Smith'; usersysid = 'a' * 32 })

        Should -Invoke Get-ADUser -Times 1 -ParameterFilter { $Identity -eq 'jdoe' }
        Should -Invoke Rename-ADObject -Times 1 -Exactly -ParameterFilter { $NewName -eq 'Jane Smith' }
    }

    It 'completes, without renaming, when the user already has the name' {
        & $script:Body $script:Job ([pscustomobject]@{ objectguid = "$script:UserGuid"; displayname = 'Jane Doe' })

        Should -Invoke Rename-ADObject -Times 0 -Exactly
        $script:Logged[-1].Message | Should -Match 'already has the name'
    }

    It 'renames when only the case differs' {
        & $script:Body $script:Job ([pscustomobject]@{ objectguid = "$script:UserGuid"; displayname = 'Jane DOE' })

        Should -Invoke Rename-ADObject -Times 1 -Exactly
    }

    It 'fails with the identity when the user does not exist' {
        Mock Get-ADUser { throw (New-NotFound) }

        { & $script:Body $script:Job ([pscustomobject]@{ objectguid = 'gone'; displayname = 'Jane Smith' }) } | Should -Throw "No Active Directory user 'gone'*"
    }

    It 'refuses a payload it cannot rename from' -ForEach @(
        @{ Payload = @{ displayname = 'x' }; Field = 'user' }
        @{ Payload = @{ objectguid = 'x' }; Field = 'fullname' }
        @{ Payload = @{ objectguid = 'x'; displayname = 'x' * 65 }; Field = 'displayname' }
    ) {
        { & $script:Body $script:Job ([pscustomobject] $Payload) } | Should -Throw "Payload field '$Field'*"
        Should -Invoke Rename-ADObject -Times 0 -Exactly
    }

    It 'fails, saying a rerun is safe, when ServiceNow does not record it' {
        $script:WriteStatus = 'error'

        { & $script:Body $script:Job ([pscustomobject]@{ objectguid = "$script:UserGuid"; displayname = 'Jane Smith' }) } | Should -Throw '*Running the job again is safe*'
    }
}
