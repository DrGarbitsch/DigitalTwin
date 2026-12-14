{{/*
Copyright (c) 2026 IndustryFusion Foundation

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

  http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.

Shared by the realm import, the users' Secrets and the post-upgrade Job
keycloak-xana-identity (openspec keycloak-xana-user-management,
contracts/platform-identity), so that a new and an existing realm get the same.
*/}}

{{/*
The default users and the tenant admin, as a JSON list: username, first and last
name, the password from the values (the Secret's, once it exists, is looked up by
the caller), whether it is temporary, and the realm and client roles.
*/}}
{{- define "keycloak.defaultUsers" -}}
{{- $k := .Values.keycloak -}}
{{- $users := list -}}
{{- if $k.defaultUsers.enabled -}}
{{- $users = append $users (dict "username" "factory-admin" "firstName" "Factory" "lastName" "Admin"
      "password" $k.defaultUsers.factoryAdmin.password "temporary" false
      "realmRoles" (list "offline_access")
      "clientRoles" (dict $k.scorpio.client (list "Factory-Admin") $k.fuseki.client (list "Factory-Admin"))) -}}
{{- $users = append $users (dict "username" "factory-reader" "firstName" "Factory" "lastName" "Reader"
      "password" $k.defaultUsers.factoryReader.password "temporary" false
      "realmRoles" (list "offline_access")
      "clientRoles" (dict $k.scorpio.client (list "Factory-Reader") $k.fuseki.client (list "Factory-Reader"))) -}}
{{- $users = append $users (dict "username" "kms-deployer-user" "firstName" "KMS" "lastName" "Deployer"
      "password" $k.defaultUsers.kmsDeployerUser.password "temporary" false
      "realmRoles" (list "kms-admin" "offline_access")
      "clientRoles" (dict)) -}}
{{- end -}}
{{- if $k.tenantAdmin.enabled -}}
{{- $users = append $users (dict "username" "tenant-admin" "firstName" "Tenant" "lastName" "Admin"
      "password" $k.tenantAdmin.password "temporary" true
      "realmRoles" (list "Tenant-Admin")
      "clientRoles" (dict)) -}}
{{- end -}}
{{- toJson $users -}}
{{- end -}}

{{/*
The roles an operator's token of xana-operator may carry (its scope mappings;
fullScopeAllowed is false, so no other role of the user, in particular not
offline_access): {"realm": [...], "<client>": [...]}.
*/}}
{{- define "keycloak.xanaOperatorScope" -}}
{{- $k := .Values.keycloak -}}
{{- toJson (dict "realm" (list "Tenant-Admin" "kms-admin")
      $k.scorpio.client (list "Factory-Admin" "Factory-Reader" "Subscriber")
      $k.fuseki.client (list "Factory-Admin" "Factory-Reader")) -}}
{{- end -}}

{{/*
xana-operator's default client scopes: those of scorpio, whose tokens operators
have today, without offline_access, so that its refresh tokens are never offline.
*/}}
{{- define "keycloak.xanaOperatorDefaultScopes" -}}
{{- $scopes := list -}}
{{- range .Values.keycloak.alerta.defaultClientScopes -}}
{{- if ne . "offline_access" -}}
{{- $scopes = append $scopes . -}}
{{- end -}}
{{- end -}}
{{- toJson $scopes -}}
{{- end -}}

{{/*
xana-operator's security settings, set by the import and on every run of the
Job: flows, PKCE, redirect URIs, role scope, and its login theme (the XANA look
of the sign-in pages, only for this client; empty: the realm's theme). Never its
secret.
*/}}
{{- define "keycloak.xanaOperatorSettings" -}}
{{- $op := .Values.keycloak.xanaOperator -}}
{{- toJson (dict "publicClient" false "standardFlowEnabled" true "implicitFlowEnabled" false
      "directAccessGrantsEnabled" false "serviceAccountsEnabled" false "fullScopeAllowed" false
      "frontchannelLogout" false "redirectUris" $op.redirectUris
      "attributes" (dict "pkce.code.challenge.method" "S256"
        "post.logout.redirect.uris" (join "##" $op.postLogoutRedirectUris)
        "oauth2.device.authorization.grant.enabled" "false"
        "oidc.ciba.grant.enabled" "false"
        "login_theme" $op.loginTheme)) -}}
{{- end -}}
