#!/usr/bin/env bash
# Phase 2 (EP2): Create data-governance Aspect Type, attach aspects to orders_net
# and orders_ask_kevin, verify schema enforcement rejection, and create Business
# Glossary (finance-metrics) with 2 terms and column links.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

init_defaults
require_cmd gcloud curl jq
require_project_id

ASPECT_TYPE_ID="data-governance"
GLOSSARY_ID="finance-metrics"
TEMPLATE_FILE="${REPO_ROOT}/config/data_governance_aspect.json"

log_step "Phase 2 (EP2): Governance Aspect Type, Entry Tagging & Business Glossary"

[[ -f "${TEMPLATE_FILE}" ]] || die "Aspect template not found: ${TEMPLATE_FILE}"

# 1. Create or reuse Aspect Type: data-governance
if [[ "${DRY_RUN}" != "true" ]] && gcloud dataplex aspect-types describe "${ASPECT_TYPE_ID}" \
  --project="${PROJECT_ID}" \
  --location="${REGION}" >/dev/null 2>&1; then
  log_ok "Aspect Type '${ASPECT_TYPE_ID}' already exists in ${REGION}."
else
  log_info "Creating Aspect Type '${ASPECT_TYPE_ID}' in ${REGION}..."
  run_cmd gcloud dataplex aspect-types create "${ASPECT_TYPE_ID}" \
    --project="${PROJECT_ID}" \
    --location="${REGION}" \
    --display-name="Data Governance" \
    --description="Ownership, certification status, and PII classification for analytics tables." \
    --metadata-template-file-name="${TEMPLATE_FILE}" \
    --quiet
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
  project_number="$(get_project_number "${PROJECT_ID}")"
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
bash "${SCRIPT_DIR}/demo_aspect_validation_error.sh"

# 4. Create Business Glossary: finance-metrics
if [[ "${DRY_RUN}" != "true" ]] && gcloud dataplex glossaries describe "${GLOSSARY_ID}" \
  --project="${PROJECT_ID}" \
  --location="${REGION}" >/dev/null 2>&1; then
  log_ok "Business Glossary '${GLOSSARY_ID}' already exists."
else
  log_info "Creating Business Glossary '${GLOSSARY_ID}' ('Finance Metrics')..."
  run_cmd gcloud dataplex glossaries create "${GLOSSARY_ID}" \
    --project="${PROJECT_ID}" \
    --location="${REGION}" \
    --display-name="Finance Metrics" \
    --description="Official standardized financial revenue and settlement metrics." \
    --quiet
  log_ok "Created Business Glossary '${GLOSSARY_ID}'."
fi

GLOSSARY_PARENT="projects/${PROJECT_ID}/locations/${REGION}/glossaries/${GLOSSARY_ID}"

create_glossary_term() {
  local term_id="$1"
  local display_name="$2"
  local description="$3"

  if [[ "${DRY_RUN}" != "true" ]] && gcloud dataplex glossaries terms describe "${term_id}" \
    --glossary="${GLOSSARY_ID}" \
    --project="${PROJECT_ID}" \
    --location="${REGION}" >/dev/null 2>&1; then
    log_ok "Glossary Term '${term_id}' already exists."
  else
    log_info "Creating Glossary Term '${term_id}' ('${display_name}')..."
    run_cmd gcloud dataplex glossaries terms create "${term_id}" \
      --glossary="${GLOSSARY_ID}" \
      --project="${PROJECT_ID}" \
      --location="${REGION}" \
      --parent="${GLOSSARY_PARENT}" \
      --display-name="${display_name}" \
      --description="${description}" \
      --quiet
    log_ok "Created Glossary Term '${term_id}'."
  fi
}

create_glossary_term \
  "net-revenue" \
  "淨營收 (Net Revenue)" \
  "官方核准之每日淨營收定義：總交易額扣除已核准退款（gross_amount - COALESCE(refund_amount, 0)）。唯一標準來源為 ${DATASET}.orders_net.net_amount，嚴禁使用已棄用之 orders_ask_kevin。"

create_glossary_term \
  "settlement-amount" \
  "結算款 (Settlement Amount)" \
  "官方實際撥付結算金額定義：淨營收扣除平台手續費（net_amount - platform_fee）。標準來源為 ${DATASET}.settlements.settlement_amount，上游血緣來自 orders_net。"

# 5. Link Glossary Terms to BigQuery columns via Dataplex Entry Links API (definition link)
link_term_to_column() {
  local link_id="$1"
  local term_id="$2"
  local table_name="$3"
  local column_name="$4"

  log_info "Linking glossary term '${term_id}' -> ${DATASET}.${table_name}.${column_name}..."
  if [[ "${DRY_RUN}" == "true" ]]; then
    log_info "[DRY-RUN] Would create definition EntryLink '${link_id}'."
    return 0
  fi

  local project_number url payload resp code body
  project_number="$(get_project_number "${PROJECT_ID}")"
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
    log_ok "Linked term '${term_id}' to column '${table_name}.${column_name}'."
  elif [[ "${code}" == "409" ]]; then
    log_ok "EntryLink '${link_id}' already exists."
  else
    log_warn "EntryLink '${link_id}' returned HTTP ${code}: ${body}"
  fi
}

link_term_to_column "link-net-revenue-col" "net-revenue" "orders_net" "net_amount"
link_term_to_column "link-settlement-amount-col" "settlement-amount" "settlements" "settlement_amount"

log_ok "Phase 2 governance setup complete."
