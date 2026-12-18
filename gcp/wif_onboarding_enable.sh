#!/usr/bin/env bash
# Enables Datadog GCP Agentless Scanning from Google Cloud Shell using Custom OIDC WIF
# (zero DD_API_KEY or DD_APP_KEY in launch URLs or shell environment).
#
# Prerequisites:
#   - Datadog Custom OIDC provider registered for https://accounts.google.com
#     with org_uuid_source="aud" and audience="datadog/<DD_ORG_UUID>".
#   - Datadog Custom OIDC persona mapping authorizing the calling GCP service account
#     (or Cloud Shell identity) for /api/v2/agentless_scanning/accounts/gcp.
#
# Usage:
#   DD_SITE=datadoghq.com DD_ORG_UUID=<uuid> SCANNER_SA=<sa@proj.iam.gserviceaccount.com> \
#     ./wif_onboarding_enable.sh <project-id-1> [project-id-2 ...]
set -euo pipefail

DD_SITE="${DD_SITE:-datadoghq.com}"
DD_ORG_UUID="${DD_ORG_UUID:?DD_ORG_UUID is required}"
SCANNER_SA="${SCANNER_SA:-}"

if [[ $# -lt 1 ]]; then
  echo "Usage: DD_SITE=... DD_ORG_UUID=... [SCANNER_SA=...] $0 <gcp-project-id> [...]" >&2
  exit 2
fi

AUD="datadog/${DD_ORG_UUID}"
if [[ -n "$SCANNER_SA" ]]; then
  GCP_OIDC_JWT="$(gcloud auth print-identity-token --impersonate-service-account="$SCANNER_SA" --audiences="$AUD" --include-email)"
else
  GCP_OIDC_JWT="$(gcloud auth print-identity-token --audiences="$AUD")"
fi

DD_TOKEN="$(curl -fsSL --max-redirs 0 -X POST "https://api.${DD_SITE}/api/v2/delegated-token" \
  -H "Authorization: Delegated oidc-${GCP_OIDC_JWT}" \
  -H "Accept: application/vnd.api+json" \
  -H "Dd-Call-Source: gcp-agentless-wif-onboarding" \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["data"]["attributes"]["access_token"])')"
unset GCP_OIDC_JWT

for PROJECT_ID in "$@"; do
  BODY="$(python3 -c 'import json,sys; print(json.dumps({"data":{"id":sys.argv[1],"type":"gcp_scan_options","attributes":{"vuln_containers_os":True,"vuln_host_os":True}}}))' "$PROJECT_ID")"
  HTTP_CODE="$(curl -sS --max-redirs 0 -o /dev/null -w '%{http_code}' -X POST \
    "https://api.${DD_SITE}/api/v2/agentless_scanning/accounts/gcp" \
    -H "Authorization: Bearer ${DD_TOKEN}" \
    -H "Content-Type: application/vnd.api+json" \
    -H "Accept: application/vnd.api+json" \
    -d "$BODY")"
  if [[ "$HTTP_CODE" == "409" ]]; then
    HTTP_CODE="$(curl -sS --max-redirs 0 -o /dev/null -w '%{http_code}' -X PATCH \
      "https://api.${DD_SITE}/api/v2/agentless_scanning/accounts/gcp/${PROJECT_ID}" \
      -H "Authorization: Bearer ${DD_TOKEN}" \
      -H "Content-Type: application/vnd.api+json" \
      -H "Accept: application/vnd.api+json" \
      -d "$BODY")"
  fi
  if [[ "$HTTP_CODE" -lt 200 || "$HTTP_CODE" -ge 300 ]]; then
    echo "Failed to enable GCP Agentless Scanning for ${PROJECT_ID} (HTTP ${HTTP_CODE})" >&2
    exit 1
  fi
  echo "Enabled GCP Agentless Scanning via WIF for project ${PROJECT_ID} (HTTP ${HTTP_CODE})"
done
