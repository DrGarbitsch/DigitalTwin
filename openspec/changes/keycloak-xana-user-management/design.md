# Design: Platform roles and XANA's Keycloak clients for user management

## Context

The Keycloak chart (`helm/charts/keycloak`) creates the realm `iff` through a
`KeycloakRealmImport` (`keycloak-realm.yaml`). The import applies only when the realm is
created; on an installed platform nothing in it is applied again. `gh-1328-kms-deployer`
met the same limit and added `kms-deployer-client-job.yaml`, a post-upgrade hook Job that
creates one client through the admin API with the master realm's initial admin and
leaves an existing client alone. Its Secret (`kms-deployer-secret.yaml`) keeps its
value across upgrades with `lookup`, and the value comes from `helm/common.gotmpl`
(`randAlphaNum 32`).

What the realm has today:

- `Factory-Admin`, `Factory-Writer` and `Factory-Reader` are client roles on `scorpio`;
  `fuseki` has its own `Factory-Admin` and `Factory-Reader`. The import's list of realm
  roles is empty, so the "realm role `Factory-Admin`" in `gh-1328-kms-deployer`'s
  design does not exist; the `kms-deployer` client gets its role only through the
  `factory-admin` client scope's hard-coded role mapper.
- `kms-admin`, which XANA-AI-PDT checks for KMS deploy and undeploy, is not created
  anywhere in the chart.
- `realm_user` holds `scorpio`'s and `fuseki`'s `Factory-Admin` and `realm-management`'s
  `manage-users`.
- XANA's chart already looks for a Secret `keycloak-client-secret-xana` (`CLIENT_SECRET`)
  for `KEYCLOAK_SERVICE_CLIENT_SECRET`, and its README says the platform has no such
  client.

The XANA-AI-PDT changes `operator-sessions` and `tenant-user-management` rely on this
change: the first uses `xana` for automatic diagnostic runs, the second uses
`xana-user-admin` and the roles.

## Goals / Non-Goals

**Goals:**

- Every role an operator is given, or a component checks, exists by default on new and
  existing realms.
- Every platform has one superuser from the start.
- XANA gets two clients, each with the least rights for its task.
- The upgrade of an existing platform adds identity objects and never changes them.
- The realm records security events, ends idle interactive sessions and slows down
  password guessing, with limits each installation may choose; on an upgrade these
  realm settings are set to the configured values (decision 9), the one thing the Job
  changes rather than adds.

**Non-Goals:**

- Several tenants per realm; e-mail invitations; fine-grained admin permissions.
- Changing the `factory-admin` client scope or its mapper.
- Removing `realm_user`'s `manage-users` (it stays; the installer's user is trusted).

## Decisions

### 1. One realm is one tenant

The broker's client sets `ifric_factory_id` and `ifric_company_id` as hard-coded claims
from Helm values, so a realm already is one factory. The superuser manages every human
user of the realm.

Alternatives: groups or Keycloak Organizations per tenant in one realm. That needs
per-user factory claims and group-scoped admin checks, a larger change that nothing
asks for yet.

### 2. `Tenant-Admin` is a realm role held by `realm_user`

The role is about the realm, not about the broker's data, so it is a realm role and not
a client role on `scorpio`, whose roles the broker reads. It is not composite: a
superuser who should also work with data is given `Factory-Admin` as well, as
`realm_user` has today. Only the installer gives it; XANA never does (its allowlist).

Alternatives: a client role on `scorpio` (mixes identity administration into the
broker's client); a composite including `Factory-Admin` (couples administering users
with changing data, which an auditor-style superuser should not need).

### 3. `kms-admin` is a realm role

XANA's `KMS_ADMIN_ROLE` defaults to `kms-admin` and is checked among realm and `scorpio`
client roles. A realm role keeps it apart from the broker's data roles. XANA's GUI
calls it "KMS deployer"; the Keycloak name stays `kms-admin` so that no XANA setting and
no role given by hand on an existing platform changes. A later rename would change
XANA's default and this contract together.

Alternative: a new name `KMS-deployer`, which breaks every hand-made assignment.

### 4. Two clients for XANA, not one

`xana` reads data for automatic runs and subscribes to it for live updates and machine
events (`scorpio` `Factory-Reader` and `Subscriber`, given to the service account
directly, and without the `factory-admin` client scope, whose mapper would give it
`Factory-Admin`; decision 7). `xana-user-admin` manages users with
`view-users`, `query-users`, `manage-users`, `view-clients` (to find the role ids of
`scorpio` and `fuseki`) and `view-realm` (realm roles). The two duties get two secrets,
as `gh-1328-kms-deployer` argued against reusing the `ngsild-updates` secret: a leaked
read secret must not be able to create users, and Keycloak can tell the callers apart.

Keycloak refuses to map a `realm-management` role the caller does not hold, so
`xana-user-admin` cannot give `realm-admin`, `manage-realm` or `manage-clients`. It can
map the five roles it holds (measured on k3d: `manage-users` is accepted), any other
role, and `Tenant-Admin`; XANA's backend refuses all of them (its allowlist), and only
XANA's namespace holds the secret. A leaked secret therefore lets an attacker create a
lasting user administrator, but no realm administrator.

Alternatives: one `xana` client with both duties (one secret fewer, mixed duties); the
superuser's own token against the admin API with `Tenant-Admin` as a composite of the
`realm-management` roles (no standing secret and Keycloak's admin events show the real
person, but any superuser could then bypass XANA's allowlist in Keycloak's console).

### 5. The import for new realms, one idempotent Job for existing ones

New realms get everything from the realm import: the two realm roles, the clients, their
service-account users with their roles (as `service-account-fuseki` is declared today),
and `Tenant-Admin` in `realm_user`'s realm roles.

Existing realms get one post-upgrade hook Job, `keycloak-xana-identity`, written like
`keycloak-kms-deployer-client`: wait for Keycloak, take a master-realm admin token,
then for each item read the live realm through the admin API (never the rendered
`KeycloakRealmImport`, which can differ from a realm it did not create) and add only
what is missing: the realm roles `kms-admin` and
`Tenant-Admin`; `Factory-Admin` and `Factory-Reader` on `scorpio` and `fuseki`;
`Subscriber` on `scorpio`;
`Tenant-Admin` for `realm_user` (if the user exists); each client (with its secret from
its Secret) and its service account's role mappings; `xana`'s audience mapper for
`mqtt-broker` (decision 8). An existing client keeps its
settings and secret, but its service account is given the roles it lacks, so that a run
that stopped after creating a client completes it on the retry. Adding a role mapping
the user holds already changes nothing, so the Job may run on every upgrade. The Job
uses `kcadm.sh` from the platform's own Keycloak image, which has no `jq`; the
`curl` image of the KMS deployer's Job would need JSON parsing in shell for this many
lookups.

The realm's security settings (decisions 10 to 12) are the exception to "only adds":
they are realm settings, not objects, and the Job sets them to the configured values on
every run (decision 9).

Alternatives: one Job per item (more hooks and more waiting); changing the realm import
to be applied on every upgrade (the operator cannot, and it would overwrite hand-made
changes); a Keycloak config tool (new dependency).

### 6. Secrets like the KMS deployer's

`keycloak-client-secret-xana` and `keycloak-client-secret-xana-user-admin`, keys
`CLIENT_ID` and `CLIENT_SECRET`, from `xanaClientSecret` and `xanaUserAdminClientSecret`
in `helm/common.gotmpl` (`randAlphaNum 32`), kept with `lookup` across upgrades and
labelled for backup. The client names are values (`keycloak.xana.client`,
`keycloak.xanaUserAdmin.client`) with the defaults above.

### 7. `xana` subscribes as `Subscriber`, not as `Factory-Admin`

XANA's live updates and machine events (XANA-AI-PDT change `operator-sessions`) run on
the `xana` client and create, renew and delete NGSI-LD subscriptions (CIM 009 clauses
5.8, 6.10 and 6.11). The broker fork allows creating, updating and deleting a
subscription only to `Factory-Admin` and `Subscriber`, and listing subscriptions to
`Factory-Admin` and `Factory-Reader`. Measured on k3d with a `xana` token that held only
`Factory-Reader`: reading entities and listing subscriptions answered `200`, creating a
subscription `403`, so neither feature could start.

`xana` therefore holds `scorpio`'s `Subscriber` next to `Factory-Reader`. The chart
creates `Subscriber` on `scorpio` (it is not in the import today) on new and existing
realms, and the Job gives it to `xana`'s service account also when the client exists,
so that a platform installed with the earlier `xana` is completed on its next upgrade.

Alternatives:

- `Factory-Admin` for `xana`: it would subscribe, but also create, change and delete
  entities; a leaked read secret would become a write secret. Rejected for least
  privilege.
- Letting `Factory-Reader` subscribe (a broker patch): a subscription makes the broker
  send the factory's data to any endpoint the subscriber names, which is more than
  reading it, and the broker keeps no owner of a subscription, so whoever may update or
  delete subscriptions may do so with anyone's. Every reader would get both rights.
  Keeping them in a role of their own leaves `Factory-Reader` users unable to subscribe.

`Subscriber` is a platform role rule, as `Factory-Admin` and `Factory-Reader` are, not
NGSI-LD; `contracts/context-broker` states it and stops listing `Subscriber` among the
roles the platform does not rely on.

### 8. `xana`'s tokens carry the audience `mqtt-broker`

XANA's live updates also connect to the platform's MQTT broker (EMQX) with a `xana`
token as the password (username `xana-explorer`). EMQX asks the MQTT bridge's auth
service (`KafkaBridge/lib/authService/authenticate.js`), whose Keycloak adapter is
configured for the client `mqtt-broker` with `verify-token-audience: true`: a token
whose `aud` does not contain `mqtt-broker` is refused ("Token decoding error").
Measured on k3d: a `xana` token has `aud` `["scorpio","account"]` and is refused; an
operator's token of the `scorpio` client has `["mqtt-broker","account"]`, because
`scorpio` has the protocol mapper `mqtt-broker-audience` (`oidc-audience-mapper`,
included client audience `mqtt-broker`, in the access token only).

`xana` gets the same mapper, in the realm import, and the Job adds it to an existing
`xana` that has no mapper of that name; it touches no other setting of the client. The
audience gives no new rights: the bridge treats a token with `scorpio`'s
`Factory-Reader` as a factory user and grants it its existing `_factory_reader` ACL,
the one an operator with `Factory-Reader` already gets through `scorpio`: subscribing
to the SparkplugB topics of its realm; a publish there is dropped.

Alternatives:

- Turning off `verify-token-audience` in the bridge: every token of the realm, for any
  client, would be accepted by the MQTT broker. Rejected.
- Adding the audience through a client scope given to `xana`: one more object to create
  and check on existing realms, for one client; the mapper on the client is what
  `scorpio` does.

### 9. The realm's security settings are values, set on every upgrade

The events, session limits and brute-force settings of decisions 10 to 12 are Helm
values under `keycloak.realmSecurity` (`events`, `sessions`, `bruteForce`) in
`helm/values.yaml.gotmpl`, each read with `.StateValues | get` and a default, as the
Flink settings are, so that an installation overrides one without repeating the others.
The realm import renders them for a new realm. For an existing realm, the Job
`keycloak-xana-identity` sets them with `kcadm.sh update realms/<realm>` (brute force
and sessions) and `kcadm.sh update events/config` (events): `kcadm.sh update` reads the
live representation, changes the named fields and writes it back, so the realm's other
settings and its event listeners (`jboss-logging`) stay as they are. Setting a value
that is already set changes nothing, so the Job stays idempotent. The Job logs the
values it set; none of them is secret.

Unlike the roles and clients, these settings are *set*, also when an administrator
changed them by hand: the installation's values are where they are chosen, and a realm
that kept the 10-year sessions of earlier charts would otherwise never get the limits.
An administrator who wants other limits sets the values, not the admin console;
`helm/README.md` says so.

Alternatives: only adding the settings where they are at Keycloak's defaults (cannot
tell a default from a choice: the old chart's 10-year sessions are an explicit value);
a separate Job (one more wait for Keycloak and one more master-admin token for three
`kcadm` calls).

### 10. Security events: sign-ins and changes, not every refresh

User events are on (`eventsEnabled`), kept 30 days (`eventsExpiration` 2592000), with
the Keycloak 25 types `LOGIN`, `LOGIN_ERROR`, `LOGOUT`, `LOGOUT_ERROR`,
`CODE_TO_TOKEN_ERROR`, `REFRESH_TOKEN_ERROR`, `CLIENT_LOGIN_ERROR`, `UPDATE_PASSWORD`,
`UPDATE_PASSWORD_ERROR`, `RESET_PASSWORD`, `RESET_PASSWORD_ERROR`,
`SEND_RESET_PASSWORD`, `UPDATE_EMAIL`, `UPDATE_PROFILE`, `UPDATE_TOTP`, `REMOVE_TOTP`,
`EXECUTE_ACTIONS`, `IMPERSONATE` and `DELETE_ACCOUNT`. Keycloak 25 has no
`UPDATE_CREDENTIAL` or `REMOVE_CREDENTIAL` (read from the `EventType` enum of the
platform's Keycloak 25.0.0 image); naming an unknown type would fail the import.
Successful `REFRESH_TOKEN`, `CODE_TO_TOKEN` and `CLIENT_LOGIN` are left out: every
device refreshes its token every few minutes and every service account signs in as
often, which would fill the event table with routine traffic; their failures are in.

Administration events are on (`adminEventsEnabled`) and their details off
(`adminEventsDetailsEnabled` false): with details, Keycloak stores the request's
representation, which for a password reset through the admin API is the new password.
The event still names the operation, the resource path and the administrator.

Events are stored in Keycloak's database (the `jpa` event store), next to the existing
`jboss-logging` listener, which keeps logging them.

Alternatives: every event type (the refresh traffic above); no expiration (the table
grows without bound); admin event details on (passwords in the database).

### 11. Interactive sessions end; offline sessions and service accounts do not

`ssoSessionIdleTimeout` becomes 8 hours (28800) and `ssoSessionMaxLifespan` 24 hours
(86400), instead of 10 years (315360000). Remember-me stays off (`rememberMe` false);
its timeouts (`ssoSessionIdleTimeoutRememberMe`, `ssoSessionMaxLifespanRememberMe`)
stay 0. Offline sessions are unchanged: `offlineSessionIdleTimeout` 30 days, no
maximum (`offlineSessionMaxLifespanEnabled` false).

Which tokens are offline tokens (verified in the code, not on a cluster):

- Keycloak 25 makes a refresh token an offline token when the client session's scopes
  contain the client scope `offline_access`, and those scopes include the client's
  default scopes, not only the requested `scope` parameter
  (`TokenManager.AccessTokenResponseBuilder.generateRefreshToken`, read from the
  image's `keycloak-services-25.0.0.jar`). The user must hold the realm role
  `offline_access`, which `defaultRoles` gives every user.
- Devices: `NgsildAgent/util/get-onboarding-token.sh` signs in once with a user's
  password (password grant, client `device`); `util/activate.sh` exchanges that
  refresh token for the device token (refresh grant with `orig_token` and the device
  headers), and `lib/CloudProxy.js` refreshes it with `grant_type=refresh_token` from
  then on, never with the password again. The client `device` has `offline_access` among
  its default scopes, so these refresh tokens are offline tokens: the SSO session
  limits do not end a device's session, `offlineSessionIdleTimeout` does, after 30
  days without a refresh, as before.
- `scorpio` and `alerta-ui` take their default scopes from
  `keycloak.alerta.defaultClientScopes`, which contains `offline_access`, and so do
  `ngsild-updates`, `fuseki`, `mqtt-broker` and `fusion-backend` in the import. A
  refresh token from a password or code grant on these clients is an offline token too.
- Service accounts (client credentials: `ngsild-updates` in the KafkaBridge,
  `kms-deployer`, `xana`, `xana-user-admin`, `fuseki`'s) get no refresh token
  (Keycloak's default for client credentials) and fetch a new token each time; an SSO
  session limit does not apply to them.
- No platform component uses a password grant with a refresh: the KafkaBridge
  (`ngsildUpdates.js`) and the KMS deployer (`broker.py`) use client credentials;
  `keycloak-scorpio-mappers-job.yaml`, `kms-deployer-client-job.yaml` and
  `keycloak-xana-identity` use a password grant of the master realm's admin, whose
  realm this change does not touch, and no refresh; the shacl2flink tools
  `ttl_test.py` and `loadgen.py` repeat the password grant of `realm_user` before
  each token expires, without a refresh.

What the limits therefore end: sessions bound to Keycloak's browser sign-in cookie
(the account console and the admin console for users of `iff`, Alerta's OIDC sign-in,
and XANA's operators when XANA signs them in through Keycloak's login page), and
refresh tokens of clients without `offline_access` among their default scopes (for
example `account-console`). Alerta issues its own token after the OIDC sign-in
(`AUTH_PROVIDER` `openid`) with its own lifetime, which the chart does not set; a
signed-in Alerta user is asked for the password again at the next Alerta sign-in after
the Keycloak session ended. Whether XANA's operator sessions hold an offline refresh
token depends on the client and scopes XANA uses; the XANA-AI-PDT change
`operator-sessions` has to state which, since with an offline token they are not ended
after 8 hours.

Alternatives: shorter limits (operators of a shift would sign in more than once a
shift); keeping 10 years (a stolen browser session never expires); remember-me (a
second, longer session class to explain and to limit).

### 12. Brute-force protection with temporary lockouts only

`bruteForceProtected` true, `permanentLockout` false, `failureFactor` 10,
`waitIncrementSeconds` 60, `maxFailureWaitSeconds` 900, `maxDeltaTimeSeconds` 43200,
`quickLoginCheckMilliSeconds` 1000 and `minimumQuickLoginWaitSeconds` 60 (Keycloak's
defaults for the last two). After 10 failures within 12 hours, Keycloak refuses every
sign-in of the user, also with the right password, for 60 seconds, longer with further
failures, up to 15 minutes; two failures less than a second apart lock it for 60
seconds. A permanent lockout would disable the user until an administrator acts.

The trade-off is a denial of service: anyone who knows a username can keep that user
locked out for up to `maxFailureWaitSeconds` at a time, by sending wrong passwords to
the token endpoint of a client with direct access grants (`scorpio`, `device`). The
lockout stays temporary so that such an attack ends by itself, and a short maximum wait
keeps it short; the alternative, no protection, lets anyone guess passwords at the
speed of the token endpoint.

Accounts that sign in with a password in the realm `iff`, and could be locked by
repeated wrong passwords:

- the users whose passwords devices are onboarded with (`get-onboarding-token.sh`,
  one password grant per onboarding, run by a person). After onboarding a device uses
  only its refresh token; a failed refresh is no failed sign-in and counts nothing.
  The agent never retries the password by itself, so a misconfigured device does not
  lock its user; a script that onboards in a loop with a wrong password would;
- `realm_user`, the installer's user, which the end-to-end tests, the shacl2flink tools
  and many manual steps use with the password from its Secret;
- operators and users created in XANA or by hand, signing in through Keycloak's login
  page or a password grant on `scorpio`.

The service accounts sign in with client secrets; Keycloak's brute-force detection is
per user and counts no failed client authentication. The master realm's `admin`, which
the chart's Jobs use, is in the master realm, whose settings this change leaves as they
are.

No end-to-end test signs in with wrong passwords against a shared user: the login-theme
test gives its own test user's old password once, after changing it; every other
password grant uses the password from a Secret. The new tests lock only their own
dedicated user and clear its lockout and delete it afterwards.

An administrator ends a lockout in the admin console (*Users* → the user → the
*temporarily locked* switch off) or through the admin API:
`DELETE /admin/realms/iff/attack-detection/brute-force/users/{id}` for one user,
`DELETE /admin/realms/iff/attack-detection/brute-force/users` for all.
`helm/README.md` documents both.

Alternatives: permanent lockout (an attacker disables any user for good);
a lower failure factor (more accidental lockouts of devices' onboarding users);
no protection.

## Architectural implications

- `contracts/platform-identity` becomes the place that names the realm's roles and the
  clients other components rely on. XANA-AI-PDT reads the role and Secret names from it.
- The platform relies on the broker's role `Subscriber` (`contracts/context-broker`); a
  broker update may no longer change what it allows.
- The Job `keycloak-xana-identity` now also sets realm settings, so its rule is "adds
  identity objects, sets the security settings" (decision 9).
- The realm gains a standing secret that can manage users. It is as powerful as
  `realm_user`'s `manage-users`, limited to non-admin roles by Keycloak and to XANA's
  allowlist by XANA.
- `gh-1328-kms-deployer`'s design names a realm role `Factory-Admin` that the chart
  does not create; this change does not alter that, and states it here.

## Risks / Trade-offs

- [Users are signed out after 8 hours idle or 24 hours] → operators sign in again at
  Keycloak's login page; devices and service accounts are not affected (decision 11).
  The proposal and the upgrade notes in `helm/README.md` name it.
- [Anyone can lock a known user for up to 15 minutes] → temporary only, documented with
  how to unlock (decision 12).
- [An administrator's hand-made realm setting is overwritten on upgrade] → only the
  settings of decisions 10 to 12, documented; the values are the place to change them.

- [The Job runs with the master realm's initial admin] → as the existing KMS deployer
  Job; the Job reads it from `keycloak-initial-admin` and prints no secret.
- [A hand-made client named `xana` with other settings] → left as it is (spec); the
  Job logs that it exists, and XANA's health shows what fails.
- [`realm_user` was renamed or removed on a platform] → the Job skips the assignment
  and logs it; the documentation says how to give `Tenant-Admin` by hand.
- [The Job adds the mapper to a hand-made `xana`] → the one addition it makes to an
  existing client; it only widens the token's audience to the MQTT broker, which then
  grants what the client's roles allow.
- [The secret of `xana` leaks] → an attacker reads the factory's data, also from the
  MQTT broker's SparkplugB topics, and can create,
  change or delete any subscription, sending the data to an endpoint of their choice or
  stopping XANA's and other components' notifications; no entity can be changed.
- [The secret of `xana-user-admin` leaks] → an attacker can create users with any
  non-admin role. Only XANA's namespace gets a copy. Rotating it means regenerating the
  client's secret in Keycloak, writing it to the Secret and redeploying XANA, as
  documented in `helm/README.md`.
