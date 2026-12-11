# Tasks

## 1. Tests first

- [x] 1.1 Add chart unit tests (`test/bats-unit/keycloak-xana-identity.bats`) that render the Keycloak release and check: the realm import has the realm roles `kms-admin` and `Tenant-Admin`, `realm_user` holds `Tenant-Admin`, the clients `xana` and `xana-user-admin` are confidential with only the service-account flow, and their service-account users hold exactly the roles of the spec. Verified: the tests fail on the current chart.
- [x] 1.2 Add chart unit tests for the two Secrets (`apiVersion`, keys `CLIENT_ID` and `CLIENT_SECRET`, backup label) and for the post-upgrade Job (hook annotations, the Secrets and `keycloak-initial-admin` as its only credentials, no `set -x`, no secret echoed). Verified: the tests fail on the current chart.
- [x] 1.3 Add Keycloak end-to-end tests (`test/bats/test-keycloak/test-keycloak-xana-identity.bats`) for every scenario of `contracts/platform-identity`: roles present; `realm_user` token carries `Tenant-Admin`; `xana` reads an entity and may not change one and has no password grant; `xana-user-admin` creates a user with `Factory-Reader` whose token carries it, is refused `realm-admin`, `manage-realm` and `manage-clients` mappings, client and realm-role creation, and broker reads; a user with only `Tenant-Admin` is refused by the broker. Verified: they run in the K8s e2e shard that runs `test-keycloak` and fail before the chart change.
- [x] 1.4 Add an end-to-end test of the upgrade path: delete both clients, the two realm roles and `realm_user`'s `Tenant-Admin` from a running realm, run the post-upgrade Job twice, and check that everything is back, unchanged on the second run, and that a hand-set description of `kms-admin` survives. Verified: it passes after the chart change.

## 2. Chart

- [x] 2.1 Add `xanaClientSecret` and `xanaUserAdminClientSecret` to `helm/common.gotmpl` and the values `keycloak.xana` and `keycloak.xanaUserAdmin` (client, clientSecret, realm) to `helm/values.yaml.gotmpl`. Verified: `helmfile template` renders both.
- [x] 2.2 Add the Secrets `keycloak-client-secret-xana` and `keycloak-client-secret-xana-user-admin`, kept with `lookup`, like `kms-deployer-secret.yaml`. Verified: tests 1.2.
- [ ] 2.3 Extend the realm import: realm roles `kms-admin` and `Tenant-Admin`, `Tenant-Admin` for `realm_user`, the two clients and their service-account users with their role mappings. Verified: tests 1.1 and 1.3 on a fresh install.
- [x] 2.4 Add the post-upgrade hook Job `keycloak-xana-identity` that adds only what is missing, as design decision 5 lists, and logs each item as added, present or skipped. Verified: tests 1.2 and 1.4.

## 3. Documentation

- [ ] 3.1 In `helm/README.md`, extend "Accessing Keycloak and Scorpio" with the roles table (where each role lives, what it allows), the first superuser `realm_user` and where its password is, giving roles in XANA's user management, giving them by hand in Keycloak's admin console (both `scorpio` and `fuseki` for the factory roles), the two XANA clients and their Secrets, and rotating a client secret. Verified: a reviewer follows the manual steps on a local cluster and the new user reads an entity (scenario "Following the documentation by hand").
- [x] 3.2 Note in the `gh-1328-kms-deployer` context of `helm/README.md` that `kms-admin` is now created by the chart. Verified: the README names no manual step for creating `kms-admin`.

## 4. Verification

- [x] 4.1 Run the chart unit tests and linting (`bats test/bats-unit`, `test/bats/linting.bats`). Verified: all pass.
- [x] 4.2 Locally on k3d, only with Marcel's OK, a baseline before and a restore after: upgrade the Keycloak release on the running platform and run the e2e tests of 1.3 and 1.4; check that `xana-role-admin`, `xana-role-reader` and the existing clients are unchanged. Verified: tests pass, the existing users' roles match the baseline.
- [ ] 4.3 Check every scenario of the delta spec against the result and record the outcome per scenario. Verified: a list with one passing check per scenario.

## 5. Subscriber for xana (found on k3d: xana's subscription create answered 403)

- [x] 5.1 Extend the chart unit tests: `scorpio` has the client role `Subscriber` with a description, `xana`'s service account holds exactly `scorpio` `Factory-Reader` and `Subscriber`, and the Job's script creates `Subscriber` on `scorpio` and maps it to `xana`'s service account. Verified: the tests fail on the chart before 5.3.
- [x] 5.2 Extend the Keycloak end-to-end tests: `scorpio` has `Subscriber`; a `xana` token carries `Factory-Reader` and `Subscriber` and not `Factory-Admin`; `xana` creates and deletes a subscription (`201`, `204`); `xana`'s attribute change is refused with `403`; a user with only `Factory-Reader` is refused a subscription create with `403`. Extend the upgrade test: the Job adds `Subscriber` when it is missing, and gives it to an existing `xana` that holds only `Factory-Reader`. Verified: they run in the K8s e2e shard that runs `test-keycloak`.
- [x] 5.3 Add the client role `Subscriber` to `scorpio` in the realm import and give it to `xana`'s service account; in the Job `keycloak-xana-identity`, create `Subscriber` on `scorpio` if missing and map it to `xana`'s service account, also when the client exists. Verified: tests 5.1 and 5.2.
- [x] 5.4 In `helm/README.md`, add `Subscriber` to the roles table and give `xana` `Factory-Reader` and `Subscriber` in the table of XANA's clients. Verified: scenario "The documentation names every role".
- [x] 5.5 Add the scenarios of *Subscriber manages subscriptions* to the context broker's contract test (`test/context-broker/contract.js`): a token with `Factory-Reader` and `Subscriber` creates and deletes a subscription and is refused an entity create with `403`; a `Factory-Reader` token is refused a subscription create with `403`. Verified: `node --check`; the caller runs `test/context-broker/run.sh`.

## 6. MQTT audience for xana (found on k3d: the MQTT bridge refused the xana token, "Token decoding error")

- [x] 6.1 Extend the chart unit tests: `xana` in the realm import has the protocol mapper `mqtt-broker-audience` (`oidc-audience-mapper`, included client audience `mqtt-broker`, access token yes, ID token no), like `scorpio`'s; the Job's script adds that mapper to an existing `xana` that has none of that name. Verified: the tests fail on the chart before 6.3.
- [x] 6.2 Extend the Keycloak end-to-end tests: a `xana` token's `aud` contains `mqtt-broker`. Extend the upgrade test: delete `xana`'s mapper, run the Job, the mapper is back and the state is otherwise unchanged. Verified: they run in the K8s e2e shard that runs `test-keycloak`.
- [x] 6.3 Add the mapper `mqtt-broker-audience` to `xana` in the realm import; in the Job `keycloak-xana-identity`, add it to an existing `xana` that has no protocol mapper of that name, also on a retry, and change nothing else of the client. Verified: tests 6.1 and 6.2.
- [x] 6.4 In `helm/README.md`, state in the table of XANA's clients that `xana`'s tokens are also for the MQTT broker. Verified: a reviewer finds it next to `xana`'s roles.
- [ ] 6.5 On k3d, only with Marcel's OK: XANA connects to EMQX with a `xana` token (username `xana-explorer`) and subscribes to `spBv1.0/iff/#`; a message published by the bridge's admin on a SparkplugB topic of the realm arrives, and a publish with the `xana` token is dropped (scenarios "The MQTT broker accepts a xana token" and "The xana token publishes no device data"). Verified: the caller records the outcome.

## 7. The realm's security settings (events, sessions, brute force)

- [ ] 7.1 Extend the chart unit tests (`test/bats-unit/keycloak-xana-identity.bats`): the realm import has the default events (types, 30 days, admin events on, details off), sessions (28800, 86400, remember-me off, offline idle 2592000) and brute-force settings (on, temporary, 10, 60, 900, 43200, 1000, 60); a rendering with other `keycloak.realmSecurity` values carries them into the import and the Job; the Job's script sets them with `kcadm.sh update` on `realms/<realm>` and `events/config`. Verified: the tests fail on the chart before 7.3.
- [ ] 7.2 Extend the Keycloak end-to-end tests (broker shard, `test/bats/test-keycloak`): the realm has the configured settings; a failed sign-in of a dedicated user is a `LOGIN_ERROR` event; an admin password reset is an admin event without a representation; too many wrong passwords lock a dedicated user, the right password fails until the lockout is cleared through the admin API; a session of a dedicated test client with a short `client.session.idle.timeout` cannot be refreshed after it; the refresh tokens of `device` and `scorpio` password grants are offline tokens. Each test removes its user and client. Extend the upgrade test: with the old settings (10-year sessions, no events, no brute force) the Job sets the configured ones and keeps the event listeners; a second run changes nothing. Verified: shellcheck clean; they run in the K8s e2e shard that runs `test-keycloak`.
- [ ] 7.3 Add the values under `keycloak.realmSecurity` to `helm/values.yaml.gotmpl` (with `.StateValues | get` defaults), render them in the realm import, and set them in the Job `keycloak-xana-identity`. Verified: tests 7.1 and 7.2.
- [ ] 7.4 In `helm/README.md`, document the settings and their values, and upgrade notes: who is signed out after 8 hours idle or 24 hours and who is not, that the upgrade sets the settings on an existing realm, which accounts a lockout can hit, and how an administrator unlocks a user (admin console, admin API for one user or all). Verified: a reviewer finds each item.
