#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The body is taken from the runbook's AST (tests/Helpers/RunbookBody.ps1) and run against
# a stand-in for Invoke-MgGraphRequest, which pages groups and members as Graph does.
# ServiceNow is a mock of Invoke-RmaRestMethod that answers as the user insertMultiple
# endpoints do (#106), with each group's sync_policy added.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Import-EntraGroups.ps1'
    $script:Body = Get-RunbookBody -Path $path
    $script:Command = Get-RunbookCommand -Path $path

    function global:Invoke-MgGraphRequest {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stand-in for a cmdlet this runner does not have installed. The parameters exist so the mock can bind them.')]
        param($Method, $Uri, $OutputType, $Headers)
    }

    # A group as Graph returns it with -OutputType Hashtable and the runbook's $select.
    function New-TestGroup {
        param([string] $Name, [hashtable] $Override = @{})
        $group = @{
            id = [guid]::NewGuid().ToString(); displayName = $Name; description = $null; groupTypes = @()
            isAssignableToRole = $false; mailEnabled = $false; mailNickname = $Name; membershipRule = $null
            securityEnabled = $true
        }
        foreach ($key in $Override.Keys) { $group[$key] = $Override[$key] }
        $group
    }

    # Pages a list by the $top in the request, as Graph does.
    function Get-TestPage {
        param([object[]] $Items, [string] $Uri)
        $top = if ($Uri -match '\$top=(\d+)') { [int] $Matches[1] } else { 100 }
        $skip = if ($Uri -match 'skip=(\d+)') { [int] $Matches[1] } else { 0 }
        $page = @{ value = @($Items | Select-Object -Skip $skip -First $top) }
        if ($skip + $top -lt $Items.Count) { $page['@odata.nextLink'] = (($Uri -replace '&skip=\d+', '') + "&skip=$($skip + $top)") }
        $page
    }
}

AfterAll {
    Remove-Item -Path Function:\Invoke-MgGraphRequest -ErrorAction SilentlyContinue
}

Describe 'Import-EntraGroups' -Tag 'Unit' {

    BeforeEach {
        Set-StrictMode -Version Latest

        $script:context = [pscustomobject]@{ BaseUri = 'https://contoso.service-now.com'; Headers = @{ Authorization = 'Basic x' } }
        $script:DomainId = 'd' * 32
        $script:CreatedWithinHours = 24
        $script:ImportBatchSize = 2
        $script:Job = [pscustomobject]@{ sys_id = 'f' * 32 }
        $script:DomainUri = "https://contoso.service-now.com/api/x_autps_active_dir/domain/$('d' * 32)"

        $script:Groups = @(
            New-TestGroup -Name 'm365' -Override @{ groupTypes = @('Unified'); mailEnabled = $true; securityEnabled = $false; description = 'private text' }
            New-TestGroup -Name 'synced'
            New-TestGroup -Name 'devices' -Override @{ groupTypes = @('DynamicMembership'); membershipRule = '(device.deviceOSType -eq "Windows")' }
        )
        $script:Members = @(
            @{ id = 'u1'; displayName = 'Adam' }
            @{ id = 'u2'; displayName = $null }
            @{ id = 'u3'; displayName = 'Carl' }
        )

        $script:GraphCalls = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-MgGraphRequest {
            $script:GraphCalls.Add([pscustomobject]@{ Uri = $Uri; Headers = $Headers })
            if ($Uri -match '/members\?') { return Get-TestPage -Items $script:Members -Uri $Uri }
            Get-TestPage -Items $script:Groups -Uri $Uri
        }

        # Every record inserted; sync_policy 1 for the groups named in $script:Synced.
        $script:Synced = @('synced')
        $script:Status = @{}
        $script:Calls = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-RmaRestMethod {
            $sent = if ($null -ne $Body) { [Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json -NoEnumerate }
            $script:Calls.Add([pscustomobject]@{ Method = $Method; Uri = $Uri; Body = $sent })
            if ($Method -ne 'PUT') { return }
            $results = for ($i = 0; $i -lt $sent.Count; $i++) {
                $key = if ($sent[$i].PSObject.Properties['mailnickname']) { $sent[$i].mailnickname } else { $sent[$i].objectid }
                [pscustomobject]@{
                    index = $i; sys_id = '0' * 32; status = $script:Status[$key] ?? 'inserted'
                    sync_policy = if ($key -in $script:Synced) { '1' } else { '0' }
                }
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

    It 'handles the Import-EntraGroups command' {
        $script:Command | Should -Be 'Import-EntraGroups'
    }

    It 'writes the new groups a page at a time, and the members of the synced ones, without cleanup' {
        & $script:Body $script:Job ([pscustomobject]@{ action = 'Import-EntraGroups' })

        $script:Calls.Uri | Should -Be @(
            "$($script:DomainUri)/syncstate/updating"
            "$($script:DomainUri)/entraidgroup/insertMultiple"
            "$($script:DomainUri)/entraidgroupmember/insertMultiple"
            "$($script:DomainUri)/entraidgroupmember/insertMultiple"
            "$($script:DomainUri)/entraidgroup/insertMultiple"
            "$($script:DomainUri)/syncstate/ready"
        ) -Because 'a cleanup after importing only the new groups would remove every older one'
        $script:Calls[1].Body.mailnickname | Should -Be @('m365', 'synced')
        $script:Calls[4].Body.mailnickname | Should -Be @('devices')

        $syncedId = $script:Groups[1].id
        @($script:Calls[2].Body.groupguid | Select-Object -Unique) | Should -Be @($syncedId)
        $script:Calls[2].Body.objectid | Should -Be @('u1', 'u2')
        $script:Calls[3].Body.objectid | Should -Be @('u3') -Because 'every page of members is read, not only the first'

        $script:Logged[-1].Message | Should -Be 'New Entra ID groups imported'
        $script:Logged[-1].Data.groups | Should -Be 3
        $script:Logged[-1].Data.syncedGroups | Should -Be 1
        $script:Logged[-1].Data.members | Should -Be 3
    }

    It 'asks Graph only for the groups created in the window, with an advanced query' {
        $script:CreatedWithinHours = 6

        & $script:Body $script:Job ([pscustomobject]@{})

        $first = $script:GraphCalls[0]
        [uri]::UnescapeDataString($first.Uri) | Should -Match '^v1\.0/groups\?\$filter=createdDateTime ge \d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ&\$select=.*&\$top=2&\$count=true$'
        $first.Headers.ConsistencyLevel | Should -Be 'eventual'
    }

    It 'sends 1.0''s group types and membership types, and empty values as empty strings' {
        & $script:Body $script:Job ([pscustomobject]@{})

        $m365, $synced = $script:Calls[1].Body
        $devices = $script:Calls[4].Body[0]
        $m365.grouptype | Should -Be 'microsoft365'
        $synced.grouptype | Should -Be 'security'
        $devices.membershiptype | Should -Be 'dynamicdevice'
        $synced.membershiptype | Should -Be 'assigned'
        $synced.description | Should -BeExactly ''
        $script:Calls[2].Body[1].name | Should -BeExactly ''
        foreach ($record in @($script:Calls | Where-Object Method -EQ 'PUT' | ForEach-Object { $_.Body })) {
            @($record.PSObject.Properties | Where-Object { $null -eq $_.Value } | ForEach-Object Name) | Should -BeNullOrEmpty
        }
    }

    It 'fails at the end when ServiceNow reports a group as failed, and names it' {
        $script:Status['m365'] = 'failed'

        { & $script:Body $script:Job ([pscustomobject]@{}) } | Should -Throw '1 Entra ID group or member record(s) were not written*'

        @($script:Calls | Where-Object Method -EQ 'PUT').Count | Should -Be 4 -Because 'the import goes on past a failed group'
        ($script:Logged | Where-Object Message -EQ 'ServiceNow did not write an Entra ID group').Data.name | Should -Be 'm365'
        $script:Calls[-1].Uri | Should -Be "$($script:DomainUri)/syncstate/ready"
    }

    It 'counts a member ServiceNow skips, such as a nested group, without failing' {
        $script:Status['u2'] = 'skipped'

        & $script:Body $script:Job ([pscustomobject]@{})

        $script:Logged[-1].Message | Should -Be 'New Entra ID groups imported'
        $script:Logged[-1].Data.skipped | Should -Be 1
        $script:Logged[-1].Data.failed | Should -Be 0
    }

    It 'fails when the endpoint does not answer as insertMultiple does' {
        Mock Invoke-RmaRestMethod { if ($Method -eq 'PUT') { [pscustomobject]@{ result = [pscustomobject]@{ status = 'ok' } } } }

        { & $script:Body $script:Job ([pscustomobject]@{}) } | Should -Throw '*entraidgroup/insertMultiple answered without result.inserted*'
    }

    It 'completes without writing when no group was created' {
        $script:Groups = @()

        & $script:Body $script:Job ([pscustomobject]@{})

        $script:Calls.Method | Should -Not -Contain 'PUT'
        $script:Logged[-1].Data.groups | Should -Be 0
    }

    It 'never logs a group''s description' {
        $script:Status['m365'] = 'failed'

        { & $script:Body $script:Job ([pscustomobject]@{}) } | Should -Throw
        ($script:Logged | ConvertTo-Json -Depth 5) | Should -Not -Match 'private text'
    }
}
