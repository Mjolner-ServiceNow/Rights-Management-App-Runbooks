#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The body is taken from the runbook's AST (tests/Helpers/RunbookBody.ps1) and run against
# a stand-in for Invoke-MgGraphRequest, which pages users as Graph does. ServiceNow is a
# mock of Invoke-RmaRestMethod that answers as /entraiduser/insertMultiple does in update
# mode: 'updated' for a user it has, 'skipped' for one it does not.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Import-EntraGuestSponsors.ps1'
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

Describe 'Import-EntraGuestSponsors' -Tag 'Unit' {

    BeforeEach {
        Set-StrictMode -Version Latest

        $script:context = [pscustomobject]@{ BaseUri = 'https://contoso.service-now.com'; Headers = @{ Authorization = 'Basic x' } }
        $script:DomainId = 'd' * 32
        $script:ImportBatchSize = 2
        $script:Job = [pscustomobject]@{ sys_id = 'f' * 32 }
        $script:DomainUri = "https://contoso.service-now.com/api/x_autps_active_dir/domain/$('d' * 32)"

        # u1 has sponsor r1, u2 none, u3 none; ServiceNow does not have u2.
        $script:Users = @(@{ id = 'u1' }, @{ id = 'u2' }, @{ id = 'u3' })
        $script:Related = @{ u1 = 'r1' }
        $script:GraphUris = [System.Collections.Generic.List[string]]::new()
        Mock Invoke-MgGraphRequest {
            $script:GraphUris.Add($Uri)
            if ($Uri -match '^v1\.0/users/(\w+)/sponsors') {
                $id = $Matches[1]
                return @{ value = @(if ($script:Related[$id]) { @{ id = $script:Related[$id] }; @{ id = 'second' } }) }
            }
            $top = if ($Uri -match '\$top=(\d+)') { [int] $Matches[1] } else { 100 }
            $skip = if ($Uri -match 'skip=(\d+)') { [int] $Matches[1] } else { 0 }
            $value = @($script:Users | Select-Object -Skip $skip -First $top | ForEach-Object {
                    @{ id = $_.id }
                })
            $page = @{ value = $value }
            if ($skip + $top -lt $script:Users.Count) { $page['@odata.nextLink'] = "v1.0/users?`$top=$top&skip=$($skip + $top)" }
            $page
        }
        Mock Update-RmaConnection {}

        $script:Missing = @('u2')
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

    It 'handles the Import-EntraGuestSponsors command' {
        $script:Command | Should -Be 'Import-EntraGuestSponsors'
    }

    It 'writes objectguid and sponsor a page at a time, in update mode' {
        & $script:Body $script:Job ([pscustomobject]@{ action = 'Import-EntraGuestSponsors' })

        $script:Calls.Uri | Should -Be @(
            "$($script:DomainUri)/entraiduser/insertMultiple"
            "$($script:DomainUri)/entraiduser/insertMultiple"
        ) -Because 'no sync state and no cleanup: which users exist is the user imports'' business'
        $script:Calls.Method | Should -Be @('PUT', 'PUT')
        $script:Calls[0].Body.mode | Should -Be 'update'
        @($script:Calls[0].Body.users | ForEach-Object { $_.PSObject.Properties.Name -join ',' } | Select-Object -Unique) | Should -Be @('objectguid,sponsor')
        $script:Calls[0].Body.users.objectguid | Should -Be @('u1', 'u2')
        $script:Calls[0].Body.users.sponsor | Should -Be @('r1', '')
        $script:Calls[1].Body.users[0].sponsor | Should -BeExactly '' -Because 'an empty string clears a removed sponsor'

        $script:Logged[-1].Message | Should -Be 'Entra ID guest sponsors imported'
        $script:Logged[-1].Data.updated | Should -Be 2
        $script:Logged[-1].Data.skipped | Should -Be 1
        [uri]::UnescapeDataString($script:GraphUris[0]) | Should -Be "v1.0/users?`$filter=userType eq 'Guest'&`$select=id&`$top=2"
        @($script:GraphUris | Where-Object { $_ -like '*/sponsors*' }).Count | Should -Be 3
        $script:Logged[-1].Data.withSponsor | Should -Be 1
    }

    It 'fails at the end when ServiceNow reports a user as failed' {
        $script:Status['u1'] = 'error'

        { & $script:Body $script:Job ([pscustomobject]@{}) } | Should -Throw '1 of 3 *'
        @($script:Calls).Count | Should -Be 2 -Because 'the import goes on past a failed user'
    }

    It 'stops when the endpoint creates users, because it ignored update mode' {
        $script:Status['u2'] = 'inserted'

        { & $script:Body $script:Job ([pscustomobject]@{}) } | Should -Throw '*although the request asked for update mode*'
    }

    It 'fails when the endpoint does not answer as insertMultiple does' {
        Mock Invoke-RmaRestMethod { [pscustomobject]@{ result = [pscustomobject]@{ status = 'ok' } } }

        { & $script:Body $script:Job ([pscustomobject]@{}) } | Should -Throw '*without result.updated*'
    }
}
