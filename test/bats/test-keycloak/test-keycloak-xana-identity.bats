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
# The platform's identity for XANA's user management on a running platform
# (openspec keycloak-xana-user-management, contracts/platform-identity): the
# roles, realm_user without Tenant-Admin, and what the clients xana and
# xana-user-admin may and may not do in Keycloak and in the broker. The default
# users, the tenant admin and xana-operator: test-keycloak-xana-operator.bats.

NAMESPACE=iff
REALM=iff
KEYCLOAK_URL=http://keycloak.local/auth
NGSILD_URL=http://ngsild.local/ngsi-ld/v1
USER_SECRET=secret/credential-iff-realm-user-iff
ENTITY_ID=urn:xana-identity-test:entity-1
# a type without entities, so a test subscription never notifies its endpoint
SUBSCRIPTION_TYPE=https://industry-fusion.com/types/v0.9/XanaIdentitySubscriptionTest
TEST_USER_PREFIX=xana-identity-test-
TEST_PASSWORD=Xana-identity-test-1

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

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

password_token() {  # password_token <username> <password>: a token of the broker's client
    curl -sf -X POST "${KEYCLOAK_URL}/realms/${REALM}/protocol/openid-connect/token" \
        --data-urlencode grant_type=password --data-urlencode client_id=scorpio \
        --data-urlencode "username=$1" --data-urlencode "password=$2" \
        | jq -r .access_token
}

realm_user_token() {
    password_token realm_user "$(kubectl -n "${NAMESPACE}" get "${USER_SECRET}" -o jsonpath='{.data.password}' | base64 -d)"
}

client_token() {  # client_token <client>: the client-credentials token of a XANA client, from its Secret
    curl -sf -X POST "${KEYCLOAK_URL}/realms/${REALM}/protocol/openid-connect/token" \
        --data-urlencode grant_type=client_credentials \
        --data-urlencode "client_id=$(secret_value "keycloak-client-secret-$1" CLIENT_ID)" \
        --data-urlencode "client_secret=$(secret_value "keycloak-client-secret-$1" CLIENT_SECRET)" \
        | jq -r .access_token
}

claims() {  # claims <token>: the token's payload as JSON
    local payload
    payload=$(cut -d. -f2 <<<"$1" | tr '_-' '/+')
    while [ $(( ${#payload} % 4 )) -ne 0 ]; do payload="${payload}="; done
    base64 -d <<<"${payload}" 2>/dev/null
}

admin_api() {  # admin_api <token> <method> <path> [body]: prints the HTTP status
    local args=(-s -o "${BATS_TEST_TMPDIR}/answer" -w '%{http_code}' -X "$2" -H "Authorization: Bearer $1")
    [ $# -lt 4 ] || args+=(-H "Content-Type: application/json" -d "$4")
    curl "${args[@]}" "${KEYCLOAK_URL}/admin/realms/${REALM}$3"
}

answer() {
    cat "${BATS_TEST_TMPDIR}/answer"
}

client_uuid() {  # client_uuid <admin token> <clientId>
    admin_api "$1" GET "/clients?clientId=$2" > /dev/null
    answer | jq -r '.[0].id'
}

entity_status() {  # entity_status <token>: HTTP status of reading the test entity
    curl -s -o /dev/null -w '%{http_code}' -H "Authorization: Bearer $1" "${NGSILD_URL}/entities/${ENTITY_ID}"
}

subscription_status() {  # subscription_status <token> <subscription id>: HTTP status of creating it
    curl -s -o /dev/null -w '%{http_code}' -X POST -H "Authorization: Bearer $1" \
        -H "Content-Type: application/ld+json" "${NGSILD_URL}/subscriptions" -d "{
            \"@context\": \"https://uri.etsi.org/ngsi-ld/v1/ngsi-ld-core-context.jsonld\",
            \"id\": \"$2\",
            \"type\": \"Subscription\",
            \"entities\": [{\"type\": \"${SUBSCRIPTION_TYPE}\"}],
            \"notification\": {\"endpoint\": {\"uri\": \"http://localhost:9/xana-identity-test\", \"accept\": \"application/json\"}}}"
}

delete_subscription() {  # delete_subscription <token> <subscription id>: HTTP status of deleting it
    curl -s -o /dev/null -w '%{http_code}' -X DELETE -H "Authorization: Bearer $1" "${NGSILD_URL}/subscriptions/$2"
}

create_user() {  # create_user <admin-like token> <username>: prints the new user's id
    # the realm's user profile requires e-mail, first and last name, or sign-in is refused
    admin_api "$1" POST /users "{\"username\":\"$2\",\"enabled\":true,\"email\":\"$2@example.com\",\"firstName\":\"Test\",\"lastName\":\"$2\",\"credentials\":[{\"type\":\"password\",\"value\":\"${TEST_PASSWORD}\",\"temporary\":false}]}" > /dev/null
    admin_api "$1" GET "/users?username=$2&exact=true" > /dev/null
    answer | jq -r '.[0].id'
}

client_role() {  # client_role <token> <client uuid> <role>: the role's representation
    admin_api "$1" GET "/clients/$2/roles/$3" > /dev/null
    answer
}

# ---------------------------------------------------------------------------
# Setup: one entity to read; teardown removes it and every test user.
# ---------------------------------------------------------------------------

setup_file() {
    local token
    token=$(realm_user_token)
    curl -s -o /dev/null -X DELETE -H "Authorization: Bearer ${token}" "${NGSILD_URL}/entities/${ENTITY_ID}"
    curl -sf -o /dev/null -X POST -H "Authorization: Bearer ${token}" -H "Content-Type: application/ld+json" \
        "${NGSILD_URL}/entities/" -d "{
            \"@context\": \"https://uri.etsi.org/ngsi-ld/v1/ngsi-ld-core-context.jsonld\",
            \"id\": \"${ENTITY_ID}\",
            \"type\": \"https://industry-fusion.com/types/v0.9/XanaIdentityTest\",
            \"https://industry-fusion.com/types/v0.9/value\": {\"type\": \"Property\", \"value\": 1}}"
}

teardown_file() {
    local token id
    token=$(admin_token)
    for id in $(curl -sf -H "Authorization: Bearer ${token}" \
            "${KEYCLOAK_URL}/admin/realms/${REALM}/users?search=${TEST_USER_PREFIX}&max=100" | jq -r '.[].id'); do
        curl -s -o /dev/null -X DELETE -H "Authorization: Bearer ${token}" "${KEYCLOAK_URL}/admin/realms/${REALM}/users/${id}"
    done
    token=$(realm_user_token)
    curl -s -o /dev/null -X DELETE -H "Authorization: Bearer ${token}" "${NGSILD_URL}/entities/${ENTITY_ID}"
    for id in urn:xana-identity-test:subscription-xana urn:xana-identity-test:subscription-reader; do
        curl -s -o /dev/null -X DELETE -H "Authorization: Bearer ${token}" "${NGSILD_URL}/subscriptions/${id}"
    done
}

# ---------------------------------------------------------------------------
# Roles
# ---------------------------------------------------------------------------

@test "the realm has the realm roles kms-admin and Tenant-Admin" {
    token=$(admin_token)
    for role in kms-admin Tenant-Admin; do
        [ "$(admin_api "${token}" GET "/roles/${role}")" = 200 ]
    done
}

@test "scorpio and fuseki have Factory-Admin and Factory-Reader" {
    token=$(admin_token)
    for c in scorpio fuseki; do
        uuid=$(client_uuid "${token}" "${c}")
        for role in Factory-Admin Factory-Reader; do
            [ "$(admin_api "${token}" GET "/clients/${uuid}/roles/${role}")" = 200 ]
        done
    done
}

@test "scorpio has the client role Subscriber" {
    token=$(admin_token)
    uuid=$(client_uuid "${token}" scorpio)
    [ "$(admin_api "${token}" GET "/clients/${uuid}/roles/Subscriber")" = 200 ]
}

@test "a user who holds only Factory-Reader may not subscribe" {
    token=$(admin_token)
    id=$(create_user "${token}" "${TEST_USER_PREFIX}reader-only")
    scorpio=$(client_uuid "${token}" scorpio)
    role=$(client_role "${token}" "${scorpio}" Factory-Reader)
    [ "$(admin_api "${token}" POST "/users/${id}/role-mappings/clients/${scorpio}" "[${role}]")" = 204 ]
    user_token=$(password_token "${TEST_USER_PREFIX}reader-only" "${TEST_PASSWORD}")
    [ "$(subscription_status "${user_token}" urn:xana-identity-test:subscription-reader)" = 403 ]
}

@test "realm_user's token carries its Factory-Admin" {
    c=$(claims "$(realm_user_token)")
    jq -e '.resource_access.scorpio.roles | index("Factory-Admin")' <<<"${c}" > /dev/null
}

@test "a new realm gives realm_user no Tenant-Admin" {
    # What a new realm gets is the realm import, whatever this realm's history; tenant-admin is the
    # first superuser (test-keycloak-xana-operator.bats). That the Job doesn't add the role to an
    # existing realm is checked before and after a run in test-keycloak-xana-identity-upgrade.bats.
    import=$(kubectl -n "${NAMESPACE}" get keycloakrealmimport/iff-keycloak-realm-import -o json)
    jq -e '.spec.realm.users[] | select(.username == "realm_user")' <<<"${import}" > /dev/null
    run jq -e '.spec.realm.users[] | select(.username == "realm_user") | (.realmRoles // []) | index("Tenant-Admin")' <<<"${import}"
    [ "${status}" -ne 0 ]
}

@test "a user who holds only Tenant-Admin reads no data" {
    token=$(admin_token)
    id=$(create_user "${token}" "${TEST_USER_PREFIX}tenant-only")
    admin_api "${token}" GET /roles/Tenant-Admin > /dev/null
    [ "$(admin_api "${token}" POST "/users/${id}/role-mappings/realm" "[$(answer)]")" = 204 ]
    user_token=$(password_token "${TEST_USER_PREFIX}tenant-only" "${TEST_PASSWORD}")
    jq -e '.realm_access.roles | index("Tenant-Admin")' <<<"$(claims "${user_token}")" > /dev/null
    status=$(entity_status "${user_token}")
    [ "${status}" = 401 ] || [ "${status}" = 403 ]
}

# ---------------------------------------------------------------------------
# The xana client
# ---------------------------------------------------------------------------

@test "both XANA Secrets give working client credentials" {
    for c in xana xana-user-admin; do
        token=$(client_token "${c}")
        [ "$(jq -r .azp <<<"$(claims "${token}")")" = "${c}" ]
    done
}

@test "the xana token carries Factory-Reader and Subscriber, not Factory-Admin" {
    roles=$(jq -c '.resource_access.scorpio.roles' <<<"$(claims "$(client_token xana)")")
    jq -e 'index("Factory-Reader") and index("Subscriber")' <<<"${roles}" > /dev/null
    run jq -e 'index("Factory-Admin")' <<<"${roles}"
    [ "${status}" -ne 0 ]
}

@test "the xana token is for the MQTT broker" {
    jq -e '.aud | if type == "array" then . else [.] end | index("mqtt-broker")' \
        <<<"$(claims "$(client_token xana)")" > /dev/null
}

@test "the xana client reads an entity" {
    [ "$(entity_status "$(client_token xana)")" = 200 ]
}

@test "the xana client cannot change data" {
    status=$(curl -s -o /dev/null -w '%{http_code}' -X PATCH -H "Authorization: Bearer $(client_token xana)" \
        -H "Content-Type: application/ld+json" "${NGSILD_URL}/entities/${ENTITY_ID}/attrs" -d '{
            "@context": "https://uri.etsi.org/ngsi-ld/v1/ngsi-ld-core-context.jsonld",
            "https://industry-fusion.com/types/v0.9/value": {"type": "Property", "value": 2}}')
    [ "${status}" = 403 ]
}

@test "the xana client creates and deletes a subscription" {
    token=$(client_token xana)
    [ "$(subscription_status "${token}" urn:xana-identity-test:subscription-xana)" = 201 ]
    [ "$(delete_subscription "${token}" urn:xana-identity-test:subscription-xana)" = 204 ]
}

@test "the xana client cannot sign in users" {
    password=$(kubectl -n "${NAMESPACE}" get "${USER_SECRET}" -o jsonpath='{.data.password}' | base64 -d)
    run curl -s -X POST "${KEYCLOAK_URL}/realms/${REALM}/protocol/openid-connect/token" \
        --data-urlencode grant_type=password --data-urlencode client_id=xana \
        --data-urlencode "client_secret=$(secret_value keycloak-client-secret-xana CLIENT_SECRET)" \
        --data-urlencode username=realm_user --data-urlencode "password=${password}"
    [ "$(jq -r '.access_token // "none"' <<<"${output}")" = none ]
    [ "$(jq -r .error <<<"${output}")" = unauthorized_client ]
}

# ---------------------------------------------------------------------------
# The xana-user-admin client
# ---------------------------------------------------------------------------

@test "the user-admin client creates a user with a factory role that reads data" {
    token=$(client_token xana-user-admin)
    id=$(create_user "${token}" "${TEST_USER_PREFIX}reader")
    [ -n "${id}" ] && [ "${id}" != null ]
    scorpio=$(client_uuid "${token}" scorpio)
    role=$(client_role "${token}" "${scorpio}" Factory-Reader)
    [ "$(admin_api "${token}" POST "/users/${id}/role-mappings/clients/${scorpio}" "[${role}]")" = 204 ]
    user_token=$(password_token "${TEST_USER_PREFIX}reader" "${TEST_PASSWORD}")
    jq -e '.resource_access.scorpio.roles | index("Factory-Reader")' <<<"$(claims "${user_token}")" > /dev/null
    [ "$(entity_status "${user_token}")" = 200 ]
}

@test "the user-admin client cannot grant admin roles it does not hold" {
    admin=$(admin_token)
    id=$(create_user "${admin}" "${TEST_USER_PREFIX}escalation")
    rm=$(client_uuid "${admin}" realm-management)
    token=$(client_token xana-user-admin)
    for name in realm-admin manage-realm manage-clients; do
        role=$(client_role "${admin}" "${rm}" "${name}")
        status=$(admin_api "${token}" POST "/users/${id}/role-mappings/clients/${rm}" "[${role}]")
        [ "${status}" = 403 ]
    done
    admin_api "${admin}" GET "/users/${id}/role-mappings/clients/${rm}" > /dev/null
    [ "$(answer | jq length)" = 0 ]
}

@test "the user-admin client cannot change the realm" {
    token=$(client_token xana-user-admin)
    [ "$(admin_api "${token}" POST /clients '{"clientId":"xana-identity-test-client"}')" = 403 ]
    [ "$(admin_api "${token}" POST /roles '{"name":"xana-identity-test-role"}')" = 403 ]
}

@test "the user-admin client reads no data" {
    status=$(entity_status "$(client_token xana-user-admin)")
    [ "${status}" = 401 ] || [ "${status}" = 403 ]
}
