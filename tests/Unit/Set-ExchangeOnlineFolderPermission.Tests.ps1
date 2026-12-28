#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The runbook requires the ExchangeOnlineManagement module, which CI does not have, so its
# body is taken from the AST (tests/Helpers/RunbookBody.ps1) and run against stand-ins for
# the cmdlets it calls.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Set-ExchangeOnlineFolderPermission.ps1'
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

Describe 'Set-ExchangeOnlineFolderPermission' -Tag 'Unit' {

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

    It 'handles the Set-ExchangeOnlineFolderPermission command' {
        $script:Command | Should -Be 'Set-ExchangeOnlineFolderPermission'
    }

    It "changes the grantee's entry on the folder of that type, found by type, not name" {
        & $script:Body $script:Job ([pscustomobject]@{
                action = 'Set-ExchangeOnlineFolderPermission'; mailboxName = 'jane@contoso.com'; folderType = 'Calendar'
                permissionRoleToSet = 'Reviewer'; userToGrant = 'bob@contoso.com'
            })

        Should -Invoke Set-MailboxFolderPermission -Times 1 -Exactly -ParameterFilter {
            $Identity -eq 'jane@contoso.com:\Kalender' -and $User -eq 'bob@contoso.com' -and $AccessRights -eq 'Reviewer'
        }
        $script:Logged[-1].Message | Should -Be 'Folder permission changed'
        $script:Logged[-1].Data.from | Should -Be 'AvailabilityOnly'
    }

    It 'adds an entry for a grantee who has none' {
        Mock Get-MailboxFolderPermission { throw [System.Exception]::new('There is no existing permission entry found for user: Bob.') }

        & $script:Body $script:Job ([pscustomobject]@{ mailboxName = 'jane@contoso.com'; folderType = 'Calendar'; permissionRoleToSet = 'Editor'; userToGrant = 'bob@contoso.com' })

        Should -Invoke Add-MailboxFolderPermission -Times 1 -Exactly -ParameterFilter { $AccessRights -eq 'Editor' }
        Should -Invoke Set-MailboxFolderPermission -Times 0 -Exactly
    }

    It 'sets the Default entry for userToGrant default' {
        & $script:Body $script:Job ([pscustomobject]@{ mailboxName = 'jane@contoso.com'; folderType = 'Calendar'; permissionRoleToSet = 'LimitedDetails'; userToGrant = 'default' })

        Should -Invoke Get-EXORecipient -Times 0 -Exactly
        Should -Invoke Set-MailboxFolderPermission -Times 1 -Exactly -ParameterFilter { $User -eq 'Default' }
    }

    It 'completes, without changing, when the grantee already has exactly the role' {
        $script:Entry = [pscustomobject]@{ AccessRights = @('Reviewer') }

        & $script:Body $script:Job ([pscustomobject]@{ mailboxName = 'jane@contoso.com'; folderType = 'Calendar'; permissionRoleToSet = 'Reviewer'; userToGrant = 'default' })

        Should -Invoke Set-MailboxFolderPermission -Times 0 -Exactly
        Should -Invoke Add-MailboxFolderPermission -Times 0 -Exactly
    }

    It 'fails when the mailbox has no folder of that type' {
        { & $script:Body $script:Job ([pscustomobject]@{ mailboxName = 'jane@contoso.com'; folderType = 'Tasks'; permissionRoleToSet = 'Reviewer'; userToGrant = 'default' }) } |
        Should -Throw "Mailbox 'jane@contoso.com' has no folder of type 'Tasks'*"
    }

    It 'refuses a payload it cannot set a permission from' -ForEach @(
        @{ Payload = @{ mailboxName = 'jane@contoso.com'; folderType = 'Calendar'; permissionRoleToSet = 'Boss'; userToGrant = 'default' }; Field = 'permissionRoleToSet' }
        @{ Payload = @{ mailboxName = 'jane@contoso.com'; folderType = 'My Calendar'; permissionRoleToSet = 'Reviewer'; userToGrant = 'default' }; Field = 'folderType' }
        @{ Payload = @{ folderType = 'Calendar'; permissionRoleToSet = 'Reviewer'; userToGrant = 'default' }; Field = 'mailboxName' }
        @{ Payload = @{ mailboxName = 'jane@contoso.com'; folderType = 'Calendar'; permissionRoleToSet = 'Reviewer'; userToGrant = 'Bob' }; Field = 'userToGrant' }
    ) {
        { & $script:Body $script:Job ([pscustomobject] $Payload) } | Should -Throw "Payload field '$Field'*"
        Should -Invoke Get-EXOMailbox -Times 0 -Exactly
    }
}
