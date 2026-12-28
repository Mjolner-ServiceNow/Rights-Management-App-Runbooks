#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The runbook requires the ActiveDirectory module, which CI does not have, so its body is
# taken from the AST (tests/Helpers/RunbookBody.ps1) and run against the stand-ins in
# tests/Helpers/AdStubs.ps1. ServiceNow is a mock of Invoke-RmaRestMethod that answers as
# the insertMultiple endpoints do.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    . (Join-Path $PSScriptRoot '../Helpers/AdStubs.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Create-ADOrganizationalUnit.ps1'
    $script:Body = Get-RunbookBody -Path $path
    $script:Command = Get-RunbookCommand -Path $path

    function script:New-NotFound { [RmaTest.ADIdentityNotFoundException]::new('Cannot find an object with identity.') }
}

AfterAll {
    Remove-RmaAdStub
}

Describe 'Create-ADOrganizationalUnit' -Tag 'Unit' {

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
        $script:OuGuid = [guid]'33333333-3333-3333-3333-333333333333'
        Mock Get-ADDomain { [pscustomobject]@{ DistinguishedName = 'DC=emea,DC=contoso,DC=com' } }
        Mock Get-ADObject { [pscustomobject]@{ DistinguishedName = 'OU=Company,DC=emea,DC=contoso,DC=com' } }
        Mock Get-ADOrganizationalUnit {}
        $script:Created = $null
        Mock New-ADOrganizationalUnit {
            $script:Created = $PesterBoundParameters
            [pscustomobject]@{ ObjectGUID = $script:OuGuid; Name = $Name; DistinguishedName = "OU=$Name,$Path" }
        }
    }

    It 'handles the Create-ADOrganizationalUnit command' {
        $script:Command | Should -Be 'Create-ADOrganizationalUnit'
    }

    It 'creates the OU under its parent and writes it back with the sys_id' {
        & $script:Body $script:Job ([pscustomobject]@{
                action = 'Create-ADOrganizationalUnit'; name = 'Sales'; parent = 'OU=Company,DC=emea,DC=contoso,DC=com'
                description = 'Sales people'; city = 'Odense'; country = 'dk'; sysid = 'e' * 32
            })

        Should -Invoke Get-ADOrganizationalUnit -Times 1 -Exactly -ParameterFilter {
            $LDAPFilter -eq '(ou=Sales)' -and $SearchBase -eq 'OU=Company,DC=emea,DC=contoso,DC=com' -and $SearchScope -eq 'OneLevel'
        }
        $script:Created.Path | Should -Be 'OU=Company,DC=emea,DC=contoso,DC=com'
        $script:Created.Country | Should -Be 'DK'
        $script:Created.City | Should -Be 'Odense'
        $script:Calls[0].Uri | Should -Be "https://contoso.service-now.com/api/x_autps_active_dir/domain/$('d' * 32)/adorganizationalunit/insertMultiple"
        $back = $script:Calls[0].Body[0]
        $back.id | Should -Be "$script:OuGuid"
        $back.sysid | Should -Be ('e' * 32)
        $back.distinguishedname | Should -Be 'OU=Sales,OU=Company,DC=emea,DC=contoso,DC=com'
        $script:Logged[-1].Message | Should -Be 'AD organizational unit created'
    }

    It 'creates the OU at the root of the domain without a parent' {
        & $script:Body $script:Job ([pscustomobject]@{ name = 'Sales' })

        $script:Created.Path | Should -Be 'DC=emea,DC=contoso,DC=com' -Because 'the domain, not the first two labels of the forest'
        $script:Created.Keys | Should -Not -Contain 'Country'
        Should -Invoke Get-ADObject -Times 0 -Exactly
    }

    It 'fails, without creating, when the OU exists under that parent' {
        Mock Get-ADOrganizationalUnit { [pscustomobject]@{ DistinguishedName = 'OU=Sales,OU=Company,DC=emea,DC=contoso,DC=com' } }

        { & $script:Body $script:Job ([pscustomobject]@{ name = 'Sales'; parent = 'OU=Company,DC=emea,DC=contoso,DC=com' }) } |
        Should -Throw "Organizational unit 'OU=Sales,OU=Company,DC=emea,DC=contoso,DC=com' already exists*"
        Should -Invoke New-ADOrganizationalUnit -Times 0 -Exactly
    }

    It 'fails, without creating, when the parent does not exist' {
        Mock Get-ADObject { throw (New-NotFound) }

        { & $script:Body $script:Job ([pscustomobject]@{ name = 'Sales'; parent = 'OU=Gone,DC=contoso,DC=com' }) } | Should -Throw "No parent 'OU=Gone,DC=contoso,DC=com'*"
        Should -Invoke New-ADOrganizationalUnit -Times 0 -Exactly
    }

    It 'escapes the name in the existence filter' {
        & $script:Body $script:Job ([pscustomobject]@{ name = 'R&D (*)' })

        Should -Invoke Get-ADOrganizationalUnit -Times 1 -Exactly -ParameterFilter { $LDAPFilter -eq '(ou=R&D \28\2a\29)' }
    }

    It 'refuses a payload it cannot create an OU from' -ForEach @(
        @{ Payload = @{ description = 'x' }; Field = 'name' }
        @{ Payload = @{ name = 'x' * 65 }; Field = 'name' }
        @{ Payload = @{ name = 'Sales'; country = 'Denmark' }; Field = 'country' }
    ) {
        { & $script:Body $script:Job ([pscustomobject] $Payload) } | Should -Throw "Payload field '$Field'*"
        Should -Invoke New-ADOrganizationalUnit -Times 0 -Exactly
    }

    It 'fails, naming the created OU, when ServiceNow does not record it' {
        $script:WriteStatus = 'error'

        { & $script:Body $script:Job ([pscustomobject]@{ name = 'Sales' }) } |
        Should -Throw "AD organizational unit 'OU=Sales,DC=emea,DC=contoso,DC=com' was created (33333333-3333-3333-3333-333333333333), but ServiceNow did not record it*"
    }
}
