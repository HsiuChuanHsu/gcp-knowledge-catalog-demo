#!/usr/bin/env bash
# Phase 2 (EP2 Profiling vs. Quality):
# 1. Idempotently insert 1 bad refund row (REF-BAD-01, order_id=NULL, $5,000) into raw_refunds
# 2. Create & run Data Profile Scan -> verify order_id null ratio = 50% (0.5)
# 3. Create & run Data Quality Scan (order_id NOT NULL, threshold 100%) -> verify FAILED

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

init_defaults
require_cmd gcloud bq curl jq
require_project_id

PROFILE_SCAN_ID="raw-refunds-profile-scan"
DQ_SCAN_ID="raw-refunds-dq-scan"
DQ_SPEC_FILE="${REPO_ROOT}/config/dq_raw_refunds_spec.json"
BQ_RESOURCE="//bigquery.googleapis.com/projects/${PROJECT_ID}/datasets/${DATASET}/tables/raw_refunds"

log_step "Phase 2 (EP2): Bad Data Injection, Data Profile Scan & Data Quality Scan"

[[ -f "${DQ_SPEC_FILE}" ]] || die "DQ spec file not found: ${DQ_SPEC_FILE}"

# 1. Idempotently inject bad refund row
log_info "Injecting bad refund row REF-BAD-01 (order_id=NULL, amount=\$5,000) into ${DATASET}.raw_refunds..."
if [[ "${DRY_RUN}" == "true" ]]; then
  log_info "[DRY-RUN] Would MERGE/INSERT REF-BAD-01 into ${PROJECT_ID}.${DATASET}.raw_refunds"
else
  bq --project_id="${PROJECT_ID}" --location="${REGION}" query \
    --use_legacy_sql=false \
    --quiet \
    "MERGE \`${PROJECT_ID}.${DATASET}.raw_refunds\` AS T
     USING (
       SELECT
         'REF-BAD-01' AS refund_id,
         CAST(NULL AS STRING) AS order_id,
         DATE_SUB(CURRENT_DATE(), INTERVAL 1 DAY) AS refund_date,
         5000 AS refund_amount
     ) AS S
     ON T.refund_id = S.refund_id
     WHEN NOT MATCHED THEN
       INSERT (refund_id, order_id, refund_date, refund_amount)
       VALUES (S.refund_id, S.order_id, S.refund_date, S.refund_amount);" >/dev/null

  ROW_STATS="$(bq --project_id="${PROJECT_ID}" --location="${REGION}" query \
    --use_legacy_sql=false \
    --format=json \
    --quiet \
    "SELECT COUNT(*) AS total_rows, COUNTIF(order_id IS NULL) AS null_order_ids FROM \`${PROJECT_ID}.${DATASET}.raw_refunds\`")"
  TOTAL_ROWS="$(echo "${ROW_STATS}" | jq -r '.[0].total_rows')"
  NULL_ROWS="$(echo "${ROW_STATS}" | jq -r '.[0].null_order_ids')"
  log_ok "raw_refunds verified: total_rows=${TOTAL_ROWS}, null_order_ids=${NULL_ROWS}"
  [[ "${TOTAL_ROWS}" == "2" && "${NULL_ROWS}" == "1" ]] || die "Expected 2 rows with 1 NULL order_id in raw_refunds."
fi

# Helper: run a datascan and poll job until SUCCEEDED or FAILED
run_and_wait_datascan() {
  local scan_id="$1"
  local label="$2"
  local run_url="https://dataplex.googleapis.com/v1/projects/${PROJECT_ID}/locations/${REGION}/dataScans/${scan_id}:run"

  log_info "Triggering ${label} (${scan_id})..." >&2
  local resp code body job_name
  resp="$(gcp_rest POST "${run_url}" "{}")"
  code="$(echo "${resp}" | head -n 1)"
  body="$(echo "${resp}" | tail -n +2)"

  if [[ "${code}" -lt 200 || "${code}" -ge 300 ]]; then
    die "Failed to trigger ${label} (HTTP ${code}): ${body}"
  fi

  job_name="$(echo "${body}" | jq -r '.job.name // empty')"
  [[ -n "${job_name}" ]] || die "No job name returned for ${label}: ${body}"
  log_info "${label} job started: ${job_name##*/}" >&2

  local start_ts now_ts elapsed state job_url jresp jcode jbody
  start_ts="$(date +%s)"
  job_url="https://dataplex.googleapis.com/v1/${job_name}?view=FULL"

  while true; do
    jresp="$(gcp_rest GET "${job_url}")"
    jcode="$(echo "${jresp}" | head -n 1)"
    jbody="$(echo "${jresp}" | tail -n +2)"

    if [[ "${jcode}" -lt 200 || "${jcode}" -ge 300 ]]; then
      die "Failed polling ${label} job (HTTP ${jcode}): ${jbody}"
    fi

    state="$(echo "${jbody}" | jq -r '.state // "UNKNOWN"')"
    now_ts="$(date +%s)"
    elapsed=$(( now_ts - start_ts ))

    case "${state}" in
      SUCCEEDED)
        log_ok "${label} job completed in ${elapsed}s (state=SUCCEEDED)." >&2
        echo "${jbody}"
        return 0
        ;;
      FAILED|CANCELLED)
        die "${label} job ended with state=${state}: $(echo "${jbody}" | jq -r '.message // .')"
        ;;
      *)
        log_info "${label} state=${state} (${elapsed}s elapsed)..." >&2
        ;;
    esac

    if (( elapsed >= 300 )); then
      die "Timed out waiting for ${label} job after 300s."
    fi
    sleep 8
  done
}

# 2. Create (or reuse) Data Profile Scan
if [[ "${DRY_RUN}" != "true" ]] && gcloud dataplex datascans describe "${PROFILE_SCAN_ID}" \
  --project="${PROJECT_ID}" \
  --location="${REGION}" >/dev/null 2>&1; then
  log_ok "Data Profile Scan '${PROFILE_SCAN_ID}' already exists."
else
  log_info "Creating Data Profile Scan '${PROFILE_SCAN_ID}' on raw_refunds..."
  run_cmd gcloud dataplex datascans create data-profile "${PROFILE_SCAN_ID}" \
    --project="${PROJECT_ID}" \
    --location="${REGION}" \
    --display-name="Raw Refunds Profile Scan" \
    --description="Statistical profile scan for raw_refunds (detects null ratio on order_id)." \
    --data-source-resource="${BQ_RESOURCE}" \
    --enable-catalog-publishing \
    --quiet
  log_ok "Created Data Profile Scan '${PROFILE_SCAN_ID}'."
fi

# 3. Create (or reuse) Data Quality Scan
if [[ "${DRY_RUN}" != "true" ]] && gcloud dataplex datascans describe "${DQ_SCAN_ID}" \
  --project="${PROJECT_ID}" \
  --location="${REGION}" >/dev/null 2>&1; then
  log_ok "Data Quality Scan '${DQ_SCAN_ID}' already exists."
else
  log_info "Creating Data Quality Scan '${DQ_SCAN_ID}' on raw_refunds..."
  run_cmd gcloud dataplex datascans create data-quality "${DQ_SCAN_ID}" \
    --project="${PROJECT_ID}" \
    --location="${REGION}" \
    --display-name="Raw Refunds DQ Scan" \
    --description="Enforces order_id NOT NULL (threshold 100%) on raw_refunds." \
    --data-source-resource="${BQ_RESOURCE}" \
    --data-quality-spec-file="${DQ_SPEC_FILE}" \
    --quiet
  log_ok "Created Data Quality Scan '${DQ_SCAN_ID}'."
fi

if [[ "${DRY_RUN}" == "true" ]]; then
  log_info "[DRY-RUN] Skipping scan execution and result verification."
  exit 0
fi

# 4. Run & verify Data Profile Scan (order_id nullRatio == 0.5)
PROFILE_JOB_JSON="$(run_and_wait_datascan "${PROFILE_SCAN_ID}" "Data Profile Scan")"
NULL_RATIO="$(echo "${PROFILE_JOB_JSON}" | jq -r '.dataProfileResult.profile.fields[] | select(.name == "order_id") | .profile.nullRatio // empty')"
ROW_COUNT="$(echo "${PROFILE_JOB_JSON}" | jq -r '.dataProfileResult.rowCount // empty')"

log_info "Data Profile result: rowCount=${ROW_COUNT}, order_id.nullRatio=${NULL_RATIO}"
if awk -v r="${NULL_RATIO}" 'BEGIN { exit !(r+0 >= 0.499 && r+0 <= 0.501) }'; then
  log_ok "Data Profile VERIFIED: order_id null ratio = 50% (${NULL_RATIO})."
else
  die "Expected order_id nullRatio=0.5 (50%), got '${NULL_RATIO}'."
fi

# 5. Run & verify Data Quality Scan (passed == false => FAILED)
# Note: Proto3 JSON omits boolean fields when false, and jq's `//` treats false as falsy;
# use `(.passed // false)` so omitted or false both normalize to "false".
DQ_JOB_JSON="$(run_and_wait_datascan "${DQ_SCAN_ID}" "Data Quality Scan")"
DQ_PASSED="$(echo "${DQ_JOB_JSON}" | jq -r 'if .dataQualityResult.passed == true then "true" else "false" end')"
DQ_RULE_PASSED="$(echo "${DQ_JOB_JSON}" | jq -r 'if .dataQualityResult.rules[0].passed == true then "true" else "false" end')"
DQ_PASS_RATIO="$(echo "${DQ_JOB_JSON}" | jq -r '.dataQualityResult.rules[0].passRatio // "0"')"
DQ_EVAL_COUNT="$(echo "${DQ_JOB_JSON}" | jq -r '.dataQualityResult.rules[0].evaluatedCount // "?"')"
DQ_PASS_COUNT="$(echo "${DQ_JOB_JSON}" | jq -r '.dataQualityResult.rules[0].passedCount // "0"')"

log_info "Data Quality result: overall_passed=${DQ_PASSED}, rule_passed=${DQ_RULE_PASSED}, passedCount=${DQ_PASS_COUNT}/${DQ_EVAL_COUNT}, passRatio=${DQ_PASS_RATIO}"
if [[ "${DQ_PASSED}" == "false" && "${DQ_RULE_PASSED}" == "false" ]]; then
  log_ok "Data Quality VERIFIED: order-id-not-null rule FAILED as expected (passRatio=${DQ_PASS_RATIO}, threshold=1.0)."
else
  die "Expected Data Quality Scan to FAIL (passed=false), got passed=${DQ_PASSED}."
fi

log_ok "Phase 2 bad data & scans complete."
