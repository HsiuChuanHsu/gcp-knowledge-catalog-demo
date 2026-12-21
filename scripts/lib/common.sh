#!/usr/bin/env bash
# Shared helper library for gcp-knowledge-catalog-demo scripts.
# Always sourced by scripts; never mutates global `gcloud config`.

set -euo pipefail

# Determine repo root relative to this file
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${LIB_DIR}/../.." && pwd)"

# Load .env if present (only fill variables not already set in the environment)
load_dotenv_defaults() {
  local env_file="${REPO_ROOT}/.env"
  if [[ -f "${env_file}" ]]; then
    while IFS= read -r line || [[ -n "${line}" ]]; do
      # Skip comments and empty lines
      [[ "${line}" =~ ^[[:space:]]*# ]] && continue
      [[ -z "${line// /}" ]] && continue
      if [[ "${line}" =~ ^([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
        local key="${BASH_REMATCH[1]}"
        local val="${BASH_REMATCH[2]}"
        # Strip surrounding single or double quotes if present
        val="${val%\"}"
        val="${val#\"}"
        val="${val%\'}"
        val="${val#\'}"
        if [[ -z "${!key:-}" && -n "${val}" ]]; then
          export "${key}=${val}"
        fi
      fi
    done < "${env_file}"
  fi
}

# Logging helpers
if [[ -t 1 ]]; then
  C_RESET='\033[0m'
  C_BOLD='\033[1m'
  C_BLUE='\033[0;34m'
  C_GREEN='\033[0;32m'
  C_YELLOW='\033[0;33m'
  C_RED='\033[0;31m'
  C_CYAN='\033[0;36m'
else
  C_RESET='' C_BOLD='' C_BLUE='' C_GREEN='' C_YELLOW='' C_RED='' C_CYAN=''
fi

log_step() { printf "\n${C_BOLD}${C_CYAN}==> %s${C_RESET}\n" "$*"; }
log_info() { printf "${C_BLUE}[INFO]${C_RESET} %s\n" "$*"; }
log_ok()   { printf "${C_GREEN}[ OK ]${C_RESET} %s\n" "$*"; }
log_warn() { printf "${C_YELLOW}[WARN]${C_RESET} %s\n" "$*" >&2; }
log_err()  { printf "${C_RED}[ERR ]${C_RESET} %s\n" "$*" >&2; }

die() {
  log_err "$*"
  exit 1
}

require_cmd() {
  local cmd
  for cmd in "$@"; do
    command -v "${cmd}" >/dev/null 2>&1 || die "Required command not found: ${cmd}"
  done
}

# Defaults
init_defaults() {
  load_dotenv_defaults
  export REGION="${REGION:-us-central1}"
  export DATASET="${DATASET:-ecommerce_demo}"
  export DRY_RUN="${DRY_RUN:-false}"
}

generate_default_project_id() {
  local date_str suffix
  date_str="$(date +%Y%m%d)"
  suffix="$(LC_ALL=C tr -dc 'a-z0-9' </dev/urandom | head -c 4 || true)"
  if [[ ${#suffix} -lt 4 ]]; then
    suffix="$(printf '%04x' $((RANDOM % 65536)))"
  fi
  echo "kc-demo-${date_str}-${suffix}"
}

require_project_id() {
  if [[ -z "${PROJECT_ID:-}" ]]; then
    die "PROJECT_ID is not set. Pass --project-id <id> or export PROJECT_ID."
  fi
}

get_active_account() {
  local acct
  acct="$(gcloud auth list --filter="status:ACTIVE" --format="value(account)" 2>/dev/null | head -n 1 || true)"
  [[ -n "${acct}" ]] || die "No active gcloud account found. Run 'gcloud auth login' first."
  echo "${acct}"
}

get_access_token() {
  gcloud auth print-access-token 2>/dev/null || die "Failed to obtain gcloud access token. Run 'gcloud auth login'."
}

get_project_number() {
  local pid="${1:-${PROJECT_ID}}"
  gcloud projects describe "${pid}" --format="value(projectNumber)" 2>/dev/null
}

detect_billing_account() {
  if [[ -n "${BILLING_ACCOUNT_ID:-}" ]]; then
    echo "${BILLING_ACCOUNT_ID#billingAccounts/}"
    return 0
  fi
  local token acct
  token="$(get_access_token)"
  # Use Cloud Billing REST API directly without X-Goog-User-Project so we never
  # depend on or prompt against an unrelated global default gcloud project.
  acct="$(curl -sS -H "Authorization: Bearer ${token}" \
    "https://cloudbilling.googleapis.com/v1/billingAccounts" \
    | jq -r '[.billingAccounts[]? | select(.open == true) | .name][0] // empty' || true)"
  acct="${acct#billingAccounts/}"
  if [[ -z "${acct}" ]]; then
    return 1
  fi
  echo "${acct}"
}

# Run a command or echo it when DRY_RUN=true
run_cmd() {
  if [[ "${DRY_RUN:-false}" == "true" ]]; then
    printf "${C_YELLOW}[DRY-RUN]${C_RESET} %s\n" "$*"
    return 0
  fi
  "$@"
}

# Authenticated REST call returning "<http_code>\n<body>"
# Usage: gcp_rest METHOD URL [JSON_DATA]
gcp_rest() {
  local method="$1"
  local url="$2"
  local data="${3:-}"
  local token tmp_body http_code
  token="$(get_access_token)"
  tmp_body="$(mktemp)"

  if [[ -n "${data}" ]]; then
    http_code="$(curl -sS -o "${tmp_body}" -w "%{http_code}" \
      -X "${method}" \
      -H "Authorization: Bearer ${token}" \
      -H "X-Goog-User-Project: ${PROJECT_ID}" \
      -H "Content-Type: application/json; charset=utf-8" \
      -d "${data}" \
      "${url}")"
  else
    http_code="$(curl -sS -o "${tmp_body}" -w "%{http_code}" \
      -X "${method}" \
      -H "Authorization: Bearer ${token}" \
      -H "X-Goog-User-Project: ${PROJECT_ID}" \
      -H "Content-Type: application/json; charset=utf-8" \
      "${url}")"
  fi

  printf '%s\n' "${http_code}"
  cat "${tmp_body}"
  rm -f "${tmp_body}"
}

# Poll a Dataplex/GCP Long-Running Operation until done
wait_for_lro() {
  local op_url="$1"
  local label="${2:-operation}"
  local timeout_sec="${3:-180}"
  local start_ts now_ts resp code body done_flag err_msg

  start_ts="$(date +%s)"
  while true; do
    resp="$(gcp_rest GET "${op_url}")"
    code="$(echo "${resp}" | head -n 1)"
    body="$(echo "${resp}" | tail -n +2)"

    if [[ "${code}" -lt 200 || "${code}" -ge 300 ]]; then
      die "Failed polling ${label} (HTTP ${code}): ${body}"
    fi

    done_flag="$(echo "${body}" | jq -r '.done // false')"
    if [[ "${done_flag}" == "true" ]]; then
      err_msg="$(echo "${body}" | jq -r '.error.message // empty')"
      if [[ -n "${err_msg}" ]]; then
        die "${label} failed: ${err_msg}"
      fi
      return 0
    fi

    now_ts="$(date +%s)"
    if (( now_ts - start_ts >= timeout_sec )); then
      die "Timed out waiting for ${label} after ${timeout_sec}s"
    fi
    sleep 3
  done
}
