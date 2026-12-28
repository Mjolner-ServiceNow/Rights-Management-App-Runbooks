#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The runbook requires the ActiveDirectory module, which CI does not have, so its body is
# taken from the AST (tests/Helpers/RunbookBody.ps1) and run against the stand-ins in
# tests/Helpers/AdStubs.ps1. ServiceNow is a mock of Invoke-RmaRestMethod that answers as
# the insertMultiple endpoints do.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    . (Join-Path $PSScriptRoot '../Helpers/AdStubs.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Update-ADOrganizationalUnit.ps1'
    $script:Body = Get-RunbookBody -Path $path
    $script:Command = Get-RunbookCommand -Path $path

    function script:New-NotFound { [RmaTest.ADIdentityNotFoundException]::new('Cannot find an object with identity.') }
}

AfterAll {
    Remove-RmaAdStub
}

Describe 'Update-ADOrganizationalUnit' -Tag 'Unit' {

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
        Mock Get-ADOrganizationalUnit {
            [pscustomobject]@{ ObjectGUID = $script:OuGuid; Name = 'Sales'; DistinguishedName = 'OU=Sales,DC=contoso,DC=com'; Description = 'Sales people' }
        }
        $script:Change = $null
        Mock Set-ADOrganizationalUnit { $script:Change = $PesterBoundParameters }
    }

    It 'handles the Update-ADOrganizationalUnit command' {
        $script:Command | Should -Be 'Update-ADOrganizationalUnit'
    }

    It 'sets and clears what the payload holds in one call and writes the OU back with the sys_id' {
        & $script:Body $script:Job ([pscustomobject]@{
                action = 'Update-ADOrganizationalUnit'; identity = 'OU=Sales,DC=contoso,DC=com'; name = 'Sales EU'
                description = 'Sales people'; city = ''; country = 'dk'; sysid = 'e' * 32
            })

        Should -Invoke Set-ADOrganizationalUnit -Times 1 -Exactly
        $script:Change.Identity | Should -Be $script:OuGuid
        $script:Change.Replace['displayName'] | Should -Be 'Sales EU' -Because "as in 1.0, 'name' is the display name"
        $script:Change.Replace['c'] | Should -Be 'DK'
        $script:Change.Clear | Should -Be @('l')
        $script:Calls[0].Uri | Should -Be "https://contoso.service-now.com/api/x_autps_active_dir/domain/$('d' * 32)/adorganizationalunit/insertMultiple"
        $script:Calls[0].Body[0].id | Should -Be "$script:OuGuid"
        $script:Calls[0].Body[0].sysid | Should -Be ('e' * 32)
    }

    It 'leaves the attributes that are not in the payload' {
        & $script:Body $script:Job ([pscustomobject]@{ identity = 'OU=Sales,DC=contoso,DC=com'; description = 'x' })

        @($script:Change.Replace.Keys) | Should -Be @('description')
        $script:Change.Keys | Should -Not -Contain 'Clear'
    }

    It 'changes nothing, and still writes back, when the payload holds no attribute' {
        & $script:Body $script:Job ([pscustomobject]@{ identity = 'OU=Sales,DC=contoso,DC=com' })

        Should -Invoke Set-ADOrganizationalUnit -Times 0 -Exactly
        $script:Calls.Count | Should -Be 1
    }

    It 'fails with the identity when the OU does not exist' {
        Mock Get-ADOrganizationalUnit { throw (New-NotFound) }

        { & $script:Body $script:Job ([pscustomobject]@{ identity = 'OU=Gone,DC=contoso,DC=com' }) } | Should -Throw "No organizational unit 'OU=Gone,DC=contoso,DC=com'*"
    }

    It 'refuses a payload it cannot update from' -ForEach @(
        @{ Payload = @{ description = 'x' }; Field = 'identity' }
        @{ Payload = @{ identity = 'OU=Sales,DC=contoso,DC=com'; country = 'Denmark' }; Field = 'country' }
    ) {
        { & $script:Body $script:Job ([pscustomobject] $Payload) } | Should -Throw "Payload field '$Field'*"
        Should -Invoke Get-ADOrganizationalUnit -Times 0 -Exactly
    }

    It 'fails, saying a rerun is safe, when ServiceNow does not record it' {
        $script:WriteStatus = 'error'

        { & $script:Body $script:Job ([pscustomobject]@{ identity = 'OU=Sales,DC=contoso,DC=com'; description = 'x' }) } | Should -Throw '*Running the job again is safe*'
    }
}
