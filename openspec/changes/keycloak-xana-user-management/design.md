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
- The upgrade of an existing platform adds and never changes.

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

## Architectural implications

- `contracts/platform-identity` becomes the place that names the realm's roles and the
  clients other components rely on. XANA-AI-PDT reads the role and Secret names from it.
- The platform relies on the broker's role `Subscriber` (`contracts/context-broker`); a
  broker update may no longer change what it allows.
- The realm gains a standing secret that can manage users. It is as powerful as
  `realm_user`'s `manage-users`, limited to non-admin roles by Keycloak and to XANA's
  allowlist by XANA.
- `gh-1328-kms-deployer`'s design names a realm role `Factory-Admin` that the chart
  does not create; this change does not alter that, and states it here.

## Risks / Trade-offs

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
