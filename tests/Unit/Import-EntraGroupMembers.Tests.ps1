#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The body is taken from the runbook's AST (tests/Helpers/RunbookBody.ps1) and run against
# a stand-in for Invoke-MgGraphRequest, which returns the group and pages its members as
# Graph does. ServiceNow is a mock of Invoke-RmaRestMethod that answers as the
# insertMultiple endpoints do (#106).

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Import-EntraGroupMembers.ps1'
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

Describe 'Import-EntraGroupMembers' -Tag 'Unit' {

    BeforeEach {
        Set-StrictMode -Version Latest

        $script:context = [pscustomobject]@{ BaseUri = 'https://contoso.service-now.com'; Headers = @{ Authorization = 'Basic x' } }
        $script:DomainId = 'd' * 32
        $script:ImportBatchSize = 2
        $script:Job = [pscustomobject]@{ sys_id = 'f' * 32 }
        $script:DomainUri = "https://contoso.service-now.com/api/x_autps_active_dir/domain/$('d' * 32)"
        $script:GroupId = '11111111-2222-3333-4444-555555555555'
        $script:Payload = [pscustomobject]@{ action = 'Import-EntraGroupMembers'; group = $script:GroupId }

        $script:Members = @(
            @{ id = 'u1'; displayName = 'Adam' }
            @{ id = 'u2'; displayName = $null }
            @{ id = 'u3'; displayName = 'Carl' }
        )

        $script:GraphUris = [System.Collections.Generic.List[string]]::new()
        Mock Invoke-MgGraphRequest {
            $script:GraphUris.Add($Uri)
            if ($Uri -notmatch '/members\?') { return @{ id = $script:GroupId; displayName = 'Sales' } }
            $top = if ($Uri -match '\$top=(\d+)') { [int] $Matches[1] } else { 100 }
            $skip = if ($Uri -match 'skip=(\d+)') { [int] $Matches[1] } else { 0 }
            $page = @{ value = @($script:Members | Select-Object -Skip $skip -First $top) }
            if ($skip + $top -lt $script:Members.Count) { $page['@odata.nextLink'] = "v1.0/groups/x/members?`$top=$top&skip=$($skip + $top)" }
            $page
        }
        Mock Update-RmaConnection {}

        $script:Status = @{}
        $script:Calls = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-RmaRestMethod {
            $sent = if ($null -ne $Body) { [Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json -NoEnumerate }
            $script:Calls.Add([pscustomobject]@{ Method = $Method; Uri = $Uri; Body = $sent })
            if ($Uri -like '*/cleanup') { return [pscustomobject]@{ result = [pscustomobject]@{ marked = 2 } } }
            $results = for ($i = 0; $i -lt $sent.Count; $i++) {
                [pscustomobject]@{ index = $i; objectid = $sent[$i].objectid; status = $script:Status[$sent[$i].objectid] ?? 'inserted' }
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

    It 'handles the Import-EntraGroupMembers command' {
        $script:Command | Should -Be 'Import-EntraGroupMembers'
    }

    It 'writes every page of members, then cleans up the group''s members with started_at' {
        & $script:Body $script:Job $script:Payload

        $script:Calls.Uri | Should -Be @(
            "$($script:DomainUri)/entraidgroupmember/insertMultiple"
            "$($script:DomainUri)/entraidgroupmember/insertMultiple"
            "$($script:DomainUri)/entraidgroupmember/cleanup"
        ) -Because 'the domain sync state and the group cleanup are not this job''s business'
        $script:Calls[0].Body.objectid | Should -Be @('u1', 'u2')
        $script:Calls[1].Body.objectid | Should -Be @('u3')
        @($script:Calls[0].Body.groupguid | Select-Object -Unique) | Should -Be @($script:GroupId)
        $script:Calls[0].Body[1].name | Should -BeExactly '' -Because 'an empty value is an empty string, never null'

        $cleanup = $script:Calls[2].Body
        $cleanup.groupguid | Should -Be $script:GroupId
        $since = [datetime]::ParseExact($cleanup.started_at, 'yyyy-MM-dd HH:mm:ss', [cultureinfo]::InvariantCulture)
        ([datetime]::UtcNow - $since).TotalMinutes | Should -BeGreaterThan 4
        ([datetime]::UtcNow - $since).TotalMinutes | Should -BeLessThan 10

        $script:Logged[-1].Message | Should -Be 'Entra ID group members imported'
        $script:Logged[-1].Data.members | Should -Be 3
        $script:Logged[-1].Data.markedObsolete | Should -Be 2
    }

    It 'cleans up a group with no members, so its last members are marked' {
        $script:Members = @()

        & $script:Body $script:Job $script:Payload

        $script:Calls.Uri | Should -Be @("$($script:DomainUri)/entraidgroupmember/cleanup")
    }

    It 'counts a skipped member, such as a nested group, and still cleans up' {
        $script:Status['u2'] = 'skipped'

        & $script:Body $script:Job $script:Payload

        $script:Logged[-1].Data.skipped | Should -Be 1
        $script:Calls.Uri | Should -Contain "$($script:DomainUri)/entraidgroupmember/cleanup"
    }

    It 'fails without cleanup when ServiceNow reports a member as failed' {
        $script:Status['u3'] = 'error'

        { & $script:Body $script:Job $script:Payload } | Should -Throw '1 of 3 member(s)*Cleanup was skipped*'

        $script:Calls.Uri | Should -Not -Contain "$($script:DomainUri)/entraidgroupmember/cleanup"
        ($script:Logged | Where-Object Message -EQ 'ServiceNow did not write an Entra ID group member').Data.objectId | Should -Be 'u3'
    }

    It 'refuses a payload without a valid group id, before calling Graph' -TestCases @(
        @{ Payload = [pscustomobject]@{ action = 'Import-EntraGroupMembers' } }
        @{ Payload = [pscustomobject]@{ group = '11111111-2222-3333-4444-555555555555/members' } }
        @{ Payload = [pscustomobject]@{ group = 'Sales' } }
    ) {
        # Pester defines $Payload from the test case.
        { & $script:Body $script:Job $Payload } | Should -Throw "Payload field 'group'*"
        $script:GraphUris.Count | Should -Be 0
    }

    It 'completes with a warning when the group was deleted' {
        Mock Invoke-MgGraphRequest { throw [Exception]::new('Request_ResourceNotFound: Resource does not exist') }
        Mock Test-RmaDeletedDirectoryObject { $true }

        & $script:Body $script:Job $script:Payload

        $script:Calls.Count | Should -Be 0
        $script:Logged[-1].Message | Should -Be 'Entra group not found; it was deleted'
    }

    It 'asks the loop to retry when the group is not found and not deleted' {
        Mock Invoke-MgGraphRequest { throw [Exception]::new('Request_ResourceNotFound: Resource does not exist') }
        Mock Test-RmaDeletedDirectoryObject { $false }
        Mock Request-RmaJobRetry { throw 'retry requested' }

        { & $script:Body $script:Job $script:Payload } | Should -Throw 'retry requested'
        Should -Invoke Request-RmaJobRetry -Times 1 -Exactly -ParameterFilter { $CompleteWhenExhausted }
    }

    It 'rethrows any other Graph failure' {
        Mock Invoke-MgGraphRequest { throw [Exception]::new('Authorization_RequestDenied') }

        { & $script:Body $script:Job $script:Payload } | Should -Throw 'Authorization_RequestDenied'
    }
}
