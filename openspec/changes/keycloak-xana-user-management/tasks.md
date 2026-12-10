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
