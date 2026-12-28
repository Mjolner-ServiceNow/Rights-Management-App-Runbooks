#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The runbook requires the ExchangeOnlineManagement module, which CI does not have, so its
# body is taken from the AST (tests/Helpers/RunbookBody.ps1) and run against stand-ins for
# the cmdlets it calls.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Create-ADDistributionGroup.ps1'
    $script:Body = Get-RunbookBody -Path $path
    $script:Command = Get-RunbookCommand -Path $path

    function global:Get-Recipient {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stand-in for a cmdlet this runner does not have installed.')]
        [CmdletBinding()]
        param([string] $Filter)
    }
    function global:New-DistributionGroup {
        [Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '', Justification = 'Stand-in for a cmdlet this runner does not have installed.')]
        [CmdletBinding()]
        param([string] $Name, [string] $Type, [string[]] $Members, [string[]] $ManagedBy)
    }
}

AfterAll {
    Remove-Item -Path Function:\Get-Recipient, Function:\New-DistributionGroup -ErrorAction SilentlyContinue
}

Describe 'Create-ADDistributionGroup' -Tag 'Unit' {

    BeforeEach {
        $script:Job = [pscustomobject]@{ sys_id = 'f' * 32 }
        $script:Logged = [System.Collections.Generic.List[object]]::new()
        Mock Write-RmaLog { $script:Logged.Add([pscustomobject]@{ Level = $Level; Message = $Message; Data = $Data }) }
        Mock Get-Recipient {}
        $script:Created = $null
        Mock New-DistributionGroup { $script:Created = $PesterBoundParameters; [pscustomobject]@{ PrimarySmtpAddress = 'sales@contoso.com' } }
    }

    It 'handles the Create-ADDistributionGroup command' {
        $script:Command | Should -Be 'Create-ADDistributionGroup'
    }

    It 'creates the group with its members and owners in one call' {
        & $script:Body $script:Job ([pscustomobject]@{
                action = 'Create-ADDistributionGroup'; distributionName = 'Sales'; members = 'ann@contoso.com; bob@contoso.com,ann@contoso.com'
                managedby = @('boss@contoso.com')
            })

        Should -Invoke New-DistributionGroup -Times 1 -Exactly
        $script:Created.Name | Should -Be 'Sales'
        $script:Created.Type | Should -Be 'Distribution'
        $script:Created.Members | Should -Be @('ann@contoso.com', 'bob@contoso.com')
        $script:Created.ManagedBy | Should -Be @('boss@contoso.com')
        $script:Logged[-1].Message | Should -Be 'Exchange distribution group created'
        $script:Logged[-1].Data.members | Should -Be 2
    }

    It 'creates the group without members or owners when none are given' {
        & $script:Body $script:Job ([pscustomobject]@{ distributionName = 'Sales'; members = '' })

        $script:Created.Keys | Should -Not -Contain 'Members'
        $script:Created.Keys | Should -Not -Contain 'ManagedBy'
    }

    It 'escapes an apostrophe in the name for the existence check' {
        & $script:Body $script:Job ([pscustomobject]@{ distributionName = "O'Brien team" })

        Should -Invoke Get-Recipient -Times 1 -Exactly -ParameterFilter { $Filter -eq "Name -eq 'O''Brien team'" }
    }

    It 'fails, without creating, when a recipient has the name' {
        Mock Get-Recipient { [pscustomobject]@{ PrimarySmtpAddress = 'sales@contoso.com' } }

        { & $script:Body $script:Job ([pscustomobject]@{ distributionName = 'Sales' }) } |
        Should -Throw "An Exchange Online recipient named 'Sales' already exists (sales@contoso.com)*"
        Should -Invoke New-DistributionGroup -Times 0 -Exactly
    }

    It 'refuses a payload it cannot create a group from' -ForEach @(
        @{ Payload = @{ members = 'ann@contoso.com' }; Field = 'distributionName' }
        @{ Payload = @{ distributionName = 'x' * 65 }; Field = 'distributionName' }
        @{ Payload = @{ distributionName = 'Sales'; members = 'ann@contoso.com, Bob Smith' }; Field = 'members' }
        @{ Payload = @{ distributionName = 'Sales'; managedby = "x'@contoso.com" }; Field = 'managedby' }
    ) {
        { & $script:Body $script:Job ([pscustomobject] $Payload) } | Should -Throw "Payload field '$Field'*"
        Should -Invoke Get-Recipient -Times 0 -Exactly
    }
}
