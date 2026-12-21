#!/usr/bin/env bash
# Phase 3 (EP3):
# 1. Attempt to create Dataplex Data Product ("Finance Revenue Product") via REST API
#    and add orders_net + settlements as Data Assets (handles Preview/Console fallback gracefully).
# 2. Generate gitignored local MCP client configs:
#    - mcp-config-group-a.local.json (BigQuery MCP only)
#    - mcp-config-group-b.local.json (BigQuery MCP + Knowledge Catalog/Dataplex MCP)
# 3. Run scripts/verify_mcp.sh live smoke test against both endpoints.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

init_defaults
require_cmd gcloud curl jq
require_project_id

DATA_PRODUCT_ID="finance-revenue-product"
GROUP_A_FILE="${REPO_ROOT}/mcp-config-group-a.local.json"
GROUP_B_FILE="${REPO_ROOT}/mcp-config-group-b.local.json"

log_step "Phase 3 (EP3): Data Product & Managed MCP A/B Setup"

# 1. Data Product creation via Dataplex v1 REST API
create_data_product() {
  local dp_base="https://dataplex.googleapis.com/v1/projects/${PROJECT_ID}/locations/${REGION}/dataProducts"
  local dp_url="${dp_base}/${DATA_PRODUCT_ID}"
  local active_user resp code body op_name

  log_info "Checking Dataplex Data Products API (${DATA_PRODUCT_ID} in ${REGION})..."
  if [[ "${DRY_RUN}" == "true" ]]; then
    log_info "[DRY-RUN] Would create Data Product '${DATA_PRODUCT_ID}' and attach orders_net & settlements."
    return 0
  fi

  resp="$(gcp_rest GET "${dp_url}")"
  code="$(echo "${resp}" | head -n 1)"
  body="$(echo "${resp}" | tail -n +2)"

  if [[ "${code}" == "200" ]]; then
    log_ok "Data Product '${DATA_PRODUCT_ID}' already exists."
  elif [[ "${code}" == "404" ]]; then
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
    resp="$(gcp_rest POST "${dp_base}?dataProductId=${DATA_PRODUCT_ID}" "${payload}")"
    code="$(echo "${resp}" | head -n 1)"
    body="$(echo "${resp}" | tail -n +2)"

    if [[ "${code}" -ge 200 && "${code}" -lt 300 ]]; then
      op_name="$(echo "${body}" | jq -r '.name // empty')"
      if [[ "${op_name}" == *"/operations/"* ]]; then
        wait_for_lro "https://dataplex.googleapis.com/v1/${op_name}" "Data Product creation" 180
      fi
      log_ok "Created Data Product '${DATA_PRODUCT_ID}'."
    else
      log_warn "Data Products API create returned HTTP ${code}: ${body}"
      log_warn "If Data Products is gated/Console-only in this project, create 'Finance Revenue Product' via Knowledge Catalog Console."
      return 0
    fi
  else
    log_warn "Data Products API check returned HTTP ${code}: ${body}"
    log_warn "Skipping automated Data Product creation; see README for Console steps."
    return 0
  fi

  # Attach orders_net and settlements as Data Assets
  local tbl asset_id asset_url asset_payload aresp acode abody aop
  for tbl in "orders_net" "settlements"; do
    asset_id="${tbl//_/-}"
    asset_url="${dp_url}/dataAssets/${asset_id}"
    aresp="$(gcp_rest GET "${asset_url}")"
    acode="$(echo "${aresp}" | head -n 1)"
    if [[ "${acode}" == "200" ]]; then
      log_ok "Data Asset '${asset_id}' already attached to '${DATA_PRODUCT_ID}'."
      continue
    fi

    asset_payload="$(jq -nc \
      --arg res "//bigquery.googleapis.com/projects/${PROJECT_ID}/datasets/${DATASET}/tables/${tbl}" \
      '{resource: $res}')"
    log_info "Attaching BigQuery table '${tbl}' as Data Asset '${asset_id}'..."
    aresp="$(gcp_rest POST "${dp_url}/dataAssets?dataAssetId=${asset_id}" "${asset_payload}")"
    acode="$(echo "${aresp}" | head -n 1)"
    abody="$(echo "${aresp}" | tail -n +2)"
    if [[ "${acode}" -ge 200 && "${acode}" -lt 300 ]]; then
      aop="$(echo "${abody}" | jq -r '.name // empty')"
      if [[ "${aop}" == *"/operations/"* ]]; then
        wait_for_lro "https://dataplex.googleapis.com/v1/${aop}" "Data Asset ${asset_id} attach" 180
      fi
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
bash "${SCRIPT_DIR}/verify_mcp.sh"

log_ok "Phase 3 complete."
