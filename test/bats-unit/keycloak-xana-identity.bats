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
# The platform's identity for XANA's user management (openspec
# keycloak-xana-user-management, contracts/platform-identity), as the platform's
# keycloak release renders it: the roles, realm_user as the first superuser, the
# clients xana and xana-user-admin, their Secrets, and the post-upgrade Job that
# brings an existing realm up to date; and the realm's security settings
# (helm/keycloak-realm-security): events, session limits and brute-force
# protection, with their defaults and with an installation's own values.

ROOT="${BATS_TEST_DIRNAME}/../.."

setup_file() {
    helmfile=""
    for candidate in "${RENDER_HELMFILE:-}" "${ROOT}/helm/helmfile" "$(command -v helmfile || true)"; do
        if [ -n "${candidate}" ] && [ -x "${candidate}" ] \
            && "${candidate}" --version 2>/dev/null | grep -q 'version v\?0\.'; then
            helmfile=${candidate}
            break
        fi
    done
    export RENDERED="${BATS_FILE_TMPDIR}/keycloak.yaml"
    if [ -n "${helmfile}" ]; then
        (cd "${ROOT}/helm" && "${helmfile}" -l app=keycloak template 2>/dev/null) > "${RENDERED}"
        yq -o json -I0 'select(.kind == "KeycloakRealmImport") | .spec.realm' < "${RENDERED}" > "${BATS_FILE_TMPDIR}/realm.json"
        yq -o json -I0 'select(.kind == "Secret" or .kind == "Job")' < "${RENDERED}" \
            | jq -s . > "${BATS_FILE_TMPDIR}/objects.json"
        # the same release with an installation's own security settings
        cat > "${BATS_FILE_TMPDIR}/security-values.yaml" <<'EOF_VALUES'
keycloak:
  realmSecurity:
    events:
      expirationSeconds: 604800
      types: [LOGIN_ERROR, UPDATE_PASSWORD]
    sessions:
      ssoSessionIdleTimeout: 3600
      ssoSessionMaxLifespan: 43200
    bruteForce:
      failureFactor: 5
      maxFailureWaitSeconds: 300
EOF_VALUES
        (cd "${ROOT}/helm" && "${helmfile}" --state-values-file "${BATS_FILE_TMPDIR}/security-values.yaml" \
            -l app=keycloak template 2>/dev/null) > "${BATS_FILE_TMPDIR}/custom.yaml"
        yq -o json -I0 'select(.kind == "KeycloakRealmImport") | .spec.realm' \
            < "${BATS_FILE_TMPDIR}/custom.yaml" > "${BATS_FILE_TMPDIR}/custom-realm.json"
        yq -o json -I0 'select(.kind == "Job" and .metadata.name == "keycloak-xana-identity")' \
            < "${BATS_FILE_TMPDIR}/custom.yaml" > "${BATS_FILE_TMPDIR}/custom-job.json"
    fi
}

setup() {
    [ -s "${RENDERED}" ] || skip "no helmfile 0.x (set RENDER_HELMFILE)"
}

realm() {  # realm <jq expression on the realm>
    jq -c "$1" "${BATS_FILE_TMPDIR}/realm.json"
}

client() {  # client <clientId>
    realm ".clients[] | select(.clientId == \"$1\")"
}

user() {  # user <username>
    realm ".users[] | select(.username == \"$1\")"
}

secret() {  # secret <name>
    jq -c ".[] | select(.kind == \"Secret\" and .metadata.name == \"$1\")" "${BATS_FILE_TMPDIR}/objects.json"
}

job() {
    jq -c '.[] | select(.kind == "Job" and .metadata.name == "keycloak-xana-identity")' "${BATS_FILE_TMPDIR}/objects.json"
}

# The realm's security settings as the import renders them, and as the Job's
# script sets them, comparable with each other.
SESSION_KEYS='["ssoSessionIdleTimeout","ssoSessionMaxLifespan","rememberMe"]'
BRUTE_FORCE_KEYS='["bruteForceProtected","permanentLockout","failureFactor","waitIncrementSeconds","maxFailureWaitSeconds","maxDeltaTimeSeconds","quickLoginCheckMilliSeconds","minimumQuickLoginWaitSeconds"]'
EVENT_KEYS='["eventsEnabled","eventsExpiration","enabledEventTypes","adminEventsEnabled","adminEventsDetailsEnabled"]'

import_settings() {  # import_settings <realm.json> <keys as JSON>
    jq -c --argjson k "$2" '. as $r | reduce $k[] as $key ({}; .[$key] = $r[$key])' "$1"
}

job_settings() {  # job_settings <job.json> <the command's start, e.g. kc update events/config>: its -s key=value as JSON
    jq -r '.spec.template.spec.containers[0].args | join("\n")' "$1" \
        | sed -e ':a' -e '/\\$/N; s/\\\n//; ta' \
        | grep -F "$2" | grep -oE -- "-s '?[A-Za-z]+=[^ ']+" \
        | sed -E "s/^-s '?//" \
        | jq -R -s -c 'split("\n") | map(select(length > 0) | capture("^(?<k>[^=]+)=(?<v>.*)$"))
                       | map({(.k): (.v as $v | try ($v | fromjson) catch $v)}) | add'
}

job_file() {
    job > "${BATS_FILE_TMPDIR}/job.json"
    echo "${BATS_FILE_TMPDIR}/job.json"
}

@test "the realm has the realm roles kms-admin and Tenant-Admin" {
    roles=$(realm '[.roles.realm[].name] | sort')
    [ "$(jq -c . <<<"${roles}")" = '["Tenant-Admin","kms-admin"]' ]
}

@test "the factory roles stay on scorpio and fuseki" {
    for c in scorpio fuseki; do
        names=$(realm "[.roles.client.${c}[].name]")
        jq -e 'index("Factory-Admin") and index("Factory-Reader")' <<<"${names}" > /dev/null
    done
}

@test "scorpio has the client role Subscriber, with a description" {
    role=$(realm '.roles.client.scorpio[] | select(.name == "Subscriber")')
    [ -n "${role}" ]
    [ "$(jq -r '.clientRole | tostring' <<<"${role}")" = true ]
    [ -n "$(jq -r '.description // empty' <<<"${role}")" ]
}

@test "realm_user is Tenant-Admin and keeps its roles" {
    u=$(user realm_user)
    jq -e '.realmRoles | index("Tenant-Admin")' <<<"${u}" > /dev/null
    jq -e '.clientRoles.scorpio | index("Factory-Admin")' <<<"${u}" > /dev/null
    jq -e '.clientRoles.fuseki | index("Factory-Admin")' <<<"${u}" > /dev/null
}

@test "xana and xana-user-admin are confidential clients with only the service-account flow" {
    for c in xana xana-user-admin; do
        cl=$(client "${c}")
        [ -n "${cl}" ]
        [ "$(jq -r '.publicClient | tostring' <<<"${cl}")" = false ]
        [ "$(jq -r '.serviceAccountsEnabled | tostring' <<<"${cl}")" = true ]
        for flow in standardFlowEnabled directAccessGrantsEnabled implicitFlowEnabled; do
            [ "$(jq -r ".${flow} | tostring" <<<"${cl}")" = false ]
        done
    done
}

@test "xana does not use the factory-admin scope, which would make it Factory-Admin" {
    [ -n "$(client xana)" ]
    run jq -e '.defaultClientScopes | index("factory-admin")' <<<"$(client xana)"
    [ "${status}" -ne 0 ]
    run jq -e '.optionalClientScopes // [] | index("factory-admin")' <<<"$(client xana)"
    [ "${status}" -ne 0 ]
}

@test "xana's tokens are for the MQTT broker, through the mapper scorpio has" {
    mapper() {  # mapper <clientId>: its mqtt-broker-audience mapper without the id
        jq -c '.protocolMappers[]? | select(.name == "mqtt-broker-audience") | del(.id)' <<<"$(client "$1")"
    }
    m=$(mapper xana)
    [ -n "${m}" ]
    [ "$(jq -r .protocolMapper <<<"${m}")" = oidc-audience-mapper ]
    [ "$(jq -r '.config["included.client.audience"]' <<<"${m}")" = mqtt-broker ]
    [ "$(jq -r '.config["access.token.claim"]' <<<"${m}")" = true ]
    [ "$(jq -r '.config["id.token.claim"]' <<<"${m}")" = false ]
    [ "$(jq -S . <<<"${m}")" = "$(jq -S . <<<"$(mapper scorpio)")" ]
}

@test "xana's service account holds exactly scorpio's Factory-Reader and Subscriber" {
    u=$(user service-account-xana)
    [ "$(jq -r .serviceAccountClientId <<<"${u}")" = xana ]
    [ "$(jq -c '.clientRoles | del(.account) | to_entries | map(select(.value | length > 0)) | from_entries' <<<"${u}")" \
        = '{"scorpio":["Factory-Reader","Subscriber"]}' ]
    [ "$(jq -c '(.realmRoles // []) - ["offline_access", "uma_authorization"]' <<<"${u}")" = '[]' ]
}

@test "xana-user-admin's service account holds exactly the five user-management roles" {
    u=$(user service-account-xana-user-admin)
    [ "$(jq -r .serviceAccountClientId <<<"${u}")" = xana-user-admin ]
    [ "$(jq -c '.clientRoles["realm-management"] | sort' <<<"${u}")" \
        = '["manage-users","query-users","view-clients","view-realm","view-users"]' ]
    [ "$(jq -c '.clientRoles | del(.account) | del(.["realm-management"]) | to_entries | map(select(.value | length > 0))' <<<"${u}")" = '[]' ]
    [ "$(jq -c '(.realmRoles // []) - ["offline_access", "uma_authorization"]' <<<"${u}")" = '[]' ]
}

@test "each XANA client's Secret has its id and secret and is backed up" {
    for c in xana xana-user-admin; do
        s=$(secret "keycloak-client-secret-${c}")
        [ "$(jq -r .apiVersion <<<"${s}")" = v1 ]
        [ "$(jq -r '.data.CLIENT_ID | @base64d' <<<"${s}")" = "${c}" ]
        [ "$(jq -r '.data.CLIENT_SECRET | @base64d | length' <<<"${s}")" -ge 32 ]
        [ "$(jq -r '.metadata.labels["velero-backup"]' <<<"${s}")" = true ]
    done
}

@test "the import gives each client the secret of its Secret" {
    for c in xana xana-user-admin; do
        [ -n "$(client "${c}")" ]
        [ "$(jq -r .secret <<<"$(client "${c}")")" \
            = "$(jq -r '.data.CLIENT_SECRET | @base64d' <<<"$(secret "keycloak-client-secret-${c}")")" ]
    done
}

@test "the two clients have different secrets" {
    [ "$(jq -r .data.CLIENT_SECRET <<<"$(secret keycloak-client-secret-xana)")" \
        != "$(jq -r .data.CLIENT_SECRET <<<"$(secret keycloak-client-secret-xana-user-admin)")" ]
}

@test "a post-upgrade hook Job brings an existing realm up to date" {
    j=$(job)
    [ -n "${j}" ]
    [ "$(jq -r '.metadata.annotations["helm.sh/hook"]' <<<"${j}")" = post-upgrade ]
    [ "$(jq -r '.metadata.annotations["helm.sh/hook-delete-policy"]' <<<"${j}")" = before-hook-creation,hook-succeeded ]
}

@test "the Job's only credentials are the initial admin and the two client Secrets" {
    refs=$(jq -c '[.spec.template.spec.containers[].env[]?.valueFrom.secretKeyRef.name] | unique' <<<"$(job)")
    [ "${refs}" = '["keycloak-client-secret-xana","keycloak-client-secret-xana-user-admin","keycloak-initial-admin"]' ]
}

@test "the Job creates Subscriber on scorpio and gives it to xana, also when xana exists" {
    [ -n "$(job)" ]
    script=$(jq -r '.spec.template.spec.containers[0].args | join("\n")' <<<"$(job)")
    grep -qE 'client_role "\$\{SCORPIO\}" Subscriber "[^"]+"' <<<"${script}"
    # the mapping follows service_client, which returns 0 for a client that exists
    # shellcheck disable=SC2016  # the Job's script is matched literally, not expanded
    grep -A3 'if service_client "${XANA_ID}"' <<<"${script}" \
        | grep -qE -- '--cclientid "\$\{SCORPIO\}" --rolename Factory-Reader --rolename Subscriber'
}

@test "the Job adds the mqtt-broker audience mapper to a xana that has none of that name" {
    [ -n "$(job)" ]
    script=$(jq -r '.spec.template.spec.containers[0].args | join("\n")' <<<"$(job)")
    grep -qx 'MQTT_BROKER="mqtt-broker"' <<<"${script}"
    # looked up by name on every run, so a retry or a second run adds nothing
    grep -qE 'kc get "clients/\$\{id\}/protocol-mappers/models"' <<<"${script}"
    grep -qE 'grep -qx mqtt-broker-audience' <<<"${script}"
    grep -qE 'kc create "clients/\$\{id\}/protocol-mappers/models"' <<<"${script}"
    # shellcheck disable=SC2016  # the Job's script is matched literally, not expanded
    body=$(sed -n '/<<EOF_MAPPER/,/^EOF_MAPPER/p' <<<"${script}" | sed '1d;$d' | sed 's/\${MQTT_BROKER}/mqtt-broker/')
    [ "$(jq -c '{name, protocol, protocolMapper, config}' <<<"${body}")" \
        = '{"name":"mqtt-broker-audience","protocol":"openid-connect","protocolMapper":"oidc-audience-mapper","config":{"included.client.audience":"mqtt-broker","access.token.claim":"true","id.token.claim":"false"}}' ]
    grep -q 'mapper mqtt-broker-audience added' <<<"${script}"
}

@test "the Job's script neither traces nor prints a secret" {
    [ -n "$(job)" ]
    script=$(jq -r '.spec.template.spec.containers[0].args | join("\n")' <<<"$(job)")
    run ! grep -qE 'set -[a-z]*x|set -o xtrace' <<<"${script}"
    run ! grep -qE 'echo[^|]*\$\{?(TOKEN|ADMIN_PASSWORD|[A-Z_]*SECRET)' <<<"${script}"
}

@test "the Job's script passes shellcheck" {
    command -v shellcheck > /dev/null || skip "no shellcheck"
    [ -n "$(job)" ]
    jq -r '.spec.template.spec.containers[0].args | join("\n")' <<<"$(job)" > "${BATS_TEST_TMPDIR}/job.sh"
    shellcheck -s sh "${BATS_TEST_TMPDIR}/job.sh"
}

# ---------------------------------------------------------------------------
# The realm's security settings (helm/keycloak-realm-security)
# ---------------------------------------------------------------------------

@test "the realm records the security events for 30 days, and admin events without their bodies" {
    [ "$(import_settings "${BATS_FILE_TMPDIR}/realm.json" "${EVENT_KEYS}")" \
        = '{"eventsEnabled":true,"eventsExpiration":2592000,"enabledEventTypes":["LOGIN","LOGIN_ERROR","LOGOUT","LOGOUT_ERROR","CODE_TO_TOKEN_ERROR","REFRESH_TOKEN_ERROR","CLIENT_LOGIN_ERROR","UPDATE_PASSWORD","UPDATE_PASSWORD_ERROR","RESET_PASSWORD","RESET_PASSWORD_ERROR","SEND_RESET_PASSWORD","UPDATE_EMAIL","UPDATE_PROFILE","UPDATE_TOTP","REMOVE_TOTP","EXECUTE_ACTIONS","IMPERSONATE","DELETE_ACCOUNT"],"adminEventsEnabled":true,"adminEventsDetailsEnabled":false}' ]
    # the existing listener stays
    [ "$(realm .eventsListeners)" = '["jboss-logging"]' ]
}

@test "the event types leave out the routine successful refreshes and client sign-ins" {
    for t in REFRESH_TOKEN CODE_TO_TOKEN CLIENT_LOGIN; do
        run jq -e --arg t "${t}" '.enabledEventTypes | index($t)' "${BATS_FILE_TMPDIR}/realm.json"
        [ "${status}" -ne 0 ]
    done
}

@test "an interactive session ends after 8 hours idle and 24 hours, offline sessions keep 30 days" {
    [ "$(import_settings "${BATS_FILE_TMPDIR}/realm.json" "${SESSION_KEYS}")" \
        = '{"ssoSessionIdleTimeout":28800,"ssoSessionMaxLifespan":86400,"rememberMe":false}' ]
    [ "$(realm '[.ssoSessionIdleTimeoutRememberMe, .ssoSessionMaxLifespanRememberMe]')" = '[0,0]' ]
    [ "$(realm '[.offlineSessionIdleTimeout, .offlineSessionMaxLifespanEnabled]')" = '[2592000,false]' ]
}

@test "the device client's refresh tokens are offline tokens, through its default scope offline_access" {
    jq -e '.defaultClientScopes | index("offline_access")' <<<"$(client device)" > /dev/null
    jq -e '.defaultRoles | index("offline_access")' "${BATS_FILE_TMPDIR}/realm.json" > /dev/null
}

@test "repeated wrong passwords lock a user for a while, never for good" {
    [ "$(import_settings "${BATS_FILE_TMPDIR}/realm.json" "${BRUTE_FORCE_KEYS}")" \
        = '{"bruteForceProtected":true,"permanentLockout":false,"failureFactor":10,"waitIncrementSeconds":60,"maxFailureWaitSeconds":900,"maxDeltaTimeSeconds":43200,"quickLoginCheckMilliSeconds":1000,"minimumQuickLoginWaitSeconds":60}' ]
}

@test "the Job sets the import's session and brute-force settings on an existing realm" {
    [ -n "$(job)" ]
    f=$(job_file)
    # shellcheck disable=SC2016  # the Job's script is matched literally, not expanded
    [ "$(job_settings "${f}" 'kc update "realms/${REALM}"')" \
        = "$(import_settings "${BATS_FILE_TMPDIR}/realm.json" "$(jq -c -n --argjson a "${SESSION_KEYS}" --argjson b "${BRUTE_FORCE_KEYS}" '$a + $b')")" ]
}

@test "the Job sets the import's event settings on an existing realm, and not its listeners" {
    [ -n "$(job)" ]
    f=$(job_file)
    [ "$(job_settings "${f}" 'kc update events/config')" = "$(import_settings "${BATS_FILE_TMPDIR}/realm.json" "${EVENT_KEYS}")" ]
    script=$(jq -r '.spec.template.spec.containers[0].args | join("\n")' "${f}")
    run ! grep -q eventsListeners <<<"${script}"
    # update merges into the live representation; --no-merge would reset the rest
    run ! grep -q -- '--no-merge' <<<"${script}"
}

@test "an installation's own security values reach the realm import" {
    [ -s "${BATS_FILE_TMPDIR}/custom-realm.json" ]
    c="${BATS_FILE_TMPDIR}/custom-realm.json"
    [ "$(jq -c '[.ssoSessionIdleTimeout, .ssoSessionMaxLifespan, .eventsExpiration, .enabledEventTypes, .failureFactor, .maxFailureWaitSeconds]' "${c}")" \
        = '[3600,43200,604800,["LOGIN_ERROR","UPDATE_PASSWORD"],5,300]' ]
    # the values not overridden keep their defaults
    [ "$(jq -c '[.waitIncrementSeconds, .bruteForceProtected, .adminEventsDetailsEnabled]' "${c}")" = '[60,true,false]' ]
}

@test "an installation's own security values reach the Job" {
    [ -s "${BATS_FILE_TMPDIR}/custom-job.json" ]
    c="${BATS_FILE_TMPDIR}/custom-realm.json"
    # shellcheck disable=SC2016  # the Job's script is matched literally, not expanded
    [ "$(job_settings "${BATS_FILE_TMPDIR}/custom-job.json" 'kc update "realms/${REALM}"')" \
        = "$(import_settings "${c}" "$(jq -c -n --argjson a "${SESSION_KEYS}" --argjson b "${BRUTE_FORCE_KEYS}" '$a + $b')")" ]
    [ "$(job_settings "${BATS_FILE_TMPDIR}/custom-job.json" 'kc update events/config')" = "$(import_settings "${c}" "${EVENT_KEYS}")" ]
}
