#!/usr/bin/env bash
# Phase 1 (EP1): Create BigQuery dataset & 6 demo tables using relative "yesterday"
# dates, verify exact revenue sums, and measure Knowledge Catalog & Data Lineage
# indexing latencies.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

init_defaults
require_cmd gcloud bq curl jq
require_project_id

log_step "Phase 1 (EP1): BigQuery Demo Dataset, 6 Tables & Lineage/Catalog Verification"

# 1. Create dataset locked to REGION
log_info "Ensuring BigQuery dataset '${PROJECT_ID}:${DATASET}' in '${REGION}'..."
if [[ "${DRY_RUN}" == "true" ]]; then
  log_info "[DRY-RUN] bq --project_id=${PROJECT_ID} mk --dataset --location=${REGION} ${PROJECT_ID}:${DATASET}"
else
  if bq --project_id="${PROJECT_ID}" show --format=none "${PROJECT_ID}:${DATASET}" >/dev/null 2>&1; then
    log_ok "Dataset '${DATASET}' already exists."
  else
    bq --project_id="${PROJECT_ID}" mk --dataset \
      --location="${REGION}" \
      --description="GCP Knowledge Catalog hands-on demo dataset (Three Revenues scenario)" \
      "${PROJECT_ID}:${DATASET}" >/dev/null
    log_ok "Created dataset '${PROJECT_ID}:${DATASET}' in ${REGION}."
  fi
fi

bq_run_sql() {
  local label="$1"
  local sql="$2"
  log_info "Running SQL: ${label}"
  if [[ "${DRY_RUN}" == "true" ]]; then
    log_info "[DRY-RUN] ${sql}"
    return 0
  fi
  bq --project_id="${PROJECT_ID}" --location="${REGION}" query \
    --use_legacy_sql=false \
    --nouse_cache \
    --quiet \
    "${sql}" >/dev/null
}

# 2. Build all 6 tables with DATE_SUB(CURRENT_DATE(), INTERVAL 1 DAY)
bq_run_sql "Create raw_orders (5 orders, gross=\$1,000,000, platform_fee=\$40,000)" "
CREATE OR REPLACE TABLE \`${PROJECT_ID}.${DATASET}.raw_orders\` AS
SELECT * FROM UNNEST([
  STRUCT('ORD-001' AS order_id, 'CUST-01' AS customer_id, DATE_SUB(CURRENT_DATE(), INTERVAL 1 DAY) AS order_date, 300000 AS gross_amount, 12000 AS platform_fee, 'COMPLETED' AS status),
  STRUCT('ORD-002', 'CUST-02', DATE_SUB(CURRENT_DATE(), INTERVAL 1 DAY), 250000, 10000, 'COMPLETED'),
  STRUCT('ORD-003', 'CUST-03', DATE_SUB(CURRENT_DATE(), INTERVAL 1 DAY), 200000,  8000, 'COMPLETED'),
  STRUCT('ORD-004', 'CUST-04', DATE_SUB(CURRENT_DATE(), INTERVAL 1 DAY), 150000,  6000, 'COMPLETED'),
  STRUCT('ORD-005', 'CUST-05', DATE_SUB(CURRENT_DATE(), INTERVAL 1 DAY), 100000,  4000, 'COMPLETED')
]);
"

bq_run_sql "Create raw_refunds (1 valid refund REF-001=\$10,000)" "
CREATE OR REPLACE TABLE \`${PROJECT_ID}.${DATASET}.raw_refunds\` AS
SELECT
  'REF-001' AS refund_id,
  'ORD-005' AS order_id,
  DATE_SUB(CURRENT_DATE(), INTERVAL 1 DAY) AS refund_date,
  10000 AS refund_amount;
"

bq_run_sql "CTAS orders_gross (Gross Revenue = \$1,000,000)" "
CREATE OR REPLACE TABLE \`${PROJECT_ID}.${DATASET}.orders_gross\` AS
SELECT
  order_id,
  customer_id,
  order_date,
  gross_amount
FROM \`${PROJECT_ID}.${DATASET}.raw_orders\`;
"

bq_run_sql "CTAS orders_net (Net Revenue = \$990,000)" "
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

bq_run_sql "CTAS settlements (Settlement Amount = \$950,000)" "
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

bq_run_sql "Create isolated legacy table orders_ask_kevin (\$982,500, no lineage)" "
CREATE OR REPLACE TABLE \`${PROJECT_ID}.${DATASET}.orders_ask_kevin\` AS
SELECT
  DATE_SUB(CURRENT_DATE(), INTERVAL 1 DAY) AS report_date,
  982500 AS rev_final_v2;
"

CTAS_DONE_TS="$(date +%s)"
log_ok "All 6 BigQuery tables created."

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
EXPECTED_TABLES=(
  "raw_orders"
  "raw_refunds"
  "orders_gross"
  "orders_net"
  "settlements"
  "orders_ask_kevin"
)

CATALOG_TIMEOUT=300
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
# Note: On a brand-new GCP project, BigQuery -> Data Lineage propagation commonly takes
# 15-20 minutes (official SLA: up to 30 min - 24 hrs). Keep default wait concise so
# setup.sh can proceed to Phase 2 & 3; override via LINEAGE_TIMEOUT=1200 if desired.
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
