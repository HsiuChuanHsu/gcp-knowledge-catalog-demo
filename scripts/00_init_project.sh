#!/usr/bin/env bash
# Phase 0: Initialize GCP project (new dedicated or explicitly opted-in reused),
# record per-project ownership manifest, link billing, enable APIs (Data Lineage
# BEFORE BigQuery CTAS), and grant roles/mcp.toolUser to the active user.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

init_defaults
require_cmd gcloud curl jq

usage() {
  cat <<'EOF'
Usage: ./scripts/00_init_project.sh --project-id <PROJECT_ID> [OPTIONS]

Options:
  --project-id <id>          Target GCP project ID (required via CLI; never read from .env/shell)
  --billing-account <id>     GCP Billing Account ID (auto-detects first open account if omitted)
  --region <region>          Region (default: us-central1)
  --dataset <name>           BigQuery dataset name (default: ecommerce_demo)
  --reuse-existing-project   Explicitly allow reusing an existing non-demo GCP project
  --dry-run                  Print planned actions without modifying GCP resources
  -h, --help                 Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --project-id)             CLI_PROJECT_ID="$2"; shift 2 ;;
    --billing-account)        BILLING_ACCOUNT_ID="$2"; shift 2 ;;
    --region)                 REGION="$2"; shift 2 ;;
    --dataset)                DATASET="$2"; shift 2 ;;
    --reuse-existing-project) REUSE_EXISTING_PROJECT="true"; shift ;;
    --dry-run)                DRY_RUN="true"; shift ;;
    -h|--help)                usage; exit 0 ;;
    *) die "Unknown argument: $1" ;;
  esac
done

require_cli_project_id

log_step "Phase 0: Project Initialization (${PROJECT_ID})"

ACTIVE_USER="$(get_active_account)"
log_info "Active gcloud account: ${ACTIVE_USER}"
log_info "Target project: ${PROJECT_ID} (region=${REGION}, dataset=${DATASET}, reuse=${REUSE_EXISTING_PROJECT})"

# 1. Create dedicated project OR validate safe rerun / explicit reuse BEFORE any write
if [[ "${DRY_RUN}" == "true" ]]; then
  if [[ "${REUSE_EXISTING_PROJECT}" == "true" ]]; then
    log_info "[DRY-RUN] Would verify existing project '${PROJECT_ID}' and record ownership_mode=reused manifest."
  else
    log_info "[DRY-RUN] Would create dedicated project '${PROJECT_ID}' with label ${DEMO_PROJECT_LABEL_KEY}=${DEMO_PROJECT_LABEL_VALUE} (or resume existing demo-owned dedicated manifest)."
  fi
else
  LIVE_PNUM="$(get_project_number "${PROJECT_ID}")"

  if [[ -n "${LIVE_PNUM}" ]]; then
    # Project already exists on GCP
    if manifest_exists "${PROJECT_ID}"; then
      manifest_verify "${PROJECT_ID}" "${REGION}" "${DATASET}"
      M_MODE="$(manifest_get "${PROJECT_ID}" '.ownership_mode')"
      if [[ "${M_MODE}" == "reused" && "${REUSE_EXISTING_PROJECT}" != "true" ]]; then
        die "Project '${PROJECT_ID}' is recorded as a reused project (ownership_mode=reused). Pass --reuse-existing-project explicitly to continue operating on it."
      fi
      log_ok "Verified existing ownership manifest for '${PROJECT_ID}' (projectNumber=${LIVE_PNUM}, mode=${M_MODE})."
    else
      if [[ "${REUSE_EXISTING_PROJECT}" != "true" ]]; then
        die "GCP project '${PROJECT_ID}' (projectNumber=${LIVE_PNUM}) already exists and has NO demo ownership manifest. Refusing to implicitly adopt or modify an existing project. Pass --reuse-existing-project explicitly if you intend to reuse it (reused projects can never be deleted by cleanup.sh)."
      fi
      manifest_create "${PROJECT_ID}" "${LIVE_PNUM}" "reused" "false" "${REGION}" "${DATASET}"
      log_ok "Explicitly adopted existing project '${PROJECT_ID}' (projectNumber=${LIVE_PNUM}, ownership_mode=reused, project_created_by_demo=false)."
    fi
  else
    # Project does not exist on GCP
    if [[ "${REUSE_EXISTING_PROJECT}" == "true" ]]; then
      die "--reuse-existing-project was specified, but GCP project '${PROJECT_ID}' does not exist (or is inaccessible). Omit --reuse-existing-project to create a new dedicated demo project."
    fi
    if manifest_exists "${PROJECT_ID}"; then
      die "Stale ownership manifest exists for '${PROJECT_ID}' ($(manifest_path "${PROJECT_ID}")), but the GCP project does not exist. Remove the stale manifest or choose a fresh project ID."
    fi

    log_info "Creating new dedicated GCP project '${PROJECT_ID}'..."
    gcloud projects create "${PROJECT_ID}" \
      --name="KC Demo ${PROJECT_ID##*-}" \
      --labels="${DEMO_PROJECT_LABEL_KEY}=${DEMO_PROJECT_LABEL_VALUE}" \
      --quiet

    LIVE_PNUM="$(get_project_number "${PROJECT_ID}")"
    [[ -n "${LIVE_PNUM}" ]] || die "Created project '${PROJECT_ID}' but could not read its projectNumber."
    manifest_create "${PROJECT_ID}" "${LIVE_PNUM}" "dedicated" "true" "${REGION}" "${DATASET}"
    log_ok "Created dedicated project '${PROJECT_ID}' (projectNumber=${LIVE_PNUM}) and recorded ownership manifest."
  fi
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
    log_ok "Billing already linked."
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
# cloudaicompanion.googleapis.com and geminidataanalytics.googleapis.com are required for
# Knowledge Catalog Gemini auto-generated documentation (Data Documentation Scans).
REQUIRED_APIS=(
  "bigquery.googleapis.com"
  "dataplex.googleapis.com"
  "datalineage.googleapis.com"
  "cloudaicompanion.googleapis.com"
  "geminidataanalytics.googleapis.com"
)

LINEAGE_ALREADY_ENABLED="false"
if [[ "${DRY_RUN}" != "true" ]]; then
  if gcloud services list --enabled --project="${PROJECT_ID}" --format="value(config.name)" 2>/dev/null | grep -qx "datalineage.googleapis.com"; then
    LINEAGE_ALREADY_ENABLED="true"
  fi
fi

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

# Brief wait for Data Lineage & Dataplex service initialization when newly enabled
if [[ "${DRY_RUN}" != "true" && "${LINEAGE_ALREADY_ENABLED}" != "true" ]]; then
  log_info "Waiting 10s for newly enabled APIs (Data Lineage / Dataplex) to propagate..."
  sleep 10
fi

log_ok "Phase 0 complete."
