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
# nothing, and that what exists is left as it is.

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
        --argjson xanaRoles "$(api GET "/users/$(api GET "/clients/${xana}/service-account-user" | jq -r .id)/role-mappings" | jq -c '.clientMappings | map_values([.mappings[].name] | sort)')" \
        --argjson adminRoles "$(api GET "/users/$(api GET "/clients/${uadmin}/service-account-user" | jq -r .id)/role-mappings" | jq -c '.clientMappings | map_values([.mappings[].name] | sort)')" \
        '{$roles, $realmUser, $subscriber, $clients, $xanaRoles, $adminRoles}'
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
}

teardown_file() {
    kubectl -n "${NAMESPACE}" delete job "${TEST_JOB}" --ignore-not-found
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
