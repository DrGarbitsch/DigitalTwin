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
# The security settings of the realm iff on a running platform (openspec
# keycloak-xana-user-management, helm/keycloak-realm-security): events,
# session limits and brute-force protection. Every test works on users and a
# client of its own, named with TEST_PREFIX, never on realm_user, and removes
# them afterwards; the realm's settings are only read, so the short idle
# timeout of the session test is a client attribute of the test's own client.

NAMESPACE=iff
REALM=iff
KEYCLOAK_URL=http://keycloak.local/auth
TEST_PREFIX=realm-security-test-
TEST_PASSWORD=Realm-security-test-1
WRONG_PASSWORD=Realm-security-wrong-1
IDLE_CLIENT=${TEST_PREFIX}idle
IDLE_SECONDS=5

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

api() {  # api <method> <path> [body]: prints the HTTP status, the answer is in answer
    local args=(-s -o "${BATS_TEST_TMPDIR}/answer" -w '%{http_code}' -X "$1" -H "Authorization: Bearer ${TOKEN}")
    [ $# -lt 3 ] || args+=(-H "Content-Type: application/json" -d "$3")
    curl "${args[@]}" "${KEYCLOAK_URL}/admin/realms/${REALM}$2"
}

answer() {
    cat "${BATS_TEST_TMPDIR}/answer"
}

sign_in() {  # sign_in <client> <username> <password>: the token endpoint's answer to a password grant
    curl -s -X POST "${KEYCLOAK_URL}/realms/${REALM}/protocol/openid-connect/token" \
        --data-urlencode grant_type=password --data-urlencode "client_id=$1" \
        --data-urlencode "username=$2" --data-urlencode "password=$3"
}

refresh() {  # refresh <client> <refresh token>: the token endpoint's answer to a refresh grant
    curl -s -X POST "${KEYCLOAK_URL}/realms/${REALM}/protocol/openid-connect/token" \
        --data-urlencode grant_type=refresh_token --data-urlencode "client_id=$1" \
        --data-urlencode "refresh_token=$2"
}

claims() {  # claims <token>: the token's payload as JSON
    local payload
    payload=$(cut -d. -f2 <<<"$1" | tr '_-' '/+')
    while [ $(( ${#payload} % 4 )) -ne 0 ]; do payload="${payload}="; done
    base64 -d <<<"${payload}" 2>/dev/null
}

create_user() {  # create_user <name>: prints the new user's id
    local name="${TEST_PREFIX}$1"
    # the realm's user profile requires e-mail, first and last name, or sign-in is refused
    api POST /users "{\"username\":\"${name}\",\"enabled\":true,\"email\":\"${name}@example.com\",\"firstName\":\"Test\",\"lastName\":\"${name}\",\"credentials\":[{\"type\":\"password\",\"value\":\"${TEST_PASSWORD}\",\"temporary\":false}]}" > /dev/null
    api GET "/users?username=${name}&exact=true" > /dev/null
    answer | jq -r '.[0].id'
}

until_found() {  # until_found <path> <jq filter>: waits up to 20 s until the filter on the answer holds
    for _ in $(seq 1 20); do
        api GET "$1" > /dev/null
        if answer | jq -e "$2" > /dev/null; then return 0; fi
        sleep 1
    done
    return 1
}

remove_test_objects() {  # every test user, with its brute-force state, and the test client
    local id
    api GET "/users?search=${TEST_PREFIX}&max=100" > /dev/null
    for id in $(answer | jq -r '.[].id'); do
        api DELETE "/attack-detection/brute-force/users/${id}" > /dev/null
        api DELETE "/users/${id}" > /dev/null
    done
    api GET "/clients?clientId=${IDLE_CLIENT}" > /dev/null
    for id in $(answer | jq -r '.[].id'); do
        api DELETE "/clients/${id}" > /dev/null
    done
}

setup_file() {
    BATS_TEST_TMPDIR="${BATS_FILE_TMPDIR}" TOKEN=$(admin_token) remove_test_objects
}

teardown_file() {
    BATS_TEST_TMPDIR="${BATS_FILE_TMPDIR}" TOKEN=$(admin_token) remove_test_objects
}

setup() {
    TOKEN=$(admin_token)
}

teardown() {
    remove_test_objects
}

# ---------------------------------------------------------------------------
# Settings
# ---------------------------------------------------------------------------

@test "the realm has the configured session and brute-force settings" {
    [ "$(api GET "")" = 200 ]
    [ "$(answer | jq -c '[.ssoSessionIdleTimeout, .ssoSessionMaxLifespan, .rememberMe, .offlineSessionIdleTimeout]')" \
        = '[28800,86400,false,2592000]' ]
    [ "$(answer | jq -c '[.bruteForceProtected, .permanentLockout, .failureFactor, .waitIncrementSeconds, .maxFailureWaitSeconds, .maxDeltaTimeSeconds]')" \
        = '[true,false,10,60,900,43200]' ]
}

@test "the realm records events for 30 days, and admin events without details" {
    [ "$(api GET /events/config)" = 200 ]
    [ "$(answer | jq -c '[.eventsEnabled, .eventsExpiration, .adminEventsEnabled, .adminEventsDetailsEnabled]')" \
        = '[true,2592000,true,false]' ]
    answer | jq -e '.enabledEventTypes | index("LOGIN_ERROR") and index("UPDATE_PASSWORD")' > /dev/null
    answer | jq -e '.eventsListeners | index("jboss-logging")' > /dev/null
}

# ---------------------------------------------------------------------------
# Events
# ---------------------------------------------------------------------------

@test "a failed sign-in is a LOGIN_ERROR event of that user" {
    id=$(create_user login-error)
    [ -n "${id}" ] && [ "${id}" != null ]
    run sign_in scorpio "${TEST_PREFIX}login-error" "${WRONG_PASSWORD}"
    [ "$(jq -r '.access_token // "none"' <<<"${output}")" = none ]
    until_found "/events?type=LOGIN_ERROR&user=${id}" 'length > 0 and all(.type == "LOGIN_ERROR")'
}

@test "an admin password reset is an admin event without its request body" {
    id=$(create_user admin-event)
    [ "$(api PUT "/users/${id}/reset-password" '{"type":"password","value":"Realm-security-reset-2","temporary":false}')" = 204 ]
    until_found "/admin-events?resourceTypes=USER&max=200" \
        "map(select(.resourcePath == \"users/${id}/reset-password\")) | length > 0"
    answer | jq -e --arg p "users/${id}/reset-password" \
        'map(select(.resourcePath == $p)) | all(.representation == null)' > /dev/null
    run ! grep -q Realm-security-reset-2 "${BATS_TEST_TMPDIR}/answer"
}

# ---------------------------------------------------------------------------
# Brute-force protection
# ---------------------------------------------------------------------------

@test "too many wrong passwords lock the user for a while, and an administrator unlocks it" {
    id=$(create_user lockout)
    user="${TEST_PREFIX}lockout"
    api GET "" > /dev/null
    failures=$(answer | jq -r .failureFactor)
    [ "${failures}" -gt 0 ]
    for _ in $(seq 1 "${failures}"); do
        sign_in scorpio "${user}" "${WRONG_PASSWORD}" > /dev/null
        # slower than the quick-login check, so the failure factor is what locks the user
        sleep 1.2
    done
    # now even the right password is refused
    run sign_in scorpio "${user}" "${TEST_PASSWORD}"
    [ "$(jq -r '.access_token // "none"' <<<"${output}")" = none ]
    [ "$(api GET "/attack-detection/brute-force/users/${id}")" = 200 ]
    answer | jq -e '.disabled == true' > /dev/null
    # unlocking ends the lockout at once
    [ "$(api DELETE "/attack-detection/brute-force/users/${id}")" = 204 ]
    run sign_in scorpio "${user}" "${TEST_PASSWORD}"
    [ "$(jq -r '.access_token // "none"' <<<"${output}")" != none ]
}

# ---------------------------------------------------------------------------
# Sessions
# ---------------------------------------------------------------------------

@test "a session idle longer than its timeout cannot be refreshed" {
    # a client of the test's own with a short idle timeout, so the realm's limits stay as they are;
    # without offline_access among its scopes, so its refresh token is not an offline token
    [ "$(api POST /clients "{\"clientId\":\"${IDLE_CLIENT}\",\"publicClient\":true,\"standardFlowEnabled\":false,\"directAccessGrantsEnabled\":true,\"defaultClientScopes\":[],\"optionalClientScopes\":[],\"attributes\":{\"client.session.idle.timeout\":\"${IDLE_SECONDS}\"}}")" = 201 ]
    create_user idle > /dev/null
    run sign_in "${IDLE_CLIENT}" "${TEST_PREFIX}idle" "${TEST_PASSWORD}"
    rt=$(jq -r '.refresh_token // empty' <<<"${output}")
    [ -n "${rt}" ]
    c=$(claims "${rt}")
    [ "$(jq -r .typ <<<"${c}")" = Refresh ]
    [ "$(jq -r '.exp - .iat' <<<"${c}")" -le "${IDLE_SECONDS}" ]
    # within the idle time a refresh works
    run refresh "${IDLE_CLIENT}" "${rt}"
    rt=$(jq -r '.refresh_token // empty' <<<"${output}")
    [ -n "${rt}" ]
    sleep $(( IDLE_SECONDS + 3 ))
    run refresh "${IDLE_CLIENT}" "${rt}"
    [ "$(jq -r '.access_token // "none"' <<<"${output}")" = none ]
    [ "$(jq -r .error <<<"${output}")" = invalid_grant ]
}

@test "a device's refresh token is an offline token, which the session limits do not end" {
    create_user device > /dev/null
    # the password grant of the device onboarding (NgsildAgent util/get-onboarding-token.sh)
    run sign_in device "${TEST_PREFIX}device" "${TEST_PASSWORD}"
    rt=$(jq -r '.refresh_token // empty' <<<"${output}")
    [ -n "${rt}" ]
    [ "$(jq -r .typ <<<"$(claims "${rt}")")" = Offline ]
}

@test "a scorpio password grant's refresh token is an offline token too" {
    create_user scorpio > /dev/null
    run sign_in scorpio "${TEST_PREFIX}scorpio" "${TEST_PASSWORD}"
    rt=$(jq -r '.refresh_token // empty' <<<"${output}")
    [ -n "${rt}" ]
    [ "$(jq -r .typ <<<"$(claims "${rt}")")" = Offline ]
}
