#!/usr/bin/env bash
# Automates creating the single-tenant Entra application + claims-mapping policy
# that injects signed dd_org_uuid into Managed Identity access tokens for
# Datadog Custom OIDC (org_uuid_source="dd_org_uuid").
#
# Usage:
#   DD_ORG_UUID=<uuid> ./setup-entra-wif-app.sh [app-display-name]
set -euo pipefail

DD_ORG_UUID="${DD_ORG_UUID:?DD_ORG_UUID is required}"
APP_NAME="${1:-datadog-wif-onboarding}"

APP_ID="$(az ad app create --display-name "$APP_NAME" --sign-in-audience AzureADMyOrg --query appId -o tsv)"
SP_ID="$(az ad sp create --id "$APP_ID" --query id -o tsv)"
az ad app update --id "$APP_ID" --identifier-uris "api://${APP_ID}" >/dev/null

# Allow custom claims mapping on the application
az rest --method PATCH \
  --uri "https://graph.microsoft.com/v1.0/applications(appId='${APP_ID}')" \
  --headers "Content-Type=application/json" \
  --body '{"api":{"acceptMappedClaims":true}}' >/dev/null

POLICY_DEF="$(python3 -c 'import json,sys; print(json.dumps({"ClaimsMappingPolicy":{"Version":1,"IncludeBasicClaimSet":"true","ClaimsSchema":[{"Value":sys.argv[1],"JwtClaimType":"dd_org_uuid"}]}}))' "$DD_ORG_UUID")"
POLICY_BODY="$(python3 -c 'import json,sys; print(json.dumps({"definition":[sys.argv[1]],"displayName":sys.argv[2],"isOrganizationDefault":False}))' "$POLICY_DEF" "${APP_NAME}-dd-org-uuid")"

POLICY_ID="$(az rest --method POST \
  --uri "https://graph.microsoft.com/v1.0/policies/claimsMappingPolicies" \
  --headers "Content-Type=application/json" \
  --body "$POLICY_BODY" \
  --query id -o tsv)"

az rest --method POST \
  --uri "https://graph.microsoft.com/v1.0/servicePrincipals/${SP_ID}/claimsMappingPolicies/\$ref" \
  --headers "Content-Type=application/json" \
  --body "{\"@odata.id\":\"https://graph.microsoft.com/v1.0/policies/claimsMappingPolicies/${POLICY_ID}\"}" >/dev/null

TENANT_ID="$(az account show --query tenantId -o tsv)"
cat <<EOF
Configured Entra Custom OIDC app for Datadog WIF:
  wifAzureAppAudience: ${APP_ID}
  issuer_url:          https://login.microsoftonline.com/${TENANT_ID}/v2.0
  jwks_url:            https://login.microsoftonline.com/${TENANT_ID}/discovery/v2.0/keys
  org_uuid_source:     dd_org_uuid
EOF
