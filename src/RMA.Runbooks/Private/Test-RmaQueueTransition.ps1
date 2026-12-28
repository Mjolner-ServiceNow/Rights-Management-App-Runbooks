function Test-RmaQueueTransition {
    <#
    .SYNOPSIS
        Reads the answer of the queue's compare-and-set endpoint. Returns $true only if the
        transition happened for this worker.
    .DESCRIPTION
        Internal. POST /api/x_autps_active_dir/queue/{sys_id}/{claim|heartbeat|requeue}
        answers { result: { won, status, worker_id, claimed_at } } (#201). A lost race is a
        200 with won=false, not an error.

        won must be the boolean true, not a string, a number or a missing field: an answer
        in a shape this does not know never counts as won. For a claim or a heartbeat the
        worker id on the row must also be this worker's.

        AcceptOwnClaim counts won=false as won when the row is in Work in Progress under
        this worker's id. That is the answer to a claim retried after its first attempt
        reached ServiceNow and its answer was lost.
    #>
    [CmdletBinding()]
    [OutputType([bool])]
    param(
        [AllowNull()] $Response,
        [string] $WorkerId,
        [switch] $AcceptOwnClaim
    )

    $result = Get-RmaProperty -InputObject $Response -Name 'result'
    if ($null -eq $result) { return $false }

    $wonValue = Get-RmaProperty -InputObject $result -Name 'won'
    $won = $wonValue -is [bool] -and $wonValue
    if (-not $WorkerId) { return [bool] $won }

    $ownRow = (Get-RmaProperty -InputObject $result -Name 'worker_id') -eq $WorkerId
    if ($won) { return $ownRow }
    [bool] ($AcceptOwnClaim -and $ownRow -and "$(Get-RmaProperty -InputObject $result -Name 'status')" -eq '2')
}
