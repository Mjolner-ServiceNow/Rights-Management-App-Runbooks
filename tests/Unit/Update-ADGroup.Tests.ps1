#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The runbook requires the ActiveDirectory module, which CI does not have, so its body is
# taken from the AST (tests/Helpers/RunbookBody.ps1) and run against the stand-ins in
# tests/Helpers/AdStubs.ps1. ServiceNow is a mock of Invoke-RmaRestMethod that answers as
# the insertMultiple endpoints do.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    . (Join-Path $PSScriptRoot '../Helpers/AdStubs.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Update-ADGroup.ps1'
    $script:Body = Get-RunbookBody -Path $path
    $script:Command = Get-RunbookCommand -Path $path

    function script:New-NotFound { [RmaTest.ADIdentityNotFoundException]::new('Cannot find an object with identity.') }
}

AfterAll {
    Remove-RmaAdStub
}

Describe 'Update-ADGroup' -Tag 'Unit' {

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
        $script:GroupObject = [pscustomobject]@{
            ObjectGUID = $script:GroupGuid; Name = 'Sales'; SamAccountName = 'Sales'; ObjectClass = 'group'
            DistinguishedName = 'CN=Sales,OU=Groups,DC=contoso,DC=com'; GroupScope = 'Global'; GroupCategory = 'Security'
            groupType = -2147483646; Description = 'Sales team'; ManagedBy = $null
        }
        Mock Get-ADGroup { $script:GroupObject }
        $script:Sets = [System.Collections.Generic.List[object]]::new()
        Mock Set-ADGroup { $script:Sets.Add($PesterBoundParameters) }
    }

    It 'handles the Update-ADGroup command' {
        $script:Command | Should -Be 'Update-ADGroup'
    }

    It 'sets and clears the attributes in one call and writes the group back with the sys_id' {
        & $script:Body $script:Job ([pscustomobject]@{
                action = 'Update-ADGroup'; group = 'Sales'; description = 'EU sales'; notes = ''; managedby = 'boss'
                groupScope = 'Global'; groupCategory = 'Security'; name = 'ignored'; groupsysid = 'b' * 32
            })

        $script:Sets.Count | Should -Be 1 -Because 'the scope and category are unchanged'
        $script:Sets[0].Identity | Should -Be $script:GroupGuid
        $script:Sets[0].Replace['description'] | Should -Be 'EU sales'
        $script:Sets[0].Clear | Should -Be @('info')
        $script:Sets[0].ManagedBy | Should -Be 'boss'
        $script:Logged[-1].Data.ignored | Should -Be 'name'
        $script:Calls[0].Uri | Should -Be "https://contoso.service-now.com/api/x_autps_active_dir/domain/$('d' * 32)/adgroup/insertMultiple"
        $script:Calls[0].Body[0].sysid | Should -Be ('b' * 32)
        $script:Calls[0].Body[0].managedby | Should -Be ''
    }

    It 'converts <From> to <To> in <Steps> step(s)' -ForEach @(
        @{ From = 'Global'; To = 'DomainLocal'; Steps = 2 }
        @{ From = 'DomainLocal'; To = 'Global'; Steps = 2 }
        @{ From = 'Global'; To = 'Universal'; Steps = 1 }
        @{ From = 'Universal'; To = 'DomainLocal'; Steps = 1 }
    ) {
        $script:GroupObject.GroupScope = $From

        & $script:Body $script:Job ([pscustomobject]@{ group = 'Sales'; groupscope = $To })

        $scopes = @($script:Sets | Where-Object { $_.ContainsKey('GroupScope') } | ForEach-Object { $_.GroupScope })
        $scopes.Count | Should -Be $Steps
        $scopes[-1] | Should -Be $To
        if ($Steps -eq 2) { $scopes[0] | Should -Be 'Universal' }
    }

    It 'changes the category' {
        & $script:Body $script:Job ([pscustomobject]@{ group = 'Sales'; groupcategory = '0' })

        Should -Invoke Set-ADGroup -Times 1 -Exactly -ParameterFilter { $GroupCategory -eq 'Distribution' }
    }

    It 'refuses to change the scope of a built-in group' {
        $script:GroupObject.groupType = -2147483643

        { & $script:Body $script:Job ([pscustomobject]@{ group = 'Sales'; groupscope = 'Universal' }) } | Should -Throw "*is a built-in group*"
        Should -Invoke Set-ADGroup -Times 0 -Exactly
    }

    It 'changes nothing, and still writes back, when no listed field is in the payload' {
        & $script:Body $script:Job ([pscustomobject]@{ group = 'Sales'; managedby = '' })

        Should -Invoke Set-ADGroup -Times 0 -Exactly
        $script:Logged[-1].Message | Should -Be 'AD group update asked for no change'
        $script:Calls.Count | Should -Be 1
    }

    It 'fails with the identity when the group does not exist' {
        Mock Get-ADGroup { throw (New-NotFound) }

        { & $script:Body $script:Job ([pscustomobject]@{ group = 'Gone' }) } | Should -Throw "No Active Directory group 'Gone'*"
    }

    It 'refuses a payload it cannot update from' -ForEach @(
        @{ Payload = @{ description = 'x' }; Field = 'group' }
        @{ Payload = @{ group = 'Sales'; groupscope = 'Forest' }; Field = 'groupscope' }
        @{ Payload = @{ group = 'Sales'; groupcategory = 'Mail' }; Field = 'groupcategory' }
    ) {
        { & $script:Body $script:Job ([pscustomobject] $Payload) } | Should -Throw "Payload field '$Field'*"
        Should -Invoke Get-ADGroup -Times 0 -Exactly
    }

    It 'fails, saying a rerun is safe, when ServiceNow does not record it' {
        $script:WriteStatus = 'error'

        { & $script:Body $script:Job ([pscustomobject]@{ group = 'Sales'; description = 'x' }) } | Should -Throw "AD group 'Sales' was updated, but ServiceNow did not record it. Running the job again is safe*"
    }
}
