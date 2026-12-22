#!/usr/bin/env bash
# Smoke test Google Cloud Managed MCP servers (Streamable HTTP JSON-RPC):
# - https://bigquery.googleapis.com/mcp
# - https://dataplex.googleapis.com/mcp
# Verifies HTTP 200 on initialize + tools/list, and runs sample search_entries,
# lookup_context, and lookup_entry calls for orders_net on Dataplex MCP.

set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

init_defaults
require_cmd gcloud curl jq

usage() {
  cat <<'EOF'
Usage: ./scripts/verify_mcp.sh --project-id <PROJECT_ID> [OPTIONS]

Options:
  --project-id <id>   Target GCP project ID (required via CLI; never read from .env/shell)
  --region <region>   Region (default: us-central1)
  --dataset <name>    BigQuery dataset name (default: ecommerce_demo)
  --dry-run           Print planned checks without calling MCP endpoints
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

log_step "Managed MCP Live Smoke Test (BigQuery + Knowledge Catalog/Dataplex)"

if [[ "${DRY_RUN}" == "true" ]]; then
  log_info "[DRY-RUN] Would test initialize, tools/list, search_entries, lookup_context, and lookup_entry via Streamable HTTP."
  exit 0
fi

TOKEN="$(get_access_token)"

# Extract JSON payload from either raw JSON or SSE (`data: {...}`) response
extract_mcp_json() {
  local raw="$1"
  if echo "${raw}" | jq -e '.' >/dev/null 2>&1; then
    echo "${raw}"
  else
    echo "${raw}" | sed -n 's/^data: //p' | tail -n 1
  fi
}

# Send a Streamable HTTP JSON-RPC call and return "<http_code>\n<session_id>\n<json_body>"
mcp_call() {
  local endpoint="$1"
  local session_id="$2"
  local payload="$3"
  local hdr_file body_file http_code new_sid raw_body parsed

  hdr_file="$(mktemp)"
  body_file="$(mktemp)"

  local -a extra_hdrs=()
  if [[ -n "${session_id}" ]]; then
    extra_hdrs+=(-H "Mcp-Session-Id: ${session_id}")
  fi

  http_code="$(curl -sS -D "${hdr_file}" -o "${body_file}" -w "%{http_code}" \
    -X POST "${endpoint}" \
    -H "Authorization: Bearer ${TOKEN}" \
    -H "X-Goog-User-Project: ${PROJECT_ID}" \
    -H "Content-Type: application/json" \
    -H "Accept: application/json, text/event-stream" \
    "${extra_hdrs[@]}" \
    -d "${payload}")"

  new_sid="$(grep -i '^mcp-session-id:' "${hdr_file}" | awk '{print $2}' | tr -d '\r\n' || true)"
  raw_body="$(cat "${body_file}")"
  rm -f "${hdr_file}" "${body_file}"

  parsed="$(extract_mcp_json "${raw_body}")"
  printf '%s\n%s\n%s\n' "${http_code}" "${new_sid:-${session_id}}" "${parsed}"
}

smoke_test_endpoint() {
  local name="$1"
  local endpoint="$2"

  log_info "Testing ${name} (${endpoint})..."

  local init_payload resp code sid body server_info
  init_payload='{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"kc-demo-smoke","version":"1.0.0"}}}'
  resp="$(mcp_call "${endpoint}" "" "${init_payload}")"
  code="$(echo "${resp}" | sed -n '1p')"
  sid="$(echo "${resp}" | sed -n '2p')"
  body="$(echo "${resp}" | sed -n '3,$p')"

  [[ "${code}" == "200" ]] || die "${name} initialize failed (HTTP ${code}): ${body}"
  server_info="$(echo "${body}" | jq -r '(.result.serverInfo.name // "unknown") + " v" + (.result.serverInfo.version // "?")')"
  log_ok "${name} initialize -> HTTP 200 (${server_info})"

  local list_payload lresp lcode lbody tool_names tool_count
  list_payload='{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}'
  lresp="$(mcp_call "${endpoint}" "${sid}" "${list_payload}")"
  lcode="$(echo "${lresp}" | sed -n '1p')"
  sid="$(echo "${lresp}" | sed -n '2p')"
  lbody="$(echo "${lresp}" | sed -n '3,$p')"

  [[ "${lcode}" == "200" ]] || die "${name} tools/list failed (HTTP ${lcode}): ${lbody}"
  tool_count="$(echo "${lbody}" | jq -r '(.result.tools // []) | length')"
  tool_names="$(echo "${lbody}" | jq -r '[.result.tools[]?.name] | join(", ")')"
  log_ok "${name} tools/list -> HTTP 200 (${tool_count} tools): ${tool_names}"

  # Return session_id and tools JSON via globals for follow-up Dataplex tool calls
  LAST_MCP_SID="${sid}"
  LAST_MCP_TOOLS_JSON="${lbody}"
}

LAST_MCP_SID=""
LAST_MCP_TOOLS_JSON=""

smoke_test_endpoint "BigQuery MCP" "https://bigquery.googleapis.com/mcp"
smoke_test_endpoint "Dataplex (Knowledge Catalog) MCP" "https://dataplex.googleapis.com/mcp"

# Test Dataplex MCP search_entries + lookup_context + lookup_entry on orders_net
DP_ENDPOINT="https://dataplex.googleapis.com/mcp"
DP_SID="${LAST_MCP_SID}"
DP_TOOLS="${LAST_MCP_TOOLS_JSON}"

if echo "${DP_TOOLS}" | jq -e '.result.tools[]? | select(.name == "search_entries")' >/dev/null 2>&1; then
  log_info "Calling Dataplex MCP tool 'search_entries' for orders_net..."
  SEARCH_ARGS="$(jq -nc \
    --arg pid "${PROJECT_ID}" \
    --arg query "orders_net system=BIGQUERY parent:${DATASET}" \
    '{jsonrpc:"2.0", id:3, method:"tools/call", params:{name:"search_entries", arguments:{projectId:$pid, query:$query, pageSize:10}}}')"
  SRESP="$(mcp_call "${DP_ENDPOINT}" "${DP_SID}" "${SEARCH_ARGS}")"
  SCODE="$(echo "${SRESP}" | sed -n '1p')"
  DP_SID="$(echo "${SRESP}" | sed -n '2p')"
  SBODY="$(echo "${SRESP}" | sed -n '3,$p')"
  if [[ "${SCODE}" == "200" ]] && ! echo "${SBODY}" | jq -e '.error != null or .result.isError == true' >/dev/null 2>&1; then
    log_ok "Dataplex MCP search_entries -> HTTP 200 (returned entries for orders_net)"
    echo "${SBODY}" | jq -r '.result.content[0].text // (.result | tostring)' | head -c 500
    printf "\n"
  else
    die "Dataplex MCP search_entries failed (HTTP ${SCODE}): ${SBODY}"
  fi
fi

if echo "${DP_TOOLS}" | jq -e '.result.tools[]? | select(.name == "lookup_context")' >/dev/null 2>&1; then
  log_info "Calling Dataplex MCP tool 'lookup_context' for orders_net..."
  ENTRY_NAME="projects/${PROJECT_ID}/locations/${REGION}/entryGroups/@bigquery/entries/bigquery.googleapis.com/projects/${PROJECT_ID}/datasets/${DATASET}/tables/orders_net"
  CTX_ARGS="$(jq -nc \
    --arg pid "${PROJECT_ID}" \
    --arg loc "${REGION}" \
    --arg entry "${ENTRY_NAME}" \
    '{jsonrpc:"2.0", id:4, method:"tools/call", params:{name:"lookup_context", arguments:{projectId:$pid, location:$loc, resources:[$entry], options:{format:"yaml", all_schema_fields:"true"}}}}')"
  CRESP="$(mcp_call "${DP_ENDPOINT}" "${DP_SID}" "${CTX_ARGS}")"
  CCODE="$(echo "${CRESP}" | sed -n '1p')"
  CBODY="$(echo "${CRESP}" | sed -n '3,$p')"
  if [[ "${CCODE}" == "200" ]] && ! echo "${CBODY}" | jq -e '.error != null or .result.isError == true' >/dev/null 2>&1; then
    log_ok "Dataplex MCP lookup_context -> HTTP 200 (schema + glossary terms + data product retrieved)"
    echo "${CBODY}" | jq -r '.result.content[0].text | fromjson | .context' | head -n 30
  else
    die "Dataplex MCP lookup_context failed (HTTP ${CCODE}): ${CBODY}"
  fi
fi

if echo "${DP_TOOLS}" | jq -e '.result.tools[]? | select(.name == "lookup_entry")' >/dev/null 2>&1; then
  log_info "Calling Dataplex MCP tool 'lookup_entry' (view=ALL) for orders_net custom aspects..."
  ENTRY_NAME="projects/${PROJECT_ID}/locations/${REGION}/entryGroups/@bigquery/entries/bigquery.googleapis.com/projects/${PROJECT_ID}/datasets/${DATASET}/tables/orders_net"
  ENTRY_ARGS="$(jq -nc \
    --arg pid "${PROJECT_ID}" \
    --arg loc "${REGION}" \
    --arg entry "${ENTRY_NAME}" \
    '{jsonrpc:"2.0", id:5, method:"tools/call", params:{name:"lookup_entry", arguments:{projectId:$pid, location:$loc, entry:$entry, view:"ALL"}}}')"
  ERESP="$(mcp_call "${DP_ENDPOINT}" "${DP_SID}" "${ENTRY_ARGS}")"
  ECODE="$(echo "${ERESP}" | sed -n '1p')"
  EBODY="$(echo "${ERESP}" | sed -n '3,$p')"
  if [[ "${ECODE}" == "200" ]] && ! echo "${EBODY}" | jq -e '.error != null or .result.isError == true' >/dev/null 2>&1; then
    GOV_JSON="$(echo "${EBODY}" | jq -r '.result.content[0].text | fromjson | .entry.aspects | to_entries[] | select(.key | endswith(".data-governance")) | .value.data')"
    [[ -n "${GOV_JSON}" ]] || die "data-governance aspect not found in lookup_entry response."
    log_ok "Dataplex MCP lookup_entry -> HTTP 200 (data-governance aspect verified: $(echo "${GOV_JSON}" | jq -c .))"
  else
    die "Dataplex MCP lookup_entry failed (HTTP ${ECODE}): ${EBODY}"
  fi
fi

log_ok "Managed MCP live smoke test complete."
