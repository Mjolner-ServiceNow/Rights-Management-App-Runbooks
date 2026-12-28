#Requires -Version 7.2
#Requires -Modules @{ ModuleName = 'RMA.Runbooks'; RequiredVersion = '2.7.0' }

<#
.SYNOPSIS
    Requeues jobs stranded in Work in Progress. Covers every command in one runbook.
.DESCRIPTION
    A job is claimed, then its worker dies: the VM reboots, the network partitions, or the
    process is killed. Without this, that job stays in Work in Progress forever and no
    later run will ever pick it up, because the queue query only matches Pending.

    The watchdog is the safety net behind the try/finally in Invoke-RmaQueueLoop. The
    finally block handles the ordinary cases; this handles the ones where the process
    never reached it.

    Started by the ServiceNow application on a cadence, not by an Azure Automation
    schedule. It cannot be request-driven like the command runbooks: there is no event for
    "a worker died", so this one has to be a periodic sweep. Running several instances
    concurrently is safe.

    A running job renews claimed_at every HeartbeatMinutes (Invoke-RmaQueueLoop, 5 by
    default), so StaleAfterMinutes is measured against that interval rather than against
    the longest job. Keep it at three heartbeats or more, so two failed renewals in a row
    do not requeue a job that is still running.
.PARAMETER StaleAfterMinutes
    How long a claim may be held before it is presumed dead.
.PARAMETER MaxRequeue
    Ceiling per run. If more than this are stranded, something systemic is wrong and a
    human should look rather than the watchdog silently churning.
#>

[CmdletBinding(SupportsShouldProcess)]
param(
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-f]{32}$')]  [string] $DomainId,
    [Parameter(Mandatory)][ValidatePattern('^[a-z0-9-]{2,40}$')][string] $Instance,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()]            [string] $VaultName,
    [Parameter(Mandatory)][ValidatePattern('^[0-9a-fA-F-]{36}$')][string] $ManagedIdentityClientId,
    [Parameter(Mandatory)][ValidateNotNullOrEmpty()]            [string] $ServiceNowUserName,

    [ValidateRange(5, 1440)] [int] $StaleAfterMinutes = 30,
    [ValidateRange(1, 500)]  [int] $MaxRequeue        = 50
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
# The Automation job pane prints ANSI escape codes literally, which buries the text of
# every error record under colour sequences.
$PSStyle.OutputRendering = 'PlainText'

$context = Test-RmaPrerequisite -Instance $Instance -VaultName $VaultName `
    -ManagedIdentityClientId $ManagedIdentityClientId -ServiceNowUserName $ServiceNowUserName

$cutoff = (Get-Date).ToUniversalTime().AddMinutes(-$StaleAfterMinutes)

# status=2 is Work in Progress. claimed_at is written by Request-RmaJobClaim.
$query = 'domain={0}^status=2^claimed_atRELATIVELT@minute@ago@{1}' -f $DomainId, $StaleAfterMinutes
$uri = '{0}/api/now/table/x_autps_active_dir_command_queue?sysparm_query={1}&sysparm_limit={2}' -f
$context.BaseUri, [uri]::EscapeDataString($query), ($MaxRequeue + 1)

function Invoke-RmaRequeue {
    [CmdletBinding(SupportsShouldProcess)]
    [OutputType([string])]
    param(
        [Parameter(Mandatory)] [PSTypeName('Rma.ServiceNowContext')] $Context,
        [Parameter(Mandatory)][AllowEmptyCollection()] [object[]] $StaleJobs,
        [Parameter(Mandatory)][ValidateRange(5, 1440)] [int] $StaleAfterMinutes
    )

    $requeued = 0
    foreach ($job in $StaleJobs) {
        # Not Get-RmaProperty: that is private to the module, and calling it from here threw
        # the first time a real stranded job was found. Read guarded, because a direct read
        # of a missing property throws under StrictMode.
        $workerProperty = $job.PSObject.Properties['worker_id']
        $worker = if ($workerProperty) { $workerProperty.Value }
        $reason = "Requeued by watchdog: no terminal state from '$worker' within $StaleAfterMinutes minutes."

        if (-not $PSCmdlet.ShouldProcess($job.sys_id, 'Requeue to Pending')) { continue }

        try {
            # A compare-and-set (#201): a job that renewed its claim or finished since the
            # scan is left alone, and only a requeue that happened is counted.
            if (Request-RmaJobRequeue -Context $Context -SysId $job.sys_id -StaleAfterMinutes $StaleAfterMinutes -Reason $reason -Confirm:$false) {
                $requeued++
                Write-RmaLog -Level Warning -Message 'Stranded job requeued' -Data @{ sysId = $job.sys_id; previousWorker = $worker }
            } else {
                Write-RmaLog -Level Information -Message 'Job no longer stranded; not requeued' -Data @{ sysId = $job.sys_id; previousWorker = $worker }
            }
        } catch {
            Write-RmaLog -Level Error -Message 'Could not requeue stranded job' -Data @{ sysId = $job.sys_id; error = $_.Exception.Message }
        }
    }
    Write-Output "Requeued $requeued of $($StaleJobs.Count) stranded job(s)."
}

$stale = @((Invoke-RmaRestMethod -Uri $uri -Method GET -Headers $context.Headers).result)

Write-RmaLog -Level Information -Message 'Watchdog scan complete' -Data @{
    strandedFound = $stale.Count; staleAfterMinutes = $StaleAfterMinutes; cutoffUtc = $cutoff.ToString('o')
}

if ($stale.Count -eq 0) {
    Write-Output 'No stranded jobs.'
} elseif ($stale.Count -gt $MaxRequeue) {
    # Deliberately refuse to act. Mass stranding means the workers or ServiceNow are
    # broken, and requeueing hundreds of jobs into a broken system makes it worse.
    Write-RmaLog -Level Error -Message 'Stranded job count exceeds MaxRequeue; refusing to requeue' `
        -Data @{ found = $stale.Count; maxRequeue = $MaxRequeue }
    throw "Found $($stale.Count) stranded jobs, above the MaxRequeue ceiling of $MaxRequeue. " +
    'This indicates a systemic failure. Investigate the workers before requeueing.'
} else {
    Invoke-RmaRequeue -Context $context -StaleJobs $stale -StaleAfterMinutes $StaleAfterMinutes
}
