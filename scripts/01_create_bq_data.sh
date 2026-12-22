#!/usr/bin/env bash
# Phase 1 (EP1): Pre-flight ownership check, create BigQuery dataset & 6 demo tables
# using relative "yesterday" dates, record table ownership in manifest, verify exact
# revenue sums, and measure Knowledge Catalog & Data Lineage indexing latencies.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

init_defaults
require_cmd gcloud bq curl jq

usage() {
  cat <<'EOF'
Usage: ./scripts/01_create_bq_data.sh --project-id <PROJECT_ID> [OPTIONS]

Options:
  --project-id <id>   Target GCP project ID (required via CLI; must have verified Phase 0 manifest)
  --region <region>   Region (default: us-central1)
  --dataset <name>    BigQuery dataset name (default: ecommerce_demo)
  --dry-run           Print planned actions without writing BigQuery resources
  -h, --help          Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --project-id) CLI_PROJECT_ID="$2"; shift 2 ;;
    --region)     REGION="$2"; shift 2 ;;
    --dataset)    DATASET="$2"; shift 2 ;;
    --dry-run)    DRY_RUN="true"; shift ;;
    -h|--help)    usage; exit 0 ;;
    *) die "Unknown argument: $1" ;;
  esac
done

require_cli_project_id

EXPECTED_TABLES=(
  "raw_orders"
  "raw_refunds"
  "orders_gross"
  "orders_net"
  "settlements"
  "orders_ask_kevin"
)

log_step "Phase 1 (EP1): BigQuery Demo Dataset, 6 Tables & Lineage/Catalog Verification"

# 0. Strict ownership verification & pre-flight check BEFORE the very first write!
DATASET_EXISTS="false"
if [[ "${DRY_RUN}" != "true" ]]; then
  manifest_verify "${PROJECT_ID}" "${REGION}" "${DATASET}"
  OWNERSHIP_MODE="$(manifest_get "${PROJECT_ID}" '.ownership_mode')"
  DATASET_OWNED="$(manifest_get "${PROJECT_ID}" 'if .dataset_created_by_demo == true then "true" else "false" end')"

  log_info "Pre-flight ownership check on dataset '${PROJECT_ID}:${DATASET}' and all 6 target tables..."
  if DS_JSON="$(bq --project_id="${PROJECT_ID}" show --format=json "${PROJECT_ID}:${DATASET}" 2>/dev/null)"; then
    DATASET_EXISTS="true"
    DS_LOC="$(echo "${DS_JSON}" | jq -r '.location // empty')"
    if [[ "$(echo "${DS_LOC}" | tr '[:upper:]' '[:lower:]')" != "$(echo "${REGION}" | tr '[:upper:]' '[:lower:]')" ]]; then
      die "Pre-flight ABORT: Existing dataset '${PROJECT_ID}:${DATASET}' is in location '${DS_LOC}', which does not match requested region '${REGION}'. No writes performed."
    fi
    if [[ "${DATASET_OWNED}" != "true" && "${OWNERSHIP_MODE}" == "dedicated" ]]; then
      die "Pre-flight ABORT: Dataset '${PROJECT_ID}:${DATASET}' already exists in dedicated project '${PROJECT_ID}', but manifest has dataset_created_by_demo=false. Refusing to modify untracked dataset."
    fi

    # Check ALL 6 target tables before creating or replacing ANY single table
    CONFLICTS=()
    for tbl in "${EXPECTED_TABLES[@]}"; do
      if bq --project_id="${PROJECT_ID}" show --format=none "${PROJECT_ID}:${DATASET}.${tbl}" >/dev/null 2>&1; then
        if ! manifest_owns_resource "${PROJECT_ID}" "tables" "${tbl}" "${PROJECT_ID}.${DATASET}.${tbl}"; then
          CONFLICTS+=("${PROJECT_ID}.${DATASET}.${tbl}")
        fi
      fi
    done

    if (( ${#CONFLICTS[@]} > 0 )); then
      die "Pre-flight ABORT before first write: Found pre-existing non-demo table(s) with conflicting names: ${CONFLICTS[*]}. Existing data was NOT modified."
    fi

    if [[ "${DATASET_OWNED}" == "true" ]]; then
      log_ok "Pre-flight PASSED: Demo-owned dataset and tables verified for safe rerun."
    else
      log_ok "Pre-flight PASSED: Reusing pre-existing shared dataset '${DATASET}' (dataset_created_by_demo=false); zero conflicting demo tables found."
    fi
  else
    log_ok "Pre-flight PASSED: Dataset '${DATASET}' does not exist yet; safe to create."
  fi
fi

# 1. Create dataset locked to REGION (if not already present)
log_info "Ensuring BigQuery dataset '${PROJECT_ID}:${DATASET}' in '${REGION}'..."
if [[ "${DRY_RUN}" == "true" ]]; then
  log_info "[DRY-RUN] bq --project_id=${PROJECT_ID} mk --dataset --location=${REGION} ${PROJECT_ID}:${DATASET}"
else
  if [[ "${DATASET_EXISTS}" == "true" ]]; then
    log_ok "Dataset '${DATASET}' already exists (ownership preserved)."
  else
    bq --project_id="${PROJECT_ID}" mk --dataset \
      --location="${REGION}" \
      --description="GCP Knowledge Catalog hands-on demo dataset (Three Revenues scenario)" \
      "${PROJECT_ID}:${DATASET}" >/dev/null
    manifest_set_dataset_owned "${PROJECT_ID}" true
    log_ok "Created dataset '${PROJECT_ID}:${DATASET}' in ${REGION} (recorded dataset_created_by_demo=true)."
  fi
fi

bq_create_owned_table() {
  local table_name="$1"
  local label="$2"
  local sql="$3"
  log_info "Running SQL: ${label}"
  if [[ "${DRY_RUN}" == "true" ]]; then
    log_info "[DRY-RUN] ${sql}"
    return 0
  fi
  local out
  if ! out="$(bq --project_id="${PROJECT_ID}" --location="${REGION}" query \
    --use_legacy_sql=false \
    --nouse_cache \
    --quiet \
    "${sql}" 2>&1)"; then
    die "BigQuery query failed for '${table_name}': ${out}"
  fi
  manifest_record_resource "${PROJECT_ID}" "tables" "${table_name}" "${PROJECT_ID}.${DATASET}.${table_name}"
}

# 2. Build all 6 tables with DATE_SUB(CURRENT_DATE(), INTERVAL 1 DAY)
bq_create_owned_table "raw_orders" "Create raw_orders (5 orders, gross=\$1,000,000, platform_fee=\$40,000)" "
CREATE OR REPLACE TABLE \`${PROJECT_ID}.${DATASET}.raw_orders\` AS
SELECT * FROM UNNEST([
  STRUCT('ORD-001' AS order_id, 'CUST-01' AS customer_id, DATE_SUB(CURRENT_DATE(), INTERVAL 1 DAY) AS order_date, 300000 AS gross_amount, 12000 AS platform_fee, 'COMPLETED' AS status),
  STRUCT('ORD-002', 'CUST-02', DATE_SUB(CURRENT_DATE(), INTERVAL 1 DAY), 250000, 10000, 'COMPLETED'),
  STRUCT('ORD-003', 'CUST-03', DATE_SUB(CURRENT_DATE(), INTERVAL 1 DAY), 200000,  8000, 'COMPLETED'),
  STRUCT('ORD-004', 'CUST-04', DATE_SUB(CURRENT_DATE(), INTERVAL 1 DAY), 150000,  6000, 'COMPLETED'),
  STRUCT('ORD-005', 'CUST-05', DATE_SUB(CURRENT_DATE(), INTERVAL 1 DAY), 100000,  4000, 'COMPLETED')
]);
"

bq_create_owned_table "raw_refunds" "Create raw_refunds (1 valid refund REF-001=\$10,000)" "
CREATE OR REPLACE TABLE \`${PROJECT_ID}.${DATASET}.raw_refunds\` AS
SELECT
  'REF-001' AS refund_id,
  'ORD-005' AS order_id,
  DATE_SUB(CURRENT_DATE(), INTERVAL 1 DAY) AS refund_date,
  10000 AS refund_amount;
"

bq_create_owned_table "orders_gross" "CTAS orders_gross (Gross Revenue = \$1,000,000)" "
CREATE OR REPLACE TABLE \`${PROJECT_ID}.${DATASET}.orders_gross\` AS
SELECT
  order_id,
  customer_id,
  order_date,
  gross_amount
FROM \`${PROJECT_ID}.${DATASET}.raw_orders\`;
"

bq_create_owned_table "orders_net" "CTAS orders_net (Net Revenue = \$990,000)" "
CREATE OR REPLACE TABLE \`${PROJECT_ID}.${DATASET}.orders_net\` AS
SELECT
  o.order_id,
  o.customer_id,
  o.order_date,
  o.gross_amount,
  COALESCE(r.refund_amount, 0) AS refund_amount,
  o.gross_amount - COALESCE(r.refund_amount, 0) AS net_amount,
  o.platform_fee
FROM \`${PROJECT_ID}.${DATASET}.raw_orders\` AS o
LEFT JOIN (
  SELECT
    order_id,
    SUM(refund_amount) AS refund_amount
  FROM \`${PROJECT_ID}.${DATASET}.raw_refunds\`
  GROUP BY order_id
) AS r
  ON o.order_id = r.order_id;
"

bq_create_owned_table "settlements" "CTAS settlements (Settlement Amount = \$950,000)" "
CREATE OR REPLACE TABLE \`${PROJECT_ID}.${DATASET}.settlements\` AS
SELECT
  order_id,
  customer_id,
  order_date,
  net_amount,
  platform_fee,
  net_amount - platform_fee AS settlement_amount
FROM \`${PROJECT_ID}.${DATASET}.orders_net\`;
"

bq_create_owned_table "orders_ask_kevin" "Create isolated legacy table orders_ask_kevin (\$982,500, no lineage)" "
CREATE OR REPLACE TABLE \`${PROJECT_ID}.${DATASET}.orders_ask_kevin\` AS
SELECT
  DATE_SUB(CURRENT_DATE(), INTERVAL 1 DAY) AS report_date,
  982500 AS rev_final_v2;
"

CTAS_DONE_TS="$(date +%s)"
log_ok "All 6 BigQuery tables created and recorded in ownership manifest."

if [[ "${DRY_RUN}" == "true" ]]; then
  log_info "[DRY-RUN] Skipping SQL reconciliation and Catalog/Lineage polling."
  exit 0
fi

# 3. Automated SQL reconciliation check
log_info "Running SQL reconciliation check..."
RECON_JSON="$(bq --project_id="${PROJECT_ID}" --location="${REGION}" query \
  --use_legacy_sql=false \
  --format=json \
  --quiet \
  "SELECT
    (SELECT SUM(gross_amount) FROM \`${PROJECT_ID}.${DATASET}.orders_gross\`) AS orders_gross_sum,
    (SELECT SUM(net_amount) FROM \`${PROJECT_ID}.${DATASET}.orders_net\`) AS orders_net_sum,
    (SELECT SUM(settlement_amount) FROM \`${PROJECT_ID}.${DATASET}.settlements\`) AS settlements_sum,
    (SELECT SUM(rev_final_v2) FROM \`${PROJECT_ID}.${DATASET}.orders_ask_kevin\`) AS legacy_sum")"

GROSS_SUM="$(echo "${RECON_JSON}" | jq -r '.[0].orders_gross_sum')"
NET_SUM="$(echo "${RECON_JSON}" | jq -r '.[0].orders_net_sum')"
SETTLE_SUM="$(echo "${RECON_JSON}" | jq -r '.[0].settlements_sum')"
LEGACY_SUM="$(echo "${RECON_JSON}" | jq -r '.[0].legacy_sum')"

log_info "Reconciliation sums: gross=${GROSS_SUM}, net=${NET_SUM}, settlements=${SETTLE_SUM}, orders_ask_kevin=${LEGACY_SUM}"
[[ "${GROSS_SUM}" == "1000000" ]] || die "Expected orders_gross_sum=1000000, got ${GROSS_SUM}"
[[ "${NET_SUM}" == "990000" ]]    || die "Expected orders_net_sum=990000, got ${NET_SUM}"
[[ "${SETTLE_SUM}" == "950000" ]] || die "Expected settlements_sum=950000, got ${SETTLE_SUM}"
[[ "${LEGACY_SUM}" == "982500" ]] || die "Expected legacy_sum=982500, got ${LEGACY_SUM}"
log_ok "Reconciliation PASSED: \$1,000,000 / \$990,000 / \$950,000 / \$982,500."

# 4. Poll Knowledge Catalog searchEntries until all 6 tables are indexed
CATALOG_TIMEOUT="${CATALOG_TIMEOUT:-300}"
CATALOG_ELAPSED=""
log_info "Polling Knowledge Catalog searchEntries until all 6 tables are indexed (timeout ${CATALOG_TIMEOUT}s)..."
while true; do
  NOW_TS="$(date +%s)"
  ELAPSED=$(( NOW_TS - CTAS_DONE_TS ))

  SEARCH_URL="https://dataplex.googleapis.com/v1/projects/${PROJECT_ID}/locations/global:searchEntries"
  PAYLOAD="$(jq -nc --arg q "projectid=${PROJECT_ID} system=bigquery parent:${DATASET}" '{query: $q, pageSize: 50}')"
  RESP="$(gcp_rest POST "${SEARCH_URL}" "${PAYLOAD}")"
  CODE="$(echo "${RESP}" | head -n 1)"
  BODY="$(echo "${RESP}" | tail -n +2)"

  if [[ "${CODE}" -ge 200 && "${CODE}" -lt 300 ]]; then
    FOUND_COUNT=0
    for tbl in "${EXPECTED_TABLES[@]}"; do
      if echo "${BODY}" | jq -e --arg t "/tables/${tbl}" '[.results[]?.dataplexEntry.name // "" | select(endswith($t))] | length > 0' >/dev/null 2>&1; then
        FOUND_COUNT=$((FOUND_COUNT + 1))
      fi
    done

    if [[ "${FOUND_COUNT}" -eq "${#EXPECTED_TABLES[@]}" ]]; then
      CATALOG_ELAPSED="${ELAPSED}"
      log_ok "Knowledge Catalog indexed all ${FOUND_COUNT}/6 tables in ${CATALOG_ELAPSED}s."
      break
    fi
    log_info "Catalog indexing progress: ${FOUND_COUNT}/6 tables (${ELAPSED}s elapsed)..."
  else
    log_warn "searchEntries returned HTTP ${CODE} at ${ELAPSED}s (retrying)..."
  fi

  if (( ELAPSED >= CATALOG_TIMEOUT )); then
    log_warn "Catalog indexing did not reach 6/6 within ${CATALOG_TIMEOUT}s; continuing."
    break
  fi
  sleep 5
done

# 5. Poll Data Lineage searchLinks until settlements & orders_net upstream links surface
LINEAGE_TIMEOUT="${LINEAGE_TIMEOUT:-120}"
LINEAGE_ELAPSED=""
log_info "Polling Data Lineage API for settlements & orders_net upstream links (timeout ${LINEAGE_TIMEOUT}s)..."

check_lineage_target() {
  local table_name="$1"
  local fqn="bigquery:${PROJECT_ID}.${DATASET}.${table_name}"
  local url="https://datalineage.googleapis.com/v1/projects/${PROJECT_ID}/locations/${REGION}:searchLinks"
  local payload resp code body count
  payload="$(jq -nc --arg fqn "${fqn}" '{target: {fullyQualifiedName: $fqn}}')"
  resp="$(gcp_rest POST "${url}" "${payload}")"
  code="$(echo "${resp}" | head -n 1)"
  body="$(echo "${resp}" | tail -n +2)"
  if [[ "${code}" -ge 200 && "${code}" -lt 300 ]]; then
    count="$(echo "${body}" | jq -r '(.links // []) | length')"
    echo "${count}"
  else
    echo "0"
  fi
}

LINEAGE_POLL_START="$(date +%s)"
while true; do
  NOW_TS="$(date +%s)"
  ELAPSED=$(( NOW_TS - CTAS_DONE_TS ))
  POLL_ELAPSED=$(( NOW_TS - LINEAGE_POLL_START ))

  SETTLE_LINKS="$(check_lineage_target "settlements")"
  NET_LINKS="$(check_lineage_target "orders_net")"

  if (( SETTLE_LINKS >= 1 && NET_LINKS >= 2 )); then
    LINEAGE_ELAPSED="${ELAPSED}s"
    log_ok "Data Lineage surfaced in ${LINEAGE_ELAPSED} (orders_net upstream links=${NET_LINKS}, settlements upstream links=${SETTLE_LINKS})."
    break
  fi

  log_info "Lineage polling: orders_net=${NET_LINKS}/2, settlements=${SETTLE_LINKS}/1 (${ELAPSED}s since CTAS)..."
  if (( POLL_ELAPSED >= LINEAGE_TIMEOUT )); then
    LINEAGE_ELAPSED="pending-async"
    log_warn "Data Lineage is still propagating asynchronously after ${ELAPSED}s (orders_net=${NET_LINKS}, settlements=${SETTLE_LINKS}). On brand-new GCP projects this typically takes ~15-20 min; proceeding to next phase."
    break
  fi
  sleep 10
done

log_ok "Phase 1 complete. (Catalog=${CATALOG_ELAPSED:-timeout}s, Lineage=${LINEAGE_ELAPSED})"
