#Requires -Modules @{ ModuleName = 'Pester'; ModuleVersion = '5.5.0' }

# The claim is a compare-and-set in ServiceNow (#201): POST /queue/{sys_id}/claim answers
# { result: { won, status, worker_id, claimed_at } }, and a lost race is a 200 with won=false.

BeforeAll {
    Import-Module "$PSScriptRoot/../../src/RMA.Runbooks/RMA.Runbooks.psd1" -Force
    $script:Context = [pscustomobject]@{
        PSTypeName = 'Rma.ServiceNowContext'
        Instance   = 'contoso'
        BaseUri    = 'https://contoso.service-now.com'
        Headers    = @{ Authorization = 'Basic redacted' }
    }
    $script:SysId = 'a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6'
}

Describe 'Request-RmaJobClaim' -Tag 'Unit', 'Concurrency' {

    BeforeEach {
        Mock -ModuleName RMA.Runbooks Write-RmaLog {}
    }

    Context 'when this worker wins the race' {
        It 'returns true' {
            Mock -ModuleName RMA.Runbooks Invoke-RmaRestMethod {
                [pscustomobject]@{ result = [pscustomobject]@{ won = $true; worker_id = 'WORKER-A/job-1'; status = '2' } }
            }

            Request-RmaJobClaim -Context $script:Context -SysId $script:SysId -WorkerId 'WORKER-A/job-1' |
            Should -BeTrue
        }

        It 'POSTs this worker''s id, and nothing else, to the claim action of the queue endpoint' {
            Mock -ModuleName RMA.Runbooks Invoke-RmaRestMethod {
                [pscustomobject]@{ result = [pscustomobject]@{ won = $true; worker_id = 'WORKER-A/job-1'; status = '2' } }
            }

            $null = Request-RmaJobClaim -Context $script:Context -SysId $script:SysId -WorkerId 'WORKER-A/job-1'

            # The compare-and-set is the entire safety property. The Table API PATCH it
            # replaces ignored its filter and won rows that were not Pending (F1).
            Should -Invoke -ModuleName RMA.Runbooks Invoke-RmaRestMethod -Times 1 -Exactly -ParameterFilter {
                $sent = $Body | ConvertFrom-Json
                $Method -eq 'POST' -and
                $Uri -eq "https://contoso.service-now.com/api/x_autps_active_dir/queue/$($script:SysId)/claim" -and
                (@($sent.PSObject.Properties.Name) -join ',') -eq 'worker_id' -and $sent.worker_id -eq 'WORKER-A/job-1'
            }
        }

        It 'returns true when a retried claim finds the row already claimed by this worker' {
            # The first attempt reached ServiceNow and its answer was lost; the retry loses
            # the race to the first attempt, which was this worker's own.
            Mock -ModuleName RMA.Runbooks Invoke-RmaRestMethod {
                [pscustomobject]@{ result = [pscustomobject]@{ won = $false; worker_id = 'WORKER-A/job-1'; status = '2' } }
            }

            Request-RmaJobClaim -Context $script:Context -SysId $script:SysId -WorkerId 'WORKER-A/job-1' |
            Should -BeTrue
        }
    }

    Context 'when this worker loses' {
        It 'returns false when the endpoint answers <Case>' -ForEach @(
            @{ Case = 'won=false for another worker'; Result = [pscustomobject]@{ won = $false; worker_id = 'WORKER-B/job-9'; status = '2' } }
            @{ Case = 'won=false on a finished row this worker once held'; Result = [pscustomobject]@{ won = $false; worker_id = 'WORKER-A/job-1'; status = '4' } }
            @{ Case = 'won for another worker'; Result = [pscustomobject]@{ won = $true; worker_id = 'WORKER-B/job-9'; status = '2' } }
            @{ Case = 'won as a string, a shape it does not know'; Result = [pscustomobject]@{ won = 'true'; worker_id = 'WORKER-A/job-1'; status = '1' } }
            @{ Case = 'without won, as the Table API did'; Result = [pscustomobject]@{ worker_id = 'WORKER-A/job-1'; status = '1' } }
            @{ Case = 'no result'; Result = $null }
        ) {
            $answer = [pscustomobject]@{ result = $Result }
            Mock -ModuleName RMA.Runbooks Invoke-RmaRestMethod { $answer }.GetNewClosure()

            Request-RmaJobClaim -Context $script:Context -SysId $script:SysId -WorkerId 'WORKER-A/job-1' |
            Should -BeFalse
        }
    }

    Context 'when the claim request itself fails' {
        It 'returns false rather than proceeding unclaimed' {
            # This is the Create-ADGroup defect. The old code caught the failure and ran
            # the job anyway, leaving it Pending so the next poll re-executed it.
            Mock -ModuleName RMA.Runbooks Invoke-RmaRestMethod { throw 'ServiceNow 503' }

            Request-RmaJobClaim -Context $script:Context -SysId $script:SysId -WorkerId 'WORKER-A/job-1' |
            Should -BeFalse
        }

        It 'logs a warning so a persistent failure is visible' {
            Mock -ModuleName RMA.Runbooks Invoke-RmaRestMethod { throw 'ServiceNow 503' }

            $null = Request-RmaJobClaim -Context $script:Context -SysId $script:SysId -WorkerId 'W/1'

            Should -Invoke -ModuleName RMA.Runbooks Write-RmaLog -Times 1 -ParameterFilter {
                $Level -eq 'Warning'
            }
        }
    }

    Context 'input validation' {
        It 'rejects a malformed sys_id' {
            { Request-RmaJobClaim -Context $script:Context -SysId 'not-a-sys-id' -WorkerId 'W/1' } |
            Should -Throw
        }
    }
}
