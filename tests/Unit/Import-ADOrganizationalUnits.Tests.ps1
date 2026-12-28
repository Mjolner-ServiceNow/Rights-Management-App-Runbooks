#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The runbook requires the ActiveDirectory module, which CI does not have, so its body is
# taken from the AST (tests/Helpers/RunbookBody.ps1) and run against a stand-in for
# Get-ADOrganizationalUnit. ServiceNow is a mock of Invoke-RmaRestMethod that answers as
# the insertMultiple endpoints do (#106).

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Import-ADOrganizationalUnits.ps1'
    $script:Body = Get-RunbookBody -Path $path
    $script:Command = Get-RunbookCommand -Path $path

    function global:Get-ADOrganizationalUnit {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stand-in for a cmdlet this runner does not have installed. The parameters exist so the mock can bind them.')]
        param($Filter, $Properties, $Server, [pscredential] $Credential)
    }
}

AfterAll {
    Remove-Item -Path Function:\Get-ADOrganizationalUnit -ErrorAction SilentlyContinue
}

Describe 'Import-ADOrganizationalUnits' -Tag 'Unit' {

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

        $script:Ous = @(
            [pscustomobject]@{ Name = 'Users'; Description = 'private note'; DistinguishedName = 'OU=Users,DC=contoso,DC=com'; ObjectGUID = [guid]::NewGuid() }
            [pscustomobject]@{ Name = 'Groups'; Description = $null; DistinguishedName = 'OU=Groups,DC=contoso,DC=com'; ObjectGUID = [guid]::NewGuid() }
            [pscustomobject]@{ Name = 'Servers'; Description = $null; DistinguishedName = 'OU=Servers,DC=contoso,DC=com'; ObjectGUID = [guid]::NewGuid() }
        )
        Mock Get-ADOrganizationalUnit { $script:Ous }

        $script:Status = @{}
        $script:Calls = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-RmaRestMethod {
            $sent = if ($null -ne $Body) { [Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json -NoEnumerate }
            $script:Calls.Add([pscustomobject]@{ Method = $Method; Uri = $Uri; Body = $sent })
            if ($Uri -like '*/cleanup') { return [pscustomobject]@{ result = [pscustomobject]@{ marked = 1 } } }
            if ($Method -ne 'PUT') { return }
            $results = for ($i = 0; $i -lt $sent.Count; $i++) {
                [pscustomobject]@{ index = $i; sys_id = '0' * 32; status = $script:Status[$sent[$i].name] ?? 'inserted' }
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

    It 'handles the Import-ADOrganizationalUnits command' {
        $script:Command | Should -Be 'Import-ADOrganizationalUnits'
    }

    It 'writes every OU in batches, sets the domain ready, then cleans up with started_at' {
        & $script:Body $script:Job ([pscustomobject]@{ action = 'Import-ADOrganizationalUnits' })

        Should -Invoke Get-ADOrganizationalUnit -Times 1 -Exactly -ParameterFilter { $Filter -eq '*' -and $Server -eq 'dc01.contoso.com' }
        $script:Calls.Uri | Should -Be @(
            "$($script:DomainUri)/syncstate/updating"
            "$($script:DomainUri)/adorganizationalunit/insertMultiple"
            "$($script:DomainUri)/adorganizationalunit/insertMultiple"
            "$($script:DomainUri)/syncstate/ready"
            "$($script:DomainUri)/adorganizationalunit/cleanup"
        )
        $users = $script:Calls[1].Body[0]
        @($users.PSObject.Properties.Name | Sort-Object) | Should -Be @('description', 'distinguishedname', 'domain', 'id', 'name')
        $users.id | Should -Be "$($script:Ous[0].ObjectGUID)"
        $script:Calls[1].Body[1].description | Should -BeExactly ''
        $script:Calls[4].Body.started_at | Should -Match '^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d$'

        $script:Logged[-1].Message | Should -Be 'AD organizational units imported'
        $script:Logged[-1].Data.ous | Should -Be 3
        $script:Logged[-1].Data.markedObsolete | Should -Be 1
    }

    It 'fails without cleanup when ServiceNow reports an OU as failed' {
        $script:Status['Servers'] = 'error'

        { & $script:Body $script:Job ([pscustomobject]@{}) } | Should -Throw '1 of 3 organizational unit(s)*Cleanup was skipped*'
        $script:Calls.Uri | Should -Not -Contain "$($script:DomainUri)/adorganizationalunit/cleanup"
        $script:Calls.Uri | Should -Contain "$($script:DomainUri)/syncstate/ready"
    }

    It 'fails without cleanup when no OU is read' {
        Mock Get-ADOrganizationalUnit {}

        { & $script:Body $script:Job ([pscustomobject]@{}) } | Should -Throw 'No organizational units were read*'
        $script:Calls.Uri | Should -Not -Contain "$($script:DomainUri)/adorganizationalunit/cleanup"
    }

    It 'never logs an OU''s description' {
        $script:Status['Users'] = 'error'

        { & $script:Body $script:Job ([pscustomobject]@{}) } | Should -Throw
        ($script:Logged | ConvertTo-Json -Depth 5) | Should -Not -Match 'private note'
    }
}
