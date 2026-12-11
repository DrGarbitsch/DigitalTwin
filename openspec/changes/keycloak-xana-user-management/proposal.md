# Proposal: Platform roles and XANA's Keycloak clients for user management

Issue: (to be opened upstream; the change ID becomes `gh-<issue>-keycloak-xana-user-management`)

## Why

Users of a platform are created by hand in Keycloak today, and XANA-AI-PDT is to let a
tenant superuser create users and give them roles in its GUI. For that the platform's
realm must carry every role XANA assigns or checks, and XANA needs two Keycloak clients
the platform does not have: one to read live data for its automatic diagnostic runs, and
one to manage the realm's users. Once XANA creates users, the realm also has to notice
and slow down password guessing and record who signed in and who changed what: today it
records no events, has no brute-force protection, and keeps a sign-in session for 10
years. The role `kms-admin`, which XANA's KMS deploy already
checks, is not created by the chart at all, so on every platform it has been added by
hand or is missing.

## What Changes

- The Keycloak chart creates the roles a platform's operators get, by default, on a new
  realm (realm import) and on an existing one (post-upgrade Job):
  - `Factory-Admin` and `Factory-Reader`, client roles on `scorpio` and on `fuseki`
    (they exist in the import today; the Job adds them where they are missing);
  - `kms-admin`, a realm role (new): may deploy and undeploy KMS packages in XANA;
  - `Tenant-Admin`, a realm role (new): the tenant's superuser, who manages the realm's
    users in XANA. It grants no data rights by itself;
  - `Subscriber`, a client role on `scorpio` (new): may create, update and delete the
    broker's subscriptions, which the broker allows only to `Factory-Admin` and
    `Subscriber`. It grants no entity writes.
- The installer's user `realm_user` holds `Tenant-Admin`, so every platform starts with
  one superuser.
- New confidential client `xana` with a service account that holds `scorpio`'s
  `Factory-Reader` and `Subscriber` directly (not through the `factory-admin` client
  scope): it reads live data and subscribes to it for XANA's live updates and machine
  events, and changes no entity. Its tokens carry the audience `mqtt-broker`, as the
  `scorpio` client's do, so that the platform's MQTT broker accepts them for XANA's live
  updates. Its Secret is
  `keycloak-client-secret-xana` (`CLIENT_ID`, `CLIENT_SECRET`), the name XANA's chart
  already looks for.
- New confidential client `xana-user-admin` with a service account that holds only the
  `realm-management` roles `view-users`, `query-users`, `manage-users`, `view-clients`
  and `view-realm`, never `realm-admin`. Its Secret is
  `keycloak-client-secret-xana-user-admin` (`CLIENT_ID`, `CLIENT_SECRET`).
- On a platform whose realm exists, a post-upgrade Job adds what is missing (roles,
  `realm_user`'s `Tenant-Admin`, the two clients, their service-account roles and
  `xana`'s audience mapper for `mqtt-broker`) through
  the admin API, and changes or removes nothing that exists, except the realm's
  security settings, which it sets to the configured values.
- The realm's security settings, each a Helm value under `keycloak.realmSecurity`, on
  a new realm (realm import) and on an existing one (the same post-upgrade Job, which
  sets them to the configured values):
  - events: sign-ins, sign-outs, failed sign-ins, failed token exchanges and refreshes,
    failed client authentications and changes of password, e-mail, profile and second
    factor are recorded and kept 30 days; administration events are recorded without
    their request bodies, which could hold passwords;
  - sessions: an interactive sign-in session ends after 8 hours without use and after
    24 hours at most (it was 10 years); remember-me stays off; offline sessions keep 30
    days without use;
  - brute-force protection: after 10 failed sign-ins a user is locked for 60 seconds,
    longer with further failures, up to 15 minutes; never permanently.
- `helm/README.md` documents the roles, what each allows, how the first superuser
  exists, and how to give the roles: in XANA's user management, or by hand in Keycloak.

## Capabilities

### New Capabilities

- `contracts/platform-identity`: the roles of the platform's realm that other
  components check, who holds them from the start, and the Keycloak clients the
  platform provides to XANA, with their rights and Secrets, on new and on existing
  realms.

- `helm/keycloak-realm-security`: the security settings of the realm `iff` (events,
  session limits, brute-force protection), their defaults as Helm values, on new and
  on existing realms.

### Modified Capabilities

- `contracts/context-broker`: the platform now relies on the broker's role
  `Subscriber`, which a token needs, next to `Factory-Reader`, to manage subscriptions
  without entity writes. The role leaves the list of what the platform does not rely on,
  and a requirement states what it allows and what it refuses.

## Out of Scope

- The master realm's settings, a password policy, second factors, and sending
  Keycloak's events to a system outside Keycloak.
- XANA's side: per-operator sessions, the user management API and page, and the audit
  record. They are the XANA-AI-PDT changes `operator-sessions` and
  `tenant-user-management`.
- Several tenants in one realm (groups, organisations): one realm is one tenant.
- E-mail invitations: the platform has no SMTP; XANA gives temporary passwords.
- `Factory-Writer`: kept as it is, not assigned by XANA, since neither the broker nor
  XANA checks it.
- The `factory-admin` client scope and its role mapper (`scorpio.Factory-Admin`), which
  `ngsild-updates` and `kms-deployer` use, are left as they are. The new `xana` client
  does not use that scope, since it must not get `Factory-Admin`.
- Fine-grained admin permissions in Keycloak: XANA enforces which roles may be given.

## Impact

- Measured on k3d: a `xana` token with only `Factory-Reader` reads entities and lists
  subscriptions (`200`) but is refused a subscription create (`403`), so XANA's live
  updates and machine events, which run on `xana`, cannot start.
- Measured on k3d: XANA connects to the MQTT broker with a `xana` token (username
  `xana-explorer`), and the MQTT bridge, which checks the audience `mqtt-broker`
  (`verify-token-audience`), refuses it with "Token decoding error": the token's `aud`
  is `["scorpio","account"]`, while an operator's token of the `scorpio` client carries
  `mqtt-broker` through the client's audience mapper.
- Sessions: users who sign in through Keycloak's login page (the account and admin
  consoles, Alerta's sign-in, XANA's operators if XANA uses that login) must sign in
  again after 8 hours without use and after 24 hours. Alerta keeps its own token after
  the sign-in, so a signed-in Alerta user is asked again only at the next sign-in.
  Not affected: devices, whose refresh tokens are offline tokens (the client `device`
  has the default scope `offline_access`; NgsildAgent refreshes and never repeats the
  password), refresh tokens of other clients with `offline_access` among their default
  scopes (`scorpio`, `alerta-ui`), and service accounts (client credentials:
  `ngsild-updates`, `kms-deployer`, `xana`, `xana-user-admin`, `fuseki`), which get no
  refresh token. No platform component uses a password grant with a refresh.
- Brute force: anyone who knows a username can lock that user for up to 15 minutes with
  wrong passwords. Accounts that sign in with a password: the users devices are
  onboarded with (one password grant per onboarding, by a person), `realm_user` (used by
  the end-to-end tests and tools with the password from its Secret) and operators. An
  administrator unlocks a user in the admin console or through the admin API, as
  `helm/README.md` documents.
- Upgrade: the Job sets the events, session and brute-force settings of an existing
  realm to the configured values, also when they were changed by hand.
- Components: `helm/charts/keycloak` (realm import, Secrets, a post-upgrade Job),
  `helm/common.gotmpl` and `helm/values.yaml.gotmpl` (two client secrets and the client
  names), `helm/README.md`, the chart's unit tests (`test/bats-unit`), the Keycloak
  end-to-end tests (`test/bats/test-keycloak`) and the context broker's contract test
  (`test/context-broker`).
- Contract between components: yes. `contracts/platform-identity` is what XANA-AI-PDT
  relies on: the role names, the client names and the Secret names and keys.
  `contracts/context-broker` gains the role `Subscriber`, which the broker fork
  already checks; the context broker's contract test checks it.
- Security: a new standing secret that can manage the realm's users. It sits in a
  Secret of the platform namespace and is copied only into XANA's namespace by XANA's
  chart; the service account cannot grant `realm-admin` or any other admin role it
  does not hold, because Keycloak refuses that; it could grant its own five, which XANA
  refuses.
- No change for running clients: existing clients, roles and users are left as they are.
  The realm's security settings change as described above.
