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
# keycloak release renders it: the roles, the default users and the tenant admin
# with their Secrets, the clients xana, xana-user-admin and xana-operator, their
# Secrets, and the post-upgrade Job that brings an existing realm up to date; and
# the realm's security settings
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
  defaultUsers:
    enabled: false
  tenantAdmin:
    enabled: false
  xanaOperator:
    loginTheme: keycloak
EOF_VALUES
        # an environment's own redirect URIs of xana-operator; the state values file
        # cannot override those of the local environment file, so they are set here
        (cd "${ROOT}/helm" && "${helmfile}" --state-values-file "${BATS_FILE_TMPDIR}/security-values.yaml" \
            -l app=keycloak template \
            --set 'keycloak.xanaOperator.redirectUris={https://xana.example.com/api/auth/callback,https://xana.example.com/other/callback}' \
            --set 'keycloak.xanaOperator.postLogoutRedirectUris={https://xana.example.com/}' \
            2>/dev/null) > "${BATS_FILE_TMPDIR}/custom.yaml"
        yq -o json -I0 'select(.kind == "KeycloakRealmImport") | .spec.realm' \
            < "${BATS_FILE_TMPDIR}/custom.yaml" > "${BATS_FILE_TMPDIR}/custom-realm.json"
        yq -o json -I0 'select(.kind == "Job" and .metadata.name == "keycloak-xana-identity")' \
            < "${BATS_FILE_TMPDIR}/custom.yaml" > "${BATS_FILE_TMPDIR}/custom-job.json"
        yq -o json -I0 'select(.kind == "Secret")' < "${BATS_FILE_TMPDIR}/custom.yaml" \
            | jq -s . > "${BATS_FILE_TMPDIR}/custom-secrets.json"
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

# shellcheck disable=SC2016 # the ${id} and ${REALM} of the Job script are matched literally
operator_job_settings() {  # operator_job_settings <job script>: the -s values of the Job's update of xana-operator, as the client's JSON
    sed -e ':a' -e '/\\$/N; s/\\\n//; ta' <<<"$1" | grep -F 'kc update "clients/${id}" -r "${REALM}" -s ' \
        | python3 -c '
import json, shlex, sys
args = shlex.split(sys.stdin.read())
out = {}
for flag, value in zip(args, args[1:]):
    if flag != "-s":
        continue
    key, _, raw = value.partition("=")
    if key.startswith("attributes."):
        out.setdefault("attributes", {})[key[len("attributes."):].strip(chr(34))] = raw
        continue
    try:
        out[key] = json.loads(raw)
    except ValueError:
        out[key] = raw
print(json.dumps(out, separators=(",", ":")))'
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

@test "realm_user is no Tenant-Admin on a new realm and keeps its roles" {
    u=$(user realm_user)
    [ -n "${u}" ]
    run jq -e '.realmRoles | index("Tenant-Admin")' <<<"${u}"
    [ "${status}" -ne 0 ]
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
    # kept after a successful run, so that `kubectl logs job/keycloak-xana-identity` shows
    # the last run's lines until the next upgrade replaces the Job
    [ "$(jq -r '.metadata.annotations["helm.sh/hook-delete-policy"]' <<<"${j}")" = before-hook-creation ]
}

@test "the Job's only credentials are the initial admin, the three client Secrets and the users' Secrets" {
    refs=$(jq -c '[.spec.template.spec.containers[].env[]?.valueFrom.secretKeyRef.name] | unique' <<<"$(job)")
    [ "${refs}" = '["credential-iff-factory-admin","credential-iff-factory-reader","credential-iff-kms-deployer-user","credential-iff-tenant-admin","keycloak-client-secret-xana","keycloak-client-secret-xana-operator","keycloak-client-secret-xana-user-admin","keycloak-initial-admin"]' ]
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

# ---------------------------------------------------------------------------
# The default users and the tenant admin (contracts/platform-identity)
# ---------------------------------------------------------------------------

DEFAULT_USERS='{
  "factory-admin": {"realmRoles": ["offline_access"], "clientRoles": {"scorpio": ["Factory-Admin"], "fuseki": ["Factory-Admin"]}},
  "factory-reader": {"realmRoles": ["offline_access"], "clientRoles": {"scorpio": ["Factory-Reader"], "fuseki": ["Factory-Reader"]}},
  "kms-deployer-user": {"realmRoles": ["kms-admin", "offline_access"], "clientRoles": {}},
  "tenant-admin": {"realmRoles": ["Tenant-Admin"], "clientRoles": {}}
}'

script() {  # the Job's script
    jq -r '.spec.template.spec.containers[0].args | join("\n")' <<<"$(job)"
}

user_roles() {  # user_roles <username>: its realm and client roles in the import, sorted
    jq -c '{realmRoles: ((.realmRoles // []) | sort), clientRoles: ((.clientRoles // {}) | map_values(sort))}' <<<"$(user "$1")"
}

@test "the default users and the tenant admin have exactly their roles" {
    for u in factory-admin factory-reader kms-deployer-user tenant-admin; do
        [ -n "$(user "${u}")" ]
        [ "$(user_roles "${u}" | jq -S -c .)" = "$(jq -S -c --arg u "${u}" '.[$u] | {realmRoles: (.realmRoles | sort), clientRoles: (.clientRoles | map_values(sort))}' <<<"${DEFAULT_USERS}")" ]
    done
}

@test "each default user has a profile Keycloak asks nothing about" {
    for u in factory-admin factory-reader kms-deployer-user tenant-admin; do
        r=$(user "${u}")
        [ "$(jq -r .enabled <<<"${r}")" = true ]
        [ -n "$(jq -r '.firstName // empty' <<<"${r}")" ]
        [ -n "$(jq -r '.lastName // empty' <<<"${r}")" ]
        [ "$(jq -r .email <<<"${r}")" = "${u}@example.com" ]
        [ "$(jq -r .emailVerified <<<"${r}")" = true ]
    done
}

@test "the default users have permanent passwords from their Secrets and no required action" {
    for u in factory-admin factory-reader kms-deployer-user; do
        r=$(user "${u}")
        [ "$(jq -c '.requiredActions // []' <<<"${r}")" = '[]' ]
        [ "$(jq -c '[.credentials[] | {type, temporary: (.temporary // false)}]' <<<"${r}")" = '[{"type":"password","temporary":false}]' ]
        [ "$(jq -r '.credentials[0].value' <<<"${r}")" = "$(jq -r '.data.password | @base64d' <<<"$(secret "credential-iff-${u}")")" ]
    done
}

@test "the tenant admin has a one-time password from its Secret and must change it" {
    r=$(user tenant-admin)
    [ "$(jq -c .requiredActions <<<"${r}")" = '["UPDATE_PASSWORD"]' ]
    [ "$(jq -c '[.credentials[] | {type, temporary}]' <<<"${r}")" = '[{"type":"password","temporary":true}]' ]
    [ "$(jq -r '.credentials[0].value' <<<"${r}")" = "$(jq -r '.data.password | @base64d' <<<"$(secret credential-iff-tenant-admin)")" ]
}

@test "each user's Secret has its username and an own generated password, and is backed up" {
    passwords=()
    for u in factory-admin factory-reader kms-deployer-user tenant-admin; do
        s=$(secret "credential-iff-${u}")
        [ "$(jq -r .apiVersion <<<"${s}")" = v1 ]
        [ "$(jq -r '.data.username | @base64d' <<<"${s}")" = "${u}" ]
        [ "$(jq -r '.data.password | @base64d | length' <<<"${s}")" -ge 32 ]
        [ "$(jq -r '.metadata.labels["velero-backup"]' <<<"${s}")" = true ]
        passwords+=("$(jq -r .data.password <<<"${s}")")
    done
    [ "$(printf '%s\n' "${passwords[@]}" | sort -u | wc -l)" -eq 4 ]
}

@test "turned off, there are neither default users, a tenant admin, nor their Secrets" {
    [ -s "${BATS_FILE_TMPDIR}/custom-realm.json" ]
    for u in factory-admin factory-reader kms-deployer-user tenant-admin; do
        [ -z "$(jq -c --arg u "${u}" '.users[] | select(.username == $u)' "${BATS_FILE_TMPDIR}/custom-realm.json")" ]
        [ -z "$(jq -c --arg n "credential-iff-${u}" '.[] | select(.metadata.name == $n)' "${BATS_FILE_TMPDIR}/custom-secrets.json")" ]
        run grep -qE -- "default_user ${u} |--uusername ${u} |credential-iff-${u}" <<<"$(jq -c . "${BATS_FILE_TMPDIR}/custom-job.json")"
        [ "${status}" -ne 0 ]
    done
    # realm_user and its Secret stay
    [ -n "$(jq -c '.users[] | select(.username == "realm_user")' "${BATS_FILE_TMPDIR}/custom-realm.json")" ]
}

@test "the Job creates a missing user with the password of its Secret, temporary only for the tenant admin" {
    [ -n "$(job)" ]
    s=$(script)
    for u in factory-admin factory-reader kms-deployer-user; do
        grep -qE "^ *default_user ${u} [A-Za-z]+ [A-Za-z]+ \"\\\$\{PASSWORD_[A-Z_]+\}\" false$" <<<"${s}"
    done
    grep -qE '^ *default_user tenant-admin [A-Za-z]+ [A-Za-z]+ "\$\{PASSWORD_TENANT_ADMIN\}" true$' <<<"${s}"
    # each password variable comes from the user's own Secret
    for u in factory-admin factory-reader kms-deployer-user tenant-admin; do
        var=PASSWORD_$(tr 'a-z-' 'A-Z_' <<<"${u}")
        [ "$(jq -c --arg v "${var}" '.spec.template.spec.containers[0].env[] | select(.name == $v) | .valueFrom.secretKeyRef' <<<"$(job)")" \
            = "{\"name\":\"credential-iff-${u}\",\"key\":\"password\"}" ]
    done
}

@test "the Job never sets the password of a user that exists" {
    [ -n "$(job)" ]
    s=$(script)
    # the password goes only into the creation of a user that is missing
    run grep -q 'set-password\|reset-password' <<<"${s}"
    [ "${status}" -ne 0 ]
    body=$(sed -n '/^ *default_user() {/,/^ *}/p' <<<"${s}")
    grep -qF 'exists, password not changed' <<<"${body}"
    grep -q 'kc create users' <<<"${body}"
    grep -q 'requiredActions' <<<"${body}"
}

@test "the Job logs whether it added a default user with its Secret's password or found it existing" {
    [ -n "$(job)" ]
    s=$(script)
    body=$(sed -n '/^ *default_user() {/,/^ *}/p' <<<"${s}")
    # shellcheck disable=SC2016  # the Job's script is matched literally, not expanded
    grep -qF 'echo "user $1: exists, password not changed; the password in Secret credential-iff-$1 may not apply to it"' <<<"${body}"
    # shellcheck disable=SC2016
    grep -qF 'echo "user $1: added with the password of Secret credential-iff-$1${note}"' <<<"${body}"
    grep -qF "note=' (one-time: Keycloak asks for a new one at the first sign-in)'" <<<"${body}"
    # the old lines are gone, the roles line stays
    run grep -qE 'present, its password left as it is|added \(password temporary' <<<"${s}"
    [ "${status}" -ne 0 ]
    for u in factory-admin factory-reader kms-deployer-user tenant-admin; do
        grep -qx " *echo \"user ${u}: holds its roles\"" <<<"${s}"
    done
    # the Secret named in the log is the one the password comes from
    for u in factory-admin factory-reader kms-deployer-user tenant-admin; do
        var=PASSWORD_$(tr 'a-z-' 'A-Z_' <<<"${u}")
        grep -qE "^ *default_user ${u} .*\"\\\$\{${var}\}\"" <<<"${s}"
        [ "$(jq -r --arg v "${var}" '.spec.template.spec.containers[0].env[] | select(.name == $v) | .valueFrom.secretKeyRef.name' <<<"$(job)")" \
            = "credential-iff-${u}" ]
    done
}

@test "turned on, the Job has a part for each default user (the negative test above is not vacuous)" {
    [ -n "$(job)" ]
    for u in factory-admin factory-reader kms-deployer-user tenant-admin; do
        grep -qE -- "default_user ${u} |--uusername ${u} |credential-iff-${u}" <<<"$(job)"
    done
}

@test "the Job gives each default user and the tenant admin the roles of the import" {
    [ -n "$(job)" ]
    s=$(script)
    for u in factory-admin factory-reader kms-deployer-user tenant-admin; do
        got=$(grep -E -- "--uusername ${u} " <<<"${s}" | sed -E 's/.*--uusername [^ ]+ //' \
            | jq -R -s -c 'split("\n") | map(select(length > 0)
                | capture("^(--cclientid (?<c>[^ ]+) )?--rolename (?<r>[^ ]+)$"))
                | {realmRoles: (map(select(.c == null) | .r) | sort),
                   clientRoles: (map(select(.c != null)) | group_by(.c) | map({key: .[0].c, value: (map(.r) | sort)}) | from_entries)}')
        [ "$(jq -S -c . <<<"${got}")" = "$(user_roles "${u}" | jq -S -c .)" ]
    done
}

@test "the Job no longer gives realm_user Tenant-Admin" {
    [ -n "$(job)" ]
    run grep -E -- '--uusername "?\$\{REALM_USER\}"? .*Tenant-Admin' <<<"$(script)"
    [ "${status}" -ne 0 ]
}

# ---------------------------------------------------------------------------
# XANA's operator client (contracts/platform-identity)
# ---------------------------------------------------------------------------

OPERATOR_SCOPE='{"realm":["Tenant-Admin","kms-admin"],"scorpio":["Factory-Admin","Factory-Reader","Subscriber"],"fuseki":["Factory-Admin","Factory-Reader"]}'

@test "xana-operator is confidential, with only the standard flow and PKCE S256" {
    c=$(client xana-operator)
    [ -n "${c}" ]
    [ "$(jq -c '{publicClient, standardFlowEnabled, implicitFlowEnabled, directAccessGrantsEnabled, serviceAccountsEnabled, fullScopeAllowed, frontchannelLogout}' <<<"${c}")" \
        = '{"publicClient":false,"standardFlowEnabled":true,"implicitFlowEnabled":false,"directAccessGrantsEnabled":false,"serviceAccountsEnabled":false,"fullScopeAllowed":false,"frontchannelLogout":false}' ]
    [ "$(jq -r '.attributes["pkce.code.challenge.method"]' <<<"${c}")" = S256 ]
    [ "$(jq -r '.attributes["oauth2.device.authorization.grant.enabled"]' <<<"${c}")" = false ]
    [ "$(jq -r '.attributes["oidc.ciba.grant.enabled"]' <<<"${c}")" = false ]
}

@test "xana-operator redirects only to the local environment's XANA, without wildcards" {
    c=$(client xana-operator)
    [ "$(jq -c .redirectUris <<<"${c}")" = '["http://xana.local/api/auth/callback"]' ]
    [ "$(jq -r '.attributes["post.logout.redirect.uris"]' <<<"${c}")" = 'http://xana.local/' ]
    [ "$(jq -c '.webOrigins // []' <<<"${c}")" = '[]' ]
    run grep -q '\*' <<<"$(jq -c '[.redirectUris, .attributes["post.logout.redirect.uris"]]' <<<"${c}")"
    [ "${status}" -ne 0 ]
}

@test "outside the local environment the redirect URIs default to none" {
    grep -qF '.StateValues | get "keycloak.xanaOperator.redirectUris" (list)' "${ROOT}/helm/values.yaml.gotmpl"
    grep -qF '.StateValues | get "keycloak.xanaOperator.postLogoutRedirectUris" (list)' "${ROOT}/helm/values.yaml.gotmpl"
    for env in production oep; do
        run grep -q 'xana.local' "${ROOT}/helm/environment/${env}.yaml"
        [ "${status}" -ne 0 ]
    done
}

@test "an installation's own redirect URIs reach the import and the Job" {
    c=$(jq -c '.clients[] | select(.clientId == "xana-operator")' "${BATS_FILE_TMPDIR}/custom-realm.json")
    [ "$(jq -c .redirectUris <<<"${c}")" = '["https://xana.example.com/api/auth/callback","https://xana.example.com/other/callback"]' ]
    [ "$(jq -r '.attributes["post.logout.redirect.uris"]' <<<"${c}")" = 'https://xana.example.com/' ]
    body=$(operator_job_settings "$(jq -r '.spec.template.spec.containers[0].args | join("\n")' "${BATS_FILE_TMPDIR}/custom-job.json")")
    [ "$(jq -c '[.redirectUris, .attributes["post.logout.redirect.uris"]]' <<<"${body}")" \
        = '[["https://xana.example.com/api/auth/callback","https://xana.example.com/other/callback"],"https://xana.example.com/"]' ]
}

@test "xana-operator has scorpio's default scopes but offline_access, and no optional scope" {
    c=$(client xana-operator)
    [ "$(jq -c '.defaultClientScopes | sort' <<<"${c}")" = "$(jq -c '.defaultClientScopes - ["offline_access"] | sort' <<<"$(client scorpio)")" ]
    run jq -e '.defaultClientScopes | index("offline_access")' <<<"${c}"
    [ "${status}" -ne 0 ]
    [ "$(jq -c '.optionalClientScopes // []' <<<"${c}")" = '[]' ]
}

@test "xana-operator's tokens carry scorpio's mappers: the mqtt-broker audience and the IFRIC claims" {
    mappers() {  # mappers <clientId>: its mappers without ids, sorted by name; sub is xana-operator's own
        jq -c '[.protocolMappers[]? | del(.id) | select(.name != "sub")] | sort_by(.name)' <<<"$(client "$1")"
    }
    [ "$(jq -c '[.[].name]' <<<"$(mappers xana-operator)")" = '["ifric_company_id","ifric_factory_id","mqtt-broker-audience"]' ]
    [ "$(mappers xana-operator)" = "$(mappers scorpio)" ]
}

@test "xana-operator's access tokens name the user by sub, without the client scope basic" {
    # Keycloak 25 adds sub only through its client scope basic, which a realm imported
    # before Keycloak 25 lacks; XANA names the operator by it
    m=$(jq -c '.protocolMappers[] | select(.name == "sub") | del(.id)' <<<"$(client xana-operator)")
    [ "$(jq -r .protocolMapper <<<"${m}")" = oidc-sub-mapper ]
    [ "$(jq -r '.config["access.token.claim"]' <<<"${m}")" = true ]
}

@test "xana-operator's tokens may carry exactly the platform's roles, not offline_access" {
    got=$(realm '{realm: ([.scopeMappings[] | select(.client == "xana-operator") | .roles[]] | sort),
                  scorpio: ([.clientScopeMappings.scorpio[]? | select(.client == "xana-operator") | .roles[]] | sort),
                  fuseki: ([.clientScopeMappings.fuseki[]? | select(.client == "xana-operator") | .roles[]] | sort)}')
    [ "${got}" = "${OPERATOR_SCOPE}" ]
    # no other client's roles
    [ "$(realm '[.clientScopeMappings | to_entries[] | select(.value[] | .client == "xana-operator") | .key] | unique')" = '["fuseki","scorpio"]' ]
}

@test "xana-operator's Secret has its id and an own secret, which the import gives it" {
    s=$(secret keycloak-client-secret-xana-operator)
    [ "$(jq -r .apiVersion <<<"${s}")" = v1 ]
    [ "$(jq -r '.data.CLIENT_ID | @base64d' <<<"${s}")" = xana-operator ]
    [ "$(jq -r '.data.CLIENT_SECRET | @base64d | length' <<<"${s}")" -ge 32 ]
    [ "$(jq -r '.metadata.labels["velero-backup"]' <<<"${s}")" = true ]
    [ "$(jq -r .secret <<<"$(client xana-operator)")" = "$(jq -r '.data.CLIENT_SECRET | @base64d' <<<"${s}")" ]
    [ "$(jq -r .data.CLIENT_SECRET <<<"${s}")" != "$(jq -r .data.CLIENT_SECRET <<<"$(secret keycloak-client-secret-xana)")" ]
}

@test "the Job sets xana-operator's security settings as the import has them, on every run" {
    [ -n "$(job)" ]
    s=$(script)
    body=$(operator_job_settings "${s}")
    [ -n "${body}" ]
    keys='["publicClient","standardFlowEnabled","implicitFlowEnabled","directAccessGrantsEnabled","serviceAccountsEnabled","fullScopeAllowed","frontchannelLogout","redirectUris"]'
    [ "$(jq -c --argjson k "${keys}" '. as $c | reduce $k[] as $key ({}; .[$key] = $c[$key])' <<<"${body}")" \
        = "$(jq -c --argjson k "${keys}" '. as $c | reduce $k[] as $key ({}; .[$key] = $c[$key])' <<<"$(client xana-operator)")" ]
    [ "$(jq -cS '.attributes' <<<"${body}")" = "$(jq -cS '.attributes' <<<"$(client xana-operator)")" ]
    # set on the live client field by field (Keycloak 25's kcadm sends an empty body for
    # `update --merge -f -`), outside any "if missing", and never its secret
    run grep -F -- '--merge -f -' <<<"${s}"
    [ "${status}" -ne 0 ]
    run jq -e 'has("secret")' <<<"${body}"
    [ "${status}" -ne 0 ]
}

@test "the Job creates a missing xana-operator with its Secret's secret and scorpio's default scopes but offline_access" {
    [ -n "$(job)" ]
    s=$(script)
    line=$(sed -e ':a' -e '/\\$/N; s/\\\n//; ta' <<<"${s}" | grep -E 'kc create clients .*OPERATOR_SECRET')
    [ -n "${line}" ]
    scopes=$(grep -oE "defaultClientScopes=\[[^]]*\]" <<<"${line}" | sed 's/^defaultClientScopes=//')
    [ "$(jq -c 'sort' <<<"${scopes}")" = "$(jq -c '.defaultClientScopes | sort' <<<"$(client xana-operator)")" ]
    grep -q 'optionalClientScopes=\[\]' <<<"${line}"
}

@test "the Job removes offline_access from xana-operator's default and optional scopes" {
    [ -n "$(job)" ]
    s=$(script)
    grep -qF "grep ',offline_access\$'" <<<"${s}"
    for kind in default-client-scopes optional-client-scopes; do
        grep -qE "kc delete \"clients/\\\$\{id\}/${kind}/\\\$\{offline\}\"" <<<"${s}"
    done
}

@test "the Job gives xana-operator the scope mappings of the import" {
    [ -n "$(job)" ]
    s=$(script)
    got=$(grep -E '^ *operator_scope ' <<<"${s}" \
        | jq -R -s -c 'split("\n") | map(select(length > 0) | ltrimstr(" ") | sub("^ *operator_scope "; "") | split(" "))
            | group_by(.[0]) | map({key: .[0][0], value: (map(.[1]) | sort)}) | from_entries')
    [ "$(jq -S -c . <<<"${got}")" = "$(jq -S -c 'with_entries(.value |= sort)' <<<"${OPERATOR_SCOPE}")" ]
}

@test "the Job adds xana-operator's mappers by name" {
    [ -n "$(job)" ]
    s=$(script)
    for m in mqtt-broker-audience sub ifric_company_id ifric_factory_id; do
        grep -qE "^ *add_mapper \"\\\$\{id\}\" \"\\\$\{OPERATOR_ID\}\" ${m} <<" <<<"${s}"
    done
}

# ---------------------------------------------------------------------------
# XANA's login theme for xana-operator (contracts/platform-identity)
# ---------------------------------------------------------------------------

THEME="${ROOT}/Keycloak/themes/theme/xana/login"

@test "the realm keeps the login theme fusion, and only xana-operator has login_theme xana" {
    [ "$(realm .loginTheme)" = '"fusion"' ]
    [ "$(jq -r '.attributes.login_theme' <<<"$(client xana-operator)")" = xana ]
    [ "$(realm '[.clients[] | select(.attributes.login_theme? != null) | .clientId]')" = '["xana-operator"]' ]
}

@test "an installation's own login theme of xana-operator reaches the import and the Job" {
    grep -qF '.StateValues | get "keycloak.xanaOperator.loginTheme" "xana"' "${ROOT}/helm/values.yaml.gotmpl"
    c=$(jq -c '.clients[] | select(.clientId == "xana-operator")' "${BATS_FILE_TMPDIR}/custom-realm.json")
    [ "$(jq -r .attributes.login_theme <<<"${c}")" = keycloak ]
    [ "$(jq -r .loginTheme "${BATS_FILE_TMPDIR}/custom-realm.json")" = fusion ]
    body=$(operator_job_settings "$(jq -r '.spec.template.spec.containers[0].args | join("\n")' "${BATS_FILE_TMPDIR}/custom-job.json")")
    [ "$(jq -r .attributes.login_theme <<<"${body}")" = keycloak ]
}

@test "the Job sets xana-operator's login theme on every run" {
    [ -n "$(job)" ]
    body=$(operator_job_settings "$(script)")
    [ "$(jq -r .attributes.login_theme <<<"${body}")" = xana ]
}

@test "the Keycloak image packs the login theme xana with parent base" {
    # the Dockerfile packs the whole themes directory into the providers' jar
    grep -qE '^COPY .*themes /themes$' "${ROOT}/Keycloak/Dockerfile"
    grep -qE 'zip -r [^ ]+\.jar theme META-INF' "${ROOT}/Keycloak/Dockerfile"
    jq -e '.themes[] | select(.name == "xana") | .types | index("login")' "${ROOT}/Keycloak/themes/META-INF/keycloak-themes.json" > /dev/null
    jq -e '.themes[] | select(.name == "fusion") | .types | index("login")' "${ROOT}/Keycloak/themes/META-INF/keycloak-themes.json" > /dev/null
    [ "$(grep -E '^parent=' "${THEME}/theme.properties")" = parent=base ]
    grep -qx 'styles=css/xana.css' "${THEME}/theme.properties"
    # no PatternFly: the class mappings name the theme's own classes
    run grep -E '^stylesCommon=.+' "${THEME}/theme.properties"
    [ "${status}" -ne 0 ]
    for f in template.ftl messages/messages_en.properties resources/css/xana.css; do
        [ -s "${THEME}/${f}" ]
    done
}

@test "the theme xana says Sign in to XANA and asks for an own password to continue to XANA" {
    m="${THEME}/messages/messages_en.properties"
    grep -qx 'loginAccountTitle=Sign in to XANA' "${m}"
    grep -qx 'loginTitle=Sign in to XANA' "${m}"
    grep -qx 'updatePasswordMessage=Set your own password to continue to XANA.' "${m}"
    # the template carries a marker the end-to-end tests look for
    grep -qF 'data-login-theme="xana"' "${THEME}/template.ftl"
}

@test "the theme xana loads nothing from outside Keycloak, and every image it names is in the theme" {
    [ -s "${THEME}/template.ftl" ]
    [ -s "${THEME}/resources/css/xana.css" ]
    # no absolute URL in a link, script, image or style (the licence headers' URLs are comments)
    run grep -nE '(href|src)="(https?:)?//|url\((["'"'"'])?(https?:)?//|@import' \
        "${THEME}/template.ftl" "${THEME}/resources/css/xana.css"
    [ "${status}" -ne 0 ]
    run grep -nE '@font-face' "${THEME}/resources/css/xana.css"
    [ "${status}" -ne 0 ]
    imgs=$(grep -ohE 'img/[A-Za-z0-9._-]+' "${THEME}/template.ftl" "${THEME}/resources/css/xana.css" | sort -u)
    [ -n "${imgs}" ]
    for img in ${imgs}; do
        [ -s "${THEME}/resources/${img}" ]
    done
    # the template offers no password-reset or registration link of its own
    run grep -nE 'loginResetCredentialsUrl|registrationUrl' "${THEME}/template.ftl"
    [ "${status}" -ne 0 ]
}


@test "a failed sign-in doesn't read as an unknown user, on the login themes fusion and xana" {
    # "Invalid user" sounds like "this user doesn't exist" for a wrong password too; Keycloak's own
    # wording, which the theme xana inherits from base, names both
    fusion="${ROOT}/Keycloak/themes/theme/fusion/login/messages/messages_en.properties"
    [ "$(grep -E '^invalidUserMessage=' "${fusion}")" = 'invalidUserMessage=Invalid username or password.' ]
    run grep -E '^invalidUserMessage=' "${THEME}/messages/messages_en.properties"
    [ "${status}" -ne 0 ]
    run grep -rE '=Invalid user$' "${ROOT}/Keycloak/themes/theme/fusion/login" "${THEME}"
    [ "${status}" -ne 0 ]
}
