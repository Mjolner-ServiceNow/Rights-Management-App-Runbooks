#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The runbook requires the ActiveDirectory module, which CI does not have, so its body is
# taken from the AST (tests/Helpers/RunbookBody.ps1) and run against the stand-ins in
# tests/Helpers/AdStubs.ps1. ServiceNow is a mock of Invoke-RmaRestMethod that answers as
# the insertMultiple endpoints do.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    . (Join-Path $PSScriptRoot '../Helpers/RunbookBody.ps1')
    . (Join-Path $PSScriptRoot '../Helpers/AdStubs.ps1')
    $path = Join-Path $PSScriptRoot '../../src/runbooks/Create-ADGroup.ps1'
    $script:Body = Get-RunbookBody -Path $path
    $script:Command = Get-RunbookCommand -Path $path

    function script:New-NotFound { [RmaTest.ADIdentityNotFoundException]::new('Cannot find an object with identity.') }
}

AfterAll {
    Remove-RmaAdStub
}

Describe 'Create-ADGroup' -Tag 'Unit' {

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
        Mock Get-ADObject { [pscustomobject]@{ DistinguishedName = 'OU=Groups,DC=contoso,DC=com' } } -ParameterFilter { $Identity }
        Mock Get-ADObject {} -ParameterFilter { $LDAPFilter }
        $script:Created = $null
        Mock New-ADGroup { $script:Created = $PesterBoundParameters; [pscustomobject]@{ ObjectGUID = $script:GroupGuid } }
        Mock Get-ADGroup {
            [pscustomobject]@{
                ObjectGUID = $script:GroupGuid; Name = 'Sales'; SamAccountName = 'Sales'; ObjectClass = 'group'
                DistinguishedName = 'CN=Sales,OU=Groups,DC=contoso,DC=com'; GroupScope = 'Global'; GroupCategory = 'Security'
                Description = 'Sales team'; ManagedBy = 'CN=Boss,OU=Staff,DC=contoso,DC=com'
            }
        }
        $script:Payload = [pscustomobject]@{
            action = 'Create-ADGroup'; name = 'Sales'; groupScope = 'Global'; groupCategory = 'Security'; description = 'Sales team'
            path = 'OU=Groups,DC=contoso,DC=com'; managedby = 'boss'; notes = 'Owned by sales'; groupsysid = 'b' * 32
        }
    }

    It 'handles the Create-ADGroup command' {
        $script:Command | Should -Be 'Create-ADGroup'
    }

    It 'creates the group with its notes in one call and writes it back with the sys_id' {
        & $script:Body $script:Job $script:Payload

        $c = $script:Created
        $c.Name | Should -Be 'Sales'
        $c.SamAccountName | Should -Be 'Sales'
        $c.GroupScope | Should -Be 'Global'
        $c.GroupCategory | Should -Be 'Security'
        $c.Path | Should -Be 'OU=Groups,DC=contoso,DC=com'
        $c.ManagedBy | Should -Be 'boss'
        $c.OtherAttributes['info'] | Should -Be 'Owned by sales'

        $script:Calls[0].Uri | Should -Be "https://contoso.service-now.com/api/x_autps_active_dir/domain/$('d' * 32)/adgroup/insertMultiple"
        $back = $script:Calls[0].Body[0]
        $back.sysid | Should -Be ('b' * 32)
        $back.objectguid | Should -Be "$script:GroupGuid"
        $back.groupscope | Should -Be 'Global'
        $back.managedby | Should -Be 'CN=Boss,OU=Staff,DC=contoso,DC=com'
        $script:Logged[-1].Message | Should -Be 'AD group created'
    }

    It 'accepts <Scope> and <Category> as <ExpectedScope> <ExpectedCategory>' -ForEach @(
        @{ Scope = '0'; Category = '0'; ExpectedScope = 'DomainLocal'; ExpectedCategory = 'Distribution' }
        @{ Scope = 'universal'; Category = ''; ExpectedScope = 'Universal'; ExpectedCategory = 'Security' }
        @{ Scope = '1'; Category = '1'; ExpectedScope = 'Global'; ExpectedCategory = 'Security' }
    ) {
        & $script:Body $script:Job ([pscustomobject]@{ name = 'Sales'; groupscope = $Scope; groupcategory = $Category })

        $script:Created.GroupScope | Should -Be $ExpectedScope
        $script:Created.GroupCategory | Should -Be $ExpectedCategory
        $script:Created.Keys | Should -Not -Contain 'Path'
        $script:Created.Keys | Should -Not -Contain 'OtherAttributes'
    }

    It 'fails, without creating, when the sAMAccountName is taken' {
        Mock Get-ADObject { [pscustomobject]@{ DistinguishedName = 'CN=Sales,OU=Old,DC=contoso,DC=com' } } -ParameterFilter { $LDAPFilter -eq '(sAMAccountName=Sales)' }

        { & $script:Body $script:Job $script:Payload } | Should -Throw "The sAMAccountName 'Sales' is already used by CN=Sales,OU=Old,DC=contoso,DC=com*"
        Should -Invoke New-ADGroup -Times 0 -Exactly
    }

    It 'fails, without creating, when the target OU does not exist' {
        Mock Get-ADObject { throw (New-NotFound) } -ParameterFilter { $Identity }

        { & $script:Body $script:Job $script:Payload } | Should -Throw "No organizational unit 'OU=Groups,DC=contoso,DC=com'*"
        Should -Invoke New-ADGroup -Times 0 -Exactly
    }

    It 'refuses a payload it cannot create a group from' -ForEach @(
        @{ Change = @{ name = '' }; Field = 'name' }
        @{ Change = @{ name = 'Sales:EU' }; Field = 'name' }
        @{ Change = @{ groupScope = '' }; Field = 'groupscope' }
        @{ Change = @{ groupScope = 'Forest' }; Field = 'groupscope' }
        @{ Change = @{ groupCategory = 'Mail' }; Field = 'groupcategory' }
    ) {
        foreach ($key in $Change.Keys) { $script:Payload | Add-Member -NotePropertyName $key -NotePropertyValue $Change[$key] -Force }

        { & $script:Body $script:Job $script:Payload } | Should -Throw "Payload field '$Field'*"
        Should -Invoke New-ADGroup -Times 0 -Exactly
    }

    It 'fails, naming the created group, when ServiceNow does not record it' {
        $script:WriteStatus = 'error'

        { & $script:Body $script:Job $script:Payload } | Should -Throw "AD group 'Sales' was created (22222222-2222-2222-2222-222222222222), but ServiceNow did not record it*"
    }
}
