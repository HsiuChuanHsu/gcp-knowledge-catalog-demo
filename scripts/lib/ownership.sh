#!/usr/bin/env bash
# Per-project ownership manifest helpers for gcp-knowledge-catalog-demo.
# Records exact project_id, project_number, ownership_mode, dataset, and
# created_by_demo resource IDs under gitignored `.demo-state/<project_id>.state.json`.

DEMO_PROJECT_LABEL_KEY="managed-by"
DEMO_PROJECT_LABEL_VALUE="gcp-knowledge-catalog-demo"

get_state_dir() {
  echo "${DEMO_STATE_DIR:-${REPO_ROOT}/.demo-state}"
}

manifest_path() {
  local pid="$1"
  echo "$(get_state_dir)/${pid}.state.json"
}

utc_now() {
  date -u +"%Y-%m-%dT%H:%M:%SZ"
}

manifest_exists() {
  local pid="$1"
  local path
  path="$(manifest_path "${pid}")"
  [[ -f "${path}" ]] || return 1
  jq -e '.schema_version == 1' "${path}" >/dev/null 2>&1
}

manifest_write_atomic() {
  local pid="$1"
  local content="$2"
  local dir path tmp
  dir="$(get_state_dir)"
  mkdir -p "${dir}"
  chmod 700 "${dir}" 2>/dev/null || true
  path="$(manifest_path "${pid}")"
  tmp="$(mktemp "${dir}/.${pid}.XXXXXX")"
  printf '%s\n' "${content}" > "${tmp}"
  chmod 600 "${tmp}"
  mv "${tmp}" "${path}"
}

manifest_create() {
  local pid="$1"
  local pnum="$2"
  local mode="$3"                 # dedicated | reused
  local project_created="$4"      # true | false
  local region="$5"
  local dataset="$6"
  local now json
  now="$(utc_now)"

  [[ "${mode}" == "dedicated" || "${mode}" == "reused" ]] || die "Invalid ownership_mode: ${mode}"
  [[ "${project_created}" == "true" || "${project_created}" == "false" ]] || die "Invalid project_created_by_demo: ${project_created}"
  [[ -n "${pnum}" ]] || die "Cannot create ownership manifest without a valid project_number."

  json="$(jq -n \
    --arg pid "${pid}" \
    --arg pnum "${pnum}" \
    --arg mode "${mode}" \
    --argjson pcreated "${project_created}" \
    --arg lkey "${DEMO_PROJECT_LABEL_KEY}" \
    --arg lval "${DEMO_PROJECT_LABEL_VALUE}" \
    --arg region "${region}" \
    --arg dataset "${dataset}" \
    --arg now "${now}" \
    '{
      schema_version: 1,
      project_id: $pid,
      project_number: $pnum,
      ownership_mode: $mode,
      project_created_by_demo: $pcreated,
      project_label_key: (if $pcreated then $lkey else "" end),
      project_label_value: (if $pcreated then $lval else "" end),
      region: $region,
      dataset: $dataset,
      dataset_created_by_demo: false,
      created_at: $now,
      updated_at: $now,
      resources: {
        tables: {},
        aspect_types: {},
        glossaries: {},
        glossary_terms: {},
        entry_links: {},
        data_scans: {},
        data_products: {},
        data_assets: {}
      }
    }')"

  manifest_write_atomic "${pid}" "${json}"
}

manifest_get() {
  local pid="$1"
  local jq_expr="$2"
  local path
  path="$(manifest_path "${pid}")"
  [[ -f "${path}" ]] || return 1
  jq -r "${jq_expr}" "${path}"
}

# Verify local ownership manifest exists, is well-formed, matches live GCP
# project_number, and (when provided) matches expected region & dataset.
manifest_verify() {
  local pid="$1"
  local expected_region="${2:-}"
  local expected_dataset="${3:-}"
  local path m_pid m_pnum m_mode m_pcreated m_region m_dataset live_pnum

  path="$(manifest_path "${pid}")"
  if [[ ! -f "${path}" ]]; then
    die "Ownership manifest not found for project '${pid}' (${path}). Refusing to modify or clean an untracked project. Initialize via Phase 0 (or pass --reuse-existing-project to explicitly adopt a reused project for demo-owned resources only)."
  fi

  if ! jq -e '.schema_version == 1' "${path}" >/dev/null 2>&1; then
    die "Ownership manifest for '${pid}' is corrupted or unsupported (${path}). Refusing to proceed."
  fi

  m_pid="$(jq -r '.project_id // empty' "${path}")"
  m_pnum="$(jq -r '.project_number // empty' "${path}")"
  m_mode="$(jq -r '.ownership_mode // empty' "${path}")"
  m_pcreated="$(jq -r 'if .project_created_by_demo == true then "true" elif .project_created_by_demo == false then "false" else "invalid" end' "${path}")"
  m_region="$(jq -r '.region // empty' "${path}")"
  m_dataset="$(jq -r '.dataset // empty' "${path}")"

  [[ "${m_pid}" == "${pid}" ]] || die "Ownership manifest project_id mismatch: expected '${pid}', manifest has '${m_pid}'."
  [[ -n "${m_pnum}" ]] || die "Ownership manifest for '${pid}' is missing project_number."

  if [[ "${m_mode}" == "dedicated" && "${m_pcreated}" != "true" ]]; then
    die "Ownership manifest inconsistency for '${pid}': mode=dedicated but project_created_by_demo=${m_pcreated}."
  elif [[ "${m_mode}" == "reused" && "${m_pcreated}" != "false" ]]; then
    die "Ownership manifest inconsistency for '${pid}': mode=reused but project_created_by_demo=${m_pcreated}."
  elif [[ "${m_mode}" != "dedicated" && "${m_mode}" != "reused" ]]; then
    die "Ownership manifest for '${pid}' has invalid ownership_mode '${m_mode}'."
  fi

  live_pnum="$(get_project_number "${pid}")"
  [[ -n "${live_pnum}" ]] || die "Cannot verify live GCP project '${pid}' (project not found or inaccessible)."
  if [[ "${live_pnum}" != "${m_pnum}" ]]; then
    die "Ownership manifest project_number mismatch for '${pid}': manifest=${m_pnum}, live GCP=${live_pnum}. Refusing to proceed."
  fi

  if [[ -n "${expected_region}" && "${m_region}" != "${expected_region}" ]]; then
    die "Region mismatch for '${pid}': manifest recorded '${m_region}', CLI requested '${expected_region}'. Refusing to mix regions."
  fi

  if [[ -n "${expected_dataset}" && "${m_dataset}" != "${expected_dataset}" ]]; then
    die "Dataset mismatch for '${pid}': manifest recorded '${m_dataset}', CLI requested '${expected_dataset}'. Refusing to switch datasets on an existing manifest."
  fi
}

manifest_set_dataset_owned() {
  local pid="$1"
  local owned="$2" # true | false
  local path now updated
  path="$(manifest_path "${pid}")"
  now="$(utc_now)"
  updated="$(jq --argjson owned "${owned}" --arg now "${now}" \
    '.dataset_created_by_demo = $owned | .updated_at = $now' "${path}")"
  manifest_write_atomic "${pid}" "${updated}"
}

manifest_record_resource() {
  local pid="$1"
  local category="$2"
  local key="$3"
  local full_name="$4"
  local path now updated
  path="$(manifest_path "${pid}")"
  now="$(utc_now)"
  updated="$(jq \
    --arg cat "${category}" \
    --arg key "${key}" \
    --arg full "${full_name}" \
    --arg now "${now}" \
    '.resources[$cat] = (.resources[$cat] // {}) |
     .resources[$cat][$key] = {
       id: $key,
       full_name: $full,
       created_by_demo: true,
       recorded_at: $now
     } |
     .updated_at = $now' "${path}")"
  manifest_write_atomic "${pid}" "${updated}"
}

manifest_remove_resource() {
  local pid="$1"
  local category="$2"
  local key="$3"
  local path now updated
  path="$(manifest_path "${pid}")"
  [[ -f "${path}" ]] || return 0
  now="$(utc_now)"
  updated="$(jq \
    --arg cat "${category}" \
    --arg key "${key}" \
    --arg now "${now}" \
    'del(.resources[$cat][$key]) | .updated_at = $now' "${path}")"
  manifest_write_atomic "${pid}" "${updated}"
}

manifest_owns_resource() {
  local pid="$1"
  local category="$2"
  local key="$3"
  local expected_full_name="${4:-}"
  local path
  path="$(manifest_path "${pid}")"
  [[ -f "${path}" ]] || return 1

  if [[ -n "${expected_full_name}" ]]; then
    jq -e \
      --arg cat "${category}" \
      --arg key "${key}" \
      --arg full "${expected_full_name}" \
      '(.resources[$cat][$key].created_by_demo == true) and (.resources[$cat][$key].full_name == $full)' \
      "${path}" >/dev/null 2>&1
  else
    jq -e \
      --arg cat "${category}" \
      --arg key "${key}" \
      '(.resources[$cat][$key].created_by_demo == true)' \
      "${path}" >/dev/null 2>&1
  fi
}

# Verify project is provably a demo-created dedicated project before delete-project.
# Checks BOTH local manifest (project_id + project_number + dedicated + created_by_demo)
# AND live GCP project label (never relying on name, prefix, or single label alone).
manifest_assert_can_delete_project() {
  local pid="$1"
  manifest_verify "${pid}"

  local mode pcreated lkey lval live_label
  mode="$(manifest_get "${pid}" '.ownership_mode')"
  pcreated="$(manifest_get "${pid}" 'if .project_created_by_demo == true then "true" else "false" end')"
  lkey="$(manifest_get "${pid}" '.project_label_key // empty')"
  lval="$(manifest_get "${pid}" '.project_label_value // empty')"

  if [[ "${mode}" != "dedicated" || "${pcreated}" != "true" ]]; then
    die "Refusing --mode delete-project for '${pid}': project is recorded as ownership_mode='${mode}' (project_created_by_demo=${pcreated}). Reused or non-demo-created projects can NEVER be deleted by cleanup.sh; use '--mode clean-resources' to remove only demo-owned resources."
  fi

  if [[ -z "${lkey}" || -z "${lval}" ]]; then
    die "Refusing --mode delete-project for '${pid}': ownership manifest is missing secondary project label metadata."
  fi

  live_label="$(get_project_label "${pid}" "${lkey}")"
  if [[ "${live_label}" != "${lval}" ]]; then
    die "Refusing --mode delete-project for '${pid}': live GCP project label '${lkey}=${live_label:-<missing>}' does not match expected '${lval}'. Ownership proof incomplete."
  fi
}

manifest_delete_file() {
  local pid="$1"
  local path
  path="$(manifest_path "${pid}")"
  rm -f "${path}"
}
