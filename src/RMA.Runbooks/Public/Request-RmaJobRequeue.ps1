function Request-RmaJobRequeue {
    <#
    .SYNOPSIS
        Puts a stranded job back to Pending, only if it is still stranded. Returns $true
        only if this call requeued it.
    .DESCRIPTION
        For Invoke-RmaQueueWatchdog. A compare-and-set on the ServiceNow side (#201): POST
        /api/x_autps_active_dir/queue/{sys_id}/requeue with StaleAfterMinutes and the
        reason. The Scripted REST resource moves the row back to Pending, clears the
        claim and writes the reason, and answers won=true, only if the row is still in
        Work in Progress with a claimed_at older than StaleAfterMinutes. A job whose
        worker renewed its claim, or finished, between the watchdog's read and this call
        is left alone, and two watchdogs cannot both requeue one row.

        Before #201 the watchdog wrote Pending through the Table API whatever the row's
        state by then, which could requeue a job that had just completed.

        A failed request throws: the watchdog logs it and goes on with the next job.
    .PARAMETER WorkerId
        Sent as the caller's id; the endpoint requires one. Defaults to this execution's.
    .EXAMPLE
        Request-RmaJobRequeue -Context $ctx -SysId $job.sys_id -StaleAfterMinutes 60 -Reason 'No heartbeat.'
    #>
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([bool])]
    param(
        [Parameter(Mandatory)] [PSTypeName('Rma.ServiceNowContext')] $Context,

        [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{32}$')]
        [string] $SysId,

        [Parameter(Mandatory)][ValidateRange(5, 1440)]
        [int] $StaleAfterMinutes,

        [Parameter(Mandatory)][ValidateNotNullOrEmpty()]
        [string] $Reason,

        [ValidateNotNullOrEmpty()]
        [string] $WorkerId = (Get-RmaWorkerId)
    )

    $uri = "$($Context.BaseUri)/api/x_autps_active_dir/queue/$SysId/requeue"
    $body = @{ worker_id = $WorkerId; stale_after_minutes = $StaleAfterMinutes; reason = $Reason } |
    ConvertTo-Json -Compress

    if (-not $PSCmdlet.ShouldProcess("ServiceNow job $SysId", 'Requeue to Pending')) { return $false }

    # Retrying is safe: a second attempt after a first that took effect finds the row
    # Pending and answers won=false, which the watchdog only counts as not requeued.
    $response = Invoke-RmaRestMethod -Uri $uri -Method POST -Headers $Context.Headers -Body $body -MaxAttempts 2

    Test-RmaQueueTransition -Response $response
}
