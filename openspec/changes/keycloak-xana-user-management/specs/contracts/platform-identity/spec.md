# contracts/platform-identity Specification

## Purpose

Defines the identity the platform's Keycloak realm provides to other components: the
roles operators are given and that components check, who holds which role from the
start, and the Keycloak clients the platform provides to XANA-AI-PDT, with their rights
and the Secrets that carry their credentials, on a new realm and on one that exists
already.

## ADDED Requirements

### Requirement: The roles operators are given exist by default

The platform's realm SHALL contain, without any manual step, the client roles
`Factory-Admin` and `Factory-Reader` on the broker's client (`scorpio`) and on the
Fuseki client (`fuseki`), the client role `Subscriber` on `scorpio`, the realm role
`kms-admin` and the realm role `Tenant-Admin`.
This SHALL hold for a realm the chart creates and for a realm that existed before the
chart was upgraded. A role that exists SHALL be left as it is.

#### Scenario: A new platform has every role

- **WHEN** the platform is installed and its realm is created
- **THEN** the realm has the client roles `Factory-Admin` and `Factory-Reader` on `scorpio` and on `fuseki`, the client role `Subscriber` on `scorpio`, and the realm roles `kms-admin` and `Tenant-Admin`

#### Scenario: An upgraded platform gets the missing roles

- **WHEN** the Keycloak chart is upgraded on a platform whose realm has no `kms-admin` and no `Tenant-Admin`
- **THEN** after the upgrade the realm has both realm roles, and its existing roles, their descriptions and their holders are unchanged

#### Scenario: An upgraded platform gets the Subscriber role

- **WHEN** the Keycloak chart is upgraded on a platform whose `scorpio` client has no role `Subscriber`
- **THEN** after the upgrade `scorpio` has the client role `Subscriber`, and its other roles and their holders are unchanged

#### Scenario: A role that exists is not changed

- **WHEN** the chart is upgraded on a realm in which `kms-admin` exists with a description set by hand
- **THEN** the role keeps that description and its holders

### Requirement: Each role's meaning

The roles SHALL mean the following to every component that checks them:
`Factory-Admin` on `scorpio` may read and change the factory's data in the broker;
`Factory-Reader` on `scorpio` may read it; on `fuseki` the factory roles give the same
rights; `kms-admin` may deploy and undeploy KMS packages; `Tenant-Admin` may manage
the realm's users in XANA and SHALL give no data rights by itself.
`helm/README.md` SHALL state this table.

#### Scenario: Tenant-Admin alone reads no data

- **WHEN** a user who holds only `Tenant-Admin` asks the broker for an entity with a token of the `scorpio` client
- **THEN** the broker refuses the request as it refuses a user without roles

#### Scenario: The documentation names every role

- **WHEN** an operator reads the platform's Keycloak section of `helm/README.md`
- **THEN** it lists `Factory-Admin`, `Factory-Reader`, `Subscriber`, `kms-admin` and `Tenant-Admin`, with where each lives and what it allows

### Requirement: Subscriber manages subscriptions, not data

`Subscriber` on `scorpio` SHALL mean, to every component that checks it, that its
holder may create, update and delete the broker's subscriptions; it SHALL give no right
to change entities, and it SHALL NOT be implied by `Factory-Reader`, so that a user with
only `Factory-Reader` cannot subscribe. `helm/README.md` SHALL state it in the roles
table. The broker's side of this rule is `contracts/context-broker`'s *Subscriber
manages subscriptions*.

#### Scenario: Factory-Reader alone does not subscribe

- **WHEN** a user who holds only `scorpio`'s `Factory-Reader` creates a subscription in the broker
- **THEN** the broker refuses it with `403`

### Requirement: The installer's user is the first superuser

The installer's user `realm_user` SHALL hold `Tenant-Admin` on a new realm, and on an
existing realm after the chart's upgrade, so that every platform has a superuser who
can give the other roles. Its other roles SHALL be unchanged.

#### Scenario: realm_user is Tenant-Admin after installation

- **WHEN** the platform is installed
- **THEN** a token of `realm_user` for the `scorpio` client carries `Tenant-Admin` among its realm roles, next to its existing `Factory-Admin`

#### Scenario: realm_user is Tenant-Admin after an upgrade

- **WHEN** the chart is upgraded on a platform whose `realm_user` lacks `Tenant-Admin`
- **THEN** `realm_user` holds `Tenant-Admin` afterwards, and the roles it held before

### Requirement: XANA's client for automatic runs reads and subscribes to live data

The realm SHALL contain a confidential client `xana` with a service account and no
browser or password sign-in. Its service account SHALL hold `scorpio`'s
`Factory-Reader` and `Subscriber` directly, so that its tokens may read the factory's
data and manage the broker's subscriptions for XANA's live updates and machine events
whatever its client scopes map, and SHALL hold no role that changes entities or users,
in particular not `Factory-Admin`.

#### Scenario: The xana token carries its two roles

- **WHEN** a token is fetched with the client credentials from `keycloak-client-secret-xana`
- **THEN** it carries `Factory-Reader` and `Subscriber` among its `scorpio` roles, and not `Factory-Admin`

#### Scenario: The xana client reads an entity

- **WHEN** a token is fetched with the client credentials from `keycloak-client-secret-xana` and an entity is read from the broker with it
- **THEN** the broker answers with the entity

#### Scenario: The xana client creates and deletes a subscription

- **WHEN** the same token creates a subscription to an entity type in the broker and then deletes it
- **THEN** the broker accepts both, with `201` and `204`

#### Scenario: The xana client cannot change data

- **WHEN** the same token is used to change an attribute in the broker
- **THEN** the broker refuses the change with `403`

#### Scenario: The xana client cannot sign in users

- **WHEN** a password grant is attempted for the `xana` client
- **THEN** Keycloak refuses it

### Requirement: XANA's client is accepted by the platform's MQTT broker

The access tokens of `xana` SHALL carry `mqtt-broker` in their audience, as those of
`scorpio` do, so that the MQTT bridge, which accepts only tokens for that audience,
lets XANA connect to the MQTT broker for its live updates. This SHALL hold on a new
realm and, after the chart's upgrade, for an existing `xana`. It SHALL give `xana` no
right beyond the bridge's for `Factory-Reader`: subscribing to its realm's SparkplugB
topics, not publishing there.

#### Scenario: The xana token is for the MQTT broker

- **WHEN** a token is fetched with the client credentials from `keycloak-client-secret-xana`
- **THEN** its `aud` claim contains `mqtt-broker`

#### Scenario: The MQTT broker accepts a xana token

- **WHEN** a client connects to the platform's MQTT broker with the username `xana-explorer` and that token as its password, and subscribes to a SparkplugB topic of the realm (`spBv1.0/<realm>/DDATA/<gateway>/<device>`), and the broker's admin then publishes a message on that topic
- **THEN** the connection and the subscription are accepted, and the subscriber receives the message

#### Scenario: The xana token publishes no device data

- **WHEN** a client connected with a `xana` token publishes on a SparkplugB topic of the realm
- **THEN** the broker drops the message, and a subscriber of that topic receives nothing

#### Scenario: An upgraded xana gets the audience

- **WHEN** the chart is upgraded on a platform whose client `xana` exists without the audience of `mqtt-broker`
- **THEN** afterwards a `xana` token's `aud` contains `mqtt-broker`, and the client's other settings, its secret and its service account's roles are unchanged

### Requirement: XANA's client for user management has only user rights

The realm SHALL contain a confidential client `xana-user-admin` with a service account
and no browser or password sign-in. Its service account SHALL hold exactly the
`realm-management` roles `view-users`, `query-users`, `manage-users`, `view-clients`
and `view-realm`, and SHALL hold neither `realm-admin` nor any role that changes the
realm's clients, roles or settings, nor any data role.

#### Scenario: The user-admin client creates a user with a factory role

- **WHEN** a token of `xana-user-admin` creates a user in the realm and gives it `scorpio`'s `Factory-Reader`
- **THEN** Keycloak accepts both, and the user's token for `scorpio` carries `Factory-Reader`

#### Scenario: The user-admin client cannot grant admin roles it does not hold

- **WHEN** a token of `xana-user-admin` tries to give a user the `realm-management` role `realm-admin`, `manage-realm` or `manage-clients`
- **THEN** Keycloak refuses it, and the user's roles are unchanged

#### Scenario: The user-admin client cannot change the realm

- **WHEN** a token of `xana-user-admin` tries to create a client or a realm role
- **THEN** Keycloak refuses it

#### Scenario: The user-admin client reads no data

- **WHEN** a token of `xana-user-admin` reads an entity from the broker
- **THEN** the broker refuses it

### Requirement: The XANA clients' credentials are in Secrets

The id and secret of `xana` SHALL be in the Secret `keycloak-client-secret-xana`, and
those of `xana-user-admin` in `keycloak-client-secret-xana-user-admin`, both in the
platform's namespace with the keys `CLIENT_ID` and `CLIENT_SECRET`. Each Secret SHALL
keep its secret across upgrades.

#### Scenario: Both Secrets give working credentials

- **WHEN** a token is fetched with the client-credentials grant and the id and secret of each Secret
- **THEN** Keycloak issues a token for `xana` and one for `xana-user-admin`

#### Scenario: The secret survives an upgrade

- **WHEN** the chart is upgraded
- **THEN** both Secrets hold the same `CLIENT_SECRET` as before, and the clients accept them

### Requirement: An existing realm gets the clients without other changes

On a platform whose realm exists, upgrading the Keycloak chart SHALL create the
clients `xana` and `xana-user-admin` if they are missing, with the secrets from their
Secrets, and SHALL give their service accounts the roles above where they lack them, also when a
client exists already.
It SHALL only add: it SHALL change no setting or secret of an existing client but `xana`'s audience, and
remove no client, role, user or role mapping. Repeating the upgrade SHALL change
nothing further.

#### Scenario: Upgrading a platform without the clients

- **WHEN** the chart is upgraded on a platform whose realm has neither client
- **THEN** both clients exist afterwards with the roles above, and fetching a token with each Secret's credentials succeeds

#### Scenario: Upgrading a platform whose xana lacks Subscriber

- **WHEN** the chart is upgraded on a platform whose client `xana` exists and whose service account holds only `scorpio`'s `Factory-Reader`
- **THEN** the service account holds `Factory-Reader` and `Subscriber` afterwards, and the client's settings and secret are unchanged

#### Scenario: Upgrading twice

- **WHEN** the chart is upgraded a second time
- **THEN** the upgrade succeeds, and the clients, roles and users are as after the first upgrade

#### Scenario: A client that exists is left alone

- **WHEN** the chart is upgraded on a realm in which a client `xana` exists already
- **THEN** that client's settings and secret are unchanged, except that the audience mapper of `mqtt-broker` is added if it was missing

### Requirement: How to give the roles is documented

`helm/README.md` SHALL describe how the first superuser exists (`realm_user` and where
its password is), how a `Tenant-Admin` gives users the roles `Factory-Admin`,
`Factory-Reader` and `kms-admin` in XANA's user management, and how an administrator
gives them by hand in Keycloak's admin console, including that `Factory-Admin` and
`Factory-Reader` are given on both `scorpio` and `fuseki`. It SHALL name the Secrets
of the two XANA clients.

#### Scenario: Following the documentation by hand

- **WHEN** an administrator follows the manual steps in `helm/README.md` to give a new user `Factory-Reader`
- **THEN** that user's token for `scorpio` carries `Factory-Reader` and the broker lets the user read an entity
