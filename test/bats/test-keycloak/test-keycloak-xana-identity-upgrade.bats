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

NAMESPACE=iff
REALM=iff
RELEASE=keycloak
KEYCLOAK_URL=http://keycloak.local/auth
JOB=keycloak-xana-identity
TEST_JOB=keycloak-xana-identity-test
DESCRIPTION="set by hand in the upgrade test"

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

run_hook_job() {  # runs the release's hook Job once, under another name, and waits for it
    kubectl -n "${NAMESPACE}" delete job "${TEST_JOB}" --ignore-not-found --wait
    helm -n "${NAMESPACE}" get hooks "${RELEASE}" \
        | yq "select(.kind == \"Job\" and .metadata.name == \"${JOB}\")
              | .metadata.name = \"${TEST_JOB}\" | del(.metadata.annotations)" \
        | kubectl -n "${NAMESPACE}" apply -f -
    kubectl -n "${NAMESPACE}" wait --for=condition=complete "job/${TEST_JOB}" --timeout=300s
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
    # what the Job adds, removed from the running realm
    for c in xana xana-user-admin; do
        uuid=$(client_uuid "${c}")
        [ -z "${uuid}" ] || api DELETE "/clients/${uuid}"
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

    run_hook_job
    TOKEN=$(admin_token)
    state > "${BATS_FILE_TMPDIR}/first"
    # a change by hand that the next run must keep
    role=$(api GET /roles/kms-admin | jq -c --arg d "${DESCRIPTION}" '.description = $d')
    api PUT /roles/kms-admin "${role}"
    jq --arg d "${DESCRIPTION}" '(.roles[] | select(.name == "kms-admin")).description = $d' \
        "${BATS_FILE_TMPDIR}/first" > "${BATS_FILE_TMPDIR}/expected"
    run_hook_job
    TOKEN=$(admin_token)
    state > "${BATS_FILE_TMPDIR}/second"
    # a platform installed with the earlier xana: the client exists, scorpio has no Subscriber
    delete_subscriber_role
    run_hook_job
    TOKEN=$(admin_token)
    state > "${BATS_FILE_TMPDIR}/third"
    # a platform installed with the earlier xana: the client exists without the MQTT audience
    delete_xana_audience
    state > "${BATS_FILE_TMPDIR}/without-audience"
    run_hook_job
    TOKEN=$(admin_token)
    state > "${BATS_FILE_TMPDIR}/fourth"
}

teardown_file() {
    kubectl -n "${NAMESPACE}" delete job "${TEST_JOB}" --ignore-not-found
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

@test "the Job gives realm_user Tenant-Admin again" {
    jq -e '.realmUser | index("Tenant-Admin")' "${BATS_FILE_TMPDIR}/first" > /dev/null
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
