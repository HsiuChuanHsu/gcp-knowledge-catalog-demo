#!/usr/bin/env bash
# Phase 3 (EP3):
# 0. Pre-flight ownership verification on orders_net, settlements, Data Product & Data Assets
# 1. Create (or reuse demo-owned) Dataplex Data Product ("Finance Revenue Product") via REST API
#    and attach orders_net + settlements as Data Assets
# 2. Generate gitignored local MCP client configs (Group A vs Group B)
# 3. Run scripts/verify_mcp.sh live smoke test against both endpoints.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

init_defaults
require_cmd gcloud curl jq

usage() {
  cat <<'EOF'
Usage: ./scripts/04_mcp_and_product.sh --project-id <PROJECT_ID> [OPTIONS]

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

DATA_PRODUCT_ID="finance-revenue-product"
DP_FULL="projects/${PROJECT_ID}/locations/${REGION}/dataProducts/${DATA_PRODUCT_ID}"
DP_BASE="https://dataplex.googleapis.com/v1/projects/${PROJECT_ID}/locations/${REGION}/dataProducts"
DP_URL="${DP_BASE}/${DATA_PRODUCT_ID}"
GROUP_A_FILE="${REPO_ROOT}/mcp-config-group-a.local.json"
GROUP_B_FILE="${REPO_ROOT}/mcp-config-group-b.local.json"

log_step "Phase 3 (EP3): Data Product & Managed MCP A/B Setup"

# 0. Pre-flight ownership verification BEFORE the very first write!
DP_EXISTS="false"
ASSET_NET_EXISTS="false"
ASSET_SETTLE_EXISTS="false"

if [[ "${DRY_RUN}" != "true" ]]; then
  manifest_verify "${PROJECT_ID}" "${REGION}" "${DATASET}"

  for req_tbl in "orders_net" "settlements"; do
    manifest_owns_resource "${PROJECT_ID}" "tables" "${req_tbl}" "${PROJECT_ID}.${DATASET}.${req_tbl}" \
      || die "Pre-flight ABORT: Required table '${PROJECT_ID}.${DATASET}.${req_tbl}' is not recorded as demo-owned in manifest. Run Phase 1 first."
  done

  CONFLICTS=()
  DP_CODE="$(gcp_rest GET "${DP_URL}" | head -n 1)"
  if [[ "${DP_CODE}" == "200" ]]; then
    DP_EXISTS="true"
    manifest_owns_resource "${PROJECT_ID}" "data_products" "${DATA_PRODUCT_ID}" "${DP_FULL}" \
      || CONFLICTS+=("dataProduct:${DATA_PRODUCT_ID}")

    for pair in "orders-net:ASSET_NET_EXISTS" "settlements:ASSET_SETTLE_EXISTS"; do
      aid="${pair%%:*}"
      var_name="${pair##*:}"
      afull="${DP_FULL}/dataAssets/${aid}"
      if [[ "$(gcp_rest GET "${DP_URL}/dataAssets/${aid}" | head -n 1)" == "200" ]]; then
        printf -v "${var_name}" '%s' "true"
        manifest_owns_resource "${PROJECT_ID}" "data_assets" "${aid}" "${afull}" \
          || CONFLICTS+=("dataAsset:${DATA_PRODUCT_ID}/${aid}")
      fi
    done
  fi

  if (( ${#CONFLICTS[@]} > 0 )); then
    die "Pre-flight ABORT before first write: Found pre-existing non-demo Data Product/Asset(s): ${CONFLICTS[*]}. No resources were modified."
  fi
  log_ok "Pre-flight PASSED: Data Product & Data Asset names verified safe."
fi

# 1. Data Product creation via Dataplex v1 REST API
create_data_product() {
  local active_user resp code body op_name

  log_info "Checking Dataplex Data Products API (${DATA_PRODUCT_ID} in ${REGION})..."
  if [[ "${DRY_RUN}" == "true" ]]; then
    log_info "[DRY-RUN] Would create Data Product '${DATA_PRODUCT_ID}' and attach orders_net & settlements."
    return 0
  fi

  if [[ "${DP_EXISTS}" == "true" ]]; then
    log_ok "Demo-owned Data Product '${DATA_PRODUCT_ID}' already exists."
  else
    active_user="$(get_active_account)"
    local payload
    payload="$(jq -nc \
      --arg dn "Finance Revenue Product" \
      --arg desc "Curated finance revenue data product bundling approved orders_net and settlements tables." \
      --arg email "${active_user}" \
      '{
        displayName: $dn,
        description: $desc,
        ownerEmails: [$email]
      }')"

    log_info "Creating Data Product '${DATA_PRODUCT_ID}' via Dataplex v1 REST API..."
    resp="$(gcp_rest POST "${DP_BASE}?dataProductId=${DATA_PRODUCT_ID}" "${payload}")"
    code="$(echo "${resp}" | head -n 1)"
    body="$(echo "${resp}" | tail -n +2)"

    if [[ "${code}" -ge 200 && "${code}" -lt 300 ]]; then
      op_name="$(echo "${body}" | jq -r '.name // empty')"
      if [[ "${op_name}" == *"/operations/"* ]]; then
        wait_for_lro "https://dataplex.googleapis.com/v1/${op_name}" "Data Product creation" 180
      fi
      manifest_record_resource "${PROJECT_ID}" "data_products" "${DATA_PRODUCT_ID}" "${DP_FULL}"
      log_ok "Created Data Product '${DATA_PRODUCT_ID}'."
    else
      log_warn "Data Products API create returned HTTP ${code}: ${body}"
      log_warn "If Data Products is gated/Console-only in this project, create 'Finance Revenue Product' via Knowledge Catalog Console."
      return 0
    fi
  fi

  # Attach orders_net and settlements as Data Assets
  local tbl asset_id exists_flag afull asset_payload aresp acode abody aop
  for tbl in "orders_net" "settlements"; do
    asset_id="${tbl//_/-}"
    afull="${DP_FULL}/dataAssets/${asset_id}"
    exists_flag="false"
    [[ "${asset_id}" == "orders-net" ]] && exists_flag="${ASSET_NET_EXISTS}"
    [[ "${asset_id}" == "settlements" ]] && exists_flag="${ASSET_SETTLE_EXISTS}"

    if [[ "${exists_flag}" == "true" ]]; then
      log_ok "Demo-owned Data Asset '${asset_id}' already attached to '${DATA_PRODUCT_ID}'."
      continue
    fi

    asset_payload="$(jq -nc \
      --arg res "//bigquery.googleapis.com/projects/${PROJECT_ID}/datasets/${DATASET}/tables/${tbl}" \
      '{resource: $res}')"
    log_info "Attaching BigQuery table '${tbl}' as Data Asset '${asset_id}'..."
    aresp="$(gcp_rest POST "${DP_URL}/dataAssets?dataAssetId=${asset_id}" "${asset_payload}")"
    acode="$(echo "${aresp}" | head -n 1)"
    abody="$(echo "${aresp}" | tail -n +2)"
    if [[ "${acode}" -ge 200 && "${acode}" -lt 300 ]]; then
      aop="$(echo "${abody}" | jq -r '.name // empty')"
      if [[ "${aop}" == *"/operations/"* ]]; then
        wait_for_lro "https://dataplex.googleapis.com/v1/${aop}" "Data Asset ${asset_id} attach" 180
      fi
      manifest_record_resource "${PROJECT_ID}" "data_assets" "${asset_id}" "${afull}"
      log_ok "Attached Data Asset '${asset_id}' (${tbl})."
    else
      log_warn "Attaching Data Asset '${asset_id}' returned HTTP ${acode}: ${abody}"
    fi
  done
}

create_data_product

# 2. Generate gitignored local MCP client config files (Group A vs Group B)
if [[ "${DRY_RUN}" == "true" ]]; then
  log_info "[DRY-RUN] Would write ${GROUP_A_FILE} and ${GROUP_B_FILE} (gitignored)."
else
  TOKEN="$(get_access_token)"

  jq -n \
    --arg auth "Bearer ${TOKEN}" \
    --arg proj "${PROJECT_ID}" \
    '{
      mcpServers: {
        "gcp-bigquery": {
          url: "https://bigquery.googleapis.com/mcp",
          headers: {
            Authorization: $auth,
            "X-Goog-User-Project": $proj
          }
        }
      }
    }' > "${GROUP_A_FILE}"
  chmod 600 "${GROUP_A_FILE}"
  log_ok "Generated gitignored Group A MCP config: $(basename "${GROUP_A_FILE}")"

  jq -n \
    --arg auth "Bearer ${TOKEN}" \
    --arg proj "${PROJECT_ID}" \
    '{
      mcpServers: {
        "gcp-bigquery": {
          url: "https://bigquery.googleapis.com/mcp",
          headers: {
            Authorization: $auth,
            "X-Goog-User-Project": $proj
          }
        },
        "gcp-knowledge-catalog": {
          url: "https://dataplex.googleapis.com/mcp",
          headers: {
            Authorization: $auth,
            "X-Goog-User-Project": $proj
          }
        }
      }
    }' > "${GROUP_B_FILE}"
  chmod 600 "${GROUP_B_FILE}"
  log_ok "Generated gitignored Group B MCP config: $(basename "${GROUP_B_FILE}")"
  log_warn "Access tokens in *.local.json expire in ~60 minutes; re-run Phase 3 right before filming to refresh."
fi

# 3. Run automated Managed MCP smoke test
VERIFY_ARGS=(--project-id "${PROJECT_ID}" --region "${REGION}" --dataset "${DATASET}")
[[ "${DRY_RUN}" == "true" ]] && VERIFY_ARGS+=(--dry-run)
bash "${SCRIPT_DIR}/verify_mcp.sh" "${VERIFY_ARGS[@]}"

log_ok "Phase 3 complete."
