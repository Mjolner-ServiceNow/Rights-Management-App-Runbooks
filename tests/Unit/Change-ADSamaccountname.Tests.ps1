#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The runbook requires the ActiveDirectory module, which CI does not have, so its body is
# taken from the AST (tests/Helpers/RunbookBody.ps1) and run against the stand-ins in
# tests/Helpers/AdStubs.ps1. ServiceNow is a mock of Invoke-RmaRestMethod that answers as
# the insertMultiple endpoints do.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    . (Join-Path $PSScriptRoot '../Helpers/AdStubs.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Change-ADSamaccountname.ps1'
    $script:Body = Get-RunbookBody -Path $path
    $script:Command = Get-RunbookCommand -Path $path

    function script:New-NotFound { [RmaTest.ADIdentityNotFoundException]::new('Cannot find an object with identity.') }
}

AfterAll {
    Remove-RmaAdStub
}

Describe 'Change-ADSamaccountname' -Tag 'Unit' {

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
        Mock Get-ADObject {}
        Mock Set-ADUser {}
    }

    It 'handles the Change-ADSamaccountname command' {
        $script:Command | Should -Be 'Change-ADSamaccountname'
    }

    It 'changes the sAMAccountName from the field 1.0 spelled <Field>' -ForEach @(
        @{ Field = 'newsamaccoutname' }
        @{ Field = 'newsamaccountname' }
    ) {
        $payload = [pscustomobject]@{ action = 'Change-ADSamaccountname'; user = 'jdoe'; usersysid = 'a' * 32 }
        $payload | Add-Member -NotePropertyName $Field -NotePropertyValue 'jsmith'

        & $script:Body $script:Job $payload

        Should -Invoke Get-ADObject -Times 1 -Exactly -ParameterFilter { $LDAPFilter -eq '(sAMAccountName=jsmith)' }
        Should -Invoke Set-ADUser -Times 1 -Exactly -ParameterFilter { $Identity -eq $script:UserGuid -and $SamAccountName -eq 'jsmith' }
        $script:Calls[0].Body[0].sysid | Should -Be ('a' * 32)
        $script:Logged[-1].Message | Should -Be 'AD user sAMAccountName changed'
    }

    It 'completes, without changing, when the user already has the name' {
        & $script:Body $script:Job ([pscustomobject]@{ user = 'jdoe'; newsamaccoutname = 'jdoe' })

        Should -Invoke Set-ADUser -Times 0 -Exactly
        $script:Logged[-1].Message | Should -Match 'already has the sAMAccountName'
    }

    It 'fails, without changing, when another object has the name' {
        Mock Get-ADObject { [pscustomobject]@{ ObjectGUID = [guid]::NewGuid(); DistinguishedName = 'CN=John Smith,OU=Staff,DC=contoso,DC=com' } }

        { & $script:Body $script:Job ([pscustomobject]@{ user = 'jdoe'; newsamaccoutname = 'jsmith' }) } |
        Should -Throw "The sAMAccountName 'jsmith' is already used by CN=John Smith,OU=Staff,DC=contoso,DC=com*"
        Should -Invoke Set-ADUser -Times 0 -Exactly
    }

    It 'refuses a sAMAccountName AD does not allow: <Name>' -ForEach @(
        @{ Name = 'averyveryverylongusername' }
        @{ Name = 'j smith' }
        @{ Name = 'j@smith' }
        @{ Name = 'jsmith.' }
    ) {
        { & $script:Body $script:Job ([pscustomobject]@{ user = 'jdoe'; newsamaccoutname = $Name }) } | Should -Throw "The new sAMAccountName '$Name' is not valid*"
        Should -Invoke Get-ADUser -Times 0 -Exactly
    }

    It 'refuses a payload without a new name' {
        { & $script:Body $script:Job ([pscustomobject]@{ user = 'jdoe' }) } | Should -Throw "Payload field 'newsamaccoutname'*"
    }

    It 'fails, saying a rerun is safe, when ServiceNow does not record it' {
        $script:WriteStatus = 'error'

        { & $script:Body $script:Job ([pscustomobject]@{ user = 'jdoe'; newsamaccoutname = 'jsmith' }) } | Should -Throw '*Running the job again is safe*'
    }
}
