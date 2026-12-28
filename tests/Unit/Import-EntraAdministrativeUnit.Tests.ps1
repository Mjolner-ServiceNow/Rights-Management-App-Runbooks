#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The body is taken from the runbook's AST (tests/Helpers/RunbookBody.ps1) and run against
# a stand-in for Invoke-MgGraphRequest, which pages administrative units as Graph does.
# ServiceNow is a mock of Invoke-RmaRestMethod that answers as the insertMultiple
# endpoints do (#106).

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Import-EntraAdministrativeUnit.ps1'
    $script:Body = Get-RunbookBody -Path $path
    $script:Command = Get-RunbookCommand -Path $path

    function global:Invoke-MgGraphRequest {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stand-in for a cmdlet this runner does not have installed. The parameters exist so the mock can bind them.')]
        param($Method, $Uri, $OutputType, $Headers)
    }
}

AfterAll {
    Remove-Item -Path Function:\Invoke-MgGraphRequest -ErrorAction SilentlyContinue
}

Describe 'Import-EntraAdministrativeUnit' -Tag 'Unit' {

    BeforeEach {
        Set-StrictMode -Version Latest

        $script:context = [pscustomobject]@{ BaseUri = 'https://contoso.service-now.com'; Headers = @{ Authorization = 'Basic x' } }
        $script:DomainId = 'd' * 32
        $script:ImportBatchSize = 2
        $script:Job = [pscustomobject]@{ sys_id = 'f' * 32 }
        $script:DomainUri = "https://contoso.service-now.com/api/x_autps_active_dir/domain/$('d' * 32)"

        $script:Units = @(
            @{ id = 'a1'; displayName = 'Aarhus'; description = 'private text'; membershipType = 'Assigned'; membershipRule = $null; membershipRuleProcessingState = $null }
            @{ id = 'a2'; displayName = 'Kolding'; description = $null; membershipType = 'Dynamic'; membershipRule = '(user.city -eq "Kolding")'; membershipRuleProcessingState = 'On' }
            @{ id = 'a3'; displayName = 'Odense'; description = $null; membershipType = $null; membershipRule = $null; membershipRuleProcessingState = $null }
        )
        $script:GraphUris = [System.Collections.Generic.List[string]]::new()
        Mock Invoke-MgGraphRequest {
            $script:GraphUris.Add($Uri)
            $top = if ($Uri -match '\$top=(\d+)') { [int] $Matches[1] } else { 100 }
            $skip = if ($Uri -match 'skip=(\d+)') { [int] $Matches[1] } else { 0 }
            $page = @{ value = @($script:Units | Select-Object -Skip $skip -First $top) }
            if ($skip + $top -lt $script:Units.Count) { $page['@odata.nextLink'] = "v1.0/directory/administrativeUnits?`$top=$top&skip=$($skip + $top)" }
            $page
        }
        Mock Update-RmaConnection {}

        $script:Status = @{}
        $script:Calls = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-RmaRestMethod {
            $sent = if ($null -ne $Body) { [Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json -NoEnumerate }
            $script:Calls.Add([pscustomobject]@{ Method = $Method; Uri = $Uri; Body = $sent })
            if ($Uri -like '*/cleanup') { return [pscustomobject]@{ result = [pscustomobject]@{ marked = 1 } } }
            if ($Method -ne 'PUT') { return }
            $results = for ($i = 0; $i -lt $sent.Count; $i++) {
                [pscustomobject]@{ index = $i; sys_id = '0' * 32; status = $script:Status[$sent[$i].id] ?? 'inserted' }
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

    It 'handles the Import-EntraAdministrativeUnit command' {
        $script:Command | Should -Be 'Import-EntraAdministrativeUnit'
    }

    It 'writes every unit a page at a time, sets the domain ready, then cleans up with started_at' {
        & $script:Body $script:Job ([pscustomobject]@{ action = 'Import-EntraAdministrativeUnit' })

        $script:Calls.Uri | Should -Be @(
            "$($script:DomainUri)/syncstate/updating"
            "$($script:DomainUri)/entraidadministrativeunit/insertMultiple"
            "$($script:DomainUri)/entraidadministrativeunit/insertMultiple"
            "$($script:DomainUri)/syncstate/ready"
            "$($script:DomainUri)/entraidadministrativeunit/cleanup"
        )
        $script:Calls[1].Body.id | Should -Be @('a1', 'a2')
        $script:Calls[2].Body.id | Should -Be @('a3') -Because 'every page is read, not only the first'
        $script:GraphUris[0] | Should -Match '^v1\.0/directory/administrativeUnits\?\$select=.*membershipType.*&\$top=2$'

        $since = [datetime]::ParseExact($script:Calls[4].Body.started_at, 'yyyy-MM-dd HH:mm:ss', [cultureinfo]::InvariantCulture)
        ([datetime]::UtcNow - $since).TotalMinutes | Should -BeGreaterThan 4
        ([datetime]::UtcNow - $since).TotalMinutes | Should -BeLessThan 10

        $script:Logged[-1].Message | Should -Be 'Entra ID administrative units imported'
        $script:Logged[-1].Data.units | Should -Be 3
        $script:Logged[-1].Data.markedObsolete | Should -Be 1
    }

    It 'sends 1.0''s fields, keyed on id, with empty values as empty strings' {
        & $script:Body $script:Job ([pscustomobject]@{})

        $aarhus, $kolding = $script:Calls[1].Body
        @($aarhus.PSObject.Properties.Name | Sort-Object) | Should -Be @(
            'description', 'domain', 'id', 'membershiprule', 'membershipruleprocessingstate', 'membershiptype', 'name')
        $kolding.membershiprule | Should -Be '(user.city -eq "Kolding")'
        $aarhus.membershiprule | Should -BeExactly ''
        $script:Calls[2].Body[0].membershiptype | Should -BeExactly ''
    }

    It 'fails without cleanup when ServiceNow reports a unit as failed' {
        $script:Status['a3'] = 'error'

        { & $script:Body $script:Job ([pscustomobject]@{}) } | Should -Throw '1 of 3 administrative unit(s)*Cleanup was skipped*'

        $script:Calls.Uri | Should -Not -Contain "$($script:DomainUri)/entraidadministrativeunit/cleanup"
        $script:Calls.Uri | Should -Contain "$($script:DomainUri)/syncstate/ready"
        ($script:Logged | Where-Object Message -EQ 'ServiceNow did not write an Entra ID administrative unit').Data.id | Should -Be 'a3'
    }

    It 'completes without cleanup in a tenant with no administrative units' {
        $script:Units = @()

        & $script:Body $script:Job ([pscustomobject]@{})

        $script:Calls.Method | Should -Not -Contain 'PUT'
        $script:Calls.Uri | Should -Not -Contain "$($script:DomainUri)/entraidadministrativeunit/cleanup"
        $script:Logged[-1].Data.units | Should -Be 0
    }

    It 'fails when the endpoint does not answer as insertMultiple does' {
        Mock Invoke-RmaRestMethod { if ($Method -eq 'PUT') { [pscustomobject]@{ result = [pscustomobject]@{ status = 'ok' } } } }

        { & $script:Body $script:Job ([pscustomobject]@{}) } | Should -Throw '*without result.inserted*'
    }

    It 'never logs a unit''s description' {
        $script:Status['a1'] = 'error'

        { & $script:Body $script:Job ([pscustomobject]@{}) } | Should -Throw
        ($script:Logged | ConvertTo-Json -Depth 5) | Should -Not -Match 'private text'
    }
}
