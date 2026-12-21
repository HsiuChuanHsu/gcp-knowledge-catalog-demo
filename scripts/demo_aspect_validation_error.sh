#!/usr/bin/env bash
# Demo helper (EP2): Intentionally attempt to attach an invalid enum value
# (pii_level="有點敏感") to orders_net and assert that Knowledge Catalog rejects it
# with INVALID_ARGUMENT (HTTP 400).

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

init_defaults
require_cmd gcloud curl jq
require_project_id

ASPECT_TYPE_ID="${ASPECT_TYPE_ID:-data-governance}"
TARGET_TABLE="${TARGET_TABLE:-orders_net}"

log_step "EP2 Negative Test: Schema Enforcement Check (pii_level='有點敏感')"

if [[ "${DRY_RUN}" == "true" ]]; then
  log_info "[DRY-RUN] Would PATCH ${TARGET_TABLE} with pii_level='有點敏感' and expect HTTP 400 INVALID_ARGUMENT."
  exit 0
fi

PROJECT_NUMBER="$(get_project_number "${PROJECT_ID}")"
ASPECT_KEY="${PROJECT_NUMBER}.${REGION}.${ASPECT_TYPE_ID}"
ENTRY_ID="bigquery.googleapis.com/projects/${PROJECT_ID}/datasets/${DATASET}/tables/${TARGET_TABLE}"
PATCH_URL="https://dataplex.googleapis.com/v1/projects/${PROJECT_ID}/locations/${REGION}/entryGroups/@bigquery/entries/${ENTRY_ID}?updateMask=aspects"

PAYLOAD="$(jq -nc \
  --arg key "${ASPECT_KEY}" \
  --arg atype "projects/${PROJECT_NUMBER}/locations/${REGION}/aspectTypes/${ASPECT_TYPE_ID}" \
  '{
    aspects: {
      ($key): {
        aspectType: $atype,
        data: {
          owner_team: "Finance",
          certification: "APPROVED",
          pii_level: "有點敏感"
        }
      }
    }
  }')"

log_info "Attempting to write invalid enum value pii_level='有點敏感' onto '${TARGET_TABLE}'..."
RESP="$(gcp_rest PATCH "${PATCH_URL}" "${PAYLOAD}")"
CODE="$(echo "${RESP}" | head -n 1)"
BODY="$(echo "${RESP}" | tail -n +2)"

ERR_STATUS="$(echo "${BODY}" | jq -r '.error.status // empty')"
ERR_MSG="$(echo "${BODY}" | jq -r '.error.message // empty')"

if [[ "${CODE}" == "400" && "${ERR_STATUS}" == "INVALID_ARGUMENT" ]]; then
  log_ok "Schema enforcement VERIFIED! API rejected invalid value with HTTP 400 (${ERR_STATUS})."
  log_info "Error message: ${ERR_MSG}"
else
  die "Expected HTTP 400 INVALID_ARGUMENT, but got HTTP ${CODE} (${ERR_STATUS}): ${BODY}"
fi
