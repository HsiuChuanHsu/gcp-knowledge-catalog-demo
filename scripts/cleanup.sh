#!/usr/bin/env bash
# Phase 4: Ownership-verified cleanup of demo-owned resources or a demo-created dedicated project.
#
# Safety guarantees:
# - `--project-id <id>` MUST be passed explicitly on CLI (never read from .env or shell env).
# - Requires a valid local ownership manifest matching live GCP project_number.
# - `--mode delete-project` ONLY permits deleting dedicated projects provably created by this demo
#   (verified via local manifest + live project_number + secondary GCP project label).
# - `--mode clean-resources` ONLY deletes resources recorded as created_by_demo=true; tables are
#   deleted individually (never `bq rm -r`), preserving reused projects, shared datasets, and
#   third-party tables.
# - Both modes print the full deletion plan and require explicit confirmation.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

init_defaults
require_cmd gcloud bq curl jq

MODE=""
CLI_REGION=""
CLI_DATASET=""
CONFIRM_PROJECT=""

usage() {
  cat <<'EOF'
Usage: ./scripts/cleanup.sh --project-id <PROJECT_ID> --mode <delete-project|clean-resources> [OPTIONS]

Options:
  --project-id <id>          Target GCP project ID (required via CLI; never read from .env/shell)
  --mode <mode>              Cleanup mode:
                               delete-project   Delete a demo-created dedicated GCP project
                               clean-resources  Delete ONLY demo-owned resources; keep project,
                                                shared dataset, and any third-party tables
  --region <region>          Optional region check (must match recorded ownership manifest)
  --dataset <name>           Optional dataset check (must match recorded ownership manifest)
  --confirm-project <id>     Non-interactive confirmation (must exactly match --project-id)
  --dry-run                  Print cleanup plan without deleting any resources
  -h, --help                 Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --project-id)      CLI_PROJECT_ID="$2"; shift 2 ;;
    --mode)            MODE="$2"; shift 2 ;;
    --region)          CLI_REGION="$2"; shift 2 ;;
    --dataset)         CLI_DATASET="$2"; shift 2 ;;
    --confirm-project) CONFIRM_PROJECT="$2"; shift 2 ;;
    --yes|-y)
      die "Blind '--yes' is disabled for safety. Run interactively to review the deletion plan and type the exact project ID (or pass '--confirm-project <PROJECT_ID>' for scripted confirmation)."
      ;;
    --dry-run)         DRY_RUN="true"; shift ;;
    -h|--help)         usage; exit 0 ;;
    *) die "Unknown argument: $1" ;;
  esac
done

require_cli_project_id
[[ "${MODE}" == "delete-project" || "${MODE}" == "clean-resources" ]] \
  || die "--mode must be 'delete-project' or 'clean-resources'. Run with --help."

# Verify ownership manifest & cross-check optional CLI region/dataset flags
manifest_verify "${PROJECT_ID}" "${CLI_REGION}" "${CLI_DATASET}"

REGION="$(manifest_get "${PROJECT_ID}" '.region')"
DATASET="$(manifest_get "${PROJECT_ID}" '.dataset')"
OWNERSHIP_MODE="$(manifest_get "${PROJECT_ID}" '.ownership_mode')"
PROJECT_NUMBER="$(manifest_get "${PROJECT_ID}" '.project_number')"
PROJECT_CREATED="$(manifest_get "${PROJECT_ID}" 'if .project_created_by_demo == true then "true" else "false" end')"
DATASET_CREATED="$(manifest_get "${PROJECT_ID}" 'if .dataset_created_by_demo == true then "true" else "false" end')"

list_owned_keys() {
  local cat="$1"
  manifest_get "${PROJECT_ID}" "(.resources.${cat} // {}) | to_entries[] | select(.value.created_by_demo == true) | .key"
}

remove_matching_local_configs() {
  local f cfg_proj
  for f in "${REPO_ROOT}/mcp-config-group-a.local.json" "${REPO_ROOT}/mcp-config-group-b.local.json"; do
    [[ -f "${f}" ]] || continue
    cfg_proj="$(jq -r '.mcpServers["gcp-bigquery"].headers["X-Goog-User-Project"] // empty' "${f}" 2>/dev/null || true)"
    if [[ "${cfg_proj}" == "${PROJECT_ID}" ]]; then
      if [[ "${DRY_RUN}" == "true" ]]; then
        log_info "[DRY-RUN] rm -f ${f}"
      else
        rm -f "${f}"
        log_ok "Removed local MCP config for '${PROJECT_ID}': $(basename "${f}")"
      fi
    fi
  done
}

require_confirmation() {
  local action_desc="$1"
  if [[ "${DRY_RUN}" == "true" ]]; then
    log_info "[DRY-RUN] Preview complete; no resources were modified."
    return 0
  fi

  if [[ -n "${CONFIRM_PROJECT}" ]]; then
    if [[ "${CONFIRM_PROJECT}" != "${PROJECT_ID}" ]]; then
      die "--confirm-project ('${CONFIRM_PROJECT}') does not match --project-id ('${PROJECT_ID}'). Aborted."
    fi
    log_info "Non-interactive confirmation matched exact project ID '${PROJECT_ID}'."
    return 0
  fi

  if [[ ! -t 0 ]]; then
    die "Interactive confirmation required for ${action_desc} (stdin is not a TTY). Re-run interactively or pass '--confirm-project ${PROJECT_ID}' after reviewing the plan."
  fi

  printf "Type the exact project ID '%s' to confirm %s: " "${PROJECT_ID}" "${action_desc}"
  local typed=""
  read -r typed
  [[ "${typed}" == "${PROJECT_ID}" ]] || die "Confirmation mismatch ('${typed}' != '${PROJECT_ID}'). Aborted."
}

print_resource_summary() {
  local cat label items
  for pair in \
    "data_assets:Data Assets" \
    "data_products:Data Products" \
    "data_scans:Data Scans" \
    "entry_links:Entry Links" \
    "glossary_terms:Glossary Terms" \
    "glossaries:Glossaries" \
    "tables:BigQuery Tables (${DATASET})" \
    "aspect_types:Aspect Types"; do
    cat="${pair%%:*}"
    label="${pair##*:}"
    items="$(list_owned_keys "${cat}" | awk '{printf "%s%s", (NR>1?", ":""), $0}' || true)"
    printf "  - %-28s: %s\n" "${label}" "${items:-<none recorded>}"
  done
}

# ==============================================================================
# MODE 1: delete-project (ONLY for provably demo-created dedicated projects)
# ==============================================================================
if [[ "${MODE}" == "delete-project" ]]; then
  log_step "Phase 4 Cleanup: Delete Dedicated Demo Project (${PROJECT_ID})"
  manifest_assert_can_delete_project "${PROJECT_ID}"

  echo ""
  echo "Cleanup Plan (--mode delete-project):"
  echo "  Project ID              : ${PROJECT_ID}"
  echo "  Project Number          : ${PROJECT_NUMBER}"
  echo "  Ownership Mode          : ${OWNERSHIP_MODE} (project_created_by_demo=${PROJECT_CREATED})"
  echo "  Region / Dataset        : ${REGION} / ${DATASET}"
  echo "  GCP Label Verified      : ${DEMO_PROJECT_LABEL_KEY}=${DEMO_PROJECT_LABEL_VALUE}"
  echo "  Action                  : PERMANENTLY SCHEDULE ENTIRE GCP PROJECT FOR DELETION"
  echo "  Recorded Demo Resources :"
  print_resource_summary
  echo ""

  require_confirmation "project deletion of '${PROJECT_ID}'"
  if [[ "${DRY_RUN}" == "true" ]]; then
    log_info "[DRY-RUN] gcloud projects delete ${PROJECT_ID} --quiet"
    remove_matching_local_configs
    exit 0
  fi

  gcloud projects delete "${PROJECT_ID}" --quiet
  remove_matching_local_configs
  manifest_delete_file "${PROJECT_ID}"
  log_ok "Dedicated demo project '${PROJECT_ID}' scheduled for deletion and ownership manifest removed."
  exit 0
fi

# ==============================================================================
# MODE 2: clean-resources (ONLY demo-owned resources; preserves project,
#         shared dataset, and third-party tables)
# ==============================================================================
log_step "Phase 4 Cleanup: Clean Demo-Owned Resources in '${PROJECT_ID}'"

echo ""
echo "Cleanup Plan (--mode clean-resources):"
echo "  Project ID              : ${PROJECT_ID} (PRESERVED)"
echo "  Project Number          : ${PROJECT_NUMBER}"
echo "  Ownership Mode          : ${OWNERSHIP_MODE} (project_created_by_demo=${PROJECT_CREATED})"
echo "  Region / Dataset        : ${REGION} / ${DATASET} (dataset_created_by_demo=${DATASET_CREATED})"
if [[ "${DATASET_CREATED}" == "true" ]]; then
  echo "  Dataset Policy          : Delete '${DATASET}' ONLY if empty after removing demo-owned tables (non-recursive)"
else
  echo "  Dataset Policy          : PRESERVE shared dataset '${DATASET}' and any non-demo tables"
fi
echo "  Demo-Owned Resources to Delete:"
print_resource_summary
echo ""

require_confirmation "cleaning demo-owned resources in '${PROJECT_ID}'"
if [[ "${DRY_RUN}" == "true" ]]; then
  remove_matching_local_configs
  exit 0
fi

# 1. Delete recorded Data Assets, then Data Products
while IFS= read -r asset_id; do
  [[ -n "${asset_id}" ]] || continue
  afull="$(manifest_get "${PROJECT_ID}" ".resources.data_assets[\"${asset_id}\"].full_name")"
  log_info "Deleting demo-owned Data Asset '${asset_id}'..."
  resp="$(gcp_rest DELETE "https://dataplex.googleapis.com/v1/${afull}")"
  code="$(echo "${resp}" | head -n 1)"
  body="$(echo "${resp}" | tail -n +2)"
  if [[ "${code}" -ge 200 && "${code}" -lt 300 ]]; then
    op="$(echo "${body}" | jq -r '.name // empty')"
    [[ "${op}" == *"/operations/"* ]] && wait_for_lro "https://dataplex.googleapis.com/v1/${op}" "Delete Data Asset ${asset_id}" 120
    manifest_remove_resource "${PROJECT_ID}" "data_assets" "${asset_id}"
    log_ok "Deleted Data Asset '${asset_id}'."
  elif [[ "${code}" == "404" ]]; then
    manifest_remove_resource "${PROJECT_ID}" "data_assets" "${asset_id}"
    log_info "Data Asset '${asset_id}' already absent."
  else
    log_warn "Failed deleting Data Asset '${asset_id}' (HTTP ${code}): ${body}"
  fi
done < <(list_owned_keys "data_assets")

while IFS= read -r dp_id; do
  [[ -n "${dp_id}" ]] || continue
  dpfull="$(manifest_get "${PROJECT_ID}" ".resources.data_products[\"${dp_id}\"].full_name")"
  log_info "Deleting demo-owned Data Product '${dp_id}'..."
  resp="$(gcp_rest DELETE "https://dataplex.googleapis.com/v1/${dpfull}")"
  code="$(echo "${resp}" | head -n 1)"
  body="$(echo "${resp}" | tail -n +2)"
  if [[ "${code}" -ge 200 && "${code}" -lt 300 ]]; then
    op="$(echo "${body}" | jq -r '.name // empty')"
    [[ "${op}" == *"/operations/"* ]] && wait_for_lro "https://dataplex.googleapis.com/v1/${op}" "Delete Data Product ${dp_id}" 120
    manifest_remove_resource "${PROJECT_ID}" "data_products" "${dp_id}"
    log_ok "Deleted Data Product '${dp_id}'."
  elif [[ "${code}" == "404" ]]; then
    manifest_remove_resource "${PROJECT_ID}" "data_products" "${dp_id}"
    log_info "Data Product '${dp_id}' already absent."
  else
    log_warn "Failed deleting Data Product '${dp_id}' (HTTP ${code}): ${body}"
  fi
done < <(list_owned_keys "data_products")

# 2. Delete recorded Data Scans
while IFS= read -r scan_id; do
  [[ -n "${scan_id}" ]] || continue
  if gcloud dataplex datascans describe "${scan_id}" --project="${PROJECT_ID}" --location="${REGION}" >/dev/null 2>&1; then
    log_info "Deleting demo-owned DataScan '${scan_id}'..."
    gcloud dataplex datascans delete "${scan_id}" \
      --project="${PROJECT_ID}" \
      --location="${REGION}" \
      --force \
      --quiet
    log_ok "Deleted DataScan '${scan_id}'."
  fi
  manifest_remove_resource "${PROJECT_ID}" "data_scans" "${scan_id}"
done < <(list_owned_keys "data_scans")

# 3. Delete recorded Entry Links
while IFS= read -r link_id; do
  [[ -n "${link_id}" ]] || continue
  lfull="$(manifest_get "${PROJECT_ID}" ".resources.entry_links[\"${link_id}\"].full_name")"
  log_info "Deleting demo-owned EntryLink '${link_id}'..."
  resp="$(gcp_rest DELETE "https://dataplex.googleapis.com/v1/${lfull}")"
  code="$(echo "${resp}" | head -n 1)"
  if [[ "${code}" -ge 200 && "${code}" -lt 300 || "${code}" == "404" ]]; then
    manifest_remove_resource "${PROJECT_ID}" "entry_links" "${link_id}"
    log_ok "Removed EntryLink '${link_id}'."
  else
    log_warn "Failed deleting EntryLink '${link_id}' (HTTP ${code}): $(echo "${resp}" | tail -n +2)"
  fi
done < <(list_owned_keys "entry_links")

# 4. Delete recorded Glossary Terms, then Glossaries
while IFS= read -r term_id; do
  [[ -n "${term_id}" ]] || continue
  tfull="$(manifest_get "${PROJECT_ID}" ".resources.glossary_terms[\"${term_id}\"].full_name")"
  glossary_id="$(echo "${tfull}" | sed -n 's|.*/glossaries/\([^/]*\)/terms/.*|\1|p')"
  if gcloud dataplex glossaries terms describe "${term_id}" \
    --glossary="${glossary_id}" --project="${PROJECT_ID}" --location="${REGION}" >/dev/null 2>&1; then
    log_info "Deleting demo-owned Glossary Term '${term_id}'..."
    gcloud dataplex glossaries terms delete "${term_id}" \
      --glossary="${glossary_id}" \
      --project="${PROJECT_ID}" \
      --location="${REGION}" \
      --quiet
    log_ok "Deleted Glossary Term '${term_id}'."
  fi
  manifest_remove_resource "${PROJECT_ID}" "glossary_terms" "${term_id}"
done < <(list_owned_keys "glossary_terms")

while IFS= read -r glossary_id; do
  [[ -n "${glossary_id}" ]] || continue
  if gcloud dataplex glossaries describe "${glossary_id}" --project="${PROJECT_ID}" --location="${REGION}" >/dev/null 2>&1; then
    log_info "Deleting demo-owned Glossary '${glossary_id}'..."
    gcloud dataplex glossaries delete "${glossary_id}" \
      --project="${PROJECT_ID}" \
      --location="${REGION}" \
      --quiet
    log_ok "Deleted Glossary '${glossary_id}'."
  fi
  manifest_remove_resource "${PROJECT_ID}" "glossaries" "${glossary_id}"
done < <(list_owned_keys "glossaries")

# 5. Delete ONLY demo-owned BigQuery tables individually (NEVER `bq rm -r`!)
while IFS= read -r tbl; do
  [[ -n "${tbl}" ]] || continue
  if bq --project_id="${PROJECT_ID}" show --format=none "${PROJECT_ID}:${DATASET}.${tbl}" >/dev/null 2>&1; then
    log_info "Deleting demo-owned BigQuery table '${PROJECT_ID}:${DATASET}.${tbl}'..."
    bq --project_id="${PROJECT_ID}" rm -f -t "${PROJECT_ID}:${DATASET}.${tbl}"
    log_ok "Deleted table '${tbl}'."
  fi
  manifest_remove_resource "${PROJECT_ID}" "tables" "${tbl}"
done < <(list_owned_keys "tables")

# 6. Delete dataset ONLY if created by demo AND completely empty (non-recursive!)
if [[ "${DATASET_CREATED}" == "true" ]]; then
  if bq --project_id="${PROJECT_ID}" show --format=none "${PROJECT_ID}:${DATASET}" >/dev/null 2>&1; then
    REMAINING_JSON="$(bq --project_id="${PROJECT_ID}" ls --format=json "${PROJECT_ID}:${DATASET}" 2>/dev/null || echo '[]')"
    [[ -z "${REMAINING_JSON}" ]] && REMAINING_JSON="[]"
    REMAINING_COUNT="$(echo "${REMAINING_JSON}" | jq 'length')"
    if [[ "${REMAINING_COUNT}" == "0" ]]; then
      log_info "Dataset '${PROJECT_ID}:${DATASET}' is demo-owned and empty; deleting dataset (non-recursive)..."
      bq --project_id="${PROJECT_ID}" rm -f -d "${PROJECT_ID}:${DATASET}"
      manifest_set_dataset_owned "${PROJECT_ID}" false
      log_ok "Deleted empty demo-owned dataset '${DATASET}'."
    else
      REMAINING_NAMES="$(echo "${REMAINING_JSON}" | jq -r '[.[].tableReference.tableId] | join(", ")')"
      log_warn "Preserving dataset '${PROJECT_ID}:${DATASET}' because ${REMAINING_COUNT} non-demo table(s)/view(s) remain: ${REMAINING_NAMES}."
    fi
  else
    manifest_set_dataset_owned "${PROJECT_ID}" false
  fi
else
  log_ok "Preserved shared dataset '${PROJECT_ID}:${DATASET}' (dataset_created_by_demo=false)."
fi

# 7. Delete recorded Aspect Types
while IFS= read -r aspect_id; do
  [[ -n "${aspect_id}" ]] || continue
  if gcloud dataplex aspect-types describe "${aspect_id}" --project="${PROJECT_ID}" --location="${REGION}" >/dev/null 2>&1; then
    log_info "Deleting demo-owned Aspect Type '${aspect_id}'..."
    gcloud dataplex aspect-types delete "${aspect_id}" \
      --project="${PROJECT_ID}" \
      --location="${REGION}" \
      --quiet
    log_ok "Deleted Aspect Type '${aspect_id}'."
  fi
  manifest_remove_resource "${PROJECT_ID}" "aspect_types" "${aspect_id}"
done < <(list_owned_keys "aspect_types")

remove_matching_local_configs
log_ok "All demo-owned resources cleaned from '${PROJECT_ID}' (project preserved)."
