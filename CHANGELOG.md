# Changelog

All notable changes to this project are documented here.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- **Module 2.7.0: the job claim is atomic** (#201, D23). `Request-RmaJobClaim`,
  `Update-RmaJobHeartbeat` and the watchdog call the ServiceNow application's
  compare-and-set endpoint, `POST /api/x_autps_active_dir/queue/{sys_id}/{claim|heartbeat|requeue}`,
  instead of a Table API PATCH whose filter the instance ignored (F1). Two executions can
  no longer both claim one job, a renewal no longer touches a row this worker does not
  hold, and the watchdog no longer requeues a job that renewed its claim or finished after
  its scan. New public function `Request-RmaJobRequeue`, used by
  `Invoke-RmaQueueWatchdog`. Every runbook now requires 2.7.0. Needs the endpoint in the
  ServiceNow application and the integration user allowed to call it.
- **`Import-EntraUsers` imports changed users, not only new ones** (#195). After the users
  created in the window it reads the Entra audit log for `UserManagement` events in the
  last `ChangedWithinHours` (24) hours and imports every user they name, 15 users per
  Graph lookup. A user the log names who is gone is skipped and left to the full import's
  cleanup. The app registration needs `AuditLog.Read.All` with admin consent; without it
  the job fails and says so (D22). No module change.
- **`Test-RmaHealth` checks Exchange Online** (#31). For a domain that uses Entra ID it
  connects to Exchange Online as the Exchange runbooks do, with the organization read
  from Graph (D20), and reads one mailbox. That proves the admin consent for
  `Exchange.ManageAsApp` and an Exchange role on the app registration, which the Graph
  check never did, so an installation could pass the health check and fail its first
  Exchange job. A missing role or consent is reported with what to do about it.
- **`Add-MailboxPermission`, `Set-ExchangeOnlineFolderPermission` and
  `Set-EntraUserExchangeOnlineFolderPermission`**, migrated from 1.0. All three are
  idempotent, retry a mailbox Exchange Online does not know yet (D18), and check the
  payload first. Changes from 1.0 that change what happens:
  - `Add-MailboxPermission` gives `usertogrant` Full Access to `mailboxuser`'s mailbox.
    1.0 had the two the other way round, and first turned the mailbox into a shared
    mailbox, which is no longer done.
  - The two folder runbooks find the folder by type rather than by its localised name,
    add an entry for a grantee who has none (1.0 could only change one), and no longer
    put the mailbox on a seven-year Litigation Hold.
  - `Set-EntraUserExchangeOnlineFolderPermission` sets the Default entry on the user's
    own folder. 1.0 gave the user a role on their own folder, which changed nothing.
  No module change.
- **`Create-ADDistributionGroup`**, migrated from 1.0 under 1.0's name, though it creates
  the group in Exchange Online. It checks the name and every member and owner address
  first, fails on a recipient of the same name with that recipient's address, and takes
  the members and owners as a list or as one string separated by commas or semicolons.
  Nothing is written back, as in 1.0: Import-EntraGroups brings the group in. No module
  change.
- **`Create-EntraGuestUser`, `Update-EntraUser`, `Update-EntraGroup` and
  `Update-EntraAdministrativeUnit`**, migrated from 1.0. All four call Graph through
  `Invoke-MgGraphRequest` only, check the payload first, retry an object Graph does not
  know yet (D18), and write back through the 2.0 `insertMultiple` endpoints with the
  ServiceNow `sysid`, failing the job when ServiceNow does not record it. Changes from 1.0
  worth knowing:
  - `Create-EntraGuestUser` checks the manager and sponsor before inviting, puts the
    message where Graph reads it (`invitedUserMessageInfo`), takes the guest's id from the
    invitation instead of searching for it ten times ten seconds apart, and fails instead
    of warning when the company, manager or sponsor cannot be set. It writes back only
    when the payload carries `usersysid`, and no longer calls the group cleanup endpoint.
  - `Update-EntraUser` sends only the properties it lists (1.0 sent every payload field
    to Graph), now sets the city and country that 1.0 dropped, makes the payload's sponsor
    the only one, sets the mobile authentication method without a fixed method id, and
    writes back to `/entraiduser` instead of 1.0's `/aduser`.
  - `Update-EntraGroup` updates Entra ID before ServiceNow (1.0 did it the other way
    round) and fails on a name another group has.
  - `Update-EntraAdministrativeUnit` writes back the unit's id, which 1.0 never set, and
    drops the rule when a unit becomes assigned.
  No module change.
- **The Active Directory create and update runbooks**, migrated from 1.0: `Create-ADUser`,
  `Update-ADUser`, `Update-ADUserName`, `Update-ADUserPath`, `Change-ADSamaccountname`,
  `Create-ADGroup`, `Update-ADGroup`, `Create-ADGroupMember`,
  `Create-ADOrganizationalUnit` and `Update-ADOrganizationalUnit`. Each checks its payload
  before the directory is asked anything, looks names up through escaped LDAP filters
  instead of string filters, and writes the object back through the 2.0
  `insertMultiple` endpoints with the ServiceNow `sysid` (1.0 wrote to `/user`, `/group`,
  `/groupmember` and `/ou` and took any answer as success). A write-back that fails fails
  the job. Changes from 1.0 worth knowing:
  - `Create-ADUser` creates the user with every attribute in one `New-ADUser` call, so a
    refused attribute leaves no half-made account; checks the name against the target OU
    (1.0 compared the full name with sAMAccountNames); sets the display name; and fails
    when the manager does not exist instead of creating the user without one.
  - `Update-ADUser` and `Update-ADGroup` change only the fields they list. 1.0 copied
    every payload field it did not exclude onto the AD object.
  - `Update-ADGroup` converts between Global and DomainLocal through Universal, which AD
    requires, and no longer imports the group's members after an update.
  - `Create-ADOrganizationalUnit` creates an OU without a parent at the root of the
    domain; 1.0 built the root from the first two labels of the forest name.
  - `Create-ADGroupMember`, `Update-ADUserName`, `Update-ADUserPath` and
    `Change-ADSamaccountname` complete the job when the change is already made.
  The AD user, group and OU `insertMultiple` endpoints are still to accept `sysid` on the
  ServiceNow side. `Create-ADDistributionGroup` is not here: it is an Exchange Online
  runbook and moves with the Exchange ones. Tests share the AD stand-ins in
  `tests/Helpers/AdStubs.ps1`. No module change.
- **`Create-EntraAdministrativeUnit`**, migrated from 1.0. It checks the payload first
  (a dynamic unit without a rule fails before Graph is called), fails on a unit of the
  same name as 1.0 did (with the name escaped in the filter), sends a membership rule and
  processing state only for a dynamic unit, and writes the new unit back with the
  ServiceNow `sysid` through `PUT /domain/{DomainId}/entraidadministrativeunit/insertMultiple`
  instead of 1.0's `/aadou`, failing the job when ServiceNow does not record it. The
  endpoint is still to accept `sysid` on the ServiceNow side. No module change.
- **`Create-EntraGroup`**, migrated from 1.0. It checks the whole payload first, fails on
  a group of the same name as 1.0 did (with the name escaped in the filter, which 1.0 did
  not do), creates the group with its owner in one request instead of adding the owner
  afterwards in a sleeping retry loop, creates a Microsoft 365 group mail-enabled as Graph
  requires (1.0 sent `mailEnabled` false for every group), and writes the new group back
  with the ServiceNow `sysid` through `PUT /domain/{DomainId}/entraidgroup/insertMultiple`.
  The endpoint is still to accept `sysid` on the ServiceNow side. No module change.
- **`Create-EntraAUGroupMember`**, migrated from 1.0. It adds the group in the payload to
  the administrative unit by the two object ids it looked up, completes the job if the
  group is already a member, refuses a unit with dynamic membership, and retries a unit or
  group Graph does not know yet (D18). Nothing is written back: ServiceNow's administrative
  unit member table holds users only, and 1.0's write-back looked the group up as a user
  and wrote nothing. 1.0 also connected with a credential name fixed in the code. No
  module change.
- **`Create-EntraGroupMember`**, migrated from 1.0. It adds the user in the payload to the
  group by the two object ids it looked up, completes the job if the user is already a
  member, refuses a group with dynamic membership, and retries a group or user Graph does
  not know yet (D18). It then records the membership through
  `PUT /domain/{DomainId}/entraidgroupmember/insertMultiple`. 1.0 always ran its failure
  callback after a successful addition, which set the ServiceNow record Failed. No module
  change.
- **`Import-ADGroups`**, **`Import-ADGroupMembers`**, **`Import-ADManagers`** and
  **`Import-ADOrganizationalUnits`**, migrated from 1.0. No module change.
  - `Import-ADGroups` imports the groups changed in the last `ChangedWithinHours` (24)
    hours (`whenChanged`, so changed memberships come too; 1.0 took only new groups) and
    the members of synced groups, with each synced group's member cleanup. It calls no
    group cleanup; 1.0 called `/adgroup/cleanup`, then the Entra ID group cleanup.
  - `Import-ADGroupMembers` reads one group's members with one `(memberOf=<DN>)` search,
    without the 5,000-member limit and without one lookup per member, writes them to
    `/adgroupmember/insertMultiple` and then calls `/adgroupmember/cleanup` for the group.
    1.0 swallowed every failed member and called the Entra ID group cleanup.
  - `Import-ADManagers` writes every user's manager DN to `/aduser/insertMultiple` in
    update mode; an empty manager clears it. 1.0 looked every manager up separately,
    never cleared a removed one, and called `/user/cleanup`.
  - `Import-ADOrganizationalUnits` is now a full import of every OU with
    `/adorganizationalunit/cleanup` afterwards. 1.0 took only the OUs created since the
    previous day and had no initial OU import, so existing OUs never reached ServiceNow.
  Update mode in `/aduser/insertMultiple` and the `adorganizationalunit` endpoints are
  still to be built on the ServiceNow side (D14).
- **`Import-EntraAdministrativeUnit`**, migrated from 1.0. It reads every administrative
  unit a Graph page of `ImportBatchSize` (200) at a time and writes each page to
  `PUT /domain/{DomainId}/entraidadministrativeunit/insertMultiple`, which upserts on
  `id`. When every unit was written it sends `started_at` to
  `PATCH /domain/{DomainId}/entraidadministrativeunit/cleanup`, which marks the units
  deleted in Entra ID as Obsolete. 1.0 read only the first 100 units and never marked a
  deleted one. Members are not imported, as in 1.0. Both endpoints are still to be built
  on the ServiceNow side (D14). No module change.
- **`Import-EntraManagers`** and **`Import-EntraGuestSponsors`**, migrated from 1.0. They
  read every user (every guest, for sponsors) a Graph page at a time and write only
  `objectguid` and `manager` (or `sponsor`) to
  `PUT /domain/{DomainId}/entraiduser/insertMultiple` with `"mode": "update"`, so a user
  ServiceNow does not have is skipped instead of created. A user without a manager or
  sponsor is sent an empty string, which clears the field. 1.0 never cleared a removed
  manager or sponsor, read only the first 100 guests, and called `/user/cleanup`, 1.0's
  cleanup of Active Directory users, after both. Update mode is still to be added to the
  endpoint on the ServiceNow side. No module change.
- **`Initial-Import-ADGroups`**, migrated from 1.0. It reads every AD group first, then
  writes them in batches of `ImportBatchSize` (200) to
  `PUT /domain/{DomainId}/adgroup/insertMultiple`; for each group with a `sync_policy`
  above 0 it writes every direct member to `/adgroupmember/insertMultiple`, followed by
  `/adgroupmember/cleanup` for that group, and when every record was written it sends
  `started_at` to `PATCH /domain/{DomainId}/adgroup/cleanup`. In 1.0 the member import
  was commented out as not working, and it called 1.0's `/adgroup/cleanup`, which then
  meant Entra ID, so AD groups were never cleaned up. The manager is sent as `managedby`,
  which the endpoint resolves; 1.0 sent it in a reference field, where it was never set.
  The four endpoints are still to be built on the ServiceNow side (D14). No module change.
- **`Initial-Import-EntraGroups`**, migrated from 1.0. It imports every Entra ID group a
  Graph page of `ImportBatchSize` (200) at a time through
  `PUT /domain/{DomainId}/entraidgroup/insertMultiple`, and for each group with a
  `sync_policy` above 0 every member through `/entraidgroupmember/insertMultiple`,
  followed by `/entraidgroupmember/cleanup` for that group. When every record was written
  it sends `started_at` to `PATCH /domain/{DomainId}/entraidgroup/cleanup`, which marks
  the groups deleted in Entra ID as Obsolete. In 1.0 the member import was commented out
  as not working. `source` ('Cloud' or 'Windows Server AD') is sent as 1.0 did, and
  `Import-EntraGroups` now sends it too. `/entraidgroup/cleanup` is still to be built on
  the ServiceNow side (D14). No module change.
- **`Import-EntraGroupMembers`**, migrated from 1.0. For the group in the payload field
  `group` it writes every direct member, a page of `ImportBatchSize` (200) at a time, to
  `PUT /domain/{DomainId}/entraidgroupmember/insertMultiple`, then sends the group and
  `started_at` to `PATCH /domain/{DomainId}/entraidgroupmember/cleanup`, which marks as
  Obsolete the group's members that left it; only when every member was written. A group
  not found completes the job if it is in deleted items, and is retried otherwise (D19).
  1.0 swallowed every failed member, called `/adgroup/cleanup`, the cleanup of every Entra
  ID group, after one group's members, and never marked a member who had left. 1.0's
  `Get-EntraGroupMembers` was the same file and is replaced by this one. Both endpoints
  are still to be built on the ServiceNow side (D14). No module change.
- **`Import-EntraGroups`**, migrated from 1.0. It imports the Entra ID groups created in
  the last `CreatedWithinHours` (24) hours, asking Graph for only those with an advanced
  query instead of reading every group, and writes them a page of `ImportBatchSize` (200)
  at a time to `PUT /domain/{DomainId}/entraidgroup/insertMultiple`. For each group the
  endpoint answers with a `sync_policy` above 0 it writes every direct member, every page
  of them, to `/entraidgroupmember/insertMultiple`; 1.0 read only the first 100. It calls
  no cleanup: 1.0 called `/adgroup/cleanup` after writing only the new groups. Both
  endpoints are still to be built on the ServiceNow side (D14). No module change.
- **`Import-ADUsers`**, migrated from 1.0. 1.0 filtered on `whenCreated` without
  requesting it, so it never imported a user, and called the AD user cleanup afterwards,
  which would have removed every older user. It reads the users whose `whenChanged`
  is within the last `ChangedWithinHours` (24) hours from the domain controller, so new
  and changed users both come, and writes them in batches of `ImportBatchSize` (200) to
  `PUT /domain/{DomainId}/aduser/insertMultiple` with the fields `Initial-Import-ADUsers`
  sends. It calls no cleanup, which belongs to the weekly full import. No module change.
- **The full user imports now clean up after themselves.** `Initial-Import-ADUsers` and
  `Initial-Import-EntraUsers` send `started_at`, when the import began, to
  `PATCH /domain/{DomainId}/aduser/cleanup` and `/entraiduser/cleanup`, which mark as
  Obsolete the users that import did not write. They are meant to run weekly, so users
  changed or deleted in the directory are found. No module change
  ([#185](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/185),
  [#193](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/193)).
- **`Import-EntraMFA`**, migrated from 1.0. It writes each Entra ID user's SMS phone
  number, the number of their mobile authentication method, to `mfasms` through
  `PUT /domain/{DomainId}/entraiduser/insertMultiple`, sending only `objectguid` and
  `mfasms`, which the endpoint upserts while keeping every other field. A user without a
  mobile method gets an empty string, which clears the field. Without `Id` in the
  payload it imports every user in the tenant, a Graph page of `ImportBatchSize` (200)
  users and one request at a time, renewing the Graph connection between pages; with
  `Id` it imports that one user, as 1.0 did. 1.0 sent the whole user again to the
  endpoint that now means Active Directory, sent every phone number the user had, and
  called cleanup and flipped the domain's sync state for every single user; 2.0 does
  neither. A 429 that outlasts the Graph SDK's own retries is run again by the loop
  ([#69](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/69)).
- **`Initial-Import-EntraUsers`**, migrated from 1.0 and rebuilt as `docs/DECISIONS.md` D12
  agreed. It reads the tenant's users from Graph a page of `ImportBatchSize` (200) at a
  time, renewing the Graph connection between pages, and writes each page to
  `PUT /domain/{DomainId}/entraiduser/insertMultiple`, which upserts on `objectguid`, the
  Graph object id. 1.0 wrote one `PUT` per user to `/aduser`, which is now Active
  Directory's (D14). A user the endpoint does not report as inserted or updated fails the
  job. The domain's sync state is `updating` while the import runs and `ready` afterwards,
  also after a failure; 1.0 never set it back. The MFA phone is no longer read or sent
  (Import-EntraMFA owns it), `employeehiredate` is ServiceNow Date/Time in UTC, the office
  phone goes to `office_phone` and the office location to `officelocation`, and every
  empty value is sent as an empty string. No cleanup is called: `/entraiduser/cleanup`
  does not exist yet
  ([#192](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/192),
  [#193](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/193)),
  so a user deleted from Entra ID stays in ServiceNow
  ([#75](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/75)).
- **`Import-EntraUsers`**, migrated from 1.0. It is the hourly command the ServiceNow
  application already sends, and imports, as 1.0 did, the Entra ID users created in the
  last `CreatedWithinHours` (24) hours. They are read from Graph a page at a time and
  written in batches of `ImportBatchSize` (200) to
  `PUT /domain/{DomainId}/entraiduser/insertMultiple`, which upserts on `objectguid`, the
  Graph object id, instead of one `PUT` per user to `/aduser`, which is now Active
  Directory's (D14). It calls no cleanup: 1.0 called `/aduser/cleanup` after writing only
  the new users, which would delete every older one, and `/entraiduser/cleanup` does not
  exist yet. The MFA phone is no longer read or sent, since `Import-EntraMFA` owns it, and
  a field left out keeps its value. `mobile` is now the user's mobile phone, which 1.0
  never filled; `employeetype`, `preferredlanguage` and `office_phone` are added. Every
  empty value is sent as an empty string, so a value cleared in Entra ID is cleared in
  ServiceNow. The domain's sync state goes back to `ready` also after a failure
  ([#71](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/71)).
- **`Initial-Import-ADUsers` sends the display name as `name`.** The ServiceNow AD user
  table has no `displayname` field, so the display name was dropped. The ServiceNow team
  decided it belongs in `name`. A user without a display name, such as a built-in
  account, gets AD's `Name` (the CN), as before. `displayname` is no longer sent
  ([#188](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/188)).
- **`Initial-Import-ADUsers` sends `extensionAttribute1` to `15`** as
  `extensionattribute1` to `15`, which the ServiceNow AD user table already has and
  neither 1.0 nor #73 filled. The attributes exist only in a forest whose schema was
  extended for Exchange, and asking `Get-ADUser` for one the schema lacks fails the whole
  read, so the runbook reads the schema first and asks only for those it has. Every
  value that is empty in AD, of any field, is now sent as an empty string instead of null:
  `/aduser/insertMultiple` clears a field given an empty string but keeps it given null,
  so a title, an expiry date or an extension attribute cleared in AD stayed in ServiceNow
  ([#186](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/186)).
- **`Initial-Import-ADUsers`**, migrated from 1.0 and rebuilt as `docs/DECISIONS.md` D12
  agreed. It writes the users in batches of `ImportBatchSize` (200) to
  `PUT /domain/{DomainId}/aduser/insertMultiple`, which upserts on `objectguid`, instead of
  one `PUT` per user. A user the endpoint does not report as inserted or updated fails the
  job, and `/aduser/cleanup` then is not called, so a partial import cannot delete good
  records. The domain's sync state is `updating` while the import runs and `ready`
  afterwards, also after a failure; 1.0 set it to `ready` before the import started. Dates
  are sent as ServiceNow Date/Time and `lastLogon` is converted from FILETIME; 1.0 sent
  ISO 8601, stored as midnight, and the raw number, stored as a date in the year 9260. The
  directory is read in full before anything is written, so the Active Directory Web
  Services enumeration is not held open for the length of the import
  ([#73](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/73)).

### Changed
- **`Import-EntraMFA` reads phone methods 20 users at a time** (#198), through Graph's
  JSON batching, instead of one request per user (about 0.4 seconds a user, so 500,000
  users took more than two days). A user Graph throttles inside a batch is read again on
  its own, where the SDK waits out `Retry-After`; one still throttled asks the loop to run
  the job again (D18). The single-user job (`Id` in the payload) is unchanged. No module
  change.

### Fixed
- **`Create-EntraUser` writes the new user to the Entra ID user table** (#40). It wrote
  to `/domain/{DomainId}/user`, the Active Directory user endpoint, so every Entra user
  created through 2.0 landed in ServiceNow's AD user table. It now writes through
  `/entraiduser/insertMultiple`, with the ServiceNow record's sys_id and the fields
  Import-EntraUsers writes, and fails the job when ServiceNow does not record the user.

### Known issues
- Every `Test-RmaHealth` job fails at its last step, because the ServiceNow health
  endpoint answers HTTP 500
  ([#23](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/23)).


## [2.6.0] - 2026-10-15

### Added
- **`Update-EntraUserHideMailbox`**, migrated from 1.0, with the same payload field, `user`,
  as an Entra object id or a user principal name. It is the first runbook that connects to
  Exchange Online. It hides the mailbox with `Set-Mailbox -HiddenFromAddressListsEnabled`.
  1.0 set the user's `showInAddressList` to true through Graph instead, which Microsoft
  documents as out of sync with Exchange, so it hid nothing. A mailbox already hidden
  completes the job; a user without a mailbox, or one synchronised from on-premises AD,
  fails it (`docs/DECISIONS.md` D16, D20). `Connect-RmaExchange` no longer needs
  `-Organization`: left out, it reads the tenant's initial domain from Graph, so the
  ServiceNow domain record needs no field for it (D20). Needs `User.Read.All`,
  `Domain.Read.All`, `Exchange.ManageAsApp` and the Exchange Recipient Administrator role.
  Not yet run end to end (#180). Module 2.6.0
  ([#102](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/102)).

### Changed
- **A pull request merges into `main` only once CI is green.** The `main` ruleset now
  requires *Static analysis*, *Module contract* and *Unit tests*, as reported by GitHub
  Actions. Repository admins can bypass them on a pull request for an emergency, and the
  bypass is logged. Before, passing CI was a convention
  ([#32](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/32)).

## [2.5.0] - 2026-10-15

2.2.1 to 2.4.0 were drafted and deleted without being published; what they held shipped here.

### Added
- **`Request-RmaJobRetry`, for a job that is not ready yet.** A runbook body calls it for
  a condition that clears on its own, and `Invoke-RmaQueueLoop` runs the body again after
  each of its new `-RetryDelaySeconds`, 15, 30 and 60 by default, holding the claim. If the
  body still asks after the last delay, the job fails with the reason and `Retried <n>
  time(s) first.` Any other error fails the job at once, as before.
  `Set-EntraUserAuthenticationPhoneMethod` uses it when Graph does not yet know a user
  created seconds earlier: its authentication methods took tens of seconds on the test
  tenant, and a job run within a second of the create was told by `Get-MgUser` that the
  user did not exist. Before, that job failed and had to be queued again by hand. A record
  naming a user who really does not exist now fails after the retries, with the same
  reason (`docs/DECISIONS.md` D18). Module 2.4.0
  ([#146](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/146)).
- **`Remove-EntraAdministrativeUnit`**, migrated from 1.0, with the same payload field,
  `organizationalunit`, which must be the administrative unit's Entra object id, as 1.0
  already passed it to Graph; a display name or anything that could change the Graph
  request path is refused. The unit is looked up and deleted by that id. The delete is a
  soft delete, as in 1.0: on the test tenant the unit moved to deleted items, from which
  Graph cannot purge an administrative unit early. Members are not touched and the unit
  is deleted whether it has any or not, as in 1.0. A unit that does not exist now
  completes the job with a warning instead of failing it (`docs/DECISIONS.md` D15).
  Needs the `AdministrativeUnit.ReadWrite.All` application permission
  ([#84](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/84)).
- **`Remove-EntraGroup`**, migrated from 1.0. The payload's `group` must be the group's
  Entra object id, as 1.0 already passed it to Graph; a display name or anything that
  could change the Graph request path is refused. The group is looked up and deleted by
  that id. The delete is a soft delete, as in 1.0: on the test tenant both a security
  group and a Microsoft 365 group moved to Deleted groups. A group that does not exist
  now completes the job with a warning instead of failing it (`docs/DECISIONS.md` D15);
  a group synchronised from on-premises AD fails it before Graph is asked, naming
  `Remove-ADGroup`. Needs the `Group.ReadWrite.All` application permission
  ([#85](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/85)).
- **`Set-EntraUserAuthenticationPhoneMethod`**, migrated from 1.0, with the same payload
  (`useridforauth`, `mobile`) and the same phone type, mobile. The user is looked up by
  user principal name or object id and its mobile method set by object id. A user without
  one gets it, as in 1.0; a user whose mobile method holds another number now has it
  changed in place, where 1.0 failed every job for a user who already had one; the same
  number, in whatever spelling Graph accepts, completes the job unchanged. An empty number
  fails the job, as in 1.0, and never removes the method. The number is never logged or
  written into a failure reason. Needs `UserAuthenticationMethod.ReadWrite.All` and
  `User.Read.All`
  ([#89](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/89)).
- **`Disable-RevokeSignInTokens`**, migrated from 1.0, for the `Revoke-SignInTokens`
  command. Looks the Entra ID user up by user principal name or object id, then disables
  the account and revokes its sign-in sessions by object id, in that order. A user who is
  already disabled is not updated again and their sessions are revoked again, so a
  repeated job completes; a user who does not exist fails the job with an actionable
  message, where 1.0 passed Graph's error on. Needs `User.ReadWrite.All` and
  `User.RevokeSessions.All`
  ([#56](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/56)).
- **`Disable-EntraUser`**, migrated from 1.0 on the `Create-EntraUser` pattern. The
  payload's `user` must be an Entra object id or a user principal name, because
  Microsoft.Graph does not escape `/` in the request path. A user who is already
  disabled completes the job unchanged; a user who does not exist fails it with an
  actionable message, and so does a user synchronised from on-premises AD, which only
  `Disable-ADUser` can disable. Disabled by object id
  ([#55](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/55)).
- **`Remove-EntraUser`**, migrated from 1.0. The payload's `user` is an object id or a
  user principal name, as before; the user is looked up and then deleted by its object id.
  The delete is a soft delete, as in 1.0, so the user stays restorable from Deleted users
  for 30 days. A user that does not exist now completes the job with a warning instead of
  failing it (`docs/DECISIONS.md` D15). Needs the `User.ReadWrite.All` application
  permission
  ([#87](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/87)).
- **`Enable-EntraUser`**, migrated from 1.0 on the `Create-EntraUser` pattern. The user is
  named by user principal name or object id, looked up, checked to be the user asked
  for, and enabled by object id. A user who is already enabled completes the job
  unchanged; a user who does not exist fails it with an actionable message, as in 1.0.
  Needs the Graph permission `User.EnableDisableAccount.All` with `User.Read.All`, or
  `User.ReadWrite.All`
  ([#58](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/58)).
- **`Set-EntraUserPassword`**, migrated from 1.0 on the `Create-EntraUser` pattern, with
  the secret handling of `Set-ADUserPassword`. The user is named by user principal name or
  object id, looked up, checked to be the user asked for, and reset by object id. As in
  1.0, `forceChangePasswordNextSignIn` is set from the payload's `mustChange` on every
  reset, false when it is absent; `mustChange` must now be `true` or `false`. The password
  goes from the payload into a `SecureString` and becomes text only inside the
  `Update-MgUser` call. Microsoft.Graph puts the request body, password included, into
  the error record it raises, so a refused reset fails the job with a new error that
  carries only Graph's message. A user synchronised from on-premises AD fails the job
  before the password is sent (`Set-ADUserPassword` is for that user), and so does a user
  who does not exist. Needs `User-PasswordProfile.ReadWrite.All` with `User.Read.All`
  ([#91](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/91)).
- **`Remove-EntraGroupMember`**, migrated from 1.0. The payload's `group` is the group's
  object id and `user` the member's object id or user principal name, as before; only a
  user is removed, as in 1.0. Both are looked up, and the membership is removed by the two
  object ids. When the user is not a direct member, or the group or the user does not
  exist, the job now completes with a warning instead of failing (`docs/DECISIONS.md`
  D15). Graph answers a non-member with the same `Request_ResourceNotFound` as a missing
  group, or, seconds after the membership was removed, with a `Request_BadRequest` whose
  message says the reference does not exist; both are read as *not a member*. Needs
  `Group.ReadWrite.All` (or `GroupMember.ReadWrite.All`) and `User.Read.All`
  ([#86](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/86)).
- **`Create-EntraAUUserMember`**, migrated from 1.0, with the same payload: `ou` is the
  administrative unit's object id and `user` the member's object id or user principal
  name; only a user is added, as in 1.0. Both are looked up, and the user is added by the
  two object ids. A user who is already a member now completes the job, where 1.0 failed
  it with Graph's error; Graph answers that case with a `Request_BadRequest` whose message
  reports a conflicting object, and only that message is read as *already a member*. An
  administrative unit or a user that does not exist fails the job, as in 1.0, and so does
  a unit with dynamic membership, before Graph is asked: Graph would refuse it with an
  `Authorization_RequestDenied` that names no reason. Needs
  `AdministrativeUnit.ReadWrite.All` and `User.Read.All`
  ([#49](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/49)).
- **`Remove-EntraAUUserMember`**, migrated from 1.0. The payload's `ou` is the
  administrative unit's object id and `user` the member's object id or user principal
  name, as before; only a user is removed, as in 1.0. Both are looked up, and the
  membership is removed by the two object ids. When the user is not a member, or the
  administrative unit or the user does not exist, the job now completes with a warning
  instead of failing (`docs/DECISIONS.md` D15). On the test tenant Graph answers a
  non-member, and a membership removed a moment before, with `Request_ResourceNotFound`;
  the `Request_BadRequest` the group endpoint gives in that case is read the same way. A
  unit with dynamic membership fails the job before Graph is asked, as in 1.0, because
  Graph's own answer is a misleading *Insufficient privileges*. Needs
  `AdministrativeUnit.ReadWrite.All` and `User.Read.All`
  ([#83](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/83)).
- **`Remove-EntraAUGroupMember`**, migrated from 1.0. The payload's `ou` is the
  administrative unit's object id and `group` the group's, as 1.0 already passed them to
  Graph; anything else is refused before Graph is asked. Both are looked up, and the
  membership is removed by the two object ids. When the group is not a member, or the
  unit or the group does not exist, the job now completes with a warning instead of
  failing (`docs/DECISIONS.md` D15); the unit's endpoint answers every one of these with
  `Request_ResourceNotFound`, immediately after a removal as well as later. A unit with
  dynamic membership fails the job before Graph is asked, as in 1.0 and as in the two
  user runbooks
  ([#159](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/159)).
  Needs `AdministrativeUnit.ReadWrite.All` and `Group.Read.All`
  ([#82](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/82)).
- **The `migrate-runbook` skill** in `.claude/skills/` writes down how a 1.0 runbook is
  moved onto the shared module, as ten have been: which migrated runbook to copy, the
  rules reviewers check, the tests, and an end-to-end test on the test environment.
  Its scripts publish a runbook to the test Automation Account, queue a row, run a real
  job and report what it did, and check the directory, reading every value from the
  gitignored `rma-worker.local.json` (which gains `AutomationAccount` and
  `LegacyRunbookPath`). Parallel agents each use a hand-made git worktree, a tunnel port
  and a remote folder of their own
  ([#137](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/137)).
- **`Remove-ADOrganizationalUnit`**, migrated from 1.0, which cleared *Protect object from
  accidental deletion* and then deleted. The service account is not allowed to change
  permissions, so a protected OU now fails the job with a message saying an
  administrator must remove the protection; an OU that is not empty fails too, and an OU
  is never deleted as a tree. An OU that does not exist completes the job
  (`docs/DECISIONS.md` D15). Needs the `OrganizationalUnits` delegation scope on the
  parent
  ([#80](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/80)).
- **`Move-ADGroupToOrganizationalUnit`**, migrated from 1.0. A group already in the
  target OU completes the job unchanged; a group or target OU that does not exist fails it
  with an actionable message. Moved by objectGUID. Needs the `Groups` delegation scope on
  both OUs
  ([#76](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/76)).
- **`Remove-ADGroupMember`**, migrated from 1.0. Membership is read from the user's
  `memberOf`, never by listing the group's members, which can number hundreds of
  thousands. A user who is not a member, or a group or user that does not exist,
  completes the job (`docs/DECISIONS.md` D15); 1.0 failed it. Needs the `Groups`
  delegation scope on the group's OU
  ([#79](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/79)).
- **`Remove-ADGroup`**, migrated from 1.0 on the `Remove-ADUser` pattern: deleted by the
  objectGUID it looked up, and a group that does not exist completes the job with a
  Warning (`docs/DECISIONS.md` D15). Needs the `Groups` delegation scope
  ([#78](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/78)).
- **`Remove-ADUser`**, migrated from 1.0 on the `Unlock-ADUser` pattern. It deletes by the
  objectGUID it looked up in the same job. A user who does not exist completes the job
  with a Warning instead of failing it as 1.0 did, so a repeated execution of a delete
  that succeeded is not reported as a failure (`docs/DECISIONS.md` D15). Needs the
  `Users` delegation scope
  ([#81](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/81)).
- **`Set-ADUserPassword`**, migrated from 1.0 on the `Unlock-ADUser` pattern. The new
  password goes from the payload into a SecureString and is never logged or put into a
  message; tests check both. `mustChange` and `unlock` must be true or false, as JSON
  booleans or text, and anything else fails the job before the directory is touched. A
  refused password fails the job with the directory's reason and nothing after it runs.
  Needs the `Users` delegation scope
  ([#88](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/88)).
- **`Disable-ADUser`**, migrated from 1.0 on the `Unlock-ADUser` pattern. A user who is
  already disabled completes the job unchanged. Needs the `Users` delegation scope
  ([#54](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/54)).
- **`Enable-ADUser`**, migrated from 1.0 on the `Unlock-ADUser` pattern. A user who is
  already enabled completes the job unchanged; an account the domain will not enable
  fails with the directory's reason. Needs the `Users` delegation scope. The tests'
  AST helper moved to `tests/Helpers/RunbookBody.ps1`, shared by the AD runbook tests
  ([#57](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/57)).
- **`scripts/Grant-RmaAdDelegation.ps1` delegates the AD service account's rights**, and
  `docs/INSTALLATION.md` step 6a says which runbook needs which. A member of Domain Users
  can read the directory but every AD runbook that writes failed with *Access is denied*;
  nothing said what to grant. The script grants three scopes (`Users`, `Groups`,
  `OrganizationalUnits`) as inherited permissions on the managed OUs with dsacls, never
  full control or Write Permissions, and returns each grant so `-WhatIf` shows exactly what
  it would write. `Test-RmaHealth` does not check the delegation, and the docs say so
  ([#123](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/123)).
- **`Unlock-ADUser`, the first Active Directory runbook migrated from 1.0** and the reference
  for the rest: the service account's password from Key Vault once before the loop,
  `-Server` and `-Credential` on every AD cmdlet, payload fields read so that a missing one
  fails with its name under StrictMode. Unlocking a user who is not locked out completes
  the job without change. Its tests take the body from the runbook's AST, so they run
  where the `ActiveDirectory` module does not
  ([#93](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/93)).

### Fixed
- **Entra ID runbooks no longer take an object Graph has not replicated yet for one that
  does not exist.** A job queued straight after the create could be told by Graph that a
  user created within the same second did not exist. `Disable-EntraUser`,
  `Enable-EntraUser`, `Disable-RevokeSignInTokens`, `Set-EntraUserPassword` and
  `Create-EntraAUUserMember` now ask for a retry (`Request-RmaJobRetry`) and fail with the
  same reason only once the retries are used. `Remove-EntraUser`, `Remove-EntraGroup`,
  `Remove-EntraAdministrativeUnit` and the three membership removals completed such a job
  with D15's *not found* Warning and deleted nothing. They now complete at once only when
  the object id is in deleted items, through the new `Test-RmaDeletedDirectoryObject`.
  Otherwise they retry, and complete with the Warning once the retries are used, through
  the new `Request-RmaJobRetry -CompleteWhenExhausted`. So that a cause that does not clear
  does not make every job wait, `Invoke-RmaQueueLoop` turns retrying off for the rest of
  the run once the new `-MaxRetryExhaustedJobs` jobs in a row, 3 by default, have used up
  their retries (`docs/DECISIONS.md` D19). Module 2.5.0
  ([#173](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/173)).
- **Every log record of a queue run names the command, the runbook's own records
  included.** `Write-RmaLog` fills `runbook` from the file that logged, and in an
  Automation job a runbook runs from a temporary file named by a GUID, so the records a
  runbook body logged could not be told apart by runbook. A new `command` field carries
  the queue command `Invoke-RmaQueueLoop` is running, from `Queue loop started` to `Queue
  loop finished`, and is empty outside the loop. `runbook` is unchanged. Module 2.2.1
  ([#124](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/124)).
- **The `migrate-runbook` skill's `Start-RmaTestJob.ps1` returns the records of failed
  rows.** Automation stores the error stream as PowerShell's formatted error view, one
  line per stream entry, with the JSON record wrapped onto continuation lines, so every
  `Job failed` record failed to parse and was dropped without a word: `Errors` was always
  empty. The new `ConvertFrom-RmaJobStream.ps1` puts each record back together from the
  error stream before parsing it
  ([#147](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/147)).
- **`Create-EntraUser` fails with its own message when the tenant has no default domain.**
  The lookup read `.Id` off a pipeline that could be empty, which under StrictMode threw
  *The property 'Id' cannot be found on this object* before the runbook's *No default
  verified domain found in the tenant.* could be reached. The lookup also stops on a Graph
  error now, so an access denied fails with Graph's reason instead of reading as no
  default domain
  ([#156](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/156)).
- **`Create-EntraUser` fails with Graph's reason when the create is refused.** `New-MgUser`
  was called without `-ErrorAction Stop`, and the runbook's preference does not reach the
  Graph cmdlets, so a user Graph refused, for a password that did not meet the complexity
  requirements for example, was a non-terminating error and the job failed on the next
  line with *The property 'Id' cannot be found on this object*. The call now stops on the
  error, and the job fails with Graph's message alone: the SDK puts the request body,
  initial password included, into the error record's `TargetObject`, so that record is
  not rethrown, as `Set-EntraUserPassword` already does for `Update-MgUser`
  ([#157](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/157)).
- **`Create-EntraUser`'s existence check no longer reads every Graph error as "no such
  user".** It looked the user principal name up with `-ErrorAction SilentlyContinue`, so
  throttling, an access denied or an expired token discarded the error and the runbook
  went on to create the user, failing later with a less useful reason or racing a user
  that did exist. A filter returns an empty result when nothing matches and does not throw
  for not-found, so the lookup now uses `-ErrorAction Stop`, and any error fails the job
  with Graph's own reason before anything is created. An empty result creates the user
  and an existing one completes the job, as before
  ([#144](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/144)).
- **`Disable-RevokeSignInTokens` revokes a synchronised user's sessions, then fails the
  job.** It asked Graph to disable every enabled user, including one synchronised from
  on-premises AD, whose account is mastered there; when that failed, the job failed
  before the revoke and the user kept their sessions. The lookup now reads
  `onPremisesSyncEnabled`. A cloud-only user is disabled and then revoked, as before. A
  synchronised, enabled user has their sessions revoked, and the job then fails saying
  that the sessions were revoked but the account was not disabled, naming
  `Disable-ADUser`; a synchronised user already disabled has their sessions revoked and
  the job completes. A revoke that fails still fails the job with Graph's error (`docs/DECISIONS.md` D17,
  [#141](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/141)).
- **`Create-EntraUser` no longer fails when an optional payload field is absent.** It read
  its fifteen payload fields as `$p.city` and so on, and under `Set-StrictMode -Version
  Latest` a payload without one of them failed the job with a property-not-found naming no
  ServiceNow field, although the optional ones are meant to be skipped. Every field is now
  read through `PSObject.Properties`: an absent optional field is left out of the new user,
  as an empty one already was, and an absent `usersysid` is written back as null, as 1.0
  did. A missing or invalid `username` or `password` fails the job with *Payload field 'x'
  ... Correct the ServiceNow record.* before Graph is asked anything, where the default
  domain used to be read first; a password with a control character is refused as well.
  The password goes from the payload into a `SecureString` and is text only inside the
  `New-MgUser` call, as in `Set-EntraUserPassword`
  ([#121](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/121)).
- **The AD service account could not delete or move anything in an OU holding a protected
  OU.** `Grant-RmaAdDelegation.ps1` granted deletion only as *Delete child* on the OU, and
  protecting an OU from accidental deletion adds *Deny Everyone: Delete child* to its
  parent, which wins. Every scope now also grants *Delete* on its objects, which Active
  Directory accepts instead. Protected objects stay undeletable. An installation that ran
  the script before should run it again with the same arguments; it only adds
  ([#131](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/131)).

### Changed
- **`HANDOVER.md` says where the material kept outside this repository is:** the private
  `Rights-Management-App-Internal` repository in the same GitHub organization, which
  points on to the 1.0 runbooks in Azure DevOps
  ([#115](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/115)).
- **The provisioning docs are checked against a real run.** Both steps were run through
  Run Command on a fresh Windows Server 2025 VM, as `docs/INSTALLATION.md` shows them, and
  work. Its note that the routes were untested is gone, and it names the two warnings that
  are expected. `docs/AZURE-RESOURCES.md` now lists the hosts the run resolved: GitHub
  downloads come from `release-assets.githubusercontent.com`, no longer
  `objects.githubusercontent.com`; the gallery serves packages from
  `cdn.powershellgallery.com`; and PowerShell 7.6.5 ships with the NuGet provider, so its
  bootstrap host is not needed
  ([#33](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/33)).
- **`Invoke-RmaRestMethod` no longer waits out a long `Retry-After`.** A throttle that asks
  for more than the new `-MaxRetryAfterSeconds`, 120 by default, fails the request at once
  with the status and the delay asked for. The wait had no upper bound, so a `Retry-After:
  3600` held the job, and the run, for an hour, past the run's `MaxMinutes`. A shorter
  `Retry-After` is waited out as before. Module 2.3.0
  ([#117](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/117)).

## [2.2.0] - 2026-10-12

### Added
- **Graph and Exchange Online sessions are renewed during a run.** `Connect-MgGraph` and
  `Connect-ExchangeOnline` keep the federated token they are given and cannot renew it,
  so a run that outlived the token (`MaxMinutes` allows 170, an import runs for hours)
  failed part-way through. `Connect-RmaGraph` and `Connect-RmaExchange` now register the
  connection with the token's expiry, read from its `exp` claim, and the new public
  `Update-RmaConnection` reconnects, with a newly minted token, any session within
  `MinimumValidityMinutes` (15) of expiry; an Exchange session is closed before the new
  one opens. `Invoke-RmaQueueLoop` calls it before every job, so runbooks need no change.
  A single job that runs for longer than a token lives calls it between pages. Both
  connect functions take `-Force` to bypass the token cache
  ([#30](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/30)).
  Module 2.2.0.

## [2.1.2] - 2026-10-12

### Fixed
- **Log redaction matches secret-like names by pattern, and scans text.** It used an
  exact list of property names, so `access_token`, `client_secret` and `adPassword` were
  logged in clear, and `Write-RmaLog`'s `-Message` was never redacted. A name is now
  redacted when, ignoring case and `_ - .`, it contains `password`, `secret`, `token`,
  `credential`, `apikey` and the like; and every string, the message included, is
  scanned for `Bearer`/`Basic` credentials, JWTs, `key=value` and `"key":"value"`
  secrets, and SAS signatures. Enums, `DateTimeOffset` and other value types are logged
  as values rather than as their properties. None of the field names the module logs
  today is affected
  ([#29](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/29)).
  Module 2.1.2.
- **`RmaAvoidUnredactedObjectLogging` now catches `$ParameterObject`**, the name under which
  the library this repository replaces logged a password, and which the rule was written
  against. Its pattern said `Parameters`. It also flags a suspect variable passed to
  `Write-RmaLog` whole, as `-Data` or as a value inside the `-Data` hashtable: that
  redaction knows only property names. `$MaxJobs` and `$jobId` are excepted from the
  `Job` match
  ([#28](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/28)).

## [2.1.1] - 2026-10-12

2.1.0 was drafted and deleted without being published; what it held shipped here.

### Added
- **All work is tracked as a GitHub issue with one owner, on the RMA 2.0 project board.**
  `docs/CONTRIBUTING.md` (*Tracking work*) describes the process: the board's columns,
  what each priority means, branch names and `Closes #<n>`. `CLAUDE.md` binds every Claude
  Code session to it, and the new `track-work` skill in `.claude/skills/` gives the exact
  `gh` commands. A pull request template asks for the issue it closes.
- **Long jobs renew their claim, so the watchdog no longer requeues them while they run.**
  The watchdog requeues any job whose `claimed_at` is older than `StaleAfterMinutes` (30
  by default). A full directory import at the 500,000-user scale runs for hours, and
  would have been requeued and started a second time by another worker. `Invoke-RmaQueueLoop`
  now runs a background thread that renews the current job's claim every
  `HeartbeatMinutes` (new parameter, 5 by default) through the new public function
  `Update-RmaJobHeartbeat`. A thread, because one blocking call such as `Get-ADUser -Filter *`
  can outlast the threshold by itself. The renewal is filtered on `status=2` and this
  worker's id and checked against the record returned, which is meant to stop it extending
  a job that has finished or passed to another worker; on an instance that ignores the
  filter it does not (see *Known issues*). A job that ends within one interval is never
  renewed, and a run that finds the queue empty never starts the thread. When a job ends,
  a lost claim is logged as Error, failed renewals as Warning, and a thread that could not
  start as Error when the job starts. Like the claim, this needs the `worker_id` and
  `claimed_at` columns in ServiceNow.
- **`Test-RmaHealth` sends its result to the ServiceNow application**, which displays it
  on the domain. The result is JSON, sent with `PATCH` to
  `/api/x_autps_active_dir/domain/{DomainId}/health` whether the checks passed or failed.
  `checked_at` is UTC `yyyy-MM-dd HH:mm:ss`, the lesson from `claimed_at`; each check's
  detail is capped at 4000 characters; the body names `charset=utf-8`, because PowerShell
  before 7.4 sends a string body as ISO-8859-1. A result that could not be sent fails the
  job even when every check passed, so the Automation job's status says whether the
  ServiceNow view is current. `PATCH` was found by trial on a test instance: `POST`, `PUT`
  and `GET` answer 405. The shape is in `docs/ARCHITECTURE.md`, *The health result*.
- `HANDOVER.md` and `docs/DECISIONS.md`: the state of the work, what is blocked on whom,
  and the decisions behind the design that were not written down anywhere in the
  repository.
- The `test-on-hybrid-worker` skill in `.claude/skills/` tells an AI agent how to use
  `scripts/Invoke-RmaWorkerRun.ps1`: the prerequisites in the order they fail, what it
  must not do, how to read a run and the traps found so far. `CLAUDE.md` points to it.
  `docs/CONTRIBUTING.md` now spells out what Bastion needs: Standard or Premium, native
  client support, Reader on the VM, NIC and Bastion, and port 22 from
  `AzureBastionSubnet`.
- `scripts/Invoke-RmaWorkerRun.ps1` runs a runbook, or a script block, from the working
  tree on a test Hybrid Worker. The connection is PowerShell SSH remoting through an Azure
  Bastion tunnel. The module under test is loaded beside the installed one, not over it.
  `docs/CONTRIBUTING.md` describes the one-time setup and what such a run does not prove.
  Its connection details and runbook parameters live in a gitignored
  `rma-worker.local.json`, and `rma-worker.example.json` shows the shape.


### Fixed
- **`Invoke-RmaRestMethod` retries again, which it had never done.** Its retry branch read
  the response's headers into `$headers`, the same variable as its `-Headers` parameter,
  because PowerShell names are case-insensitive. An HTTP 408, 429 or 5xx therefore failed
  with `Cannot convert "System.Object[]" ... to type "System.Collections.Hashtable"`
  instead of being retried, losing the status and the service's message, and a transport
  failure was retried without `Authorization` and came back as a 401. Every ServiceNow
  call, Key Vault read and federated token exchange goes through the function. `Retry-After`
  is now read from the real response, as seconds or as an HTTP date, and jitter only ever
  lengthens it. The old tests threw a fake response without headers; the new ones use a
  real `HttpResponseMessage`
  ([#24](https://github.com/Mjolner-ServiceNow/Rights-Management-App-Runbooks/issues/24)).
  Module 2.1.1, which replaces the unpublished 2.1.0.
- **The watchdog threw the first time it found a stranded job.** `Invoke-RmaQueueWatchdog`
  read the previous worker id with `Get-RmaProperty`, which is private to the module and
  not visible to a runbook. A scan that found nothing never reached the call, and no test
  ran the runbook. Found on a test worker; the watchdog now requeues a stale job, leaves a
  fresh one alone, and the queue loop runs the requeued job again. A new test reads every
  runbook's AST and fails on any call to an `Rma` function the module does not export.
- **`claimed_at` was stored as midnight, so the heartbeat renewed nothing and the watchdog
  would have requeued every running job.** The claim and the heartbeat wrote it as ISO 8601
  (`2026-09-30T12:24:25.8533277Z`). The Table API does not reject that for a Date/Time
  field: it keeps the date and stores `00:00:00`. Found on a real instance, where three
  successful renewals left the value unchanged. From half past midnight UTC every job in
  progress would have looked older than `StaleAfterMinutes`. Both now write the internal
  format, UTC `yyyy-MM-dd HH:mm:ss`, through the new private `Get-RmaGlideDateTime`.
- **Every job on a worker had the same worker id, so the claim could not tell two
  concurrent jobs apart.** `Get-RmaWorkerId` combined the machine name with the job id from
  `$PSPrivateMetadata`, and fell back to `local`. A Hybrid Worker job on a runtime
  environment (PowerShell 7.x) has no such variable; the environment variable of that name
  holds the literal text `System.Collections.Hashtable`. Every real job was therefore
  `<machine>/local`, found by running one in Azure Automation. Two jobs running at once on
  one worker would both read back their own id after the claim, both believe they had won,
  and both run the job; the heartbeat's worker filter was equally blind. The id now uses the
  job id where it exists, then `AUTOMATION_ASSET_SANDBOX_ID`, which is unique per job, then
  the process id and start time. It never falls back to a shared constant.


### Changed
- The runbooks require `RMA.Runbooks` 2.1.0. Install it on every Hybrid Worker before
  republishing them.
- `StaleAfterMinutes` is now measured against the heartbeat interval, not against the
  longest job. `docs/INSTALLATION.md` and the watchdog's help say to keep it at three
  heartbeats or more; the defaults leave six.
- The README's runbook example no longer passes `-DomainId` to `Test-RmaPrerequisite`,
  which has not taken it since 2.0.0.
- The documentation was checked against the code before a change of maintainer. It no
  longer describes the job claim as atomic, documents the heartbeat, the worker id and the
  watchdog's parameters, and corrects the worker provisioning route, the roles each
  installation step needs, the Key Vault network setting and the release example, which
  installed 1.0.0.
- `[2.0.1]` now has its own section. Its fixes were left under *Unreleased* when it was
  tagged, so they read as new in 2.1.0.


## [2.0.1] - 2026-09-24

### Fixed
- **Every module function that logged at Information and then returned a value returned
  the log line as well.** `Write-RmaLog` wrote Information records with `Write-Output`,
  which is the success stream, so `Connect-RmaServiceNow` handed back
  `@($line, $context)` and `Test-RmaPrerequisite` failed on `$context.BaseUri` under
  StrictMode. `Test-RmaPrerequisite`, `Connect-RmaGraph`, `Connect-RmaExchange`,
  `Set-RmaJobState` and `Invoke-RmaQueueLoop` all log before they return, so every
  runbook was affected, not only the health check. Information now goes to the
  information stream. The unit tests had mocked `Write-RmaLog` away wherever a return
  value was checked, which is why none of them saw it; `tests/Unit/Logging.Tests.ps1` now
  runs `Connect-RmaServiceNow` against the real logger.
- `Test-RmaHealth` could not be started: Azure Automation rejects a runbook that declares
  parameter sets (*"Parameter sets in runbooks are not supported in this release"*), and
  2.0.0 gave it three. The Entra ID pair and the Active Directory pair are now ordinary
  optional parameters, and the script body enforces what the sets did: at least one
  whole pair, half a pair fails the job naming the missing half, and `AdSecretName`
  without the AD pair is refused. `tests/Unit/RunbookDefinition.Tests.ps1` fails any
  runbook in `src/runbooks` that declares a parameter set.
- `Test-RmaHealth` could never pass. Under `Set-StrictMode -Version Latest`, reading a
  property through an empty collection throws, and it did so twice: the queue check read
  `.Count` of `Get-RmaPendingJob`'s result, which is nothing at all when the queue is empty
  (the normal state, since nothing queues `Test-RmaHealth` jobs), and the summary read
  `.Check` of the failed checks, which is empty when every check passes. Both are in 1.2.0
  and 2.0.0.
  `tests/Unit/Test-RmaHealth.Tests.ps1` now runs the script against mocks instead of
  reading its metadata, which is how both surfaced.
- A failed `Test-RmaHealth` was close to unreadable in the Automation job pane, which
  hid the one line that mattered. `Format-Table` cut each check's detail at the pane's
  width, so a Key Vault failure stopped at `(HTT.` before its status code. The failed
  summary was logged at Error as well as thrown, so the pane interleaved two error records
  with the table. And the pane prints ANSI escape codes literally, so both were wrapped in
  colour sequences. Each check is now one line with its full detail below it, the summary
  is logged at Information, and every runbook sets `$PSStyle.OutputRendering` to
  `PlainText`, which `tests/Unit/RunbookDefinition.Tests.ps1` requires.
- An array in a log record's `data` changed JSON type with its length. The redactor
  returned arrays unwrapped, so PowerShell unrolled them: an empty array was logged as
  `null` and a one-element array as a bare value. `Test-RmaHealth`'s `checks` was a string
  for a domain with one directory and an array for a domain with both, so a KQL
  `mv-expand` over it gave different results by domain. Arrays are now always logged as
  arrays.
- **Publishing a draft release no longer rebuilds its assets.** Clicking Publish creates the
  tag, the tag push ran the release workflow again, and it packaged the module afresh and
  replaced both the zip and the notes. `Compress-Archive` stores each file's modification
  time, which on a runner is the moment of checkout, so the new zip had a new hash: v2.0.0,
  installed from notes copied off the draft, failed its hash check with nothing installed.
  The first change below prevents it; the second would have made the rebuild harmless;
  the third closes a neighbouring gap:
  - `Get-RmaReleasePlan.ps1` tells published releases, drafts and bare tags apart. A tag
    push for a published release does nothing, and one that meets a draft fails with
    instructions. It also fails when `gh` cannot list releases, rather than reading that
    as "none exist".
  - `New-RmaModulePackage.ps1` writes the zip itself: entries in ordinal order, a fixed
    timestamp, contents only. The same module source gives the same SHA256.
  - Drafts are created with `target_commitish` set to the commit they were built from, so
    Publish tags that commit rather than whatever `main` has moved on to.

### Changed
- The runbooks require `RMA.Runbooks` 2.0.1. Install it on every Hybrid Worker before
  republishing them.

## [2.0.0] - 2026-09-24

### Added
- `docs/AZURE-RESOURCES.md` specifies ServiceNow's own app registration, which the
  application uses to publish runbooks and start jobs: Automation Contributor on the
  Automation Account only, no API permissions, and a credential that expires. The
  runbooks' app registration is now named as such, and the checklist's "no client secret"
  item says which of the two it means.
- `docs/AZURE-RESOURCES.md`, the specification of what to build in Azure: three resource
  groups (`rg-rma-automation-prod`, `rg-rma-shared-prod`, `rg-rma-workloads-prod`), every
  resource in them, the settings each one requires, the app registration's federated
  credential and API permissions, and the order to build them in. Every name ends in its
  environment. `INSTALLATION.md` step 1 now points at it
  instead of carrying its own shorter list, and the examples throughout use its names.

### Changed
- **Breaking: every configuration value is now a runbook parameter**, and the runbooks read
  nothing from ServiceNow but the command queue. The ServiceNow application already holds
  these values when it starts a job, so reading the domain record back at the start of
  every run cost a REST call and a failure point, and needed read access to one more
  table. The ServiceNow application and the workers must move to 2.0.0 together.
  - `Create-EntraUser` takes a new mandatory `TenantId`. `TenantId`, `ApplicationId` and
    `ManagedIdentityClientId` must be GUIDs, checked when the job binds its parameters
    rather than at token exchange.
  - `Test-RmaHealth` replaces `-IncludeActiveDirectory` with three parameter sets, one
    per combination of directories: `TenantId` and `ApplicationId` run the Graph check,
    `DomainController`, `AdUserName` and an optional `AdSecretName` run the AD check, and
    at least one pair is required. A domain with Entra switched off can therefore still be
    health-checked. The AD check now signs in with the AD service account from Key
    Vault instead of reading the RootDSE anonymously, so a wrong username or an expired
    password fails the health check rather than the first real job. The *Key Vault + ServiceNow + domain
    record* check is now *Key Vault + ServiceNow*.
  - `Test-RmaPrerequisite` loses `-DomainId` and `-RequireDomainField`, and its context no
    longer carries `DomainId` or `Domain`.
  - `Connect-RmaGraph` and `Connect-RmaExchange` take a mandatory `-TenantId` instead of
    reading it from the context.
  - `ARCHITECTURE.md` has a new *Runbook parameters* section listing every parameter, the
    ServiceNow domain record field it comes from, and why passwords, and only passwords,
    stay out of them.

### Removed
- `Get-RmaDomainConfig`. Nothing reads the domain record any more.
- Log Analytics, diagnostic settings, action groups and alert rules from the documentation.
  None of them is needed for the runbooks to run, and the ServiceNow application already
  tracks the status of every runbook job and flags the ones that fail.
  `RUNBOOK-OPERATIONS.md` now reads the job output in the Automation Account instead of
  querying Log Analytics, and describes each non-clean outcome by the stop reason or
  message a run logs rather than by an alert name. The checklist loses its Monitoring
  section.

### Fixed
- `docs/DEPLOYMENT.md` said to provision the workers before the runbooks, and why, but not
  what a mismatch looks like or what it costs. Both are now written down: `#Requires` is a
  parse-time directive, so the runbook body never runs, `Invoke-RmaQueueLoop` is never
  reached, no claim is attempted and queue rows stay at `status = 1` — a version mismatch
  postpones work rather than creating any. The error text is included verbatim because it
  says the module is **missing** even when it is installed and only the version differs,
  which sends whoever reads it looking for a failed installation.

## [1.2.0] - 2026-09-22

### Changed
- `Invoke-RmaQueueLoop` polls a batch of rows per request instead of one, and enters the
  batch at a random offset. Polling one row at a time made every worker contend for the
  same head of the queue: one won and the rest lost, every time, so adding workers raised
  the wasted-PATCH rate without raising throughput. Worse, a worker that kept losing the
  head row never reached the rows behind it and stopped with `claim-contention` having
  processed nothing while the queue was full — measured in `Invoke-RmaQueueLoop.Tests.ps1`,
  which runs the same fixture at `-BatchSize 1` (0 jobs done) and `-BatchSize 10` (5).
  New `-BatchSize` parameter, default 20; `Get-RmaPendingJob` already accepted up to 100
  and is unchanged.

- **Behaviour change:** `MaxConsecutiveSkips` now counts consecutive *batches* in which a
  claim was attempted and none was won, not individual lost claims, and its default drops
  from 25 to 5. Under batching the old meaning was actively misleading — losing most of a
  batch and winning the rest is a healthy outcome, and would have exhausted the budget
  within a single poll. The parameter name is unchanged, so no caller breaks; callers that
  pass an explicit value should divide it by roughly their batch size.

  Rows too malformed to claim now back the loop off without counting toward the ceiling,
  so a bad row can no longer be reported as contention. The stop stays bounded by
  `MaxMinutes`, as before.

  `MaxJobs` and `MaxMinutes` are now also checked between rows of a batch, so a large
  `BatchSize` cannot overshoot either cap.

### Added
- The release notes carry a second, clearly separate command for `-PruneUnpinned`.
  Pruning was documented only in `docs/INSTALLATION.md` and appeared in neither
  `docs/DEPLOYMENT.md`'s upgrade steps nor the block people now paste, so on the easiest
  path nothing was ever cleaned up — while the accumulation it prevents is the incident
  this repository was built around. It is kept out of the main block on purpose: it
  uninstalls things, and a destructive step does not belong in a command people run
  without reading.
- `Initialize-RmaWorker.ps1` ships as a release asset beside the module it installs, and
  the release notes carry a generated block that downloads it, checks its SHA256 and runs
  it against the verified package. A worker needs no checkout and no copied files.

  Deliberately not `iex (irm ...)`. `#Requires` is a parse-time directive for script files
  and is ignored when the text runs through `Invoke-Expression` — measured: a script with
  `#Requires -Version 99.0` is refused as a file and runs anyway through `iex` — so
  `-RunAsAdministrator` and `-Version 7.2` would both stop being enforced. Parameters
  cannot be passed that way either: `iex "$text -ModuleSource ..."` runs the body with its
  defaults and reports the error afterwards, having already installed modules. And a
  branch URL is mutable, so two workers provisioned a week apart would get different
  scripts, which is the opposite of what the version pinning here is for.
- `tests/Unit/ReleasePackage.Tests.ps1`, asserting that each published hash matches the
  artefact it describes and that the shipped script is byte-identical to the source. The
  hash in the notes is the only thing between a worker and a substituted payload.
- `build/Get-RmaReleasePlan.ps1` and a second entry point in `release.yml`. A push to
  `main` whose `ModuleVersion` has no release yet now **drafts** one, with the package and
  its SHA256 attached; a pushed `v*` tag still publishes. The last step stays human on
  purpose: a release here is not a marker but the artefact somebody installs on every
  Hybrid Worker by hand, and since `Assert-ModuleVersionBump.ps1` requires a bump on every
  module pull request, publishing automatically would put out one release per pull request
  and let release cadence follow merge tempo rather than whether the fleet is ready. A
  draft holds its `tag_name` without creating the tag, so nothing is public until someone
  publishes it. Covered by `tests/Unit/ReleasePlan.Tests.ps1`.
### Removed
- `scripts/Publish-RmaContent.ps1`. The ServiceNow app pulls the runbooks from this
  repository into the Automation Account, so the script published nothing anybody ran.

  The one safety property it carried — refusing to publish a runbook whose pinned
  `RMA.Runbooks` version disagrees with the module in the repository — is not lost; it
  moved earlier. `tests/Unit/PinnedModuleVersions.Tests.ps1` asserts the same thing in CI
  on every pull request, which matters more now, because the app publishes whatever is on
  `main` and `main` being self-consistent is the last check there is.

  What the script knew about Runtime environments is kept in `docs/INSTALLATION.md`, as a
  requirement on whatever does the importing rather than as a feature of a script: 7.4 and
  7.6 exist only in that experience, `-Type` stops at `PowerShell72`, the API refuses a
  `runtimeEnvironment` on a `PowerShell72` runbook, runbook type is immutable through PUT
  so a migration needs a PATCH first, and importing as a Draft keeps the live version
  serving if the import fails.

### Fixed
- **`docs/INSTALLATION.md` is now scoped to Azure only.** Setting up the ServiceNow
  application has its own guide, maintained outside this repository, and this one was
  duplicating part of it: step 1 had the reader confirm the application version, populate
  the domain record and check the integration account's permissions. That step is removed
  and the remaining nine renumbered.

  The guide now opens with a scope note saying to read the ServiceNow guide first, names
  the three values it produces (domain record sys_id, instance name, integration account
  username) in *Values to record*, and drops the ServiceNow administrator from the roles
  table because none of their work happens here. The two guides are to be merged into one
  end-to-end document once the solution is settled.

  `PRODUCTION-CHECKLIST.md`'s ServiceNow section is now a pointer to that guide and
  verifies nothing itself. The Azure-side consequence is still covered: the
  duplicate-execution test in section 7 proves the job claim works end to end, which is the
  behaviour that depends on the queue columns and on the conditional `PATCH` being atomic,
  so a ServiceNow-side problem still surfaces here rather than in production.
- **The installation guide described a scheduled design that was never how this works.**
  Every job is event-driven: ServiceNow writes a queue row and starts the runbook job that
  drains it. Step 10 had the customer create Azure Automation schedules for each runbook
  plus four offset hourly ones for the watchdog; all of it is removed, and the section now
  explains the event-driven flow and says to delete any schedules found in an existing
  installation, because a schedule competing with the application doubles claim contention
  for no gain.

  The same assumption was load-bearing in five other places and is corrected in each:
  `ARCHITECTURE.md`'s throughput formula (`workers × jobs-per-run ÷ schedule-interval`, of
  which the last term no longer exists), the emergency stop and drain procedure in
  `DEPLOYMENT.md`, the "stop everything" and alert-response guidance in
  `RUNBOOK-OPERATIONS.md`, two checklist items in `PRODUCTION-CHECKLIST.md`, and the
  docstrings of `Invoke-RmaQueueWatchdog.ps1` and `Test-RmaHealth.ps1`.

  The batched poll from the previous entry is unaffected, and matters more under this
  model rather than less: concurrency is now set by request arrival rather than by a worker
  count anyone configures, so overlapping runs are the normal case.
- Step 1 had the customer add `worker_id` and `claimed_at` to the command queue table by
  hand. They ship with the scoped application and arrive when it is updated. What is left
  in step 1 is the configuration only the customer can supply: the domain record and the
  integration account.
- Step 8 was headed *Publish the runbooks* under "Who: Contributor on the Automation
  Account", though its own body already said the application publishes them. The customer's
  only task there is creating the PowerShell 7.6 Runtime environment for the application to
  link them to.
- Step 9 had the customer trigger the health check by hand. The application runs it and
  surfaces the result in ServiceNow. The manual invocation is kept, demoted to what it
  actually is: a diagnostic for when the ServiceNow-side view is the thing that is broken.
- `docs/INSTALLATION.md` specified `claimed_at` as String (64). It must be a Date/Time
  field: `Invoke-RmaQueueWatchdog` queries it with the `RELATIVELT@minute@ago@` operator,
  and a date operator does not behave reliably against a string column. Caught before the
  column was built, which is the only reason it is a documentation fix rather than a
  migration.
- The `worker_id` / `claimed_at` blocker in `docs/PRODUCTION-CHECKLIST.md` and
  `docs/INSTALLATION.md` understated its own effect. It said the duplicate-execution
  protection would not work; in fact **nothing runs at all**. The Table API ignores unknown
  fields silently, so the claim `PATCH` appears to succeed and moves the row to Work in
  Progress, but the read-back finds no `worker_id`, every claim is lost, and rows strand
  with no terminal state. The difference matters: one reads as a missing safety net, the
  other as a full stop that also dirties the queue.
- `docs/ARCHITECTURE.md`'s scaling section implied that adding workers raises throughput
  because the claim makes it safe. The claim makes it *correct*; the batched poll is what
  makes it faster. Both are now stated, with `BatchSize` added as a fourth lever.
- The `job-claim-contention` response in `docs/RUNBOOK-OPERATIONS.md` described only one of
  its three causes. A ServiceNow instance failing every `PATCH` produces an identical
  summary to ordinary contention and is not harmless; the entry now separates them and says
  which log line tells them apart.
- `Initialize-RmaWorker.ps1 -WhatIf` failed on the URL path. The staging directory is
  created with `New-Item`, which honours `-WhatIf`, so it was never created, the download
  had nowhere to land, and the preview died on
  `Could not find a part of the path ...\package.zip`. The scratch operations inside that
  temp directory now run with `-WhatIf:$false`; the state changes `-WhatIf` is actually
  about stay behind `ShouldProcess`. Found by testing the `-WhatIf` advice in the new
  release notes before publishing it.

### Added (continued)
- `tests/Unit/PinnedModuleVersions.Tests.ps1` asserts that every runbook's `RMA.Runbooks`
  `RequiredVersion` matches the manifest. `Assert-ModuleVersionBump.ps1` requires the
  manifest to move but not the three `#Requires` lines that have to move with it, so a
  half-done bump passed CI and was caught only later by `Publish-RmaContent.ps1` — or
  would have produced a drafted release no runbook refers to.

## [1.1.0] - 2026-09-21

First release of the shared module. Everything below shipped in 1.0.0's development and
in the review that followed it; 1.1.0 is the first version a Hybrid Worker installs.

### Added
- `build/Assert-ModuleVersionBump.ps1`, run by CI on every pull request. If anything under
  `src/RMA.Runbooks` changed against the merge base, `ModuleVersion` must be greater.
  CONTRIBUTING.md claimed CI enforced this; the only check was in `release.yml` at tagging
  time, so an unbumped change passed pull-request CI and failed later in front of whoever
  was cutting the release. `Test-ModuleManifestIntegrity.ps1` is in the same new CI job,
  having also been documented as enforced while running only by hand.
- `tests/Unit/Identity.Tests.ps1`. `Get-RmaImdsToken`, `Test-RmaPrerequisite`,
  `Connect-RmaGraph` and `Connect-RmaExchange` were all at 0% line coverage — the identity
  path, which is the constraint the whole design turns on, was the one part with no tests,
  and the coverage floor was met on the back of the queue logic. Covers the `client_id`
  that stops IMDS returning the VM's system-assigned identity, the Automation sandbox
  branch, token cache isolation between tenants, the context contract between
  `Test-RmaPrerequisite` and the two Connect functions, and that Graph is handed a
  `SecureString` rather than a raw token. Line coverage is 92.9%, from 73.2%.
- `-ExpectedSha256` on `scripts/Initialize-RmaWorker.ps1`.
- `-MaxConsecutiveSkips` on `Invoke-RmaQueueLoop`.
- `tests/Unit/RmaRules.Tests.ps1`. The five custom analyzer rules are the gate's teeth and
  had no tests of their own; a rule that quietly matches nothing lets the build go green
  while the defect it exists to stop walks through. The CI test job now installs
  PSScriptAnalyzer so it can run them.
- `RMA.Runbooks` shared module replacing the per-runbook preamble.
- Atomic job claim (`Request-RmaJobClaim`) so a queued job can only be executed once.
- Guaranteed terminal state via `Invoke-RmaQueueLoop`, closing the stranded-job defect.
- Bounded queue loop with iteration and wall-clock limits.
- Structured logging with a correlation id per job.
- CI pipeline: PSScriptAnalyzer with custom rules, Pester and a coverage floor.
- Watchdog runbook that requeues jobs stranded in Work in Progress.
- `tests/Unit/PinnedModuleVersions.Tests.ps1`, asserting that every `RequiredVersion` a
  runbook declares matches what `Initialize-RmaWorker.ps1` installs, that the provisioner
  installs every third-party module the runbooks require, and that the Graph submodules stay
  on one version. The first two lists moved independently during the 7.6 upgrade, which
  would have failed every job at parse time.
- `scripts/Initialize-RmaWorkerHost.ps1`, which installs PowerShell 7.6 and sets the machine
  environment variable the Hybrid Worker extension uses to locate `pwsh.exe`. Without that
  variable a worker registers and reports healthy but starts no PowerShell 7 job, and
  `Initialize-RmaWorker.ps1` cannot set it because it requires PowerShell 7 to run at all.
  Older runtime version names are registered as aliases by default so runbooks can move to
  7.6 one at a time; `-SkipLegacyPaths` turns that off once they all have.

### Changed
- Modules are declared with `#Requires` and pinned versions instead of installed at run time.
- Runbooks are published on **PowerShell 7.6** instead of 7.2. 7.6 is the current PowerShell
  LTS, supported until 14 November 2028; 7.2 is already out of support in PowerShell and
  retires in Azure Automation on 30 September 2026, and 7.4 leaves support on 10 November 2026.
- `Publish-RmaContent.ps1` selects the interpreter through a **Runtime environment** rather
  than the `PowerShell72` runbook type, because 7.4 and 7.6 exist only in that experience:
  `Import-AzAutomationRunbook` stops at `PowerShell72` and the API rejects a
  `runtimeEnvironment` on a `PowerShell72` runbook. The `-RunbookType` parameter is replaced
  by `-RuntimeEnvironmentName` and `-RuntimeVersion`, and the named Runtime environment is
  verified to exist and be the expected version before anything is published. Runbooks
  published earlier as `PowerShell72` are migrated in place, since runbook type is immutable
  through PUT but can be changed by PATCH in the same call that sets the Runtime environment.
- Secrets move from Automation credential assets to Key Vault, read via managed identity.
- Pinned module set moved to `Microsoft.Graph.* 2.39.0` and `ExchangeOnlineManagement 3.10.1`,
  with the matching `#Requires` in the runbooks and the floor in `Set-RmaAppRegistration.ps1`.
  Graph submodules must share a version: they share `Microsoft.Graph.Core` and the
  Authentication module's assemblies, and a mixed set fails as missing cmdlets.
- `Microsoft.Graph.Beta.Users` is no longer installed. Nothing calls a `Get-MgBeta*` cmdlet,
  so no Beta submodule is needed at all; the docs and the production checklist no longer ask
  for one.

### Documentation
- `docs/INSTALLATION.md`: complete first-time setup guide for the customer, with the roles
  required at each step, the values to carry between steps, and a troubleshooting section
  organised by symptom.
- `docs/DEPLOYMENT.md` narrowed to updating an existing installation, so the two documents
  do not drift.
- `docs/INSTALLATION.md` step 4 split into host provisioning and module provisioning, and
  documents Azure Run Command as the way to reach a worker with no public IP. Run Command
  executes as local SYSTEM, the account the jobs use, so it cannot install to the wrong
  profile. Added a troubleshooting entry for a PowerShell 7 job that never starts.

### Fixed
- Responses are read through `Get-RmaProperty` everywhere, not almost everywhere. The
  helper exists because ServiceNow, IMDS and Graph are all shape-variable and an unguarded
  read throws under `Set-StrictMode -Version Latest`, but nine call sites still read
  directly. The worst was `$job.sys_id` in `Invoke-RmaQueueLoop`, outside the try/finally:
  one malformed row threw out of the loop and abandoned every remaining job. A row without
  a `sys_id` is now skipped and logged, and a row without an `input` payload fails that one
  job with a message naming the field.
- Two context shapes travelled through the module under one parameter name and one type,
  so passing the wrong one surfaced as a property-not-found far from the call.
  `Connect-RmaServiceNow` now returns an `Rma.ServiceNowContext` and `Test-RmaPrerequisite`
  an `Rma.Context` that also answers to the former, and each function declares which it
  takes with `[PSTypeName(...)]`. Handing `Connect-RmaGraph` a ServiceNow context now fails
  at parameter binding.
- `CustomRulePath` in `build/PSScriptAnalyzerSettings.psd1` never loaded the custom rules.
  A relative path in a settings file resolves against the current directory, so from
  anywhere but the repository root the run failed outright with "Cannot find path
  .../build/rules", and from the repository root the rules did not load at all — verified
  both ways. Removed; `build/Invoke-Analysis.ps1` passes `-CustomRulePath` explicitly,
  which is the mechanism that works. The `ExcludeRules` comment also described two rules
  other than the two excluded.
- `$env:COMPUTERNAME` is `[Environment]::MachineName`. The former is null off Windows, so
  the worker id in the log and in the claim read-back was `/local` on a Linux runner.
- `Join-Path $modulesRoot "RMA.Runbooks\$version"` had a literal backslash three lines
  below an explicit non-Windows branch. PowerShell normalises it, so this was style rather
  than a break, but the house rule says no literal separators and the file argued both
  ways at once.
- `[CmdletBinding()]` and validated parameters on `Add-Check`, `Invoke-AutomationApi` and
  `Invoke-RmaRequeue`, and `-ErrorAction Stop` on the `Invoke-RestMethod` inside
  `Get-RmaImdsToken`'s try.
- `Get-RmaAccessToken` could hand one tenant a token minted for another. The cache key was
  parameter set, resource and managed identity client id; `ApplicationId` and `TenantId`
  were missing, so two federated calls for the same scope through the same managed
  identity but a different app registration shared one entry. Multi-domain is the normal
  case here, which is what made this reachable.
- `Set-RmaAppRegistration.ps1` could not run with `-WhatIf` on a tenant where the
  application did not exist yet. The create was skipped, `$app` stayed `$null`, and the
  next line threw under `Set-StrictMode -Version Latest` — so the switch was unusable on a
  first run, which is exactly when you want to see what it would do. The reads that need a
  real object id are now skipped under `-WhatIf` and every planned operation is printed.
- OData string literals are escaped. `Set-RmaAppRegistration.ps1` interpolated
  `-DisplayName` and `Create-EntraUser.ps1` the payload's `username` straight into a
  `$filter`; a single quote — legitimate in a name like O'Brien — changed what the filter
  matched, which silently turned the idempotency check into no check. `username` is also
  validated against the local part Entra accepts, so a value carrying spaces or brackets
  is refused before it reaches Graph.
- `Initialize-RmaWorker.ps1` installs an unverified package no longer. `-ExpectedSha256`
  is checked before the archive is expanded; without it the script warns instead of going
  quiet. This is the one point where code from off the machine is written into
  `Program Files` as administrator, and the release already published a SHA256 that
  nothing compared. The release notes now show the verified form.
- `Get-RmaWorkerId` lived in `Public/Request-RmaJobClaim.ps1` and was never listed in
  `FunctionsToExport`, so it looked exported and was unreachable from a runbook. It is in
  `Private/` now. `Test-ModuleManifestIntegrity.ps1` could not see it because it compared
  file names; it now reads functions from the AST and checks `.SYNOPSIS` and
  `[CmdletBinding()]` per function rather than once per file.
- `build/Invoke-Tests.ps1` caps Pester with `-MaximumVersion 5.99.99` and prints the
  version it loaded. `#Requires -Modules @{ ModuleVersion = '5.5.0' }` is a floor, not a
  pin, so a machine with Pester 6 installed ran the suite on a different major version
  than CI's 5.8.0. The house rules said the version was pinned; it was not.
- `Invoke-RmaQueueLoop` polled without bound when it could not claim a job. A lost claim
  leaves the row Pending, so the next poll returns the same job; nothing incremented, so
  `MaxJobs` never applied, the empty-poll exit never triggered, and there was no sleep on
  that path. Measured at 90,637 polls in 60 seconds against a claim that always failed —
  and `Request-RmaJobClaim` returns `$false` precisely when ServiceNow is failing the
  PATCH, so the flood arrived when the instance was already struggling. Lost claims are
  now backed off, and `-MaxConsecutiveSkips` (default 25) stops the loop with
  `StopReason = 'claim-contention'`.
- `Write-RmaLog -Level Debug` discarded every record. It called
  `Write-Verbose $line -Verbose:$false`, which forces the preference off for that call, so
  no Debug record was reachable by any caller under any preference. Among them was
  'Job claim lost to another worker' — the one line that would have made the loop above
  visible in the job log. Debug now goes to the verbose stream and honours the caller.
- `build/Invoke-Analysis.ps1` reported success while Error findings were on screen.
  `-FailOn` took an unvalidated `[string[]]`, so under `pwsh -File` the literal string
  `Error,Warning` bound as one value that matched no severity. Verified against four Error
  findings, which the gate passed. `-FailOn` is now a `ValidateSet`, turning the silent
  pass into a binding failure.
- `RmaAvoidUnredactedObjectLogging` did not cover the variable names this repository uses.
  It matched `$ParameterObject` and `$Payload` from the previous library, but
  `Invoke-RmaQueueLoop` decodes the payload into `$parameters` and hands it to the body as
  `$p` — the name every runbook copies from `Create-EntraUser.ps1`. `Write-Output $p` with
  a password in it passed the gate. The name list now covers `$parameters`, `$p`, `$job`,
  `$response`, `$token` and `$assertion`.
- `Initialize-RmaWorker.ps1` could not run with `-WhatIf`, and silently skipped
  RSAT-AD-PowerShell without it. `ServerManager` has no PowerShell 7 build, so PowerShell 7
  loads it through the Windows PowerShell compatibility shim, which stages a proxy module
  with `Copy-Item`; under `-WhatIf` those copies are simulated, the module never loads, and
  `Get-WindowsFeature` fails. With `-ErrorAction SilentlyContinue` it returned `$null` and
  the script reported the feature already present while installing nothing. It now tests for
  the `ActiveDirectory` module, which is what the runbooks actually require, and verifies the
  module is discoverable after installing the feature.
- `.gitignore` coverage patterns were lowercase and would not have matched `Coverage.xml`
  on a case-sensitive filesystem, so CI on Linux could have committed test output.
- Corrected the scheduling guidance throughout. Azure Automation schedules cannot run more
  often than hourly; a 15 minute cadence needs four offset hourly schedules. The previous
  text asked for an interval the platform does not offer.
- `RMA.Runbooks` is installed on the Hybrid Worker by `Initialize-RmaWorker.ps1`, not
  imported into the Automation Account. An Automation Account module is available to Azure
  sandbox jobs only; a Hybrid Worker resolves modules from its own `PSModulePath`, so the
  earlier approach would have looked correct while every runbook failed at `#Requires`.
- `Publish-RmaContent.ps1` now refuses to publish a runbook whose pinned `RMA.Runbooks`
  version disagrees with the module in the repository.

### Removed
- `MSAL.PS` dependency.
- Runtime `Install-Module` calls.
- Module import into the Automation Account, and the staging storage account that served it.
