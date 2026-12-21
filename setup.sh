#!/usr/bin/env bash
# One-click orchestrator for GCP Knowledge Catalog Hands-On Demo:
# 《同一天，怎麼有三個營收？3 集從零實測 GCP Knowledge Catalog》

set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${ROOT_DIR}/scripts/lib/common.sh"

init_defaults

PHASE="all"
SKIP_BAD_DATA="false"

usage() {
  cat <<'EOF'
Usage: ./setup.sh [OPTIONS]

One-click reproducible demo setup for GCP Knowledge Catalog (EP1 - EP3).

Options:
  --project-id <id>        Target GCP project ID (auto-generates kc-demo-YYYYMMDD-xxxx if omitted)
  --billing-account <id>   GCP Billing Account ID (auto-detects first open billing account if omitted)
  --region <region>        GCP region for BQ dataset, Aspect Type, Scans & Glossary (default: us-central1)
  --dataset <name>         BigQuery dataset name (default: ecommerce_demo)
  --phase <phase>          Phase to execute: all | 0 | 1 | 2 | 3 (default: all)
  --skip-bad-data          In Phase 2, skip bad data injection & Profile/DQ scans (useful for EP1/EP2 filming)
  --dry-run                Print planned actions without creating or modifying GCP resources
  -h, --help               Show this help message

Examples:
  # Full end-to-end setup on a brand-new auto-named project
  ./setup.sh

  # Full setup on a specific project ID
  ./setup.sh --project-id kc-demo-20261221-ab12

  # Only refresh Phase 3 (Data Product + local MCP configs + live MCP smoke test)
  ./setup.sh --project-id kc-demo-20261221-ab12 --phase 3

  # Dry-run preview
  ./setup.sh --project-id kc-demo-preview --dry-run
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --project-id)      PROJECT_ID="$2"; shift 2 ;;
    --billing-account) BILLING_ACCOUNT_ID="$2"; shift 2 ;;
    --region)          REGION="$2"; shift 2 ;;
    --dataset)         DATASET="$2"; shift 2 ;;
    --phase)           PHASE="$2"; shift 2 ;;
    --skip-bad-data)   SKIP_BAD_DATA="true"; shift ;;
    --dry-run)         DRY_RUN="true"; shift ;;
    -h|--help)         usage; exit 0 ;;
    *) die "Unknown option: $1 (run './setup.sh --help' for usage)" ;;
  esac
done

case "${PHASE}" in
  all|0|1|2|3) ;;
  *) die "Invalid --phase '${PHASE}'. Must be one of: all, 0, 1, 2, 3." ;;
esac

if [[ -z "${PROJECT_ID:-}" ]]; then
  if [[ "${PHASE}" == "all" || "${PHASE}" == "0" ]]; then
    PROJECT_ID="$(generate_default_project_id)"
    log_info "No --project-id provided; generated project ID: ${PROJECT_ID}"
  else
    die "--project-id is required when running --phase ${PHASE} individually."
  fi
fi

export PROJECT_ID REGION DATASET DRY_RUN
if [[ -n "${BILLING_ACCOUNT_ID:-}" ]]; then
  export BILLING_ACCOUNT_ID
fi

START_TS="$(date +%s)"
log_step "GCP Knowledge Catalog Demo Orchestrator"
log_info "PROJECT_ID=${PROJECT_ID} | REGION=${REGION} | DATASET=${DATASET} | PHASE=${PHASE} | SKIP_BAD_DATA=${SKIP_BAD_DATA} | DRY_RUN=${DRY_RUN}"

run_phase_0() { bash "${ROOT_DIR}/scripts/00_init_project.sh"; }
run_phase_1() { bash "${ROOT_DIR}/scripts/01_create_bq_data.sh"; }
run_phase_2() {
  bash "${ROOT_DIR}/scripts/02_governance_setup.sh"
  if [[ "${SKIP_BAD_DATA}" == "true" ]]; then
    log_warn "Skipping bad data injection & Profile/DQ scans (--skip-bad-data)."
  else
    bash "${ROOT_DIR}/scripts/03_bad_data_and_scans.sh"
  fi
}
run_phase_3() { bash "${ROOT_DIR}/scripts/04_mcp_and_product.sh"; }

case "${PHASE}" in
  all)
    run_phase_0
    run_phase_1
    run_phase_2
    run_phase_3
    ;;
  0) run_phase_0 ;;
  1) run_phase_1 ;;
  2) run_phase_2 ;;
  3) run_phase_3 ;;
esac

END_TS="$(date +%s)"
TOTAL_ELAPSED=$(( END_TS - START_TS ))

log_step "All Requested Phases Complete (${TOTAL_ELAPSED}s)"
log_ok "Demo Project ID : ${PROJECT_ID}"
log_ok "BigQuery Console: https://console.cloud.google.com/bigquery?project=${PROJECT_ID}"
log_ok "Catalog Console : https://console.cloud.google.com/dataplex/search?project=${PROJECT_ID}"
log_info "Cleanup command : ./scripts/cleanup.sh --project-id ${PROJECT_ID} --mode delete-project --yes"
