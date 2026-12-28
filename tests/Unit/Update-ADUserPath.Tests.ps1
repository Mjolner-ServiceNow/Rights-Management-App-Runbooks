#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The runbook requires the ActiveDirectory module, which CI does not have, so its body is
# taken from the AST (tests/Helpers/RunbookBody.ps1) and run against the stand-ins in
# tests/Helpers/AdStubs.ps1. ServiceNow is a mock of Invoke-RmaRestMethod that answers as
# the insertMultiple endpoints do.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    . (Join-Path $PSScriptRoot '../Helpers/AdStubs.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Update-ADUserPath.ps1'
    $script:Body = Get-RunbookBody -Path $path
    $script:Command = Get-RunbookCommand -Path $path

    function script:New-NotFound { [RmaTest.ADIdentityNotFoundException]::new('Cannot find an object with identity.') }
}

AfterAll {
    Remove-RmaAdStub
}

Describe 'Update-ADUserPath' -Tag 'Unit' {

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
        $script:Target = 'OU=Finance,DC=contoso,DC=com'
        Mock Get-ADObject { [pscustomobject]@{ DistinguishedName = $script:Target } }
        Mock Get-ADUser { $script:UserObject }
        Mock Move-ADObject {}
    }

    It 'handles the Update-ADUserPath command' {
        $script:Command | Should -Be 'Update-ADUserPath'
    }

    It 'moves the user by objectGUID and writes it back with the sys_id' {
        & $script:Body $script:Job ([pscustomobject]@{ action = 'Update-ADUserPath'; user = 'jdoe'; path = $script:Target; usersysid = 'a' * 32 })

        Should -Invoke Move-ADObject -Times 1 -Exactly -ParameterFilter { $Identity -eq $script:UserGuid -and $TargetPath -eq $script:Target -and $Credential.UserName -eq 'CONTOSO\svc-rma' }
        $script:Logged[-1].Data.from | Should -Be 'OU=Staff,DC=contoso,DC=com'
        $script:Calls[0].Body[0].sysid | Should -Be ('a' * 32)
    }

    It 'reads the target from ou, as the ServiceNow application sends it' {
        & $script:Body $script:Job ([pscustomobject]@{ action = 'Update-ADUserPath'; user = 'jdoe'; ou = $script:Target; ousysid = 'b' * 32 })

        Should -Invoke Get-ADObject -Times 1 -Exactly -ParameterFilter { $Identity -eq $script:Target }
        Should -Invoke Move-ADObject -Times 1 -Exactly
    }

    It 'completes, without moving, when the user is already in the target' {
        $script:Target = 'OU=Staff,DC=contoso,DC=com'

        & $script:Body $script:Job ([pscustomobject]@{ user = 'jdoe'; path = $script:Target })

        Should -Invoke Move-ADObject -Times 0 -Exactly
        $script:Logged[-1].Message | Should -Match 'already in the target'
    }

    It 'reads the parent past an escaped comma in the name' {
        $script:UserObject.DistinguishedName = 'CN=Doe\, Jane,OU=Staff,DC=contoso,DC=com'
        $script:Target = 'OU=Staff,DC=contoso,DC=com'

        & $script:Body $script:Job ([pscustomobject]@{ user = 'jdoe'; path = $script:Target })

        Should -Invoke Move-ADObject -Times 0 -Exactly
    }

    It 'fails, without moving, when the target does not exist' {
        Mock Get-ADObject { throw (New-NotFound) }

        { & $script:Body $script:Job ([pscustomobject]@{ user = 'jdoe'; path = 'OU=Gone,DC=contoso,DC=com' }) } | Should -Throw "No organizational unit or container 'OU=Gone,DC=contoso,DC=com'*"
        Should -Invoke Move-ADObject -Times 0 -Exactly
    }

    It 'refuses a payload without <Field>' -ForEach @(
        @{ Payload = @{ path = 'OU=Finance,DC=contoso,DC=com' }; Field = 'user' }
        @{ Payload = @{ user = 'jdoe' }; Field = 'ou' }
    ) {
        { & $script:Body $script:Job ([pscustomobject] $Payload) } | Should -Throw "Payload field '$Field'*"
    }

    It 'fails, saying a rerun is safe, when ServiceNow does not record it' {
        $script:WriteStatus = 'error'

        { & $script:Body $script:Job ([pscustomobject]@{ user = 'jdoe'; path = $script:Target }) } | Should -Throw '*Running the job again is safe*'
    }
}
