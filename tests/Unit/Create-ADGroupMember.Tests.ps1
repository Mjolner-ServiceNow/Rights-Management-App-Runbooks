#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The runbook requires the ActiveDirectory module, which CI does not have, so its body is
# taken from the AST (tests/Helpers/RunbookBody.ps1) and run against the stand-ins in
# tests/Helpers/AdStubs.ps1. ServiceNow is a mock of Invoke-RmaRestMethod that answers as
# the insertMultiple endpoints do.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    . (Join-Path $PSScriptRoot '../Helpers/AdStubs.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Create-ADGroupMember.ps1'
    $script:Body = Get-RunbookBody -Path $path
    $script:Command = Get-RunbookCommand -Path $path

    function script:New-NotFound { [RmaTest.ADIdentityNotFoundException]::new('Cannot find an object with identity.') }
}

AfterAll {
    Remove-RmaAdStub
}

Describe 'Create-ADGroupMember' -Tag 'Unit' {

    BeforeEach {
        # The script-scope variables the body reads, as the runbook sets them before the loop.
        $script:server = @{
            Server     = 'dc01.contoso.com'
            Credential = [pscredential]::new('CONTOSO\svc-rma', [securestring]::new())
        }
        $script:context = [pscustomobject]@{ BaseUri = 'https://contoso.service-now.com'; Headers = @{ Authorization = 'Basic x' } }
        $script:DomainId = 'd' * 32
        $script:Job = [pscustomobject]@{ sys_id = 'f' * 32 }

        $script:Logged = [System.Collections.Generic.List[object]]::new()
        Mock Write-RmaLog { $script:Logged.Add([pscustomobject]@{ Level = $Level; Message = $Message; Data = $Data }) }

        $script:WriteStatus = 'updated'
        $script:Calls = [System.Collections.Generic.List[object]]::new()
        Mock Invoke-RmaRestMethod {
            $sent = [Text.Encoding]::UTF8.GetString($Body) | ConvertFrom-Json -NoEnumerate
            $script:Calls.Add([pscustomobject]@{ Method = $Method; Uri = $Uri; Body = $sent })
            [pscustomobject]@{ result = [pscustomobject]@{
                    inserted = 0; updated = 1
                    results = @([pscustomobject]@{ index = 0; status = $script:WriteStatus; message = 'Update failed (ACL or data policy)' })
                }
            }
        }
        $script:GroupGuid = [guid]'22222222-2222-2222-2222-222222222222'
        $script:UserGuid = [guid]'11111111-1111-1111-1111-111111111111'
        $script:GroupDn = 'CN=Sales,OU=Groups,DC=contoso,DC=com'
        Mock Get-ADGroup { [pscustomobject]@{ ObjectGUID = $script:GroupGuid; SamAccountName = 'Sales'; DistinguishedName = $script:GroupDn } }
        $script:MemberOf = @('CN=Other,OU=Groups,DC=contoso,DC=com')
        Mock Get-ADUser { [pscustomobject]@{ ObjectGUID = $script:UserGuid; SamAccountName = 'jdoe'; Name = 'Jane Doe'; ObjectClass = 'user'; MemberOf = $script:MemberOf } }
        Mock Add-ADGroupMember {}
    }

    It 'handles the Create-ADGroupMember command' {
        $script:Command | Should -Be 'Create-ADGroupMember'
    }

    It 'adds the user by objectGUID and writes the membership back' {
        & $script:Body $script:Job ([pscustomobject]@{ action = 'Create-ADGroupMember'; group = 'Sales'; user = 'jdoe'; membersysid = 'c' * 32 })

        Should -Invoke Add-ADGroupMember -Times 1 -Exactly -ParameterFilter {
            $Identity -eq $script:GroupGuid -and $Members -eq $script:UserGuid -and $null -eq $MemberTimeToLive -and
            $Server -eq 'dc01.contoso.com' -and $Credential.UserName -eq 'CONTOSO\svc-rma'
        }
        $script:Calls[0].Uri | Should -Be "https://contoso.service-now.com/api/x_autps_active_dir/domain/$('d' * 32)/adgroupmember/insertMultiple"
        $back = $script:Calls[0].Body[0]
        $back.groupguid | Should -Be "$script:GroupGuid"
        $back.objectguid | Should -Be "$script:UserGuid"
        $back.objectclass | Should -Be 'user'
        $script:Logged[-1].Message | Should -Be 'AD user added to group'
    }

    It 'adds the membership with a time to live' {
        & $script:Body $script:Job ([pscustomobject]@{ group = 'Sales'; user = 'jdoe'; ttl = '2.00:00:00' })

        Should -Invoke Add-ADGroupMember -Times 1 -Exactly -ParameterFilter { $MemberTimeToLive -eq [timespan]::FromDays(2) }
    }

    It 'completes, without adding, when the user is already a member' {
        $script:MemberOf = @($script:GroupDn)

        & $script:Body $script:Job ([pscustomobject]@{ group = 'Sales'; user = 'jdoe' })

        Should -Invoke Add-ADGroupMember -Times 0 -Exactly
        $script:Logged[-1].Message | Should -Match 'already a member'
        $script:Calls.Count | Should -Be 1 -Because 'the membership is still written back'
    }

    It 'fails with the name of the <What> that does not exist' -ForEach @(
        @{ What = 'group'; Expected = "No Active Directory group 'Sales'*" }
        @{ What = 'user'; Expected = "No Active Directory user 'jdoe'*" }
    ) {
        if ($What -eq 'group') { Mock Get-ADGroup { throw (New-NotFound) } } else { Mock Get-ADUser { throw (New-NotFound) } }

        { & $script:Body $script:Job ([pscustomobject]@{ group = 'Sales'; user = 'jdoe' }) } | Should -Throw $Expected
        Should -Invoke Add-ADGroupMember -Times 0 -Exactly
    }

    It 'refuses a payload it cannot add a member from' -ForEach @(
        @{ Payload = @{ user = 'jdoe' }; Field = 'group' }
        @{ Payload = @{ group = 'Sales' }; Field = 'user' }
        @{ Payload = @{ group = 'Sales'; user = 'jdoe'; ttl = 'soon' }; Field = 'ttl' }
        @{ Payload = @{ group = 'Sales'; user = 'jdoe'; ttl = '-1.00:00:00' }; Field = 'ttl' }
    ) {
        { & $script:Body $script:Job ([pscustomobject] $Payload) } | Should -Throw "Payload field '$Field'*"
        Should -Invoke Get-ADGroup -Times 0 -Exactly
    }

    It 'fails, saying a rerun is safe, when ServiceNow does not record it' {
        $script:WriteStatus = 'error'

        { & $script:Body $script:Job ([pscustomobject]@{ group = 'Sales'; user = 'jdoe' }) } |
        Should -Throw "'jdoe' is a member of AD group 'Sales', but ServiceNow did not record it. Running the job again is safe*"
    }
}
