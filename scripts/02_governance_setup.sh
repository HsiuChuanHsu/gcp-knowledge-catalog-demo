#!/usr/bin/env bash
# Phase 2 (EP2): Pre-flight ownership check, create data-governance Aspect Type,
# attach aspects to demo-owned orders_net & orders_ask_kevin, verify schema enforcement,
# and create Business Glossary (finance-metrics) with 2 terms and column links.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

init_defaults
require_cmd gcloud curl jq

usage() {
  cat <<'EOF'
Usage: ./scripts/02_governance_setup.sh --project-id <PROJECT_ID> [OPTIONS]

Options:
  --project-id <id>   Target GCP project ID (required via CLI; must have verified manifest)
  --region <region>   Region (default: us-central1)
  --dataset <name>    BigQuery dataset name (default: ecommerce_demo)
  --dry-run           Print planned actions without modifying GCP resources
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

ASPECT_TYPE_ID="data-governance"
GLOSSARY_ID="finance-metrics"
TEMPLATE_FILE="${REPO_ROOT}/config/data_governance_aspect.json"

ASPECT_FULL="projects/${PROJECT_ID}/locations/${REGION}/aspectTypes/${ASPECT_TYPE_ID}"
GLOSSARY_FULL="projects/${PROJECT_ID}/locations/${REGION}/glossaries/${GLOSSARY_ID}"
TERM_NET_FULL="${GLOSSARY_FULL}/terms/net-revenue"
TERM_SETTLE_FULL="${GLOSSARY_FULL}/terms/settlement-amount"
LINK_NET_FULL="projects/${PROJECT_ID}/locations/${REGION}/entryGroups/@bigquery/entryLinks/link-net-revenue-col"
LINK_SETTLE_FULL="projects/${PROJECT_ID}/locations/${REGION}/entryGroups/@bigquery/entryLinks/link-settlement-amount-col"

log_step "Phase 2 (EP2): Governance Aspect Type, Entry Tagging & Business Glossary"

[[ -f "${TEMPLATE_FILE}" ]] || die "Aspect template not found: ${TEMPLATE_FILE}"

# 0. Pre-flight ownership verification BEFORE the very first write!
ASPECT_EXISTS="false"
GLOSSARY_EXISTS="false"
TERM_NET_EXISTS="false"
TERM_SETTLE_EXISTS="false"
LINK_NET_EXISTS="false"
LINK_SETTLE_EXISTS="false"

if [[ "${DRY_RUN}" != "true" ]]; then
  manifest_verify "${PROJECT_ID}" "${REGION}" "${DATASET}"

  for req_tbl in "orders_net" "orders_ask_kevin" "settlements"; do
    manifest_owns_resource "${PROJECT_ID}" "tables" "${req_tbl}" "${PROJECT_ID}.${DATASET}.${req_tbl}" \
      || die "Pre-flight ABORT: Required table '${PROJECT_ID}.${DATASET}.${req_tbl}' is not recorded as demo-owned in manifest. Run Phase 1 first."
  done

  CONFLICTS=()
  if gcloud dataplex aspect-types describe "${ASPECT_TYPE_ID}" --project="${PROJECT_ID}" --location="${REGION}" >/dev/null 2>&1; then
    ASPECT_EXISTS="true"
    manifest_owns_resource "${PROJECT_ID}" "aspect_types" "${ASPECT_TYPE_ID}" "${ASPECT_FULL}" || CONFLICTS+=("aspectType:${ASPECT_TYPE_ID}")
  fi

  if gcloud dataplex glossaries describe "${GLOSSARY_ID}" --project="${PROJECT_ID}" --location="${REGION}" >/dev/null 2>&1; then
    GLOSSARY_EXISTS="true"
    manifest_owns_resource "${PROJECT_ID}" "glossaries" "${GLOSSARY_ID}" "${GLOSSARY_FULL}" || CONFLICTS+=("glossary:${GLOSSARY_ID}")
  fi

  if gcloud dataplex glossaries terms describe "net-revenue" --glossary="${GLOSSARY_ID}" --project="${PROJECT_ID}" --location="${REGION}" >/dev/null 2>&1; then
    TERM_NET_EXISTS="true"
    manifest_owns_resource "${PROJECT_ID}" "glossary_terms" "net-revenue" "${TERM_NET_FULL}" || CONFLICTS+=("glossaryTerm:net-revenue")
  fi

  if gcloud dataplex glossaries terms describe "settlement-amount" --glossary="${GLOSSARY_ID}" --project="${PROJECT_ID}" --location="${REGION}" >/dev/null 2>&1; then
    TERM_SETTLE_EXISTS="true"
    manifest_owns_resource "${PROJECT_ID}" "glossary_terms" "settlement-amount" "${TERM_SETTLE_FULL}" || CONFLICTS+=("glossaryTerm:settlement-amount")
  fi

  if [[ "$(gcp_rest GET "https://dataplex.googleapis.com/v1/${LINK_NET_FULL}" | head -n 1)" == "200" ]]; then
    LINK_NET_EXISTS="true"
    manifest_owns_resource "${PROJECT_ID}" "entry_links" "link-net-revenue-col" "${LINK_NET_FULL}" || CONFLICTS+=("entryLink:link-net-revenue-col")
  fi

  if [[ "$(gcp_rest GET "https://dataplex.googleapis.com/v1/${LINK_SETTLE_FULL}" | head -n 1)" == "200" ]]; then
    LINK_SETTLE_EXISTS="true"
    manifest_owns_resource "${PROJECT_ID}" "entry_links" "link-settlement-amount-col" "${LINK_SETTLE_FULL}" || CONFLICTS+=("entryLink:link-settlement-amount-col")
  fi

  if (( ${#CONFLICTS[@]} > 0 )); then
    die "Pre-flight ABORT before first write: Found pre-existing non-demo governance resource(s): ${CONFLICTS[*]}. No resources were modified."
  fi
  log_ok "Pre-flight PASSED: Zero conflicting non-demo governance resources."
fi

# 1. Create or reuse demo-owned Aspect Type: data-governance
if [[ "${DRY_RUN}" != "true" && "${ASPECT_EXISTS}" == "true" ]]; then
  log_ok "Demo-owned Aspect Type '${ASPECT_TYPE_ID}' already exists in ${REGION}."
else
  log_info "Creating Aspect Type '${ASPECT_TYPE_ID}' in ${REGION}..."
  run_cmd gcloud dataplex aspect-types create "${ASPECT_TYPE_ID}" \
    --project="${PROJECT_ID}" \
    --location="${REGION}" \
    --display-name="Data Governance" \
    --description="Ownership, certification status, and PII classification for analytics tables." \
    --metadata-template-file-name="${TEMPLATE_FILE}" \
    --quiet
  if [[ "${DRY_RUN}" != "true" ]]; then
    manifest_record_resource "${PROJECT_ID}" "aspect_types" "${ASPECT_TYPE_ID}" "${ASPECT_FULL}"
  fi
  log_ok "Created Aspect Type '${ASPECT_TYPE_ID}'."
fi

# 2. Attach data-governance aspect to orders_net and orders_ask_kevin
attach_governance_aspect() {
  local table_name="$1"
  local owner_team="$2"
  local certification="$3"
  local pii_level="$4"

  log_info "Attaching data-governance aspect to '${table_name}' (owner=${owner_team}, cert=${certification}, pii=${pii_level})..."
  if [[ "${DRY_RUN}" == "true" ]]; then
    log_info "[DRY-RUN] Would PATCH ${table_name} with governance aspect."
    return 0
  fi

  local project_number aspect_key entry_id patch_url payload resp code body
  project_number="$(manifest_get "${PROJECT_ID}" '.project_number')"
  aspect_key="${project_number}.${REGION}.${ASPECT_TYPE_ID}"
  entry_id="bigquery.googleapis.com/projects/${PROJECT_ID}/datasets/${DATASET}/tables/${table_name}"
  patch_url="https://dataplex.googleapis.com/v1/projects/${PROJECT_ID}/locations/${REGION}/entryGroups/@bigquery/entries/${entry_id}?updateMask=aspects"

  payload="$(jq -nc \
    --arg key "${aspect_key}" \
    --arg atype "projects/${project_number}/locations/${REGION}/aspectTypes/${ASPECT_TYPE_ID}" \
    --arg owner "${owner_team}" \
    --arg cert "${certification}" \
    --arg pii "${pii_level}" \
    '{
      aspects: {
        ($key): {
          aspectType: $atype,
          data: {
            owner_team: $owner,
            certification: $cert,
            pii_level: $pii
          }
        }
      }
    }')"

  resp="$(gcp_rest PATCH "${patch_url}" "${payload}")"
  code="$(echo "${resp}" | head -n 1)"
  body="$(echo "${resp}" | tail -n +2)"

  if [[ "${code}" -lt 200 || "${code}" -ge 300 ]]; then
    die "Failed to attach aspect to '${table_name}' (HTTP ${code}): ${body}"
  fi
  log_ok "Attached data-governance aspect to '${table_name}'."
}

attach_governance_aspect "orders_net" "Finance" "APPROVED" "INTERNAL"
attach_governance_aspect "orders_ask_kevin" "Legacy" "DEPRECATED" "INTERNAL"

# 3. Run negative schema validation test (pii_level="有點敏感" => INVALID_ARGUMENT)
NEG_ARGS=(--project-id "${PROJECT_ID}" --region "${REGION}" --dataset "${DATASET}")
[[ "${DRY_RUN}" == "true" ]] && NEG_ARGS+=(--dry-run)
bash "${SCRIPT_DIR}/demo_aspect_validation_error.sh" "${NEG_ARGS[@]}"

# 4. Create or reuse demo-owned Business Glossary: finance-metrics
if [[ "${DRY_RUN}" != "true" && "${GLOSSARY_EXISTS}" == "true" ]]; then
  log_ok "Demo-owned Business Glossary '${GLOSSARY_ID}' already exists."
else
  log_info "Creating Business Glossary '${GLOSSARY_ID}' ('Finance Metrics')..."
  run_cmd gcloud dataplex glossaries create "${GLOSSARY_ID}" \
    --project="${PROJECT_ID}" \
    --location="${REGION}" \
    --display-name="Finance Metrics" \
    --description="Official standardized financial revenue and settlement metrics." \
    --quiet
  if [[ "${DRY_RUN}" != "true" ]]; then
    manifest_record_resource "${PROJECT_ID}" "glossaries" "${GLOSSARY_ID}" "${GLOSSARY_FULL}"
  fi
  log_ok "Created Business Glossary '${GLOSSARY_ID}'."
fi

create_glossary_term() {
  local term_id="$1"
  local display_name="$2"
  local description="$3"
  local exists_flag="$4"
  local full_name="${GLOSSARY_FULL}/terms/${term_id}"

  if [[ "${DRY_RUN}" != "true" && "${exists_flag}" == "true" ]]; then
    log_ok "Demo-owned Glossary Term '${term_id}' already exists."
  else
    log_info "Creating Glossary Term '${term_id}' ('${display_name}')..."
    run_cmd gcloud dataplex glossaries terms create "${term_id}" \
      --glossary="${GLOSSARY_ID}" \
      --project="${PROJECT_ID}" \
      --location="${REGION}" \
      --parent="${GLOSSARY_FULL}" \
      --display-name="${display_name}" \
      --description="${description}" \
      --quiet
    if [[ "${DRY_RUN}" != "true" ]]; then
      manifest_record_resource "${PROJECT_ID}" "glossary_terms" "${term_id}" "${full_name}"
    fi
    log_ok "Created Glossary Term '${term_id}'."
  fi
}

create_glossary_term \
  "net-revenue" \
  "淨營收 (Net Revenue)" \
  "官方核准之每日淨營收定義：總交易額扣除已核准退款（gross_amount - COALESCE(refund_amount, 0)）。唯一標準來源為 ${DATASET}.orders_net.net_amount，嚴禁使用已棄用之 orders_ask_kevin。" \
  "${TERM_NET_EXISTS}"

create_glossary_term \
  "settlement-amount" \
  "結算款 (Settlement Amount)" \
  "官方實際撥付結算金額定義：淨營收扣除平台手續費（net_amount - platform_fee）。標準來源為 ${DATASET}.settlements.settlement_amount，上游血緣來自 orders_net。" \
  "${TERM_SETTLE_EXISTS}"

# 5. Link Glossary Terms to BigQuery columns via Dataplex Entry Links API (definition link)
link_term_to_column() {
  local link_id="$1"
  local term_id="$2"
  local table_name="$3"
  local column_name="$4"
  local exists_flag="$5"
  local full_name="projects/${PROJECT_ID}/locations/${REGION}/entryGroups/@bigquery/entryLinks/${link_id}"

  if [[ "${DRY_RUN}" != "true" && "${exists_flag}" == "true" ]]; then
    log_ok "Demo-owned EntryLink '${link_id}' already exists."
    return 0
  fi

  log_info "Linking glossary term '${term_id}' -> ${DATASET}.${table_name}.${column_name}..."
  if [[ "${DRY_RUN}" == "true" ]]; then
    log_info "[DRY-RUN] Would create definition EntryLink '${link_id}'."
    return 0
  fi

  local project_number url payload resp code body
  project_number="$(manifest_get "${PROJECT_ID}" '.project_number')"
  url="https://dataplex.googleapis.com/v1/projects/${PROJECT_ID}/locations/${REGION}/entryGroups/@bigquery/entryLinks?entryLinkId=${link_id}"

  payload="$(jq -nc \
    --arg src "projects/${project_number}/locations/${REGION}/entryGroups/@bigquery/entries/bigquery.googleapis.com/projects/${PROJECT_ID}/datasets/${DATASET}/tables/${table_name}" \
    --arg col "Schema.${column_name}" \
    --arg tgt "projects/${project_number}/locations/${REGION}/entryGroups/@dataplex/entries/projects/${project_number}/locations/${REGION}/glossaries/${GLOSSARY_ID}/terms/${term_id}" \
    '{
      entryLinkType: "projects/dataplex-types/locations/global/entryLinkTypes/definition",
      entryReferences: [
        { name: $src, path: $col, type: "SOURCE" },
        { name: $tgt, type: "TARGET" }
      ]
    }')"

  resp="$(gcp_rest POST "${url}" "${payload}")"
  code="$(echo "${resp}" | head -n 1)"
  body="$(echo "${resp}" | tail -n +2)"

  if [[ "${code}" -ge 200 && "${code}" -lt 300 ]]; then
    manifest_record_resource "${PROJECT_ID}" "entry_links" "${link_id}" "${full_name}"
    log_ok "Linked term '${term_id}' to column '${table_name}.${column_name}'."
  else
    log_warn "EntryLink '${link_id}' returned HTTP ${code}: ${body}"
  fi
}

link_term_to_column "link-net-revenue-col" "net-revenue" "orders_net" "net_amount" "${LINK_NET_EXISTS}"
link_term_to_column "link-settlement-amount-col" "settlement-amount" "settlements" "settlement_amount" "${LINK_SETTLE_EXISTS}"

log_ok "Phase 2 governance setup complete."
