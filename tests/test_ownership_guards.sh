#!/usr/bin/env bash
# Regression test suite for P0 ownership, reuse, pre-flight, and cleanup guards.
# Uses isolated mock binaries (gcloud, bq, curl) and a temporary DEMO_STATE_DIR —
# never touches real GCP projects or real local state.

set -euo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"

PASS_COUNT=0
FAIL_COUNT=0

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "${TMP_ROOT}"' EXIT

MOCK_BIN="${TMP_ROOT}/bin"
mkdir -p "${MOCK_BIN}"

# Mock state files controlled per test
MOCK_LOG="${TMP_ROOT}/mock_calls.log"
MOCK_PROJECTS_FILE="${TMP_ROOT}/projects.tsv"     # project_id<TAB>project_number<TAB>managed_by_label
MOCK_DATASETS_FILE="${TMP_ROOT}/datasets.tsv"     # project_id:dataset<TAB>location
MOCK_TABLES_FILE="${TMP_ROOT}/tables.txt"         # project_id:dataset.table
MOCK_ASPECTS_FILE="${TMP_ROOT}/aspects.txt"       # project_id:region:aspect_id
MOCK_SCANS_FILE="${TMP_ROOT}/scans.txt"           # project_id:region:scan_id
MOCK_REST_200_FILE="${TMP_ROOT}/rest_200.txt"     # URL substrings returning HTTP 200

reset_mock_world() {
  : > "${MOCK_LOG}"
  : > "${MOCK_PROJECTS_FILE}"
  : > "${MOCK_DATASETS_FILE}"
  : > "${MOCK_TABLES_FILE}"
  : > "${MOCK_ASPECTS_FILE}"
  : > "${MOCK_SCANS_FILE}"
  : > "${MOCK_REST_200_FILE}"
  rm -rf "${TMP_ROOT}/state"
  mkdir -p "${TMP_ROOT}/state"
  export DEMO_STATE_DIR="${TMP_ROOT}/state"
}

cat > "${MOCK_BIN}/gcloud" <<'EOF'
#!/usr/bin/env bash
echo "gcloud $*" >> "${MOCK_LOG}"
case "$*" in
  *"auth list"*)
    echo "tester@example.com"
    exit 0
    ;;
  *"auth print-access-token"*)
    echo "mock-token"
    exit 0
    ;;
  *"projects describe"*)
    pid="$3"
    line="$(awk -F'\t' -v p="$pid" '$1==p {print; exit}' "${MOCK_PROJECTS_FILE}")"
    [[ -n "$line" ]] || exit 1
    if [[ "$*" == *"projectNumber"* ]]; then
      echo "$line" | awk -F'\t' '{print $2}'
    elif [[ "$*" == *"labels.managed-by"* ]]; then
      echo "$line" | awk -F'\t' '{print $3}'
    else
      echo "projectId: $pid"
    fi
    exit 0
    ;;
  *"projects delete"*)
    pid="$3"
    echo "DELETED_PROJECT:$pid" >> "${MOCK_LOG}"
    exit 0
    ;;
  *"dataplex aspect-types describe"*)
    aid="$4"
    pid="$(echo "$*" | sed -n 's/.*--project=\([^ ]*\).*/\1/p')"
    loc="$(echo "$*" | sed -n 's/.*--location=\([^ ]*\).*/\1/p')"
    grep -qx "${pid}:${loc}:${aid}" "${MOCK_ASPECTS_FILE}" && exit 0 || exit 1
    ;;
  *"dataplex glossaries describe"*|*"dataplex glossaries terms describe"*)
    exit 1
    ;;
  *"dataplex datascans describe"*)
    sid="$4"
    pid="$(echo "$*" | sed -n 's/.*--project=\([^ ]*\).*/\1/p')"
    loc="$(echo "$*" | sed -n 's/.*--location=\([^ ]*\).*/\1/p')"
    grep -qx "${pid}:${loc}:${sid}" "${MOCK_SCANS_FILE}" && exit 0 || exit 1
    ;;
  *)
    exit 0
    ;;
esac
EOF

cat > "${MOCK_BIN}/bq" <<'EOF'
#!/usr/bin/env bash
echo "bq $*" >> "${MOCK_LOG}"
if [[ "$*" == *" show "* ]]; then
  target="${@: -1}"
  if [[ "$target" == *"."* ]]; then
    grep -qx "${target}" "${MOCK_TABLES_FILE}" && { echo "{}"; exit 0; } || exit 1
  else
    line="$(awk -F'\t' -v t="$target" '$1==t {print; exit}' "${MOCK_DATASETS_FILE}")"
    [[ -n "$line" ]] || exit 1
    loc="$(echo "$line" | awk -F'\t' '{print $2}')"
    echo "{\"location\":\"${loc}\"}"
    exit 0
  fi
elif [[ "$*" == *" ls "* ]]; then
  target="${@: -1}"
  # Return JSON list of remaining tables in dataset
  awk -v prefix="${target}." '
    index($0, prefix) == 1 {
      tbl = substr($0, length(prefix) + 1)
      items[++n] = "{\"tableReference\":{\"tableId\":\"" tbl "\"}}"
    }
    END {
      printf "["
      for (i = 1; i <= n; i++) {
        printf "%s%s", (i > 1 ? "," : ""), items[i]
      }
      printf "]\n"
    }
  ' "${MOCK_TABLES_FILE}"
  exit 0
elif [[ "$*" == *" rm "* ]]; then
  target="${@: -1}"
  if [[ "$*" == *" -t "* ]]; then
    grep -vx "${target}" "${MOCK_TABLES_FILE}" > "${MOCK_TABLES_FILE}.tmp" || true
    mv "${MOCK_TABLES_FILE}.tmp" "${MOCK_TABLES_FILE}"
    echo "DELETED_TABLE:${target}" >> "${MOCK_LOG}"
    exit 0
  elif [[ "$*" == *" -d "* ]]; then
    if [[ "$*" == *" -r "* ]]; then
      echo "FORBIDDEN_RECURSIVE_DATASET_DELETE:${target}" >> "${MOCK_LOG}"
      exit 99
    fi
    awk -F'\t' -v t="$target" '$1!=t' "${MOCK_DATASETS_FILE}" > "${MOCK_DATASETS_FILE}.tmp" || true
    mv "${MOCK_DATASETS_FILE}.tmp" "${MOCK_DATASETS_FILE}"
    echo "DELETED_DATASET:${target}" >> "${MOCK_LOG}"
    exit 0
  fi
elif [[ "$*" == *" query "* ]]; then
  echo "BQ_QUERY_EXECUTED" >> "${MOCK_LOG}"
  exit 0
fi
exit 0
EOF

cat > "${MOCK_BIN}/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >> "${MOCK_LOG}"
out_file=""
url=""
prev=""
for arg in "$@"; do
  if [[ "$prev" == "-o" ]]; then
    out_file="$arg"
  fi
  prev="$arg"
  url="$arg"
done
code="404"
if [[ -s "${MOCK_REST_200_FILE}" ]]; then
  while IFS= read -r pat; do
    [[ -n "$pat" && "$url" == *"$pat"* ]] && code="200"
  done < "${MOCK_REST_200_FILE}"
fi
[[ -n "$out_file" ]] && echo '{}' > "$out_file"
printf '%s' "$code"
exit 0
EOF

chmod +x "${MOCK_BIN}/gcloud" "${MOCK_BIN}/bq" "${MOCK_BIN}/curl"
export MOCK_LOG MOCK_PROJECTS_FILE MOCK_DATASETS_FILE MOCK_TABLES_FILE MOCK_ASPECTS_FILE MOCK_SCANS_FILE MOCK_REST_200_FILE
export PATH="${MOCK_BIN}:${PATH}"

assert_fails() {
  local name="$1"
  local expected_pattern="$2"
  shift 2
  local out rc=0
  out="$("$@" 2>&1)" || rc=$?
  if [[ "${rc}" -eq 0 ]]; then
    printf "[FAIL] %s: expected non-zero exit, got 0\n  output: %s\n" "${name}" "${out}"
    FAIL_COUNT=$((FAIL_COUNT + 1))
    return 0
  fi
  if ! grep -qE "${expected_pattern}" <<< "${out}"; then
    printf "[FAIL] %s: exit=%d but output did not match /%s/\n  output: %s\n" "${name}" "${rc}" "${expected_pattern}" "${out}"
    FAIL_COUNT=$((FAIL_COUNT + 1))
    return 0
  fi
  printf "[PASS] %s\n" "${name}"
  PASS_COUNT=$((PASS_COUNT + 1))
}

assert_succeeds() {
  local name="$1"
  shift
  local out rc=0
  out="$("$@" 2>&1)" || rc=$?
  if [[ "${rc}" -ne 0 ]]; then
    printf "[FAIL] %s: expected exit 0, got %d\n  output: %s\n" "${name}" "${rc}" "${out}"
    FAIL_COUNT=$((FAIL_COUNT + 1))
    return 0
  fi
  printf "[PASS] %s\n" "${name}"
  PASS_COUNT=$((PASS_COUNT + 1))
}

write_manifest() {
  local pid="$1"
  local pnum="$2"
  local mode="$3"
  local pcreated="$4"
  local dcreated="$5"
  local tables_json='{}'
  [[ -n "${6:-}" ]] && tables_json="$6"
  local label_key="" label_val=""
  if [[ "${pcreated}" == "true" ]]; then
    label_key="managed-by"
    label_val="gcp-knowledge-catalog-demo"
  fi
  jq -n \
    --arg pid "$pid" \
    --arg pnum "$pnum" \
    --arg mode "$mode" \
    --argjson pcreated "$pcreated" \
    --argjson dcreated "$dcreated" \
    --arg lkey "$label_key" \
    --arg lval "$label_val" \
    --argjson tables "$tables_json" \
    '{
      schema_version: 1,
      project_id: $pid,
      project_number: $pnum,
      ownership_mode: $mode,
      project_created_by_demo: $pcreated,
      project_label_key: $lkey,
      project_label_value: $lval,
      region: "us-central1",
      dataset: "ecommerce_demo",
      dataset_created_by_demo: $dcreated,
      created_at: "2026-12-22T00:00:00Z",
      updated_at: "2026-12-22T00:00:00Z",
      resources: {
        tables: $tables,
        aspect_types: {},
        glossaries: {},
        glossary_terms: {},
        entry_links: {},
        data_scans: {},
        data_products: {},
        data_assets: {}
      }
    }' > "${DEMO_STATE_DIR}/${pid}.state.json"
}

echo "=== Running P0 Ownership & Cleanup Guard Regression Tests ==="

# Test 1: setup.sh refuses ambient shell PROJECT_ID
reset_mock_world
assert_fails "setup.sh rejects ambient shell PROJECT_ID" \
  "Implicit PROJECT_ID" \
  env PROJECT_ID=existing-prod-project bash "${REPO_ROOT}/setup.sh" --dry-run

# Test 2: cleanup.sh refuses ambient shell PROJECT_ID
reset_mock_world
assert_fails "cleanup.sh rejects ambient shell PROJECT_ID" \
  "Refusing implicit PROJECT_ID" \
  env PROJECT_ID=existing-prod-project bash "${REPO_ROOT}/scripts/cleanup.sh" --mode clean-resources

# Test 3: cleanup.sh rejects .env PROJECT_ID (temporarily test with isolated copy or check if .env absent)
if [[ ! -f "${REPO_ROOT}/.env" ]]; then
  reset_mock_world
  printf 'PROJECT_ID=existing-dotenv-project\n' > "${REPO_ROOT}/.env"
  assert_fails "setup.sh rejects .env PROJECT_ID" \
    "Implicit PROJECT_ID" \
    bash "${REPO_ROOT}/setup.sh" --dry-run
  assert_fails "cleanup.sh rejects .env PROJECT_ID" \
    "Refusing implicit PROJECT_ID" \
    bash "${REPO_ROOT}/scripts/cleanup.sh" --mode clean-resources
  rm -f "${REPO_ROOT}/.env"
fi

# Test 4: Direct phase & helper scripts reject ambient PROJECT_ID without --project-id
reset_mock_world
for sc in \
  "scripts/00_init_project.sh" \
  "scripts/01_create_bq_data.sh" \
  "scripts/02_governance_setup.sh" \
  "scripts/03_bad_data_and_scans.sh" \
  "scripts/04_mcp_and_product.sh" \
  "scripts/demo_aspect_validation_error.sh" \
  "scripts/verify_mcp.sh" \
  "scripts/grant_viewer.sh"; do
  assert_fails "direct ${sc} rejects ambient PROJECT_ID" \
    "Refusing implicit PROJECT_ID" \
    env PROJECT_ID=existing-prod-project bash "${REPO_ROOT}/${sc}"
done

# Test 5: cleanup.sh rejects blind --yes
reset_mock_world
assert_fails "cleanup.sh rejects blind --yes" \
  "Blind '--yes' is disabled" \
  bash "${REPO_ROOT}/scripts/cleanup.sh" --project-id kc-demo-test --mode delete-project --yes

# Test 6: 00_init_project.sh refuses existing project without --reuse-existing-project
#         even when name starts with kc-demo- and has the demo label!
reset_mock_world
printf 'kc-demo-20261222-fake\t999000111\tgcp-knowledge-catalog-demo\n' > "${MOCK_PROJECTS_FILE}"
assert_fails "00_init_project refuses existing project without --reuse-existing-project (even with kc-demo- prefix & label)" \
  "already exists and has NO demo ownership manifest" \
  bash "${REPO_ROOT}/scripts/00_init_project.sh" --project-id kc-demo-20261222-fake

# Test 7: 00_init_project.sh refuses --reuse-existing-project when project does not exist
reset_mock_world
assert_fails "00_init_project refuses --reuse-existing-project for non-existent project" \
  "does not exist" \
  bash "${REPO_ROOT}/scripts/00_init_project.sh" --project-id nonexistent-proj --reuse-existing-project

# Test 8: 01_create_bq_data.sh aborts when manifest missing or project_number mismatched
reset_mock_world
printf 'reused-proj\t111222333\t\n' > "${MOCK_PROJECTS_FILE}"
assert_fails "01_create_bq_data refuses project with no ownership manifest" \
  "Ownership manifest not found" \
  bash "${REPO_ROOT}/scripts/01_create_bq_data.sh" --project-id reused-proj

write_manifest "reused-proj" "999999999" "reused" "false" "false"
assert_fails "01_create_bq_data refuses manifest with mismatched project_number" \
  "project_number mismatch" \
  bash "${REPO_ROOT}/scripts/01_create_bq_data.sh" --project-id reused-proj

# Test 9: 01_create_bq_data.sh aborts BEFORE FIRST WRITE when non-demo table with same name exists
reset_mock_world
printf 'reused-proj\t111222333\t\n' > "${MOCK_PROJECTS_FILE}"
printf 'reused-proj:ecommerce_demo\tus-central1\n' > "${MOCK_DATASETS_FILE}"
printf 'reused-proj:ecommerce_demo.orders_net\n' > "${MOCK_TABLES_FILE}"
write_manifest "reused-proj" "111222333" "reused" "false" "false"
assert_fails "01_create_bq_data aborts before first write on non-demo orders_net conflict" \
  "Pre-flight ABORT before first write.*orders_net" \
  bash "${REPO_ROOT}/scripts/01_create_bq_data.sh" --project-id reused-proj
if grep -q "BQ_QUERY_EXECUTED" "${MOCK_LOG}"; then
  printf "[FAIL] 01_create_bq_data executed a BigQuery write despite pre-flight conflict!\n"
  FAIL_COUNT=$((FAIL_COUNT + 1))
else
  printf "[PASS] 01_create_bq_data performed ZERO writes when non-demo table conflicted\n"
  PASS_COUNT=$((PASS_COUNT + 1))
fi

# Test 10: 02 / 03 / 04 pre-flight abort on unowned existing resources before any write
reset_mock_world
printf 'reused-proj\t111222333\t\n' > "${MOCK_PROJECTS_FILE}"
OWNED_TABLES='{"raw_refunds":{"id":"raw_refunds","full_name":"reused-proj.ecommerce_demo.raw_refunds","created_by_demo":true},"orders_net":{"id":"orders_net","full_name":"reused-proj.ecommerce_demo.orders_net","created_by_demo":true},"orders_ask_kevin":{"id":"orders_ask_kevin","full_name":"reused-proj.ecommerce_demo.orders_ask_kevin","created_by_demo":true},"settlements":{"id":"settlements","full_name":"reused-proj.ecommerce_demo.settlements","created_by_demo":true}}'
write_manifest "reused-proj" "111222333" "reused" "false" "false" "${OWNED_TABLES}"
printf 'reused-proj:us-central1:data-governance\n' > "${MOCK_ASPECTS_FILE}"
assert_fails "02_governance_setup aborts on pre-existing non-demo data-governance aspectType" \
  "Pre-flight ABORT.*aspectType:data-governance" \
  bash "${REPO_ROOT}/scripts/02_governance_setup.sh" --project-id reused-proj

printf 'reused-proj:us-central1:raw-refunds-profile-scan\n' > "${MOCK_SCANS_FILE}"
assert_fails "03_bad_data_and_scans aborts before MERGE on pre-existing non-demo DataScan" \
  "Pre-flight ABORT.*dataScan:raw-refunds-profile-scan" \
  bash "${REPO_ROOT}/scripts/03_bad_data_and_scans.sh" --project-id reused-proj

printf '/dataProducts/finance-revenue-product\n' > "${MOCK_REST_200_FILE}"
assert_fails "04_mcp_and_product aborts on pre-existing non-demo Data Product" \
  "Pre-flight ABORT.*dataProduct:finance-revenue-product" \
  bash "${REPO_ROOT}/scripts/04_mcp_and_product.sh" --project-id reused-proj

# Test 11: cleanup.sh --mode delete-project refuses reused project AND refuses dedicated project missing GCP label
reset_mock_world
printf 'reused-proj\t111222333\t\n' > "${MOCK_PROJECTS_FILE}"
write_manifest "reused-proj" "111222333" "reused" "false" "false"
assert_fails "cleanup.sh delete-project refuses reused project" \
  "Reused or non-demo-created projects can NEVER be deleted" \
  bash "${REPO_ROOT}/scripts/cleanup.sh" --project-id reused-proj --mode delete-project --confirm-project reused-proj

printf 'ded-no-label\t222333444\t\n' > "${MOCK_PROJECTS_FILE}"
write_manifest "ded-no-label" "222333444" "dedicated" "true" "true"
assert_fails "cleanup.sh delete-project refuses dedicated manifest without matching GCP label" \
  "does not match expected" \
  bash "${REPO_ROOT}/scripts/cleanup.sh" --project-id ded-no-label --mode delete-project --confirm-project ded-no-label

# Test 12: cleanup.sh --mode clean-resources requires confirmation, deletes ONLY demo-owned tables,
#          preserves reused project, shared dataset, AND third-party table!
reset_mock_world
printf 'reused-proj\t111222333\t\n' > "${MOCK_PROJECTS_FILE}"
printf 'reused-proj:ecommerce_demo\tus-central1\n' > "${MOCK_DATASETS_FILE}"
printf 'reused-proj:ecommerce_demo.raw_orders\nreused-proj:ecommerce_demo.orders_net\nreused-proj:ecommerce_demo.third_party_table\n' > "${MOCK_TABLES_FILE}"
DEMO_TWO_TABLES='{"raw_orders":{"id":"raw_orders","full_name":"reused-proj.ecommerce_demo.raw_orders","created_by_demo":true},"orders_net":{"id":"orders_net","full_name":"reused-proj.ecommerce_demo.orders_net","created_by_demo":true}}'
write_manifest "reused-proj" "111222333" "reused" "false" "false" "${DEMO_TWO_TABLES}"

assert_fails "cleanup.sh clean-resources requires confirmation on non-TTY" \
  "Interactive confirmation required" \
  bash -c "bash '${REPO_ROOT}/scripts/cleanup.sh' --project-id reused-proj --mode clean-resources </dev/null"

assert_fails "cleanup.sh clean-resources rejects mismatched --confirm-project" \
  "does not match" \
  bash "${REPO_ROOT}/scripts/cleanup.sh" --project-id reused-proj --mode clean-resources --confirm-project wrong-proj

assert_succeeds "cleanup.sh clean-resources succeeds with exact --confirm-project" \
  bash "${REPO_ROOT}/scripts/cleanup.sh" --project-id reused-proj --mode clean-resources --confirm-project reused-proj

if grep -q "third_party_table" "${MOCK_TABLES_FILE}" \
   && ! grep -q "raw_orders" "${MOCK_TABLES_FILE}" \
   && ! grep -q "orders_net" "${MOCK_TABLES_FILE}" \
   && grep -q "reused-proj:ecommerce_demo" "${MOCK_DATASETS_FILE}" \
   && ! grep -q "FORBIDDEN_RECURSIVE_DATASET_DELETE" "${MOCK_LOG}" \
   && ! grep -q "DELETED_PROJECT" "${MOCK_LOG}"; then
  printf "[PASS] clean-resources deleted ONLY demo tables, preserved shared dataset, third_party_table & project\n"
  PASS_COUNT=$((PASS_COUNT + 1))
else
  printf "[FAIL] clean-resources state check failed!\n  tables: %s\n  datasets: %s\n" "$(cat "${MOCK_TABLES_FILE}")" "$(cat "${MOCK_DATASETS_FILE}")"
  FAIL_COUNT=$((FAIL_COUNT + 1))
fi

# Test 13: cleanup.sh --mode clean-resources on demo-owned dataset STILL preserves dataset if a third-party table exists
reset_mock_world
printf 'ded-proj\t333444555\tgcp-knowledge-catalog-demo\n' > "${MOCK_PROJECTS_FILE}"
printf 'ded-proj:ecommerce_demo\tus-central1\n' > "${MOCK_DATASETS_FILE}"
printf 'ded-proj:ecommerce_demo.raw_orders\nded-proj:ecommerce_demo.third_party_table\n' > "${MOCK_TABLES_FILE}"
DEMO_ONE_TABLE='{"raw_orders":{"id":"raw_orders","full_name":"ded-proj.ecommerce_demo.raw_orders","created_by_demo":true}}'
write_manifest "ded-proj" "333444555" "dedicated" "true" "true" "${DEMO_ONE_TABLE}"
assert_succeeds "clean-resources on demo-owned dataset with third_party_table runs cleanly" \
  bash "${REPO_ROOT}/scripts/cleanup.sh" --project-id ded-proj --mode clean-resources --confirm-project ded-proj
if grep -q "third_party_table" "${MOCK_TABLES_FILE}" && grep -q "ded-proj:ecommerce_demo" "${MOCK_DATASETS_FILE}"; then
  printf "[PASS] clean-resources preserved demo-owned dataset when third_party_table remained (non-recursive)\n"
  PASS_COUNT=$((PASS_COUNT + 1))
else
  printf "[FAIL] demo-owned dataset with third_party_table was unexpectedly deleted!\n"
  FAIL_COUNT=$((FAIL_COUNT + 1))
fi

# Test 14: cleanup.sh --mode delete-project succeeds for verified dedicated demo project and removes manifest
reset_mock_world
printf 'ded-proj\t333444555\tgcp-knowledge-catalog-demo\n' > "${MOCK_PROJECTS_FILE}"
write_manifest "ded-proj" "333444555" "dedicated" "true" "true"
assert_succeeds "delete-project succeeds for verified dedicated demo project" \
  bash "${REPO_ROOT}/scripts/cleanup.sh" --project-id ded-proj --mode delete-project --confirm-project ded-proj
if grep -q "DELETED_PROJECT:ded-proj" "${MOCK_LOG}" && [[ ! -f "${DEMO_STATE_DIR}/ded-proj.state.json" ]]; then
  printf "[PASS] delete-project deleted dedicated project and removed ownership manifest\n"
  PASS_COUNT=$((PASS_COUNT + 1))
else
  printf "[FAIL] delete-project did not delete project or remove manifest!\n"
  FAIL_COUNT=$((FAIL_COUNT + 1))
fi

echo ""
echo "=== Summary: ${PASS_COUNT} passed, ${FAIL_COUNT} failed ==="
[[ "${FAIL_COUNT}" -eq 0 ]]
