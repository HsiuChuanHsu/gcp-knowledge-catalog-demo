#!/usr/bin/env bash
# Phase 4: Cleanup demo resources or delete the entire demo GCP project.
#
# Usage:
#   ./scripts/cleanup.sh --project-id <PROJECT_ID> --mode clean-resources [--region us-central1] [--dataset ecommerce_demo] [--dry-run]
#   ./scripts/cleanup.sh --project-id <PROJECT_ID> --mode delete-project [--yes] [--dry-run]

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

init_defaults
require_cmd gcloud bq curl jq

MODE=""
AUTO_YES="false"

usage() {
  cat <<'EOF'
Usage: ./scripts/cleanup.sh --project-id <PROJECT_ID> --mode <delete-project|clean-resources> [OPTIONS]

Options:
  --project-id <id>    Target demo GCP project ID (required)
  --mode <mode>        Cleanup mode:
                         delete-project   Delete the entire GCP project (requires --yes or interactive confirmation)
                         clean-resources  Remove dataset, data scans, aspect type, glossary, data product & *.local.json
  --region <region>    Region (default: us-central1)
  --dataset <name>     BigQuery dataset name (default: ecommerce_demo)
  --yes                Skip interactive confirmation prompt for delete-project
  --dry-run            Print actions without modifying GCP resources
  -h, --help           Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --project-id) PROJECT_ID="$2"; shift 2 ;;
    --mode)       MODE="$2"; shift 2 ;;
    --region)     REGION="$2"; shift 2 ;;
    --dataset)    DATASET="$2"; shift 2 ;;
    --yes)        AUTO_YES="true"; shift ;;
    --dry-run)    DRY_RUN="true"; shift ;;
    -h|--help)    usage; exit 0 ;;
    *) die "Unknown argument: $1" ;;
  esac
done

require_project_id
[[ "${MODE}" == "delete-project" || "${MODE}" == "clean-resources" ]] \
  || die "--mode must be 'delete-project' or 'clean-resources'. Run with --help."

remove_local_configs() {
  local f
  for f in "${REPO_ROOT}/mcp-config-group-a.local.json" "${REPO_ROOT}/mcp-config-group-b.local.json"; do
    if [[ -f "${f}" ]]; then
      if [[ "${DRY_RUN}" == "true" ]]; then
        log_info "[DRY-RUN] rm -f ${f}"
      else
        rm -f "${f}"
        log_ok "Removed local file: $(basename "${f}")"
      fi
    fi
  done
}

if [[ "${MODE}" == "delete-project" ]]; then
  log_step "Phase 4 Cleanup: Delete Entire GCP Project (${PROJECT_ID})"
  if [[ "${DRY_RUN}" == "true" ]]; then
    log_info "[DRY-RUN] gcloud projects delete ${PROJECT_ID} --quiet"
    remove_local_configs
    exit 0
  fi

  if [[ "${AUTO_YES}" != "true" ]]; then
    printf "Type the exact project ID '%s' to permanently schedule project deletion: " "${PROJECT_ID}"
    read -r CONFIRM
    [[ "${CONFIRM}" == "${PROJECT_ID}" ]] || die "Confirmation mismatch. Aborted."
  fi

  gcloud projects delete "${PROJECT_ID}" --quiet
  remove_local_configs
  log_ok "Project '${PROJECT_ID}' scheduled for deletion."
  exit 0
fi

# MODE == clean-resources
log_step "Phase 4 Cleanup: Clean Demo Resources in '${PROJECT_ID}' (Keeping Project)"

# 1. Delete Data Product & its Data Assets (if created)
if [[ "${DRY_RUN}" == "true" ]]; then
  log_info "[DRY-RUN] Would delete Data Product finance-revenue-product (if present)"
else
  DP_URL="https://dataplex.googleapis.com/v1/projects/${PROJECT_ID}/locations/${REGION}/dataProducts/finance-revenue-product"
  if [[ "$(gcp_rest GET "${DP_URL}" | head -n 1)" == "200" ]]; then
    for asset_id in "orders-net" "settlements"; do
      gcp_rest DELETE "${DP_URL}/dataAssets/${asset_id}" >/dev/null || true
    done
    sleep 3
    gcp_rest DELETE "${DP_URL}" >/dev/null || true
    log_ok "Deleted Data Product 'finance-revenue-product'."
  fi
fi

# 2. Delete Data Scans
for scan_id in "raw-refunds-profile-scan" "raw-refunds-dq-scan"; do
  if gcloud dataplex datascans describe "${scan_id}" --project="${PROJECT_ID}" --location="${REGION}" >/dev/null 2>&1; then
    log_info "Deleting DataScan '${scan_id}'..."
    run_cmd gcloud dataplex datascans delete "${scan_id}" \
      --project="${PROJECT_ID}" \
      --location="${REGION}" \
      --force \
      --quiet || true
    log_ok "Deleted DataScan '${scan_id}'."
  fi
done

# 3. Delete Glossary Terms & Glossary
GLOSSARY_ID="finance-metrics"
for term_id in "net-revenue" "settlement-amount"; do
  if gcloud dataplex glossaries terms describe "${term_id}" \
    --glossary="${GLOSSARY_ID}" --project="${PROJECT_ID}" --location="${REGION}" >/dev/null 2>&1; then
    log_info "Deleting Glossary Term '${term_id}'..."
    run_cmd gcloud dataplex glossaries terms delete "${term_id}" \
      --glossary="${GLOSSARY_ID}" \
      --project="${PROJECT_ID}" \
      --location="${REGION}" \
      --quiet || true
  fi
done
if gcloud dataplex glossaries describe "${GLOSSARY_ID}" --project="${PROJECT_ID}" --location="${REGION}" >/dev/null 2>&1; then
  log_info "Deleting Glossary '${GLOSSARY_ID}'..."
  run_cmd gcloud dataplex glossaries delete "${GLOSSARY_ID}" \
    --project="${PROJECT_ID}" \
    --location="${REGION}" \
    --quiet || true
  log_ok "Deleted Glossary '${GLOSSARY_ID}'."
fi

# 4. Delete BigQuery Dataset (and tables)
if bq --project_id="${PROJECT_ID}" show --format=none "${PROJECT_ID}:${DATASET}" >/dev/null 2>&1; then
  log_info "Deleting BigQuery dataset '${PROJECT_ID}:${DATASET}'..."
  run_cmd bq --project_id="${PROJECT_ID}" rm -r -f -d "${PROJECT_ID}:${DATASET}"
  log_ok "Deleted BigQuery dataset '${DATASET}'."
fi

# 5. Delete Aspect Type
ASPECT_TYPE_ID="data-governance"
if gcloud dataplex aspect-types describe "${ASPECT_TYPE_ID}" --project="${PROJECT_ID}" --location="${REGION}" >/dev/null 2>&1; then
  log_info "Deleting Aspect Type '${ASPECT_TYPE_ID}'..."
  run_cmd gcloud dataplex aspect-types delete "${ASPECT_TYPE_ID}" \
    --project="${PROJECT_ID}" \
    --location="${REGION}" \
    --quiet || true
  log_ok "Deleted Aspect Type '${ASPECT_TYPE_ID}'."
fi

remove_local_configs
log_ok "All demo resources cleaned from '${PROJECT_ID}'."
