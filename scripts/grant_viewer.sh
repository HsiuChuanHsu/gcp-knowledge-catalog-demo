#!/usr/bin/env bash
# Optional helper: Grant read-only analyst viewer + MCP toolUser permissions
# on a manifest-verified demo project to a specified Google account email.
# Usage:
#   ./scripts/grant_viewer.sh --project-id <id> --email <analyst@example.com> [--dry-run]

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

init_defaults
require_cmd gcloud jq

while [[ $# -gt 0 ]]; do
  case "$1" in
    --project-id) CLI_PROJECT_ID="$2"; shift 2 ;;
    --email)      VIEWER_EMAIL="$2"; shift 2 ;;
    --dry-run)    DRY_RUN="true"; shift ;;
    -h|--help)
      echo "Usage: $0 --project-id <PROJECT_ID> --email <VIEWER_EMAIL> [--dry-run]"
      exit 0
      ;;
    *) die "Unknown argument: $1" ;;
  esac
done

require_cli_project_id
[[ -n "${VIEWER_EMAIL:-}" ]] || die "VIEWER_EMAIL is required. Pass --email <email> or export VIEWER_EMAIL."

if [[ "${DRY_RUN}" != "true" ]]; then
  manifest_verify "${PROJECT_ID}"
fi

ROLES=(
  "roles/bigquery.dataViewer"
  "roles/bigquery.jobUser"
  "roles/dataplex.viewer"
  "roles/dataplex.catalogViewer"
  "roles/mcp.toolUser"
)

log_step "Granting Read-Only Analyst & MCP Viewer Roles (${PROJECT_ID})"
for role in "${ROLES[@]}"; do
  log_info "Binding ${role} -> user:${VIEWER_EMAIL}"
  run_cmd gcloud projects add-iam-policy-binding "${PROJECT_ID}" \
    --member="user:${VIEWER_EMAIL}" \
    --role="${role}" \
    --condition=None \
    --quiet >/dev/null
done

log_ok "Viewer roles granted on '${PROJECT_ID}'."
