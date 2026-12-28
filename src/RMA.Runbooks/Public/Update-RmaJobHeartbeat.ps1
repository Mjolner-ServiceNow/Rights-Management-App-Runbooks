function Update-RmaJobHeartbeat {
    <#
    .SYNOPSIS
        Renews this worker's claim on a job it is still running. Returns $true only if the
        claim is still its own.
    .DESCRIPTION
        The watchdog requeues any job whose claimed_at is older than StaleAfterMinutes. A
        full directory import runs for hours, so without renewal the watchdog would requeue
        it while it was still running, and a second worker would start the same import.

        The renewal is a compare-and-set on the ServiceNow side (#201): POST
        /api/x_autps_active_dir/queue/{sys_id}/heartbeat with this worker's id. The
        Scripted REST resource writes claimed_at, and answers won=true, only if the row is
        in Work in Progress under this worker's id. A renewal therefore never reports
        success for a job that has finished, been requeued, or been claimed by someone
        else, and never touches such a row. Before #201 this was a filtered Table API
        PATCH, which the instance applied whatever the filter (docs/DECISIONS.md F1).

        Invoke-RmaQueueLoop calls this from a background thread for every job it runs, so
        a runbook body does not call it itself.
    .PARAMETER WorkerId
        The id the job was claimed with. Defaults to this execution's, as the claim does.
    .EXAMPLE
        Update-RmaJobHeartbeat -Context $ctx -SysId $job.sys_id
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [PSTypeName('Rma.ServiceNowContext')] $Context,

        [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{32}$')]
        [string] $SysId,

        [ValidateNotNullOrEmpty()]
        [string] $WorkerId = (Get-RmaWorkerId)
    )

    $uri = "$($Context.BaseUri)/api/x_autps_active_dir/queue/$SysId/heartbeat"
    $body = @{ worker_id = $WorkerId } | ConvertTo-Json -Compress

    if (-not $PSCmdlet.ShouldProcess("ServiceNow job $SysId", 'Renew claim')) { return $false }

    # Not caught. A failed request is not a lost claim, and the caller has to tell the two
    # apart: the first is retried on the next beat, the second is not. Retrying a renewal
    # is harmless, since it only moves claimed_at forward on a row this worker holds.
    $response = Invoke-RmaRestMethod -Uri $uri -Method POST -Headers $Context.Headers -Body $body -MaxAttempts 2

    $held = Test-RmaQueueTransition -Response $response -WorkerId $WorkerId

    Write-RmaLog -Level $(if ($held) { 'Debug' } else { 'Warning' }) `
        -Message $(if ($held) { 'Job claim renewed' } else { 'Job claim no longer held by this worker' }) `
        -Data @{ sysId = $SysId; workerId = $WorkerId; held = $held }

    $held
}
