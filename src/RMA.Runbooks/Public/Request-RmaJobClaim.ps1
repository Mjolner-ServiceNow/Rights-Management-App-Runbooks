function Request-RmaJobClaim {
    <#
    .SYNOPSIS
        Atomically claims a queued job. Returns $true only if this worker won.
    .DESCRIPTION
        This is the fix for duplicate execution.

        The claim is a compare-and-set on the ServiceNow side (#201): POST
        /api/x_autps_active_dir/queue/{sys_id}/claim with this worker's id. The Scripted
        REST resource moves the row from Pending to Work in Progress, writes worker_id and
        claimed_at, and answers won=true, only if the row was still Pending; otherwise it
        changes nothing and answers won=false. Two workers that race for one row cannot
        both win.

        Before #201 this was a Table API PATCH filtered on status=1, which the instance
        ignores on a single-record PATCH (docs/DECISIONS.md F1), so it won rows that were
        Completed or held by another worker.

        A request that fails is retried once. If the first attempt reached ServiceNow but
        its answer was lost, the retry answers won=false with this worker's own id on a
        row in Work in Progress; that is counted as won, since the claim is this worker's.
    .PARAMETER WorkerId
        Unique per execution. Defaults to the machine plus the Automation job id, the
        sandbox id when the job id is unavailable, or the process otherwise, which
        distinguishes two runs on the same worker. See Get-RmaWorkerId.
    .EXAMPLE
        if (-not (Request-RmaJobClaim -Context $ctx -SysId $job.sys_id)) { continue }
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [PSTypeName('Rma.ServiceNowContext')] $Context,

        [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{32}$')]
        [string] $SysId,

        [ValidateNotNullOrEmpty()]
        [string] $WorkerId = (Get-RmaWorkerId)
    )

    $uri = "$($Context.BaseUri)/api/x_autps_active_dir/queue/$SysId/claim"
    $body = @{ worker_id = $WorkerId } | ConvertTo-Json -Compress

    try {
        $response = Invoke-RmaRestMethod -Uri $uri -Method POST -Headers $Context.Headers -Body $body -MaxAttempts 2
    } catch {
        # A failed claim must never be swallowed. Treating it as "not claimed" is the safe
        # outcome: the job stays Pending and some worker retries it later. The previous
        # code caught this and continued, which executed an unclaimed job in a loop.
        Write-RmaLog -Level Warning -Message 'Job claim request failed; treating as not claimed' -Data @{
            sysId = $SysId; error = $_.Exception.Message
        }
        return $false
    }

    $won = Test-RmaQueueTransition -Response $response -WorkerId $WorkerId -AcceptOwnClaim

    Write-RmaLog -Level $(if ($won) { 'Information' } else { 'Debug' }) `
        -Message $(if ($won) { 'Job claimed' } else { 'Job claim lost to another worker' }) `
        -Data @{ sysId = $SysId; workerId = $WorkerId; won = $won }

    $won
}
