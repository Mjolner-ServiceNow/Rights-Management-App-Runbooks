#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The watchdog's requeue is a compare-and-set in ServiceNow (#201): POST
# /queue/{sys_id}/requeue answers won=true only if the row was still stranded.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    $script:Context = [pscustomobject]@{
        PSTypeName = 'Rma.ServiceNowContext'
        Instance   = 'contoso'
        BaseUri    = 'https://contoso.service-now.com'
        Headers    = @{ Authorization = 'Basic redacted' }
    }
    $script:SysId = 'a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6'
    $script:Requeue = @{
        Context = $script:Context; SysId = $script:SysId; StaleAfterMinutes = 60
        Reason = 'Requeued by watchdog.'; WorkerId = 'WATCHDOG/1'
    }
}

Describe 'Request-RmaJobRequeue' -Tag 'Unit', 'Concurrency' {

    It 'returns true when the endpoint requeued the job' {
        Mock -ModuleName RMA.Runbooks Invoke-RmaRestMethod {
            [pscustomobject]@{ result = [pscustomobject]@{ won = $true; status = '1'; worker_id = '' } }
        }

        Request-RmaJobRequeue @script:Requeue | Should -BeTrue
    }

    It 'POSTs the staleness, the reason and the caller''s id to the requeue action' {
        Mock -ModuleName RMA.Runbooks Invoke-RmaRestMethod {
            [pscustomobject]@{ result = [pscustomobject]@{ won = $true; status = '1' } }
        }

        $null = Request-RmaJobRequeue @script:Requeue

        Should -Invoke -ModuleName RMA.Runbooks Invoke-RmaRestMethod -Times 1 -Exactly -ParameterFilter {
            $sent = $Body | ConvertFrom-Json
            $Method -eq 'POST' -and
            $Uri -eq "https://contoso.service-now.com/api/x_autps_active_dir/queue/$($script:SysId)/requeue" -and
            $sent.stale_after_minutes -eq 60 -and $sent.reason -eq 'Requeued by watchdog.' -and $sent.worker_id -eq 'WATCHDOG/1'
        }
    }

    It 'returns false when the endpoint answers <Case>' -ForEach @(
        @{ Case = 'won=false: the job renewed its claim or finished since the scan'; Result = [pscustomobject]@{ won = $false; status = '2' } }
        @{ Case = 'won as a string'; Result = [pscustomobject]@{ won = 'true'; status = '1' } }
        @{ Case = 'no result'; Result = $null }
    ) {
        $answer = [pscustomobject]@{ result = $Result }
        Mock -ModuleName RMA.Runbooks Invoke-RmaRestMethod { $answer }.GetNewClosure()

        Request-RmaJobRequeue @script:Requeue | Should -BeFalse
    }

    It 'throws when the request fails' {
        Mock -ModuleName RMA.Runbooks Invoke-RmaRestMethod { throw 'POST failed after 2 attempt(s) (HTTP 503)' }

        { Request-RmaJobRequeue @script:Requeue } | Should -Throw '*HTTP 503*'
    }

    It 'sends nothing under -WhatIf' {
        Mock -ModuleName RMA.Runbooks Invoke-RmaRestMethod {}

        Request-RmaJobRequeue @script:Requeue -WhatIf | Should -BeFalse
        Should -Invoke -ModuleName RMA.Runbooks Invoke-RmaRestMethod -Times 0 -Exactly
    }
}
