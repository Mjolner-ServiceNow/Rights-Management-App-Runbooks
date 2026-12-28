# Decisions and findings

Why the design is the way it is, and what was learned by testing against real systems.
Most of this was agreed in conversation or found on a test instance, and none of it can be
read back out of the code. Before changing anything listed here, read the entry: several
look arbitrary and are not.

Two kinds of entry:

- **Decision**: a choice that was made, with the reason. Reverse it deliberately or not
  at all.
- **Finding**: a fact about ServiceNow or Azure established by testing. The code depends
  on it, and it was not documented anywhere it could be looked up.

Add a new entry at the end of its section with a date. When one is superseded, leave it
and say so on it, rather than deleting it: the history of a wrong turn is what stops the
next person taking it.

Nothing here may identify a customer. Instance names, tenant ids and real `sys_id` values
stay out, as everywhere else in this repository.

## Decisions

### D1. The module owns the queue contract; runbooks own business logic only

*2026-08-27, the start of the rewrite (commit `39ff768`).*

The library this replaces pasted the same 200-line preamble into 63 runbooks, and every
copy drifted. `Invoke-RmaQueueLoop` now claims, bounds, retries, renews and sets the
terminal state; a runbook supplies a body. A runbook that does any of that itself is
rejected in review, because that duplication is the defect the repository exists to
remove. See [ARCHITECTURE.md](ARCHITECTURE.md).

### D2. Many small jobs, not long-running ones

*2026-09-21.*

The rewrite is driven by one large customer, with over 500,000 users, that was not
satisfied with version 1.0. The design target is many small jobs drained by short runs, so
`Invoke-RmaQueueLoop` keeps its shape. Do not reshape it around one long-running job per
command.

The volume-sensitive defaults (`MaxJobs = 500`, `BatchSize`, the backoff counters) were
calibrated against a low-volume internal test instance, not that customer. Expect to tune
them against real traffic. They are `Invoke-RmaQueueLoop` parameters that no runbook
exposes yet, so tuning is a code change and a release.

### D3. One user-assigned managed identity, federated to the app registration

The workload has no client secrets and no certificates. A user-assigned identity on the
Hybrid Worker VM reads Key Vault and acts as the app registration through a federated
credential. The Automation Account must have **no** managed identity of its own: enabling
one overrides the VM's identity and breaks authentication everywhere. IMDS requests always
pass `client_id`, because the Hybrid Worker extension also creates a system-assigned
identity on the VM.

### D4. No infrastructure-as-code for now

*2026-09-21, commit `6b3d13a`.*

The Bicep did not meet the bar, and finishing it was deferred until the wider framework is
settled. A half-trusted template is worse than none, so it was removed and the resources
are created by hand from [AZURE-RESOURCES.md](AZURE-RESOURCES.md). Two automated guards
went with it and are now review duties: rejecting real Azure resource ids in committed
files, and asserting that the Automation Account has no identity. Do not re-add Bicep
without agreeing it first.

### D5. Modules reach the worker as a release package, not through Automation

Azure Automation cannot deliver modules to a Hybrid Runbook Worker. The module is packaged
by `release.yml`, installed on each worker by `scripts/Initialize-RmaWorker.ps1` with a
SHA256 check, and pinned by every runbook's `#Requires`. Dependencies are never installed
at runtime.

### D6. Releases are drafted automatically and published by hand

*2026-09-21, PR #8.*

A release is what somebody installs on every worker by hand, so its cadence follows the
fleet, not the merge tempo. A push to `main` with a new `ModuleVersion` drafts a release;
a human clicks Publish. The zip is written deterministically, because v2.0.0's was rebuilt
at publish time and no longer matched the hash people had copied. See
[CLAUDE.md](../CLAUDE.md), *Releases*.

### D7. ServiceNow passes all configuration as runbook parameters

*2026-09-23, PR #15, module 2.0.0. Breaking on both sides.*

ServiceNow already holds every value when it starts a job, so fetching the domain record
back cost a REST call and a failure point, and needed read access to the domain table.
`Get-RmaDomainConfig` was removed. The only ServiceNow table the runbooks read is the
command queue, `x_autps_active_dir_command_queue`.

- All runbooks take `Instance`, `DomainId` (still the queue filter), `ServiceNowUserName`,
  `VaultName` and `ManagedIdentityClientId`. Entra ID adds `TenantId` and
  `ApplicationId`; Active Directory adds `DomainController`, `AdUserName` and
  `AdSecretName`.
- **Passwords are never parameters.** Automation shows job input in the job history.
- The ServiceNow password has a fixed secret name, `servicenow-api-password`, because
  there is one instance per installation. The AD secret name is a parameter, defaulting to
  `ad-service-account-password`, because one installation can have several AD domains.
- No forest parameter: nothing uses it yet.
- When a directory is disabled on a domain, the application must **omit** that
  directory's parameters, not send empty strings. Validation rejects empty strings.

The full table is in [ARCHITECTURE.md](ARCHITECTURE.md), *Runbook parameters*.

### D8. The managed identity field is the Client ID, on the Setup tab

*2026-09-23.*

The first plan put "Managed Identity Object ID" under Entra ID Setup. The runbooks need
the **client** ID, for IMDS; the object (principal) ID is only the federated credential
subject, set once in Entra. Swapping the two is the most likely installation mistake. The
field belongs on Setup because the identity sits on the worker and reads Key Vault whether
or not the domain uses Entra ID.

### D9. Changes to the ServiceNow domain record

*2026-09-23. Planned on the ServiceNow side; not confirmed as built.*

The domain record form has the tabs Setup, Active Directory Setup, Entra ID Setup and
Password Policy. To supply D7's parameters:

| Tab | Field | Change | Runbook parameter |
|---|---|---|---|
| Setup | Automation account | keep | none: ServiceNow uses it to start the job |
| Setup | Hybrid worker group | keep | none: the job's RunOn |
| Setup | ServiceNow Credentials | **replace** with a plain user name | `ServiceNowUserName` |
| Setup | Key Vault name | **add** | `VaultName` |
| Setup | Managed Identity Client ID | **add** | `ManagedIdentityClientId` |
| AD Setup | Domain Controller IP | keep | `DomainController` |
| AD Setup | Active Directory Credentials | **replace** with user name and secret name | `AdUserName`, `AdSecretName` |
| AD Setup | Domain mode, Forest mode, Forest name, Default user path, PAM enabled | keep | none yet |
| Entra ID Setup | Tenant | keep | `TenantId` |
| Entra ID Setup | Application ID | keep | `ApplicationId` |
| Entra ID Setup | Certificate Thumbprint, Client secret Credentials | **remove** | none |

`Instance` needs no field: ServiceNow knows its own name. Exchange's `Organization`
(`*.onmicrosoft.com`) needs none either: `Connect-RmaExchange` reads it from Graph (D20).

### D10. The watchdog is started by ServiceNow, not by an Automation schedule

There is no event for "a worker died", so the watchdog has to be a periodic sweep, and the
ServiceNow application starts it on a cadence, once per domain. The cadence has not been
agreed; see [HANDOVER.md](../HANDOVER.md).

### D11. Long jobs renew their claim; the watchdog threshold stays low

*2026-09-25, implemented in PR #21.*

A full import at the target scale runs for hours. Raising `StaleAfterMinutes` above the
longest job would leave a genuinely dead job stranded for hours, so instead a background
thread renews `claimed_at` every `HeartbeatMinutes` (5) and the watchdog keeps 30 minutes.
Keep `StaleAfterMinutes` at three heartbeats or more.

### D12. How the four Initial-Import runbooks are to be rebuilt

*2026-09-25. Agreed, not yet implemented.* Applies to Initial-Import-ADUsers,
-ADGroups, -EntraUsers and -EntraGroups.

- **Heartbeat** (D11), not a higher watchdog threshold.
- **`/cleanup`** removes every record not imported since the previous run. ServiceNow has
  been asked to run it on their side. Until they do, the runbook calls it, and **only when
  zero records failed**, since a partial import followed by cleanup deletes good records.
  ServiceNow's own version must skip after a failed job too.
- **`/insertMultiple`** exists on the ServiceNow side (confirmed by the ServiceNow team)
  and replaces one `PUT` per record. Its exact URL, body, upsert semantics and response
  were not known when this was written; groups need `sync_policy` per record.
  *Update 2026-10-21:* the Active Directory user endpoint is live and was probed on the
  test instance ([#106](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/106)):
  `PUT /domain/{DomainId}/aduser/insertMultiple` takes a non-empty array of 1.0's per-user
  fields, upserts on `objectguid`, and answers
  `{"result":{"total","inserted","updated","failed","results":[{"index","objectguid","status","sys_id"}]}}`.
  It writes to the AD user table, `x_autps_active_dir_user`. Initial-Import-ADUsers uses it
  ([#73](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/73)).
  A field given an empty string is cleared; a field given `null`, or left out, keeps its
  value. So an empty value is sent as `""`, or a value cleared in AD is never cleared in
  ServiceNow ([#186](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/186)).
  The Entra ID user endpoint, `/domain/{DomainId}/entraiduser/insertMultiple`, followed
  the same day and was probed the same way
  ([#106](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/106#issuecomment-6314843155)):
  it upserts on `objectguid`, which holds the Graph object id, ignoring case, writes to
  `x_autps_active_dir_azure_ad_user`, answers as `aduser` does, and treats `""`, `null` and
  absent fields as `aduser` does. The office phone field is `office_phone`; 1.0's
  `officephone` sets it but cannot clear it. `username` is cut to 40 characters, which the
  local part of a guest's user principal name often exceeds. **`/entraiduser/cleanup` does
  not exist**, so Initial-Import-EntraUsers
  ([#75](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/75))
  imports without cleanup until the ServiceNow team adds it
  ([#192](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/192),
  [#193](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/193)).
- **Import-EntraUsers, the hourly import, calls no `/cleanup`.** It imports only the users
  created in the last day, as 1.0 did, and a cleanup after it would remove every other
  user. 1.0 called one all the same. Cleanup belongs to the full import
  ([#71](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/71)).
- **The MFA phone (`mfasms`) is dropped** from Initial-Import-EntraUsers, and from
  Import-EntraUsers ([#71](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/71)).
  Import-EntraMFA owns it. The imports leave the field out, so the value it wrote is kept.
  *Update 2026-10-21
  ([#69](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/69)):*
  it owns that one field and nothing else. It sends `objectguid` and `mfasms` only, which
  `/entraiduser/insertMultiple` upserts while keeping every field left out (#106), calls
  no cleanup and leaves the sync state alone: which users exist is the user imports'
  business. `mfasms` is the mobile authentication method's number, the one Entra sends
  SMS codes to.
- **Group members are restored** in the initial group imports, with the 1.0 monolith's
  field names (`groupguid`, `objectguid`, ...), not the broken `group` / `member` rename.
- API naming in the ServiceNow application: `user` and `group` are Active Directory;
  `aduser` and `adgroup` are Entra ID. In 1.0, Initial-Import-ADGroups called the
  `adgroup` cleanup and Initial-Import-EntraUsers called the `user` cleanup. Both were
  wrong. *Superseded by D14: the resources are being renamed so the name says which
  directory it is.*

*Update 2026-12-17: the full user imports run weekly, and cleanup is told when.*
  Initial-Import-ADUsers and Initial-Import-EntraUsers were only run at installation, so a
  user changed or deleted in the directory was never noticed. The ServiceNow application now
  starts them weekly. `insertMultiple` stamps `last_imported` on every user it receives,
  changed or not, and the import sends `started_at` (UTC, five minutes early to allow for
  clock difference) to `/aduser/cleanup` or `/entraiduser/cleanup`, which marks as Obsolete
  the domain's users with an older stamp or none. It deletes nothing. Without `started_at`
  cleanup does nothing.

### D13. Test-RmaHealth chooses its checks in its body

*2026-09-24, module 2.0.1.*

Azure Automation rejects a runbook that declares parameter sets. The Entra ID pair and the
Active Directory pair are ordinary optional parameters, and the body enforces at least one
whole pair. A test fails any runbook that declares a parameter set.

### D14. ServiceNow REST resources are named for their directory

*2026-10-09. Agreed with the ServiceNow application developer; the renames are theirs to
make ([#35](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/35)).*

In 1.0 the `ad` prefix meant Entra ID (`aduser`, `adgroup`) and no prefix meant Active
Directory (`user`, `group`). That caught 1.0 twice (D12) and 2.0's Create-EntraUser once
([#40](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/40)).
Every resource under `/api/x_autps_active_dir/domain/{DomainId}/` is now named
`entraid<resource>` or `ad<resource>`, **all in lower case**, and the operations under it
are the same for each: `/insertMultiple` for writing records (D12) and `/cleanup`.

*Update 2026-10-21:* the names were first agreed in camel case (`entraIdUser`,
`adUser`). The ServiceNow team delivered the user endpoints in lower case,
`/aduser/insertMultiple` and `/entraiduser/insertMultiple`, so lower case is the rule for
every resource. Paths are case-sensitive: `/adUser/insertMultiple` answers 400. Note that
`aduser` and `adgroup` now mean Active Directory, the reverse of 1.0.

| 1.0 resource | Directory | 2.0 resource |
|---|---|---|
| `user` | Active Directory | `aduser` |
| `aduser` | Entra ID | `entraiduser` |
| `group` | Active Directory | `adgroup` |
| `adgroup` | Entra ID | `entraidgroup` |
| `groupmember` | Active Directory | `adgroupmember` |
| `adgroupmember` | Entra ID | `entraidgroupmember` |
| `ou` | Active Directory | `adorganizationalunit` |
| `aadou` | Entra ID (administrative unit) | `entraidadministrativeunit` |
| `adoumember` | Entra ID (administrative unit member) | `entraidadministrativeunitmember` |
| `usermanager` | Active Directory | `adusermanager` |
| `useradmanager` | Entra ID | `entraidusermanager` |
| `useradsponsors` | Entra ID | `entraidusersponsor` |

`health` and `syncstate` belong to the domain, not to a directory, and keep their names.

*Update 2026-12-28, the contract as built
([#106](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/106)):*

- **Path and method.** `PUT /api/x_autps_active_dir/domain/{DomainId}/<resource>/insertMultiple`.
  `/cleanup` is `PATCH` on the same resource.
- **Body.** A JSON array of records, or an object holding the array (`{ "users": [...] }`,
  `{ "groups": [...] }`). At most 200 records per request for users, Entra groups and
  administrative units, 1000 for AD groups and OUs. Field names are the table's column
  names. An empty string clears a field; a field left out is not changed.
- **Upsert key.** `objectguid` for users and groups, `id` for OUs and administrative units,
  the group's `groupguid` plus the member's `objectguid` for group members. A record that
  carries `sysid` is found by its ServiceNow sys_id instead, within the domain in the path:
  that is how a record created in ServiceNow, which has no object id yet, gets one from
  the Create runbook that made the object. Every write sets `sync_state` to Ready and
  `last_imported` to now, without business rules (`setWorkflow(false)`).
- **Update mode.** `{ "mode": "update", "users": [...] }` updates only users ServiceNow
  already has, creates none, and leaves `sync_state` and `last_imported` alone. The
  manager imports use it.
- **Response.** `200` with `total`, `inserted`, `updated`, `skipped` where it applies,
  `failed`, and `results`: one entry per record with its `index`, `status` (`inserted`,
  `updated`, `skipped` or `error`), `sys_id`, and `message` for an error. Groups also
  carry `sync_policy`. A runbook fails the job on any entry that is not inserted or
  updated (or skipped, where skipping is expected). `400` and `413` mean the request as a
  whole was refused.
- **Single records.** The Create and Update runbooks write their one record through
  `/insertMultiple` too, with `sysid`.
- **Cleanup.** `PATCH .../<resource>/cleanup` with `{ "started_at": "yyyy-MM-dd HH:mm:ss" }`
  (UTC), plus `groupguid` for group members. Records that are Ready, were created before
  `started_at` and not written since are marked Obsolete; nothing is deleted. Without a
  valid `started_at` nothing is marked. The full imports call it only when no record of
  the run failed (D12).

Delivered: `aduser`, `entraiduser`, `adgroup`, `entraidgroup`, `adgroupmember`,
`entraidgroupmember`, `adorganizationalunit` and `entraidadministrativeunit`, each with
`/insertMultiple` and `/cleanup`. The manager and sponsor imports write through the user
resources in update mode, so `adusermanager`, `entraidusermanager` and
`entraidusersponsor` were not needed. `entraidadministrativeunitmember` is not used:
nothing writes administrative unit members back.

### D15. A delete whose object is already gone completes

*2026-10-13. First applied in Remove-ADUser
([#81](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/81)).*

The `Remove-*` runbooks complete the job, with a Warning record, when the object to delete
does not exist. The 1.0 runbooks failed it.

The outcome ServiceNow asked for, that the object is gone, is then true. Failing would
turn every repeated execution of a delete that already succeeded into a failed job: a
second worker that won the same row while the claim is not atomic (F1), or the watchdog
requeueing a job whose Completed state was not written. The cost is that an identity that
never existed, a typo, also completes; nothing is deleted by it, the Warning says so, and
the identities come from ServiceNow's own import of the directory.

Only *not found* completes. Every other failure, such as access denied or a protected
object, fails the job as before.

The same holds for removing a membership (`Remove-ADGroupMember`,
[#79](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/79)): when
the user is not a member, or the group or the user does not exist, the membership is gone
and the job completes.

*Amended by D19 for Entra ID:* an object found neither live nor in deleted items is retried
before the job completes, because it may not have reached Graph yet.

### D16. Entra ID runbooks refuse objects synchronised from on-premises AD

*2026-10-13. Applied in Disable-EntraUser
([#55](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/55)),
Remove-EntraGroup
([#85](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/85)) and
Set-EntraUserPassword
([#91](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/91));
recorded in [#161](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/161).*

An Entra ID runbook that would change an object synchronised from on-premises AD
(`onPremisesSyncEnabled` true) fails the job before Graph is asked to change it, with a
message naming the AD runbook to use instead: `Disable-ADUser`, `Remove-ADGroup`,
`Set-ADUserPassword`. The 1.0 runbooks passed the change to Graph.

Such an object is mastered in AD. Graph refuses most changes to it, with a reason that
does not say where the change belongs, and a change it did accept would be overwritten by
the next sync. Failing up front tells whoever reads the ServiceNow record which runbook
the request should have gone to.

`onPremisesSyncEnabled` is not in Graph's default property set; a lookup that does not
name it in `-Property` gets null, and every synchronised object then looks cloud-only.

The refusal is covered by unit tests only: the test tenant's synchronised objects are real
accounts, not fixtures.

### D17. Revoke-SignInTokens revokes a synchronised user's sessions, then fails

*2026-10-13
([#141](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/141)).*

`Disable-RevokeSignInTokens` disables an Entra ID user and revokes their sign-in
sessions. For a user synchronised from on-premises AD, the disable cannot be done in
Entra ID: the account is mastered in AD. The runbook reads `onPremisesSyncEnabled` in its
lookup and:

- **cloud-only user:** disables, then revokes, so no new sign-in fits between the two;
- **synchronised, enabled user:** revokes the sessions, then fails the job with a reason
  saying the sessions were revoked but the account was not disabled, and naming
  `Disable-ADUser`;
- **synchronised user already disabled:** revokes and completes. The account is disabled,
  which is what ServiceNow asked for, the same outcome `Disable-EntraUser` completes on.

D16 has the Entra ID runbooks refuse a synchronised object before Graph is asked to change
it. This runbook is the exception that does the cloud-side part first. The revoke is the
part that cuts access off at once, and it works for a synchronised user, so refusing
before it would be the worst outcome. Completing without the disable would tell
ServiceNow the account is disabled when it is not; a failed row makes someone act. Even
after `Disable-ADUser`, the change takes up to a sync cycle to reach Entra ID, so revoking
at once is worth it.

If the revoke fails, the job fails with Graph's error, not with the message that claims
a revoke.


### D18. The module retries a job that is not ready yet; the runbook only says so

*2026-10-15
([#146](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/146)).*

Graph does not learn of a new user everywhere at once. On the test tenant,
`Get-MgUser` found a user created seconds earlier while the authentication-methods
endpoint still answered `resourceNotFound` for tens of seconds. On 2026-10-15 a job run
within a second of the create was told by `Get-MgUser` itself that the user did not exist.
A follow-up job that ServiceNow queues straight after `Create-EntraUser`, such as setting
the user's phone method, could therefore fail on a user that exists.

A runbook body calls `Request-RmaJobRetry -Reason <text>` for such a condition.
`Invoke-RmaQueueLoop` recognises it, keeps the job claimed, and runs the body again after
each of `RetryDelaySeconds`, 15, 30 and 60 by default. If the body asks once more after
the last delay, or a retry would end past `MaxMinutes`, the job fails with the reason and
`Retried <n> time(s) first.` Any other error fails the job at once, as before.

Two alternatives were turned down:

- **Put the job back to Pending.** Runs are started by ServiceNow when it queues a row, so
  a requeued row waits for the next request of the same command and domain, which for a
  follow-up command can be hours away. It would also need a bound, such as the row's age,
  so a user that never arrives is not requeued for ever.
- **Leave it to ServiceNow**, by queuing follow-up jobs only after the create completed,
  with a delay, or by requeuing jobs that failed with the message. That adds work for a
  team that already holds most of this repository's blockers, and a delay chosen there
  would be a guess at Graph's lag.

A lookup that finds nothing cannot tell an object that is not there yet from one that
never will be, so `Set-EntraUserAuthenticationPhoneMethod` retries its user lookup too.
A record that names a user who does not exist now fails after the retries instead of at
once, with the same reason. Each Entra ID runbook that acts on an object another job may
have just created needs the same choice; that is
[#173](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/173).

The cost is that the rest of the run waits while a body is retried: at most 105 seconds
per job at the defaults, and only when the condition actually occurs. In a burst of
follow-ups for users created together, the first jobs wait and the later ones find the
users ready. D1 still holds: the runbook says that the job is not ready; the module
decides when to try again.

### D19. Entra ID runbooks retry an object they cannot find, and deleted items say when not to

*2026-10-15
([#173](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/173)).*

D18 found that Graph can answer *not found* for an object created within the same second.
Every Entra ID runbook that looks up an object another job may have just created now
treats *not found* as possibly not there yet:

- **An action on an object that must exist** (`Disable-EntraUser`, `Enable-EntraUser`,
  `Disable-RevokeSignInTokens`, `Set-EntraUserPassword`,
  `Set-EntraUserAuthenticationPhoneMethod`, `Create-EntraAUUserMember`) calls
  `Request-RmaJobRetry`. A record that names an object that does not exist fails once the
  retries are used, with the same reason as before.
- **A delete or a membership removal** (`Remove-EntraUser`, `Remove-EntraGroup`,
  `Remove-EntraAdministrativeUnit`, `Remove-EntraGroupMember`, `Remove-EntraAUUserMember`,
  `Remove-EntraAUGroupMember`) first asks `Test-RmaDeletedDirectoryObject` whether the
  object id is in the directory's deleted items. If it is, the object was deleted, and the
  job completes at once with D15's Warning: this is the repeated delete D15 exists for,
  which comes minutes after the first. If it is not, the runbook calls
  `Request-RmaJobRetry -CompleteWhenExhausted`. The job completes with the Warning once the
  retries are used. Without this, a delete queued straight after the create completed and
  deleted nothing.

A user principal name cannot be looked up in deleted items, because Entra rewrites a
deleted user's. A payload that names a user by UPN therefore waits out the retries before a
delete completes. *Not a member* is left final: nothing tells a membership added seconds
before from one that never existed, and adding and removing the same membership within
seconds is rare.

The cost is time spent on records that name nothing: about 105 seconds each at the
defaults. So that a cause that will not clear, such as a domain record pointing at the
wrong tenant, does not make every job wait, `Invoke-RmaQueueLoop` turns retrying off for
the rest of the run once `MaxRetryExhaustedJobs` jobs in a row, 3 by default, have used up
their retries. After that, a job that asks fails at once, or completes at once if it asked
for that.

### D20. Exchange Online's organization comes from Graph, and a mailbox is hidden through Exchange

*2026-10-15
([#102](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/102)).*

`Connect-RmaExchange` needs the tenant's `*.onmicrosoft.com` name as `-Organization`, and
the domain record was to get a field for it (#108). Instead, when `-Organization` is left
out, `Connect-RmaExchange` reads the tenant's initial domain from Graph (`GET /domains`,
`isInitial`), with the `Domain.Read.All` the app already has. Every tenant has exactly one
initial domain, and it cannot be renamed or removed, so the value cannot drift from the
tenant the app signs in to. 1.0 read the default domain from Graph in the same way. A
runbook that uses Exchange therefore connects Graph first. The ServiceNow application has
one value fewer to supply, and the Exchange runbooks no longer wait on #108 for it.

`Update-EntraUserHideMailbox` is the first Exchange runbook. In 1.0 it set the user's
`showInAddressList` to **true** through Graph. That shows the user rather than hiding them,
and Microsoft documents the property as not to be used from Graph and as out of sync with
Exchange, so the 1.0 runbook hid nothing. 2.0 hides the mailbox with `Set-Mailbox
-HiddenFromAddressListsEnabled $true`, as the command's name says. A user synchronised from
on-premises AD fails the job (D16): for such a user the setting is mastered on-premises, in
`msExchHideFromAddressLists`.

### D21. A finished password job loses its password from the queue

*2026-12-28, [#130](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/130).*

`Create-ADUser`, `Create-EntraUser`, `Set-ADUserPassword` and `Set-EntraUserPassword` carry
the password in the queue row's `input`, which is base64 and so readable by anyone who can
read `x_autps_active_dir_command_queue`. The runbooks read `input` once, when they start a
job, and never write it.

Decided: a *before update* business rule on the queue table, **Remove password from
finished job**, removes the `password` field from `input` when a row of one of those four
commands changes to Completed (`4`) or Failed (`3`). The rest of the payload stays, so a
finished row still shows what was asked. A row whose `input` cannot be decoded as JSON has
`input` cleared instead. A background script did the same once for the rows that had
already finished.

Not chosen: encrypting the field, which would need a key on the worker; and a short
retention, which would also lose the history of every other command.

Consequences:

- A Failed password job set back to Pending by hand fails with *Payload field 'password'
  is empty*. Queue a new job instead. Retries and the watchdog's requeue never pass
  through Completed or Failed, so they keep the password.
- The queue table is not audited (`audit` is false on the collection and on `input`), so
  the password does not reach `sys_audit` or `sys_history_line`. Turning auditing on for
  the table would undo this; `input` should then get the `no_audit` attribute.

### D22. Changed Entra ID users are found in the audit log

*2026-12-28, [#195](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/195).*

The hourly `Import-EntraUsers` imported only users created in the window, as 1.0 did, so a
change to an existing user reached ServiceNow only with the next full import. A Graph user
has no last-modified property to filter on.

Decided: the same job also reads the Entra audit log (`/auditLogs/directoryAudits`) for
`UserManagement` events in the last `ChangedWithinHours` (24) hours, takes every user they
name, and reads those users back from Graph, 15 at a time (the limit of `id in`), to write
them through `/entraiduser/insertMultiple` as the new users are. A user the audit log names
that Graph no longer has was deleted and is skipped; the full import's cleanup marks it.

Not chosen: Graph's delta query. It needs the delta link kept between runs, per domain,
which this repository has nowhere to keep (D7) without a new field and endpoint in
ServiceNow, and a full resynchronisation when the link expires. The audit log needs no
state: like `Import-ADUsers`' `whenChanged`, the window overlaps the cadence.

Consequences:

- The app registration needs `AuditLog.Read.All`. Without it the job fails with a message
  that says so.
- The audit log lags by minutes, rarely more; the 24-hour window covers that. The tenant
  keeps audit events for 7 days, or 30 with Entra ID P1, which bounds how far back a
  missed run can be caught up; the full import covers anything older.
- Every user touched by any `UserManagement` event is read again, including events that
  change nothing ServiceNow stores (a licence change, for example). Writing such a user
  again is a harmless upsert.

### D23. Claim, heartbeat and requeue go through ServiceNow's compare-and-set endpoint

*2026-12-28, [#201](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/201),
module 2.7.0.*

F1 found that the Table API ignores the filter on a single-record PATCH, so the claim, the
heartbeat's renewal and the watchdog's requeue changed rows they should have left alone.
[#27](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/27)
built the compare-and-set in the ServiceNow application: the Scripted REST resource
`POST /api/x_autps_active_dir/queue/{sys_id}/{action}`, with `action` one of `claim`,
`heartbeat` and `requeue`, records each transition in `x_autps_active_dir_job_transition`
under a unique key, and answers `{ result: { won, status, worker_id, claimed_at } }`.

Decided:

- `Request-RmaJobClaim` POSTs `{ worker_id }` to `claim`. It won only if `won` is the
  boolean `true` and `worker_id` is its own. A retry after a first attempt whose answer was
  lost gets `won=false` on a row in Work in Progress under its own id; that counts as won.
  A failed request is still "not claimed".
- `Update-RmaJobHeartbeat` POSTs `{ worker_id }` to `heartbeat`. The claim is held only if
  `won` is `true` for its own id. A failed request still throws, so the loop can tell a
  failed beat from a lost claim.
- The watchdog calls the new `Request-RmaJobRequeue`, which POSTs `{ worker_id,
  stale_after_minutes, reason }` to `requeue`, and counts only the jobs it actually
  requeued. A job that renewed its claim or finished after the scan is logged and left.
- A lost race is a 200 with `won=false`, never an error. An answer without a boolean `won`
  is never counted as won, so an endpoint that changes shape fails safe.

The function signatures do not change, so no runbook body changes; every runbook pins
2.7.0 because the module did. The watchdog's scan still reads the queue through the Table
API: a read needs no compare-and-set.

### F1. The job claim is not atomic on the instance it was tested on

*2026-09-30, ServiceNow test instance. Resolved in module 2.7.0 by D23.*

The Table API **ignores `sysparm_query` on a single-record `PATCH`**.
`Request-RmaJobClaim` won a Completed row, and a row another worker held, and overwrote
both. The read-back cannot tell, because it only shows that this worker wrote last. The
heartbeat's renewal and the watchdog's requeue use the same filter.

The fix is a server-side compare-and-set: a Scripted REST endpoint in the ServiceNow
application that changes the row only if it is still in the expected state, and says
whether it did. `Request-RmaJobClaim`'s signature does not change, so no runbook does.
That endpoint is the ServiceNow team's to build.

### F2. Date/Time fields must be written as UTC `yyyy-MM-dd HH:mm:ss`

*2026-09-30.*

ISO 8601 (`2026-09-30T12:24:25Z`) is accepted for a Date/Time field and stored as midnight
of that date. No error. `yyyy-MM-dd HH:mm:ss` is stored as given and read as UTC. The
private `Get-RmaGlideDateTime` produces it; `Test-RmaHealth` inlines the format because a
runbook cannot call a private function.

### F3. A PowerShell 7 job cannot read its Automation job id

*2026-09-28, real jobs on a Hybrid Worker, runtime environment PowerShell 7.6.*

There is no `$PSPrivateMetadata` variable. An environment variable of that name holds the
literal text `System.Collections.Hashtable`. `AUTOMATION_ASSET_SANDBOX_ID` is a GUID unique
per job, and `Get-RmaWorkerId` uses it. Until this was fixed every real job had the worker
id `<machine>/local`. The script's file name GUID is per runbook version, not per job.
`AUTOMATION_VMRESOURCEID` carries the subscription id: never paste a job's environment
into this repository.

Real jobs run as SYSTEM under `Orchestrator.Sandbox.exe`, with execution policy
RemoteSigned. A remote session for testing runs as the admin you sign in as, so it is not
an exact copy.

### F4. The command queue table

*Observed 2026-09-21 and 2026-09-30.*

`x_autps_active_dir_command_queue` has `command`, `status`, `domain` (a reference),
`exception`, `input`, `worker_id`, `claimed_at` and the system fields. `worker_id` and
`claimed_at` were added on the test instance on 2026-09-30; `worker_id` holds at least 100
characters. The integration account gets 403 on `sys_dictionary`, so field definitions
cannot be read through the API.

`input` is a String of at most 1000 characters (`max_length`, seen in the dictionary on
2026-12-28). Base64 makes a payload a third longer, so that holds about 750 bytes of
JSON: a `Create-ADUser` job with many attributes can exceed it, and a cut-off `input`
fails the job when it is decoded. Raise it before the create runbooks are used.

For the imports, `input` is base64 of a small JSON object carrying only `action`, for example
`{"action": "Import-EntraUsers"}`. Rows for Import-EntraManagers come from a different
actor and use single quotes, `{'action' : 'Import-EntraManagers'}`. PowerShell 7's
`ConvertFrom-Json` accepts that; a strict parser would not.

The live traffic on the test instance is all imports, Entra ID into ServiceNow
(Import-EntraUsers, -Groups, -Managers, -AdministrativeUnit), hourly. `Create-EntraUser`,
the reference runbook in this repository, runs the other way and is not in that traffic.

### F5. The health endpoint takes PATCH

*2026-10-09.*

`/api/x_autps_active_dir/domain/{DomainId}/health` answers 405 to `POST`, `PUT` and `GET`.
`PATCH` reaches the resource script, which currently fails with HTTP 500
([#23](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/23)).
