#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The runbook requires the ActiveDirectory module, which CI does not have, so its body is
# taken from the AST (tests/Helpers/RunbookBody.ps1) and run against a stand-in for
# Get-ADUser. ServiceNow is a mock of Invoke-RmaRestMethod that answers as
# /aduser/insertMultiple does in update mode.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Import-ADManagers.ps1'
    $script:Body = Get-RunbookBody -Path $path
    $script:Command = Get-RunbookCommand -Path $path

    function global:Get-ADUser {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stand-in for a cmdlet this runner does not have installed. The parameters exist so the mock can bind them.')]
        param($Filter, $Properties, $Server, [pscredential] $Credential)
    }
}

AfterAll {
    Remove-Item -Path Function:\Get-ADUser -ErrorAction SilentlyContinue
}

Describe 'Import-ADManagers' -Tag 'Unit' {

    BeforeEach {
        Set-StrictMode -Version Latest

        $script:server = @{
            Server     = 'dc01.contoso.com'
            Credential = [pscredential]::new('CONTOSO\svc-rma', [securestring]::new())
        }
        $script:context = [pscustomobject]@{ BaseUri = 'https://contoso.service-now.com'; Headers = @{ Authorization = 'Basic x' } }
        $script:DomainId = 'd' * 32
        $script:ImportBatchSize = 2
        $script:Job = [pscustomobject]@{ sys_id = 'f' * 32 }
        $script:DomainUri = "https://contoso.service-now.com/api/x_autps_active_dir/domain/$('d' * 32)"

        $script:Users = @(
            [pscustomobject]@{ ObjectGUID = [guid]'00000000-0000-0000-0000-000000000001'; Manager = 'CN=Boss,OU=Users,DC=contoso,DC=com' }
            [pscustomobject]@{ ObjectGUID = [guid]'00000000-0000-0000-0000-000000000002'; Manager = $null }
            [pscustomobject]@{ ObjectGUID = [guid]'00000000-0000-0000-0000-000000000003'; Manager = $null }
        )
        Mock Get-ADUser { $script:Users }

        $script:Missing = @('00000000-0000-0000-0000-000000000002')
        $script:Status = @{}
        $script:Calls = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-RmaRestMethod {
            $sent = [Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json
            $script:Calls.Add([pscustomobject]@{ Method = $Method; Uri = $Uri; Body = $sent })
            $users = @($sent.users)
            $results = for ($i = 0; $i -lt $users.Count; $i++) {
                $id = $users[$i].objectguid
                $status = $script:Status[$id] ?? $(if ($id -in $script:Missing) { 'skipped' } else { 'updated' })
                [pscustomobject]@{ index = $i; objectguid = $id; status = $status }
            }
            [pscustomobject]@{ result = [pscustomobject]@{
                    inserted = @($results | Where-Object status -EQ 'inserted').Count
                    updated = @($results | Where-Object status -EQ 'updated').Count; results = @($results)
                }
            }
        }

        $script:Logged = [System.Collections.Generic.List[object]]::new()
        Mock Write-RmaLog { $script:Logged.Add([pscustomobject]@{ Level = $Level; Message = $Message; Data = $Data }) }
    }

    It 'handles the Import-ADManagers command' {
        $script:Command | Should -Be 'Import-ADManagers'
    }

    It 'reads every user once and writes objectguid and the manager''s DN in update mode' {
        & $script:Body $script:Job ([pscustomobject]@{ action = 'Import-ADManagers' })

        Should -Invoke Get-ADUser -Times 1 -Exactly -ParameterFilter {
            $Filter -eq '*' -and $Properties -contains 'Manager' -and $Server -eq 'dc01.contoso.com'
        }
        $script:Calls.Uri | Should -Be @(
            "$($script:DomainUri)/aduser/insertMultiple"
            "$($script:DomainUri)/aduser/insertMultiple"
        ) -Because 'no cleanup: 1.0 called the AD user cleanup after importing managers'
        $script:Calls[0].Body.mode | Should -Be 'update'
        $script:Calls[0].Body.users.manager | Should -Be @('CN=Boss,OU=Users,DC=contoso,DC=com', '')
        $script:Calls[1].Body.users[0].manager | Should -BeExactly '' -Because 'an empty string clears a removed manager'

        $script:Logged[-1].Message | Should -Be 'AD managers imported'
        $script:Logged[-1].Data.withManager | Should -Be 1
        $script:Logged[-1].Data.updated | Should -Be 2
        $script:Logged[-1].Data.skipped | Should -Be 1
    }

    It 'stops when the endpoint creates users, because it ignored update mode' {
        $script:Status['00000000-0000-0000-0000-000000000002'] = 'inserted'

        { & $script:Body $script:Job ([pscustomobject]@{}) } | Should -Throw '*although the request asked for update mode*'
    }

    It 'fails at the end when ServiceNow reports a user as failed' {
        $script:Status['00000000-0000-0000-0000-000000000001'] = 'error'

        { & $script:Body $script:Job ([pscustomobject]@{}) } | Should -Throw '1 of 3 AD user(s)*'
        @($script:Calls).Count | Should -Be 2
    }
}
