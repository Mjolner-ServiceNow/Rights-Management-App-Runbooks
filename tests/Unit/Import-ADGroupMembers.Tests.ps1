#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The runbook requires the ActiveDirectory module, which CI does not have, so its body is
# taken from the AST (tests/Helpers/RunbookBody.ps1) and run against stand-ins for the AD
# cmdlets it calls. ServiceNow is a mock of Invoke-RmaRestMethod that answers as the
# insertMultiple endpoints do (#106).

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Import-ADGroupMembers.ps1'
    $script:Body = Get-RunbookBody -Path $path
    $script:Command = Get-RunbookCommand -Path $path

    function global:Get-ADGroup {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stand-in for a cmdlet this runner does not have installed. The parameters exist so the mock can bind them.')]
        param($Identity, $Properties, $Server, [pscredential] $Credential)
    }
    function global:Get-ADObject {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '',
            Justification = 'Stand-in for a cmdlet this runner does not have installed. The parameters exist so the mock can bind them.')]
        param($LDAPFilter, $Properties, $Server, [pscredential] $Credential)
    }
}

AfterAll {
    Remove-Item -Path Function:\Get-ADGroup, Function:\Get-ADObject -ErrorAction SilentlyContinue
}

Describe 'Import-ADGroupMembers' -Tag 'Unit' {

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
        $script:GroupGuid = '11111111-2222-3333-4444-555555555555'
        $script:Payload = [pscustomobject]@{ action = 'Import-ADGroupMembers'; group = $script:GroupGuid }

        Mock Get-ADGroup {
            [pscustomobject]@{ Name = 'Sales (EU)'; ObjectGUID = [guid] $script:GroupGuid; DistinguishedName = 'CN=Sales (EU),OU=Groups,DC=contoso,DC=com' }
        }
        $script:Members = @(
            [pscustomobject]@{ Name = 'adam'; ObjectClass = 'user'; ObjectGUID = [guid]::NewGuid() }
            [pscustomobject]@{ Name = 'PC01'; ObjectClass = 'computer'; ObjectGUID = [guid]::NewGuid() }
            [pscustomobject]@{ Name = 'carl'; ObjectClass = 'user'; ObjectGUID = [guid]::NewGuid() }
        )
        Mock Get-ADObject { $script:Members }

        $script:Status = @{}
        $script:Calls = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-RmaRestMethod {
            $sent = if ($null -ne $Body) { [Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json -NoEnumerate }
            $script:Calls.Add([pscustomobject]@{ Method = $Method; Uri = $Uri; Body = $sent })
            if ($Uri -like '*/cleanup') { return [pscustomobject]@{ result = [pscustomobject]@{ marked = 2 } } }
            $results = for ($i = 0; $i -lt $sent.Count; $i++) {
                $default = if ($sent[$i].objectclass -eq 'computer') { 'skipped' } else { 'inserted' }
                [pscustomobject]@{ index = $i; objectguid = $sent[$i].objectguid; status = $script:Status[$sent[$i].name] ?? $default }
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

    It 'handles the Import-ADGroupMembers command' {
        $script:Command | Should -Be 'Import-ADGroupMembers'
    }

    It 'reads the members with one escaped memberOf search, writes them, then cleans up the group''s members' {
        & $script:Body $script:Job $script:Payload

        Should -Invoke Get-ADObject -Times 1 -Exactly -ParameterFilter {
            $LDAPFilter -eq '(memberOf=CN=Sales \28EU\29,OU=Groups,DC=contoso,DC=com)' -and $Server -eq 'dc01.contoso.com'
        }
        $script:Calls.Uri | Should -Be @(
            "$($script:DomainUri)/adgroupmember/insertMultiple"
            "$($script:DomainUri)/adgroupmember/insertMultiple"
            "$($script:DomainUri)/adgroupmember/cleanup"
        )
        $script:Calls[0].Body.name | Should -Be @('adam', 'PC01')
        $script:Calls[1].Body.name | Should -Be @('carl')
        $script:Calls[2].Body.groupguid | Should -Be $script:GroupGuid

        $script:Logged[-1].Message | Should -Be 'AD group members imported'
        $script:Logged[-1].Data.members | Should -Be 3
        $script:Logged[-1].Data.skipped | Should -Be 1
        $script:Logged[-1].Data.markedObsolete | Should -Be 2
    }

    It 'cleans up a group with no members' {
        $script:Members = @()

        & $script:Body $script:Job $script:Payload

        $script:Calls.Uri | Should -Be @("$($script:DomainUri)/adgroupmember/cleanup")
    }

    It 'fails without cleanup when ServiceNow reports a member as failed' {
        $script:Status['carl'] = 'error'

        { & $script:Body $script:Job $script:Payload } | Should -Throw '1 of 3 member(s)*Cleanup was skipped*'
        $script:Calls.Uri | Should -Not -Contain "$($script:DomainUri)/adgroupmember/cleanup"
    }

    It 'refuses a payload without an objectGUID, before reading the directory' {
        { & $script:Body $script:Job ([pscustomobject]@{ group = 'Sales' }) } | Should -Throw "Payload field 'group'*"
        { & $script:Body $script:Job ([pscustomobject]@{ action = 'Import-ADGroupMembers' }) } | Should -Throw "Payload field 'group'*"
        Should -Invoke Get-ADGroup -Times 0 -Exactly
    }
}
