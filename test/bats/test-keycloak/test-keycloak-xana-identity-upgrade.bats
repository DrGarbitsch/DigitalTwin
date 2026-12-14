#!/usr/bin/env bats
#
# Copyright (c) 2026 IndustryFusion Foundation
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
# An existing realm brought up to date by the Keycloak chart's post-upgrade Job
# (openspec keycloak-xana-user-management, contracts/platform-identity): this
# removes what the Job adds from the running realm, runs the release's own hook
# Job twice, and checks that everything is back, that the second run changes
# nothing, and that what exists is left as it is. Then it removes, one at a time,
# what a platform installed with an earlier xana lacks (scorpio's Subscriber,
# xana's mqtt-broker audience mapper) and checks that the Job adds it back.
# The realm's security settings (helm/keycloak-realm-security) are put back to
# those of earlier charts (10-year sessions, no events, no brute-force
# protection) before the first run; the Job sets them to the configured values,
# which on the test platform are the ones the realm import created it with.
# The default users, tenant-admin and xana-operator are removed before the first
# run; between the first and the second run an administrator's changes are made
# by hand (a password, an extra role, a missing role, tenant-admin's own password,
# realm_user's Tenant-Admin, a weakened xana-operator): the second run keeps the
# users' changes, adds the missing role and puts xana-operator's settings back.
# teardown_file restores the users, so that later tests find them as installed.
# test-keycloak-xana-operator.bats, which runs after this file, signs operators
# in through the xana-operator this Job recreated and put back.

NAMESPACE=iff
REALM=iff
RELEASE=keycloak
KEYCLOAK_URL=http://keycloak.local/auth
JOB=keycloak-xana-identity
TEST_JOB=keycloak-xana-identity-test
DESCRIPTION="set by hand in the upgrade test"
DEFAULT_USERS="factory-admin factory-reader kms-deployer-user tenant-admin"
HAND_PASSWORD=Upgrade-test-hand-1
OWN_PASSWORD=Upgrade-test-own-2
REDIRECT_URI=http://xana.local/api/auth/callback

secret_value() {  # secret_value <secret> <key>
    kubectl -n "${NAMESPACE}" get "secret/$1" -o jsonpath="{.data.$2}" | base64 -d
}

admin_token() {
    curl -sf -X POST "${KEYCLOAK_URL}/realms/master/protocol/openid-connect/token" \
        --data-urlencode grant_type=password --data-urlencode client_id=admin-cli \
        --data-urlencode "username=$(secret_value keycloak-initial-admin username)" \
        --data-urlencode "password=$(secret_value keycloak-initial-admin password)" \
        | jq -r .access_token
}

api() {  # api <method> <path> [body]: prints the answer; fails on an HTTP error
    local args=(-sf -X "$1" -H "Authorization: Bearer ${TOKEN}")
    [ $# -lt 3 ] || args+=(-H "Content-Type: application/json" -d "$3")
    curl "${args[@]}" "${KEYCLOAK_URL}/admin/realms/${REALM}$2"
}

client_uuid() {
    api GET "/clients?clientId=$1" | jq -r '.[0].id // empty'
}

delete_subscriber_role() {  # removes scorpio's Subscriber, and so every mapping of it, if it exists
    local scorpio
    scorpio=$(client_uuid scorpio)
    if curl -sf -o /dev/null -H "Authorization: Bearer ${TOKEN}" \
            "${KEYCLOAK_URL}/admin/realms/${REALM}/clients/${scorpio}/roles/Subscriber"; then
        api DELETE "/clients/${scorpio}/roles/Subscriber"
    fi
}

delete_xana_audience() {  # removes xana's mqtt-broker-audience mapper, if it has one
    local xana mapper
    xana=$(client_uuid xana)
    mapper=$(api GET "/clients/${xana}/protocol-mappers/models" | jq -r '.[] | select(.name == "mqtt-broker-audience") | .id')
    [ -z "${mapper}" ] || api DELETE "/clients/${xana}/protocol-mappers/models/${mapper}"
}

security() {  # the realm's security settings and event listeners, comparable between runs
    jq -n -c \
        --argjson realm "$(api GET "" | jq -c '{ssoSessionIdleTimeout, ssoSessionMaxLifespan, rememberMe,
            bruteForceProtected, permanentLockout, failureFactor, waitIncrementSeconds, maxFailureWaitSeconds,
            maxDeltaTimeSeconds, quickLoginCheckMilliSeconds, minimumQuickLoginWaitSeconds}')" \
        --argjson events "$(api GET /events/config | jq -c '{eventsEnabled, eventsExpiration,
            enabledEventTypes: (.enabledEventTypes | sort), eventsListeners: (.eventsListeners | sort),
            adminEventsEnabled, adminEventsDetailsEnabled}')" \
        '$realm + $events'
}

set_old_security() {  # the settings of earlier charts: 10-year sessions, no events, no brute force
    api PUT "" '{"ssoSessionIdleTimeout":315360000,"ssoSessionMaxLifespan":315360000,"bruteForceProtected":false,"failureFactor":30}'
    api PUT /events/config '{"eventsEnabled":false,"adminEventsEnabled":false,"enabledEventTypes":[]}'
}

restore_security() {  # restore_security <file from security>: puts the settings back
    api PUT "" "$(jq -c 'del(.eventsEnabled, .eventsExpiration, .enabledEventTypes, .eventsListeners, .adminEventsEnabled, .adminEventsDetailsEnabled)' "$1")"
    api PUT /events/config "$(jq -c '{eventsEnabled, eventsExpiration, enabledEventTypes, eventsListeners, adminEventsEnabled, adminEventsDetailsEnabled}' "$1")"
}

realm_user_id() {
    api GET "/users?username=realm_user&exact=true" | jq -r '.[0].id'
}

user_id() {  # user_id <username>: empty when the user does not exist
    api GET "/users?username=$1&exact=true" | jq -r '.[0].id // empty'
}

user_roles() {  # user_roles <username>: its direct realm and client roles, sorted, Keycloak's defaults aside
    api GET "/users/$(user_id "$1")/role-mappings" | jq -c '{
        realm: ([.realmMappings[]?.name] - ["default-roles-iff", "offline_access", "uma_authorization"] | sort),
        clients: (.clientMappings // {} | del(.account) | map_values([.mappings[].name] | sort))}'
}

grant() {  # grant <username> <password>: the answer of a password grant on scorpio
    curl -s -X POST "${KEYCLOAK_URL}/realms/${REALM}/protocol/openid-connect/token" \
        --data-urlencode grant_type=password --data-urlencode client_id=scorpio \
        --data-urlencode "username=$1" --data-urlencode "password=$2"
}

grant_result() {  # grant_result <username> <password>: "ok", or Keycloak's error description
    grant "$1" "$2" | jq -r 'if .access_token then "ok" else .error_description end'
}

set_password() {  # set_password <username> <password> <temporary>
    api PUT "/users/$(user_id "$1")/reset-password" "{\"type\":\"password\",\"value\":\"$2\",\"temporary\":$3}"
}

set_required_actions() {  # set_required_actions <username> <JSON list>: the whole user, as the user profile wants it
    local id
    id=$(user_id "$1")
    api PUT "/users/${id}" "$(api GET "/users/${id}" | jq -c --argjson a "$2" '.requiredActions = $a')"
}

same() {  # same <file> <JSON>: equal, whatever the order of their keys
    [ "$(jq -S -c . "$1")" = "$(jq -S -c . <<<"$2")" ]
}

operator_uuid() {
    client_uuid "$(secret_value keycloak-client-secret-xana-operator CLIENT_ID)"
}

operator_state() {  # xana-operator's security settings, scopes, role scope and secret
    local uuid
    uuid=$(operator_uuid)
    jq -n \
        --argjson client "$(api GET "/clients/${uuid}" | jq -c '{publicClient, standardFlowEnabled, implicitFlowEnabled,
            directAccessGrantsEnabled, serviceAccountsEnabled, fullScopeAllowed, redirectUris,
            pkce: .attributes["pkce.code.challenge.method"], loginTheme: .attributes.login_theme}')" \
        --argjson defaultScopes "$(api GET "/clients/${uuid}/default-client-scopes" | jq -c 'map(.name) | sort')" \
        --argjson optionalScopes "$(api GET "/clients/${uuid}/optional-client-scopes" | jq -c 'map(.name) | sort')" \
        --argjson realmScope "$(api GET "/clients/${uuid}/scope-mappings/realm" | jq -c 'map(.name) | sort')" \
        --argjson scorpioScope "$(api GET "/clients/${uuid}/scope-mappings/clients/$(client_uuid scorpio)" | jq -c 'map(.name) | sort')" \
        --argjson fusekiScope "$(api GET "/clients/${uuid}/scope-mappings/clients/$(client_uuid fuseki)" | jq -c 'map(.name) | sort')" \
        --argjson secret "$(api GET "/clients/${uuid}/client-secret" | jq -c .value)" \
        '{$client, $defaultScopes, $optionalScopes, $realmScope, $scorpioScope, $fusekiScope, $secret}'
}

users_state() {  # users_state <dir> <suffix>: each default user's roles and required actions, and realm_user's roles
    local u
    for u in ${DEFAULT_USERS}; do
        user_roles "${u}" > "$1/roles-${u}-$2"
        api GET "/users/$(user_id "${u}")" | jq -c '.requiredActions | sort' > "$1/actions-${u}-$2"
    done
    user_roles realm_user > "$1/roles-realm_user-$2"
}

weaken_operator() {  # what a careless administrator might do to xana-operator
    local uuid offline
    uuid=$(operator_uuid)
    api PUT "/clients/${uuid}" "$(api GET "/clients/${uuid}" | jq -c '.directAccessGrantsEnabled = true
        | .fullScopeAllowed = true | .redirectUris = ["*"] | .attributes["pkce.code.challenge.method"] = ""
        | .attributes.login_theme = "keycloak"')"
    offline=$(api GET /client-scopes | jq -r '.[] | select(.name == "offline_access") | .id')
    api PUT "/clients/${uuid}/default-client-scopes/${offline}"
}

run_hook_job() {  # run_hook_job <log file>: runs the release's hook Job once, under another name, waits for it and keeps its log
    kubectl -n "${NAMESPACE}" delete job "${TEST_JOB}" --ignore-not-found --wait
    helm -n "${NAMESPACE}" get hooks "${RELEASE}" \
        | yq "select(.kind == \"Job\" and .metadata.name == \"${JOB}\")
              | .metadata.name = \"${TEST_JOB}\" | del(.metadata.annotations)" \
        | kubectl -n "${NAMESPACE}" apply -f -
    kubectl -n "${NAMESPACE}" wait --for=condition=complete "job/${TEST_JOB}" --timeout=300s
    kubectl -n "${NAMESPACE}" logs "job/${TEST_JOB}" > "$1"
}

state() {  # what the Job is responsible for, comparable between runs
    local xana uadmin
    xana=$(client_uuid xana)
    uadmin=$(client_uuid xana-user-admin)
    jq -n \
        --argjson roles "$(api GET /roles | jq -c '[.[] | select(.name == "kms-admin" or .name == "Tenant-Admin") | {name, id, description}] | sort_by(.name)')" \
        --argjson realmUser "$(api GET "/users/$(realm_user_id)/role-mappings/realm" | jq -c '[.[].name] | sort')" \
        --argjson subscriber "$(api GET "/clients/$(client_uuid scorpio)/roles/Subscriber" | jq -c '{name, description}')" \
        --argjson clients "$(jq -n --arg a "${xana}" --arg b "${uadmin}" '[$a, $b]')" \
        --argjson xanaClient "$(api GET "/clients/${xana}" | jq -c 'del(.protocolMappers)')" \
        --argjson xanaSecret "$(api GET "/clients/${xana}/client-secret" | jq -c .value)" \
        --argjson xanaMappers "$(api GET "/clients/${xana}/protocol-mappers/models" | jq -c 'map(del(.id)) | sort_by(.name)')" \
        --argjson xanaRoles "$(api GET "/users/$(api GET "/clients/${xana}/service-account-user" | jq -r .id)/role-mappings" | jq -c '.clientMappings | map_values([.mappings[].name] | sort)')" \
        --argjson adminRoles "$(api GET "/users/$(api GET "/clients/${uadmin}/service-account-user" | jq -r .id)/role-mappings" | jq -c '.clientMappings | map_values([.mappings[].name] | sort)')" \
        --argjson security "$(security)" \
        '{$roles, $realmUser, $subscriber, $clients, $xanaClient, $xanaSecret, $xanaMappers, $xanaRoles, $adminRoles, $security}'
}

setup_file() {
    TOKEN=$(admin_token)
    export TOKEN
    # whether realm_user was a Tenant-Admin before, which teardown_file restores
    api GET "/users/$(realm_user_id)/role-mappings/realm" | jq -r 'map(.name) | index("Tenant-Admin") != null' \
        > "${BATS_FILE_TMPDIR}/realm-user-tenant-admin"
    # what the Job adds, removed from the running realm
    for c in xana xana-user-admin "$(secret_value keycloak-client-secret-xana-operator CLIENT_ID)"; do
        uuid=$(client_uuid "${c}")
        [ -z "${uuid}" ] || api DELETE "/clients/${uuid}"
    done
    for u in ${DEFAULT_USERS}; do
        id=$(user_id "${u}")
        [ -z "${id}" ] || api DELETE "/users/${id}"
    done
    tenant=$(api GET /roles/Tenant-Admin)
    api DELETE "/users/$(realm_user_id)/role-mappings/realm" "[${tenant}]"
    api DELETE /roles-by-id/"$(jq -r .id <<<"${tenant}")"
    api DELETE /roles-by-id/"$(api GET /roles/kms-admin | jq -r .id)"
    delete_subscriber_role
    # the security settings as the realm import created them, then those of earlier charts
    security > "${BATS_FILE_TMPDIR}/security-configured"
    set_old_security
    security > "${BATS_FILE_TMPDIR}/security-old"

    run_hook_job "${BATS_FILE_TMPDIR}/log-first"
    TOKEN=$(admin_token)
    state > "${BATS_FILE_TMPDIR}/first"
    users_state "${BATS_FILE_TMPDIR}" first
    for u in factory-admin factory-reader kms-deployer-user tenant-admin; do
        grant_result "${u}" "$(secret_value "credential-iff-${u}" password)" > "${BATS_FILE_TMPDIR}/grant-${u}-first"
    done
    operator_state > "${BATS_FILE_TMPDIR}/operator-first"
    # changes by hand that the next run must keep
    role=$(api GET /roles/kms-admin | jq -c --arg d "${DESCRIPTION}" '.description = $d')
    api PUT /roles/kms-admin "${role}"
    set_password factory-reader "${HAND_PASSWORD}" false
    scorpio=$(client_uuid scorpio)
    api POST "/users/$(user_id factory-reader)/role-mappings/clients/${scorpio}" "[$(api GET "/clients/${scorpio}/roles/Subscriber")]"
    set_password tenant-admin "${OWN_PASSWORD}" false
    set_required_actions tenant-admin '[]'
    api POST "/users/$(realm_user_id)/role-mappings/realm" "[$(api GET /roles/Tenant-Admin)]"
    # a change by hand that the next run must undo: a missing role, a weakened operator client
    fuseki=$(client_uuid fuseki)
    api DELETE "/users/$(user_id factory-admin)/role-mappings/clients/${fuseki}" "[$(api GET "/clients/${fuseki}/roles/Factory-Admin")]"
    weaken_operator
    operator_state > "${BATS_FILE_TMPDIR}/operator-weakened"
    jq --arg d "${DESCRIPTION}" '(.roles[] | select(.name == "kms-admin")).description = $d
        | .realmUser = (.realmUser + ["Tenant-Admin"] | unique)' \
        "${BATS_FILE_TMPDIR}/first" > "${BATS_FILE_TMPDIR}/expected"
    run_hook_job "${BATS_FILE_TMPDIR}/log-second"
    TOKEN=$(admin_token)
    state > "${BATS_FILE_TMPDIR}/second"
    users_state "${BATS_FILE_TMPDIR}" second
    grant_result factory-reader "${HAND_PASSWORD}" > "${BATS_FILE_TMPDIR}/grant-factory-reader-second"
    grant_result tenant-admin "${OWN_PASSWORD}" > "${BATS_FILE_TMPDIR}/grant-tenant-admin-second"
    operator_state > "${BATS_FILE_TMPDIR}/operator-second"
    # a platform installed with the earlier xana: the client exists, scorpio has no Subscriber
    delete_subscriber_role
    run_hook_job "${BATS_FILE_TMPDIR}/log-third"
    TOKEN=$(admin_token)
    state > "${BATS_FILE_TMPDIR}/third"
    # a platform installed with the earlier xana: the client exists without the MQTT audience
    delete_xana_audience
    state > "${BATS_FILE_TMPDIR}/without-audience"
    run_hook_job "${BATS_FILE_TMPDIR}/log-fourth"
    TOKEN=$(admin_token)
    state > "${BATS_FILE_TMPDIR}/fourth"
}

teardown_file() {
    kubectl -n "${NAMESPACE}" delete job "${TEST_JOB}" --ignore-not-found
    TOKEN=$(admin_token)
    # the users as installed: the passwords of their Secrets, tenant-admin's one-time
    if [ -n "$(user_id factory-reader)" ]; then
        set_password factory-reader "$(secret_value credential-iff-factory-reader password)" false || true
        scorpio=$(client_uuid scorpio)
        api DELETE "/users/$(user_id factory-reader)/role-mappings/clients/${scorpio}" \
            "[$(api GET "/clients/${scorpio}/roles/Subscriber")]" || true
    fi
    if [ -n "$(user_id tenant-admin)" ]; then
        set_password tenant-admin "$(secret_value credential-iff-tenant-admin password)" true || true
        set_required_actions tenant-admin '["UPDATE_PASSWORD"]' || true
    fi
    if [ "$(cat "${BATS_FILE_TMPDIR}/realm-user-tenant-admin" 2>/dev/null)" = false ]; then
        api DELETE "/users/$(realm_user_id)/role-mappings/realm" "[$(api GET /roles/Tenant-Admin)]" || true
    fi
    # a failed run must not leave the realm with the old security settings
    if [ -s "${BATS_FILE_TMPDIR}/security-configured" ]; then
        TOKEN=$(admin_token)
        restore_security "${BATS_FILE_TMPDIR}/security-configured"
    fi
}

setup() {
    TOKEN=$(admin_token)
}

@test "the Job adds the missing realm roles" {
    [ "$(jq -c '[.roles[].name]' "${BATS_FILE_TMPDIR}/first")" = '["Tenant-Admin","kms-admin"]' ]
}

@test "the Job does not give realm_user Tenant-Admin, and keeps it where realm_user holds it" {
    # the role was deleted and recreated before the first run, so realm_user lacked it
    run jq -e '.realmUser | index("Tenant-Admin")' "${BATS_FILE_TMPDIR}/first"
    [ "${status}" -ne 0 ]
    # given by hand before the second run, as on a platform installed with the earlier chart
    jq -e '.realm | index("Tenant-Admin")' "${BATS_FILE_TMPDIR}/roles-realm_user-second" > /dev/null
}

@test "the Job adds both clients, and their Secrets' credentials work" {
    jq -e '.clients | all(. != "")' "${BATS_FILE_TMPDIR}/first" > /dev/null
    for c in xana xana-user-admin; do
        curl -sf -o /dev/null -X POST "${KEYCLOAK_URL}/realms/${REALM}/protocol/openid-connect/token" \
            --data-urlencode grant_type=client_credentials \
            --data-urlencode "client_id=$(secret_value "keycloak-client-secret-${c}" CLIENT_ID)" \
            --data-urlencode "client_secret=$(secret_value "keycloak-client-secret-${c}" CLIENT_SECRET)"
    done
}

@test "the Job adds scorpio's role Subscriber, with its description" {
    [ "$(jq -r .subscriber.name "${BATS_FILE_TMPDIR}/first")" = Subscriber ]
    [ -n "$(jq -r '.subscriber.description // empty' "${BATS_FILE_TMPDIR}/first")" ]
}

@test "the service accounts get exactly their roles" {
    [ "$(jq -c '.xanaRoles | with_entries(select(.key != "account"))' "${BATS_FILE_TMPDIR}/first")" \
        = '{"scorpio":["Factory-Reader","Subscriber"]}' ]
    [ "$(jq -c '.adminRoles | with_entries(select(.key != "account"))' "${BATS_FILE_TMPDIR}/first")" \
        = '{"realm-management":["manage-users","query-users","view-clients","view-realm","view-users"]}' ]
}

@test "a second run changes nothing and keeps a description set by hand" {
    [ "$(jq -S . "${BATS_FILE_TMPDIR}/second")" = "$(jq -S . "${BATS_FILE_TMPDIR}/expected")" ]
}

@test "the factory roles on scorpio and fuseki are still there" {
    for c in scorpio fuseki; do
        uuid=$(client_uuid "${c}")
        for role in Factory-Admin Factory-Reader; do
            api GET "/clients/${uuid}/roles/${role}" > /dev/null
        done
    done
}

@test "an existing xana without Subscriber gets it, and nothing else changes" {
    [ "$(jq -c '.xanaRoles.scorpio' "${BATS_FILE_TMPDIR}/third")" = '["Factory-Reader","Subscriber"]' ]
    [ "$(jq -S . "${BATS_FILE_TMPDIR}/third")" = "$(jq -S . "${BATS_FILE_TMPDIR}/expected")" ]
}

@test "the Job gives a xana it creates the mqtt-broker audience mapper" {
    jq -e '[.xanaMappers[] | select(.name == "mqtt-broker-audience")] | length == 1 and (.[0]
            | .protocolMapper == "oidc-audience-mapper"
              and .config["included.client.audience"] == "mqtt-broker"
              and .config["access.token.claim"] == "true"
              and .config["id.token.claim"] == "false")' "${BATS_FILE_TMPDIR}/first" > /dev/null
}

@test "an existing xana without the audience mapper gets it back, and nothing else changes" {
    jq -e '[.xanaMappers[] | select(.name == "mqtt-broker-audience")] | length == 0' \
        "${BATS_FILE_TMPDIR}/without-audience" > /dev/null
    [ "$(jq -S . "${BATS_FILE_TMPDIR}/fourth")" = "$(jq -S . "${BATS_FILE_TMPDIR}/expected")" ]
    token=$(curl -sf -X POST "${KEYCLOAK_URL}/realms/${REALM}/protocol/openid-connect/token" \
            --data-urlencode grant_type=client_credentials \
            --data-urlencode "client_id=$(secret_value keycloak-client-secret-xana CLIENT_ID)" \
            --data-urlencode "client_secret=$(secret_value keycloak-client-secret-xana CLIENT_SECRET)" \
        | jq -r .access_token)
    payload=$(cut -d. -f2 <<<"${token}" | tr '_-' '/+')
    while [ $(( ${#payload} % 4 )) -ne 0 ]; do payload="${payload}="; done
    base64 -d <<<"${payload}" 2>/dev/null \
        | jq -e '.aud | if type == "array" then . else [.] end | index("mqtt-broker")' > /dev/null
}

@test "the Job sets the configured security settings on a realm with those of earlier charts" {
    # the old settings were in place before the run
    jq -e '.ssoSessionIdleTimeout == 315360000 and .bruteForceProtected == false and .eventsEnabled == false' \
        "${BATS_FILE_TMPDIR}/security-old" > /dev/null
    [ "$(jq -S .security "${BATS_FILE_TMPDIR}/first")" = "$(jq -S . "${BATS_FILE_TMPDIR}/security-configured")" ]
}

@test "the Job keeps the realm's event listeners" {
    [ "$(jq -c .security.eventsListeners "${BATS_FILE_TMPDIR}/first")" \
        = "$(jq -c .eventsListeners "${BATS_FILE_TMPDIR}/security-old")" ]
}

@test "the Job adds the default users and tenant-admin with their roles" {
    for u in factory-admin factory-reader; do
        role=$([ "${u}" = factory-admin ] && echo Factory-Admin || echo Factory-Reader)
        same "${BATS_FILE_TMPDIR}/roles-${u}-first" "{\"realm\":[],\"clients\":{\"fuseki\":[\"${role}\"],\"scorpio\":[\"${role}\"]}}"
    done
    same "${BATS_FILE_TMPDIR}/roles-kms-deployer-user-first" '{"realm":["kms-admin"],"clients":{}}'
    same "${BATS_FILE_TMPDIR}/roles-tenant-admin-first" '{"realm":["Tenant-Admin"],"clients":{}}'
}

@test "the default users the Job adds sign in with the passwords of their Secrets" {
    for u in factory-admin factory-reader kms-deployer-user; do
        [ "$(cat "${BATS_FILE_TMPDIR}/grant-${u}-first")" = ok ]
        [ "$(cat "${BATS_FILE_TMPDIR}/actions-${u}-first")" = '[]' ]
    done
}

@test "the tenant-admin the Job adds has the one-time password of its Secret" {
    [ "$(cat "${BATS_FILE_TMPDIR}/actions-tenant-admin-first")" = '["UPDATE_PASSWORD"]' ]
    # "not fully set up", not "invalid credentials": the password is the Secret's
    [[ "$(cat "${BATS_FILE_TMPDIR}/grant-tenant-admin-first")" == *"not fully set up"* ]]
}

@test "a second run keeps a changed password and an extra role" {
    [ "$(cat "${BATS_FILE_TMPDIR}/grant-factory-reader-second")" = ok ]
    jq -e '.clients.scorpio | index("Subscriber") and index("Factory-Reader")' \
        "${BATS_FILE_TMPDIR}/roles-factory-reader-second" > /dev/null
}

@test "a second run keeps tenant-admin's own password and gives it no required action" {
    [ "$(cat "${BATS_FILE_TMPDIR}/grant-tenant-admin-second")" = ok ]
    [ "$(cat "${BATS_FILE_TMPDIR}/actions-tenant-admin-second")" = '[]' ]
}

@test "a second run gives back a missing role" {
    same "${BATS_FILE_TMPDIR}/roles-factory-admin-second" '{"realm":[],"clients":{"fuseki":["Factory-Admin"],"scorpio":["Factory-Admin"]}}'
}

@test "the Job adds xana-operator with its security settings, role scope and the secret of its Secret" {
    f="${BATS_FILE_TMPDIR}/operator-first"
    jq -c .client "${f}" > "${BATS_TEST_TMPDIR}/client"
    same "${BATS_TEST_TMPDIR}/client" "{\"publicClient\":false,\"standardFlowEnabled\":true,\"implicitFlowEnabled\":false,\"directAccessGrantsEnabled\":false,\"serviceAccountsEnabled\":false,\"fullScopeAllowed\":false,\"redirectUris\":[\"${REDIRECT_URI}\"],\"pkce\":\"S256\",\"loginTheme\":\"xana\"}"
    run jq -e '(.defaultScopes + .optionalScopes) | index("offline_access")' "${f}"
    [ "${status}" -ne 0 ]
    jq -e '.defaultScopes | index("roles") and index("profile") and index("email") and index("pgrest_role")' "${f}" > /dev/null
    [ "$(jq -c '[.realmScope, .scorpioScope, .fusekiScope]' "${f}")" \
        = '[["Tenant-Admin","kms-admin"],["Factory-Admin","Factory-Reader","Subscriber"],["Factory-Admin","Factory-Reader"]]' ]
    [ "$(jq -r .secret "${f}")" = "$(secret_value keycloak-client-secret-xana-operator CLIENT_SECRET)" ]
}

@test "a second run puts a weakened xana-operator back and keeps its secret" {
    # the weakening took effect, also of the login theme
    jq -e '.client.directAccessGrantsEnabled and (.defaultScopes | index("offline_access"))
           and .client.loginTheme == "keycloak"' \
        "${BATS_FILE_TMPDIR}/operator-weakened" > /dev/null
    [ "$(jq -S . "${BATS_FILE_TMPDIR}/operator-second")" = "$(jq -S . "${BATS_FILE_TMPDIR}/operator-first")" ]
}

@test "the Job's log names each user it adds with the Secret its password comes from" {
    for u in factory-admin factory-reader kms-deployer-user; do
        grep -qx "user ${u}: added with the password of Secret credential-iff-${u}" "${BATS_FILE_TMPDIR}/log-first"
    done
    grep -qx "user tenant-admin: added with the password of Secret credential-iff-tenant-admin (one-time: Keycloak asks for a new one at the first sign-in)" \
        "${BATS_FILE_TMPDIR}/log-first"
    grep -qx "user factory-reader: holds its roles" "${BATS_FILE_TMPDIR}/log-first"
}

@test "the Job's log says that the Secret's password may not apply to a user that exists" {
    # factory-reader's password was changed by hand before the second run
    grep -qx "user factory-reader: exists, password not changed; the password in Secret credential-iff-factory-reader may not apply to it" \
        "${BATS_FILE_TMPDIR}/log-second"
    run grep -q "user factory-reader: added" "${BATS_FILE_TMPDIR}/log-second"
    [ "${status}" -ne 0 ]
    # the changed password is the one that works
    [ "$(cat "${BATS_FILE_TMPDIR}/grant-factory-reader-second")" = ok ]
}

