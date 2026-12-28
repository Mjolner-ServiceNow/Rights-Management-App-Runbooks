#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The runbook requires the ExchangeOnlineManagement module, which CI does not have, so its
# body is taken from the AST (tests/Helpers/RunbookBody.ps1) and run against stand-ins for
# the cmdlets it calls.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Set-EntraUserExchangeOnlineFolderPermission.ps1'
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

Describe 'Set-EntraUserExchangeOnlineFolderPermission' -Tag 'Unit' {

    BeforeEach {
        $script:Job = [pscustomobject]@{ sys_id = 'f' * 32 }
        $script:Logged = [System.Collections.Generic.List[object]]::new()
        Mock Write-RmaLog { $script:Logged.Add([pscustomobject]@{ Level = $Level; Message = $Message; Data = $Data }) }
        Mock Get-EXOMailbox { [pscustomobject]@{ PrimarySmtpAddress = 'jane@contoso.com'; ExternalDirectoryObjectId = '11111111-1111-1111-1111-111111111111' } }
        Mock Get-EXORecipient { [pscustomobject]@{ PrimarySmtpAddress = 'bob@contoso.com' } }
        Mock Get-EXOMailboxFolderStatistics {
            [pscustomobject]@{ FolderType = 'Inbox'; FolderPath = '/Indbakke' }
            [pscustomobject]@{ FolderType = 'Calendar'; FolderPath = '/Kalender' }
        }
        $script:Entry = [pscustomobject]@{ AccessRights = @('AvailabilityOnly') }
        Mock Get-MailboxFolderPermission { $script:Entry }
        Mock Set-MailboxFolderPermission {}
        Mock Add-MailboxFolderPermission {}
    }

    It 'handles the Set-EntraUserExchangeOnlineFolderPermission command' {
        $script:Command | Should -Be 'Set-EntraUserExchangeOnlineFolderPermission'
    }

    It "sets the Default entry on the user's own folder" {
        & $script:Body $script:Job ([pscustomobject]@{
                action = 'Set-EntraUserExchangeOnlineFolderPermission'; userToGrant = '11111111-1111-1111-1111-111111111111'
                folderType = 'Calendar'; permissionRoleToSet = 'Reviewer'
            })

        Should -Invoke Get-EXOMailbox -Times 1 -Exactly -ParameterFilter { $Identity -eq '11111111-1111-1111-1111-111111111111' }
        Should -Invoke Set-MailboxFolderPermission -Times 1 -Exactly -ParameterFilter {
            $Identity -eq 'jane@contoso.com:\Kalender' -and $User -eq 'Default' -and $AccessRights -eq 'Reviewer'
        }
        Should -Invoke Get-EXORecipient -Times 0 -Exactly
    }

    It 'completes, without changing, when Default already has exactly the role' {
        $script:Entry = [pscustomobject]@{ AccessRights = @('Reviewer') }

        & $script:Body $script:Job ([pscustomobject]@{ userToGrant = 'jane@contoso.com'; folderType = 'Calendar'; permissionRoleToSet = 'Reviewer' })

        Should -Invoke Set-MailboxFolderPermission -Times 0 -Exactly
        $script:Logged[-1].Message | Should -Match 'already set'
    }

    It 'asks the loop to retry when Exchange does not know the mailbox yet' {
        Mock Get-EXOMailbox { throw (New-NotFound) }

        { & $script:Body $script:Job ([pscustomobject]@{ userToGrant = 'jane@contoso.com'; folderType = 'Calendar'; permissionRoleToSet = 'Reviewer' }) } |
        Should -Throw '*No Exchange Online mailbox*' -ErrorId 'RmaJobRetry,*'
    }

    It 'refuses a payload without a user' {
        { & $script:Body $script:Job ([pscustomobject]@{ folderType = 'Calendar'; permissionRoleToSet = 'Reviewer' }) } | Should -Throw "Payload field 'userToGrant'*"
    }
}
