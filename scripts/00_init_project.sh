#!/usr/bin/env bash
# Phase 0: Initialize GCP project, link billing, enable APIs (including Data Lineage
# BEFORE BigQuery CTAS queries), and grant roles/mcp.toolUser to the active user.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

init_defaults
require_cmd gcloud curl jq
require_project_id

log_step "Phase 0: Project Initialization (${PROJECT_ID})"

ACTIVE_USER="$(get_active_account)"
log_info "Active gcloud account: ${ACTIVE_USER}"
log_info "Target project: ${PROJECT_ID} (region=${REGION})"

# 1. Create or reuse project
if [[ "${DRY_RUN}" != "true" ]] && gcloud projects describe "${PROJECT_ID}" >/dev/null 2>&1; then
  log_ok "Project '${PROJECT_ID}' already exists — reusing it."
else
  log_info "Creating new GCP project '${PROJECT_ID}'..."
  run_cmd gcloud projects create "${PROJECT_ID}" \
    --name="KC Demo ${PROJECT_ID##*-}" \
    --quiet
  log_ok "Created project '${PROJECT_ID}'."
fi

# 2. Link billing account (via Cloud Billing REST API so global gcloud project is never touched)
if [[ "${DRY_RUN}" == "true" ]]; then
  log_info "[DRY-RUN] Would check/link billing account to ${PROJECT_ID}"
else
  TOKEN="$(get_access_token)"
  BILLING_INFO="$(curl -sS -H "Authorization: Bearer ${TOKEN}" \
    "https://cloudbilling.googleapis.com/v1/projects/${PROJECT_ID}/billingInfo")"
  CURRENT_BILLING="$(echo "${BILLING_INFO}" | jq -r '.billingAccountName // empty')"
  BILLING_ENABLED="$(echo "${BILLING_INFO}" | jq -r '.billingEnabled // false')"

  if [[ "${BILLING_ENABLED}" == "true" && -n "${CURRENT_BILLING}" ]]; then
    log_ok "Billing already linked (${CURRENT_BILLING})."
  else
    BILLING_ID="$(detect_billing_account)" || die "No open billing account found. Pass --billing-account <ID> or set BILLING_ACCOUNT_ID."
    log_info "Linking open billing account to '${PROJECT_ID}'..."
    LINK_RESP="$(curl -sS -X PUT \
      -H "Authorization: Bearer ${TOKEN}" \
      -H "Content-Type: application/json" \
      -d "{\"billingAccountName\": \"billingAccounts/${BILLING_ID}\"}" \
      "https://cloudbilling.googleapis.com/v1/projects/${PROJECT_ID}/billingInfo")"
    LINKED_OK="$(echo "${LINK_RESP}" | jq -r '.billingEnabled // false')"
    if [[ "${LINKED_OK}" != "true" ]]; then
      die "Failed to link billing account: ${LINK_RESP}"
    fi
    log_ok "Billing linked successfully."
  fi
fi

# 3. Enable required APIs (CRITICAL: datalineage.googleapis.com MUST be enabled BEFORE BigQuery CTAS!)
# Note: As of gcloud SDK 582+, `gcloud beta services mcp enable` is a removed no-op;
# enabling bigquery.googleapis.com and dataplex.googleapis.com enables their managed MCP endpoints directly.
REQUIRED_APIS=(
  "bigquery.googleapis.com"
  "dataplex.googleapis.com"
  "datalineage.googleapis.com"
)

log_info "Enabling required APIs on '${PROJECT_ID}': ${REQUIRED_APIS[*]}"
run_cmd gcloud services enable "${REQUIRED_APIS[@]}" \
  --project="${PROJECT_ID}" \
  --quiet
log_ok "All required APIs enabled (including datalineage.googleapis.com before CTAS)."

# 4. Grant roles/mcp.toolUser to the active user for Google Cloud Managed MCP access
log_info "Ensuring roles/mcp.toolUser IAM binding for active user on '${PROJECT_ID}'..."
run_cmd gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
  --member="user:${ACTIVE_USER}" \
  --role="roles/mcp.toolUser" \
  --condition=None \
  --quiet >/dev/null
log_ok "Granted roles/mcp.toolUser to active user."

# Brief wait for Data Lineage & Dataplex service initialization on brand-new projects
if [[ "${DRY_RUN}" != "true" ]]; then
  log_info "Waiting 10s for newly enabled APIs (Data Lineage / Dataplex) to propagate..."
  sleep 10
fi

log_ok "Phase 0 complete."
