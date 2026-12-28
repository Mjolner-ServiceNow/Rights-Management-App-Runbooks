#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The runbook requires the ExchangeOnlineManagement module, which CI does not have, so its
# body is taken from the AST (tests/Helpers/RunbookBody.ps1) and run against stand-ins for
# the cmdlets it calls.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Add-MailboxPermission.ps1'
    $script:Body = Get-RunbookBody -Path $path
    $script:Command = Get-RunbookCommand -Path $path

    $script:Stubs = @{
        'Get-EXOMailbox'                 = '$Identity, $Properties'
        'Get-EXORecipient'               = '$Identity'
        'Get-EXOMailboxPermission'       = '$Identity, $User'
        'Add-MailboxPermission'          = '$Identity, $User, $AccessRights, $InheritanceType'
        'Get-EXOMailboxFolderStatistics' = '$Identity'
        'Get-MailboxFolderPermission'    = '$Identity, $User'
        'Set-MailboxFolderPermission'    = '$Identity, $User, $AccessRights'
        'Add-MailboxFolderPermission'    = '$Identity, $User, $AccessRights'
    }
    foreach ($name in $script:Stubs.Keys) {
        $definition = "[Diagnostics.CodeAnalysis.SuppressMessageAttribute('PSReviewUnusedParameter', '')] [CmdletBinding()] param($($script:Stubs[$name]))"
        Set-Item -Path "Function:\global:$name" -Value ([scriptblock]::Create($definition))
    }
    function script:New-NotFound { [System.Exception]::new("The operation couldn't be performed because object 'x' couldn't be found.") }
}

AfterAll {
    foreach ($name in $script:Stubs.Keys) { Remove-Item -Path "Function:\$name" -ErrorAction SilentlyContinue }
}

Describe 'Add-MailboxPermission' -Tag 'Unit' {

    BeforeEach {
        $script:Job = [pscustomobject]@{ sys_id = 'f' * 32 }
        $script:Logged = [System.Collections.Generic.List[object]]::new()
        Mock Write-RmaLog { $script:Logged.Add([pscustomobject]@{ Level = $Level; Message = $Message; Data = $Data }) }
        Mock Get-EXOMailbox { [pscustomobject]@{ PrimarySmtpAddress = 'jane@contoso.com'; ExternalDirectoryObjectId = '11111111-1111-1111-1111-111111111111' } }
        Mock Get-EXORecipient { [pscustomobject]@{ PrimarySmtpAddress = 'bob@contoso.com' } }
        Mock Get-EXOMailboxPermission {}
        Mock Add-MailboxPermission {}
    }

    It 'handles the Add-MailboxPermission command' {
        $script:Command | Should -Be 'Add-MailboxPermission'
    }

    It "gives usertogrant Full Access to mailboxuser's mailbox, not the other way round" {
        & $script:Body $script:Job ([pscustomobject]@{ action = 'Add-MailboxPermission'; mailboxuser = 'jane@contoso.com'; usertogrant = 'bob@contoso.com'; mailboxName = 'other@contoso.com' })

        Should -Invoke Get-EXOMailbox -Times 1 -Exactly -ParameterFilter { $Identity -eq 'jane@contoso.com' }
        Should -Invoke Add-MailboxPermission -Times 1 -Exactly -ParameterFilter {
            $Identity -eq 'jane@contoso.com' -and $User -eq 'bob@contoso.com' -and $AccessRights -eq 'FullAccess' -and $InheritanceType -eq 'All'
        }
        $script:Logged[-1].Message | Should -Be 'Full Access to the mailbox granted'
    }

    It 'takes the mailbox from mailboxName when mailboxuser is empty' {
        & $script:Body $script:Job ([pscustomobject]@{ mailboxuser = ''; mailboxName = 'shared@contoso.com'; usertogrant = 'bob@contoso.com' })

        Should -Invoke Get-EXOMailbox -Times 1 -Exactly -ParameterFilter { $Identity -eq 'shared@contoso.com' }
    }

    It 'completes, without granting, when the user already has Full Access' {
        Mock Get-EXOMailboxPermission { [pscustomobject]@{ AccessRights = @('FullAccess'); Deny = $false } }

        & $script:Body $script:Job ([pscustomobject]@{ mailboxuser = 'jane@contoso.com'; usertogrant = 'bob@contoso.com' })

        Should -Invoke Add-MailboxPermission -Times 0 -Exactly
        $script:Logged[-1].Message | Should -Match 'already has Full Access'
    }

    It 'asks the loop to retry when Exchange does not know the mailbox yet' {
        Mock Get-EXOMailbox { throw (New-NotFound) }

        { & $script:Body $script:Job ([pscustomobject]@{ mailboxuser = 'jane@contoso.com'; usertogrant = 'bob@contoso.com' }) } |
        Should -Throw "No Exchange Online mailbox for 'jane@contoso.com'*" -ErrorId 'RmaJobRetry,*'
    }

    It 'fails when the grantee does not exist' {
        Mock Get-EXORecipient { throw (New-NotFound) }

        { & $script:Body $script:Job ([pscustomobject]@{ mailboxuser = 'jane@contoso.com'; usertogrant = 'nobody@contoso.com' }) } |
        Should -Throw "No Exchange Online recipient for 'nobody@contoso.com'*"
        Should -Invoke Add-MailboxPermission -Times 0 -Exactly
    }

    It 'refuses to give a mailbox to its own owner' {
        Mock Get-EXORecipient { [pscustomobject]@{ PrimarySmtpAddress = 'jane@contoso.com' } }

        { & $script:Body $script:Job ([pscustomobject]@{ mailboxuser = 'jane@contoso.com'; usertogrant = 'jane@contoso.com' }) } | Should -Throw '*are the same mailbox*'
    }

    It 'refuses a payload without <Field>' -ForEach @(
        @{ Payload = @{ usertogrant = 'bob@contoso.com' }; Field = 'mailboxuser' }
        @{ Payload = @{ mailboxuser = 'jane@contoso.com' }; Field = 'usertogrant' }
        @{ Payload = @{ mailboxuser = 'jane'; usertogrant = 'bob@contoso.com' }; Field = 'mailboxuser' }
    ) {
        { & $script:Body $script:Job ([pscustomobject] $Payload) } | Should -Throw "Payload field '$Field'*"
        Should -Invoke Get-EXOMailbox -Times 0 -Exactly
    }
}
