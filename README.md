# Rights Management App — Runbooks

Automation runbooks that connect ServiceNow to Active Directory and Microsoft Entra ID,
and the shared PowerShell module they run on.

This repository holds no credentials and deploys nothing itself. The Azure resources the
runbooks need are provisioned by hand for now — there is no infrastructure-as-code here.
See [`docs/AZURE-RESOURCES.md`](docs/AZURE-RESOURCES.md) for what to create.

| | |
|---|---|
| **Shared module** | [`src/RMA.Runbooks`](src/RMA.Runbooks) — queue handling, identity, logging |
| **Runbooks** | [`src/runbooks`](src/runbooks) — see *Runbooks* below |
| **Scripts** | [`scripts`](scripts) — prepare a worker host, install the modules on it, create the app registration, try a change on a test worker |
| **CI** | [`.github/workflows/ci.yml`](.github/workflows/ci.yml) — validation only, no Azure access |
| **Release** | [`.github/workflows/release.yml`](.github/workflows/release.yml) — packages the module for worker installation |
| **Architecture** | [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) |
| **Azure resources** | [`docs/AZURE-RESOURCES.md`](docs/AZURE-RESOURCES.md) — what to build in Azure |
| **Installation** | [`docs/INSTALLATION.md`](docs/INSTALLATION.md) — start here |
| **Updating** | [`docs/DEPLOYMENT.md`](docs/DEPLOYMENT.md) |
| **Go-live checklist** | [`docs/PRODUCTION-CHECKLIST.md`](docs/PRODUCTION-CHECKLIST.md) |
| **Operations** | [`docs/RUNBOOK-OPERATIONS.md`](docs/RUNBOOK-OPERATIONS.md) |
| **Handover** | [`HANDOVER.md`](HANDOVER.md) — state of the work and the open points |
| **Decisions** | [`docs/DECISIONS.md`](docs/DECISIONS.md) — why things are as they are |
| **Work tracking** | [RMA 2.0 board](https://github.com/orgs/Mjolner-ServiceNow/projects/1) — every piece of work is an issue with an owner; see *Tracking work* in [`docs/CONTRIBUTING.md`](docs/CONTRIBUTING.md) |

## Why this repository exists

It replaces a library in which the same 200-line preamble was pasted into 63 runbooks. That
structure produced four defects the customer's engineers found in production:

| Defect | Now |
|---|---|
| No atomic job claim, so two runs could execute the same job | `Request-RmaJobClaim` sends a conditional update and verifies it won. **Not yet atomic:** ServiceNow ignores the condition, so this needs a server-side compare-and-set — see [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md#job-lifecycle) |
| 59 runbooks could strand a job with no terminal state | `Invoke-RmaQueueLoop` guarantees Completed or Failed via `try/finally`, with a watchdog behind it |
| Runtime `Install-Module` with no pinned version filled the worker's disk | Dependencies are `#Requires` assertions; provisioning is `scripts/Initialize-RmaWorker.ps1` |
| Module install ran before any configuration was validated | `#Requires` at parse time, then `Test-RmaPrerequisite` cheapest-check-first |

Secrets are gone too: the workload authenticates with a user-assigned managed identity,
federated to the app registration. See [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md).

## Local development

Requires PowerShell 7.2+, and Pester 5.5+ / PSScriptAnalyzer 1.25+ for the build scripts.

```powershell
./build/Invoke-Format.ps1                        # apply house formatting
./build/Invoke-Analysis.ps1 -FailOn Error,Warning # the gate CI runs
./build/Invoke-Tests.ps1                          # Pester with coverage
./build/Assert-Coverage.ps1 -Path ./tests/Coverage.xml -MinimumPercent 70
./build/Test-ModuleManifestIntegrity.ps1          # manifest vs reality
```

CI runs all of these on every pull request, with the formatter in `-Check` mode, plus
`build/Assert-ModuleVersionBump.ps1`, which fails a pull request that changes the module
without raising `ModuleVersion`. None of them touch Azure, so the workflow needs no secrets
and runs safely on forks.

## Runbooks

| Runbook | Started by | What it does |
|---|---|---|
| [`Create-EntraUser`](src/runbooks/Create-EntraUser.ps1) | The ServiceNow application, per request | The reference command runbook for Entra ID. A new Entra ID runbook starts as a copy of it. |
| [`Disable-RevokeSignInTokens`](src/runbooks/Disable-RevokeSignInTokens.ps1) | The ServiceNow application, per request (`Revoke-SignInTokens`) | Disables an Entra ID user and revokes their sign-in sessions; a user already disabled has their sessions revoked again; a user synchronised from on-premises AD has their sessions revoked and the job fails, naming `Disable-ADUser` |
| [`Disable-EntraUser`](src/runbooks/Disable-EntraUser.ps1) | The ServiceNow application, per request | Disables an Entra ID user; refuses one synchronised from on-premises AD |
| [`Remove-EntraUser`](src/runbooks/Remove-EntraUser.ps1) | The ServiceNow application, per request | Deletes an Entra ID user (soft delete, restorable for 30 days); a user already gone completes the job |
| [`Enable-EntraUser`](src/runbooks/Enable-EntraUser.ps1) | The ServiceNow application, per request | Enables a disabled Entra ID user |
| [`Create-EntraGuestUser`](src/runbooks/Create-EntraGuestUser.ps1) | The ServiceNow application, per request | Invites an Entra ID guest, optionally with the invitation e-mail, and sets company, manager and sponsor; written back when the payload carries the ServiceNow record |
| [`Update-EntraUser`](src/runbooks/Update-EntraUser.ps1) | The ServiceNow application, per request | Sets the listed properties of an Entra ID user in one request, and its manager, sponsor and mobile authentication method; written back through `/entraiduser/insertMultiple` |
| [`Update-EntraGroup`](src/runbooks/Update-EntraGroup.ps1) | The ServiceNow application, per request | Changes an Entra ID group's name, mail nickname and description; a name another group has fails the job |
| [`Update-EntraAdministrativeUnit`](src/runbooks/Update-EntraAdministrativeUnit.ps1) | The ServiceNow application, per request | Changes an Entra ID administrative unit's name, description and membership; a name another unit has fails the job |
| [`Create-EntraGroup`](src/runbooks/Create-EntraGroup.ps1) | The ServiceNow application, per request | Creates an Entra ID security or Microsoft 365 group, assigned or dynamic, with its owner, and writes it back through `/entraidgroup/insertMultiple`; a group of the same name fails the job |
| [`Remove-EntraGroup`](src/runbooks/Remove-EntraGroup.ps1) | The ServiceNow application, per request | Deletes an Entra ID group by object id (soft delete, to Deleted groups); a group already gone completes the job, one synchronised from on-premises AD is refused |
| [`Set-EntraUserAuthenticationPhoneMethod`](src/runbooks/Set-EntraUserAuthenticationPhoneMethod.ps1) | The ServiceNow application, per request | Adds an Entra ID user's mobile phone authentication method, or changes its number; the same number already set completes the job |
| [`Set-EntraUserPassword`](src/runbooks/Set-EntraUserPassword.ps1) | The ServiceNow application, per request | Resets an Entra ID user's password; optionally requires a change at next sign-in. Refuses a user synchronised from on-premises AD |
| [`Create-EntraGroupMember`](src/runbooks/Create-EntraGroupMember.ps1) | The ServiceNow application, per request | Adds a user to an Entra ID group and records the membership through `/entraidgroupmember/insertMultiple`; a user already a member completes the job, a group with dynamic membership is refused |
| [`Remove-EntraGroupMember`](src/runbooks/Remove-EntraGroupMember.ps1) | The ServiceNow application, per request | Removes a user from an Entra ID group; a membership already gone completes the job |
| [`Create-EntraAUUserMember`](src/runbooks/Create-EntraAUUserMember.ps1) | The ServiceNow application, per request | Adds a user to an Entra ID administrative unit; a user already a member completes the job, a unit with dynamic membership is refused |
| [`Create-EntraAUGroupMember`](src/runbooks/Create-EntraAUGroupMember.ps1) | The ServiceNow application, per request | Adds a group to an Entra ID administrative unit; a group already a member completes the job, a unit with dynamic membership is refused |
| [`Create-EntraAdministrativeUnit`](src/runbooks/Create-EntraAdministrativeUnit.ps1) | The ServiceNow application, per request | Creates an Entra ID administrative unit, assigned or dynamic, and writes it back through `/entraidadministrativeunit/insertMultiple`; a unit of the same name fails the job |
| [`Remove-EntraAdministrativeUnit`](src/runbooks/Remove-EntraAdministrativeUnit.ps1) | The ServiceNow application, per request | Deletes an Entra ID administrative unit by object id (soft delete, to deleted items); its members stay. One already gone completes the job |
| [`Remove-EntraAUUserMember`](src/runbooks/Remove-EntraAUUserMember.ps1) | The ServiceNow application, per request | Removes a user from an Entra ID administrative unit; a membership already gone completes the job, a unit with dynamic membership is refused |
| [`Remove-EntraAUGroupMember`](src/runbooks/Remove-EntraAUGroupMember.ps1) | The ServiceNow application, per request | Removes a group from an Entra ID administrative unit; a membership already gone completes the job, a unit with dynamic membership is refused |
| [`Create-ADDistributionGroup`](src/runbooks/Create-ADDistributionGroup.ps1) | The ServiceNow application, per request | Creates an Exchange Online distribution group (1.0's name) with its members and owners in one call; a recipient of the same name fails the job |
| [`Add-MailboxPermission`](src/runbooks/Add-MailboxPermission.ps1) | The ServiceNow application, per request | Gives a user Full Access to another user's Exchange Online mailbox; one who has it already completes the job |
| [`Set-ExchangeOnlineFolderPermission`](src/runbooks/Set-ExchangeOnlineFolderPermission.ps1) | The ServiceNow application, per request | Sets a user's (or Default's) role on a folder of a mailbox, found by type; adds the entry when there is none |
| [`Set-EntraUserExchangeOnlineFolderPermission`](src/runbooks/Set-EntraUserExchangeOnlineFolderPermission.ps1) | The ServiceNow application, per request | Sets the Default role on a folder of the user's own mailbox, such as making the calendar Reviewer for everyone |
| [`Update-EntraUserHideMailbox`](src/runbooks/Update-EntraUserHideMailbox.ps1) | The ServiceNow application, per request | Hides a user's Exchange Online mailbox from the address lists. The first runbook that connects to Exchange Online, with the organization read from Graph (D20). |
| [`Initial-Import-EntraUsers`](src/runbooks/Initial-Import-EntraUsers.ps1) | The ServiceNow application, per domain | Imports every Entra ID user into ServiceNow through `/entraiduser/insertMultiple`, a Graph page per batch, then calls `/entraiduser/cleanup` only if every user was written |
| [`Initial-Import-EntraGroups`](src/runbooks/Initial-Import-EntraGroups.ps1) | The ServiceNow application, per domain, weekly | Imports every Entra ID group through `/entraidgroup/insertMultiple` and the members of synced groups through `/entraidgroupmember/insertMultiple`, cleaning up each synced group's members, then calls `/entraidgroup/cleanup` only if every record was written |
| [`Unlock-ADUser`](src/runbooks/Unlock-ADUser.ps1) | The ServiceNow application, per request | Unlocks a locked-out AD user. The reference for Active Directory runbooks: the service account from Key Vault, `-Server` and `-Credential` on every AD cmdlet. |
| [`Enable-ADUser`](src/runbooks/Enable-ADUser.ps1) | The ServiceNow application, per request | Enables a disabled AD user |
| [`Disable-ADUser`](src/runbooks/Disable-ADUser.ps1) | The ServiceNow application, per request | Disables an AD user |
| [`Remove-ADUser`](src/runbooks/Remove-ADUser.ps1) | The ServiceNow application, per request | Deletes an AD user; a user already gone completes the job |
| [`Remove-ADGroup`](src/runbooks/Remove-ADGroup.ps1) | The ServiceNow application, per request | Deletes an AD group; a group already gone completes the job |
| [`Remove-ADGroupMember`](src/runbooks/Remove-ADGroupMember.ps1) | The ServiceNow application, per request | Removes a user from an AD group; a membership already gone completes the job |
| [`Create-ADUser`](src/runbooks/Create-ADUser.ps1) | The ServiceNow application, per request | Creates an AD user with all its attributes in one call and writes it back through `/aduser/insertMultiple`; a taken sAMAccountName or UPN fails the job |
| [`Update-ADUser`](src/runbooks/Update-ADUser.ps1) | The ServiceNow application, per request | Sets or clears the listed attributes of an AD user in one call and writes it back; other payload fields are ignored |
| [`Update-ADUserName`](src/runbooks/Update-ADUserName.ps1) | The ServiceNow application, per request | Renames an AD user (its CN) and writes it back |
| [`Update-ADUserPath`](src/runbooks/Update-ADUserPath.ps1) | The ServiceNow application, per request | Moves an AD user to another OU or container and writes it back |
| [`Change-ADSamaccountname`](src/runbooks/Change-ADSamaccountname.ps1) | The ServiceNow application, per request | Changes an AD user's sAMAccountName after checking it is free, and writes it back |
| [`Create-ADGroup`](src/runbooks/Create-ADGroup.ps1) | The ServiceNow application, per request | Creates an AD group and writes it back through `/adgroup/insertMultiple`; a taken name fails the job |
| [`Update-ADGroup`](src/runbooks/Update-ADGroup.ps1) | The ServiceNow application, per request | Updates an AD group's description, notes, manager, scope and category, and writes it back |
| [`Create-ADGroupMember`](src/runbooks/Create-ADGroupMember.ps1) | The ServiceNow application, per request | Adds an AD user to a group, optionally with a time to live; one already a member completes the job |
| [`Create-ADOrganizationalUnit`](src/runbooks/Create-ADOrganizationalUnit.ps1) | The ServiceNow application, per request | Creates an OU and writes it back through `/adorganizationalunit/insertMultiple`; one of the same name under the parent fails the job |
| [`Update-ADOrganizationalUnit`](src/runbooks/Update-ADOrganizationalUnit.ps1) | The ServiceNow application, per request | Sets or clears an OU's display name, description, city and country, and writes it back |
| [`Move-ADGroupToOrganizationalUnit`](src/runbooks/Move-ADGroupToOrganizationalUnit.ps1) | The ServiceNow application, per request | Moves an AD group to another OU |
| [`Remove-ADOrganizationalUnit`](src/runbooks/Remove-ADOrganizationalUnit.ps1) | The ServiceNow application, per request | Deletes an empty, unprotected OU; refuses a protected or non-empty one |
| [`Set-ADUserPassword`](src/runbooks/Set-ADUserPassword.ps1) | The ServiceNow application, per request | Resets an AD user's password; optionally requires a change at next logon and unlocks |
| [`Initial-Import-ADUsers`](src/runbooks/Initial-Import-ADUsers.ps1) | The ServiceNow application, per domain | Imports every AD user into ServiceNow through `/aduser/insertMultiple`, then calls `/aduser/cleanup` only if every user was written |
| [`Initial-Import-ADGroups`](src/runbooks/Initial-Import-ADGroups.ps1) | The ServiceNow application, per domain, weekly | Imports every AD group through `/adgroup/insertMultiple` and the members of synced groups through `/adgroupmember/insertMultiple`, cleaning up each synced group's members, then calls `/adgroup/cleanup` only if every record was written |
| [`Import-ADUsers`](src/runbooks/Import-ADUsers.ps1) | The ServiceNow application, hourly, per domain | Imports the AD users created or changed in the last 24 hours (`whenChanged`) into ServiceNow through `/aduser/insertMultiple`. No cleanup: it imports only the changed users |
| [`Import-ADGroups`](src/runbooks/Import-ADGroups.ps1) | The ServiceNow application, hourly, per domain | Imports the AD groups created or changed in the last 24 hours (`whenChanged`) through `/adgroup/insertMultiple`, and the members of synced groups through `/adgroupmember/insertMultiple` with that group's member cleanup. No group cleanup |
| [`Import-ADGroupMembers`](src/runbooks/Import-ADGroupMembers.ps1) | The ServiceNow application, per group (`group`) | Writes every member of one AD group through `/adgroupmember/insertMultiple`, read with one memberOf search, then calls `/adgroupmember/cleanup` for that group only if every member was written |
| [`Import-ADManagers`](src/runbooks/Import-ADManagers.ps1) | The ServiceNow application, per domain | Writes every AD user's manager (DN) through `/aduser/insertMultiple` in update mode; an empty manager clears it. Creates no users, no cleanup |
| [`Import-ADOrganizationalUnits`](src/runbooks/Import-ADOrganizationalUnits.ps1) | The ServiceNow application, per domain | Imports every AD OU through `/adorganizationalunit/insertMultiple`, then calls `/adorganizationalunit/cleanup` only if every OU was written |
| [`Import-EntraUsers`](src/runbooks/Import-EntraUsers.ps1) | The ServiceNow application, hourly, per domain | Imports the Entra ID users created in the last 24 hours into ServiceNow through `/entraiduser/insertMultiple`. No cleanup: it imports only the new users |
| [`Import-EntraGroups`](src/runbooks/Import-EntraGroups.ps1) | The ServiceNow application, hourly, per domain | Imports the Entra ID groups created in the last 24 hours through `/entraidgroup/insertMultiple`, and the members of those ServiceNow syncs through `/entraidgroupmember/insertMultiple`. No cleanup |
| [`Import-EntraGroupMembers`](src/runbooks/Import-EntraGroupMembers.ps1) | The ServiceNow application, per group (`group`) | Writes every member of one Entra ID group through `/entraidgroupmember/insertMultiple`, then calls `/entraidgroupmember/cleanup` for that group only if every member was written. Replaces 1.0's `Get-EntraGroupMembers` too |
| [`Import-EntraManagers`](src/runbooks/Import-EntraManagers.ps1) | The ServiceNow application, per domain | Writes every Entra ID user's manager through `/entraiduser/insertMultiple` in update mode; an empty manager clears it. Creates no users, no cleanup |
| [`Import-EntraGuestSponsors`](src/runbooks/Import-EntraGuestSponsors.ps1) | The ServiceNow application, per domain | Writes every Entra ID guest's sponsor through `/entraiduser/insertMultiple` in update mode; an empty sponsor clears it. Creates no users, no cleanup |
| [`Import-EntraAdministrativeUnit`](src/runbooks/Import-EntraAdministrativeUnit.ps1) | The ServiceNow application, per domain | Imports every Entra ID administrative unit through `/entraidadministrativeunit/insertMultiple`, then calls `/entraidadministrativeunit/cleanup` only if every unit was written. No members |
| [`Import-EntraMFA`](src/runbooks/Import-EntraMFA.ps1) | The ServiceNow application, per domain or per user (`Id`) | Writes every Entra ID user's SMS phone number (the mobile authentication method) to `mfasms` through `/entraiduser/insertMultiple`, a page at a time, and nothing else; no cleanup |
| [`Invoke-RmaQueueWatchdog`](src/runbooks/Invoke-RmaQueueWatchdog.ps1) | The ServiceNow application, on a cadence, per domain | Requeues jobs stranded in Work in Progress |
| [`Test-RmaHealth`](src/runbooks/Test-RmaHealth.ps1) | The ServiceNow application | Proves every dependency end to end and reports the result to ServiceNow |

The rest of the previous library's runbooks, including the other live `Import-Entra*` commands,
are not migrated yet. See [`HANDOVER.md`](HANDOVER.md).

## Writing a runbook

Every runbook is the same setup plus a body. Copy
[`src/runbooks/Create-EntraUser.ps1`](src/runbooks/Create-EntraUser.ps1); this is an abridged
view of it:

```powershell
#Requires -Modules @{ ModuleName = 'RMA.Runbooks'; RequiredVersion = '2.6.0' }

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$PSStyle.OutputRendering = 'PlainText'   # the job pane prints ANSI codes literally

$context = Test-RmaPrerequisite -Instance $Instance -VaultName $VaultName `
    -ManagedIdentityClientId $ManagedIdentityClientId -ServiceNowUserName $ServiceNowUserName

$summary = Invoke-RmaQueueLoop -Context $context -DomainId $DomainId -Command 'Your-Command' -Body {
    param($job, $p)
    # Business logic only. Throw to fail the job; return normally to complete it.
}

Write-Output ($summary | Format-List | Out-String)
if ($summary.Failed -gt 0) { throw "$($summary.Failed) job(s) failed." }
```

The final `throw` is what makes the Automation job itself show as failed when any queue job
did. `tests/Unit/RunbookDefinition.Tests.ps1` rejects a runbook with parameter sets, without
the `PlainText` line, or calling a module function that is not exported.

Claiming, the heartbeat, terminal state, retry, bounds, correlation and redaction are
handled for you. Do not reimplement them.

## Rules the pipeline enforces

Five custom analyzer rules in [`build/rules`](build/rules), each written against a defect
that reached production:

- `RmaAvoidEmptyCatchBlock`
- `RmaAvoidRuntimeModuleInstall`
- `RmaRequirePinnedModuleVersion`
- `RmaAvoidScriptScopeReturn`
- `RmaAvoidUnredactedObjectLogging`

Run against the previous library they produce 235 findings. Suppressions are allowed but
must carry a `Justification`.

## Licence

[MIT](LICENSE). The customer may deploy, adapt and redistribute this in their own tenant.
See [`NOTICE.md`](NOTICE.md).
