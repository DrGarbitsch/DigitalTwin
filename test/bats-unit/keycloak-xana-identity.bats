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
# brings an existing realm up to date.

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
