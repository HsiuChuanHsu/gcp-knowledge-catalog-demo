# GCP Knowledge Catalog Hands-On Demo

一鍵可重現的實戰示範環境，對應 YouTube 實測系列影片：
**《同一天，怎麼有三個營收？3 集從零實測 GCP Knowledge Catalog》**

本專案以極輕量 Serverless 資源（6 張微型 BigQuery 資料表 + Dataplex Knowledge Catalog 治理物件）完整演練從「自動探索、技術 Metadata 與 Gemini 自動描述（Data Documentation）（EP1）」→「Data Lineage 血緣排查、Aspect Type 強制治理、商業詞彙表與 Profiling vs. Data Quality（EP2）」→「Data Product 與 Google Cloud Managed MCP A/B 實測（EP3）」。

---

## 場景設計：同一天為什麼有三個營收？

所有日期均動態使用 `DATE_SUB(CURRENT_DATE(), INTERVAL 1 DAY)`，無論哪一天錄影或重跑，「昨天的營收」永遠成立：

| BigQuery 資料表 | 說明 | 昨日金額 | 上游血緣 | Knowledge Catalog 治理標記 |
|---|---|---:|---|---|
| `raw_orders` | 5 筆原始訂單（`ORD-001`～`ORD-005`），手續費合計 `$40,000` | `$1,000,000` | 源頭表 | — |
| `raw_refunds` | 原始退款（初始 1 筆 `REF-001` `$10,000`；EP2 注入異常列 `REF-BAD-01` `order_id=NULL` `$5,000`） | `$10,000` (+ `$5,000` 異常) | 源頭表 | Profile `nullRatio=50%` / DQ `FAILED` |
| `orders_gross` | CTAS 自 `raw_orders`（總交易額） | `$1,000,000` | `raw_orders` | — |
| **`orders_net`** | CTAS 合併 `raw_orders` 與 `raw_refunds`（**官方淨營收**） | **`$990,000`** | `raw_orders` + `raw_refunds` | `owner_team=Finance`, `certification=APPROVED`, `pii_level=INTERNAL`; 欄位 `net_amount` 綁定詞彙「淨營收」; 收錄於 `Finance Revenue Product` |
| **`settlements`** | CTAS 自 `orders_net` 扣除 `platform_fee`（**實際結算款**） | **`$950,000`** | `orders_net` | 欄位 `settlement_amount` 綁定詞彙「結算款」; 收錄於 `Finance Revenue Product` |
| `orders_ask_kevin` | 孤島遺留表（欄位 `rev_final_v2`） | `$982,500` | **無血緣** | `owner_team=Legacy`, `certification=DEPRECATED`, `pii_level=INTERNAL` |

---

## 專案結構

```text
gcp-knowledge-catalog-demo/
├── setup.sh                                # 一鍵總控腳本（支援 --phase / --reuse-existing-project / --skip-bad-data / --dry-run）
├── .env.example                            # 環境變數範本（PROJECT_ID 僅限 CLI --project-id，不從 .env 讀取）
├── config/
│   ├── data_governance_aspect.json         # data-governance Aspect Type Schema（含嚴格 Enum）
│   └── dq_raw_refunds_spec.json            # Data Quality 規則：order_id NOT NULL (threshold 1.0)
├── scripts/
│   ├── lib/common.sh                       # 共用函式庫（絕不修改全域 gcloud config、拒絕隱式 PROJECT_ID）
│   ├── lib/ownership.sh                    # 按專案維護之本機所有權清單（.demo-state/<project_id>.state.json，已 gitignore）
│   ├── 00_init_project.sh                  # Phase 0：建專用專案（或明示重用）、寫入所有權清單、綁計費、開 API、授與 roles/mcp.toolUser
│   ├── 01_create_bq_data.sh                # Phase 1 (EP1)：寫入前所有權預檢、建 Dataset + 6 表、自動對帳、量測 Catalog/Lineage 延遲
│   ├── 02_governance_setup.sh              # Phase 2 (EP2)：預檢後建 Aspect Type、貼標、反例測試、Glossary + 欄位 EntryLink
│   ├── demo_aspect_validation_error.sh     # EP2 獨立展示腳本：寫入 pii_level="有點敏感" 驗證 API 報 INVALID_ARGUMENT
│   ├── 03_bad_data_and_scans.sh            # Phase 2 (EP2)：預檢後冪等注入異常退款、跑 Profile Scan (50% NULL) & DQ Scan (FAILED)
│   ├── 04_mcp_and_product.sh               # Phase 3 (EP3)：預檢後建 Data Product、產出 Group A/B 本地 MCP 設定、執行實測
│   ├── verify_mcp.sh                       # Managed MCP Streamable HTTP 實測（initialize / tools/list / search_entries / lookup_context / lookup_entry）
│   ├── grant_viewer.sh                     # 選用：授與分析師唯讀與 MCP 權限
│   └── cleanup.sh                          # Phase 4：所有權驗證清場（雙模式皆須 CLI 明示 --project-id、列清單與確認）
├── tests/
│   └── test_ownership_guards.sh            # P0 所有權與清場防護回歸測試（Mock 環境，不觸碰真實 GCP 專案）
└── docs/
    └── ep3-benchmark-questions.md          # EP3 固定 5 題 A/B 實測題庫與 40 分制四維度評分表
```

---

## 前置需求

- 已安裝並登入 [`gcloud`](https://cloud.google.com/sdk/)（含 `bq` CLI）、`curl`、`jq`
- 帳號具備建立 GCP 專案與連結 Billing Account 的權限
- 本腳本**絕不修改全域 `gcloud config`**，所有指令皆明確帶入 `--project` / `--project_id`；計費帳號偵測與連結改走 Cloud Billing REST API，不會觸碰或誤開其他既有專案的 API。

---

## 快速開始（一鍵建置）

```bash
# 1. 登入 gcloud（若尚未登入）
gcloud auth login

# 2. 一鍵從零建立全新專用 Demo 專案並跑完 Phase 0 – Phase 3（預設 region=us-central1, dataset=ecommerce_demo）
./setup.sh

# （選用）指定新專案 ID（或安全重跑既有由 Demo 建立的專用專案），亦可先用 --dry-run 預覽
./setup.sh --project-id kc-demo-20261222-demo --dry-run
./setup.sh --project-id kc-demo-20261222-demo

# （選用）明確重用既有 GCP 專案（須同時明示 --project-id 與 --reuse-existing-project）
# 注意：重用模式下若發現同名非 Demo 資料表或資源，將於第一筆寫入前立即中止；且重用專案永遠不可整案刪除。
./setup.sh --project-id my-existing-sandbox --reuse-existing-project

# （選用）若想在 EP2 錄影當下才親手注入異常資料，可先跳過壞資料與掃描：
./setup.sh --project-id kc-demo-20261222-demo --skip-bad-data
```

### 分階段重跑常用指令

所有分階段腳本與輔助腳本皆要求透過 CLI 明示 `--project-id <PROJECT_ID>`（不會從 `.env` 或 shell 環境變數隱式帶入）：

```bash
# 單獨展示 EP2 Schema 強制驗證（故意寫入非法值 pii_level="有點敏感"）
./scripts/demo_aspect_validation_error.sh --project-id <YOUR_PROJECT_ID>

# 錄影 EP3 前重新整理本地短期 OAuth Token（*.local.json 已 gitignore，Token 約 60 分鐘過期）
./setup.sh --project-id <YOUR_PROJECT_ID> --phase 3

# 只執行 Managed MCP 即時連線檢查
./scripts/verify_mcp.sh --project-id <YOUR_PROJECT_ID>

# （選用）授與另一組分析師帳號唯讀權限
./scripts/grant_viewer.sh --project-id <YOUR_PROJECT_ID> --email analyst@example.com

# 執行本機 P0 所有權與清場防護回歸測試（不觸碰真實 GCP 專案）
bash tests/test_ownership_guards.sh
```

---

## 所有權保護與清場機制（Phase 4）

為避免誤寫或誤刪非 Demo 資源，本專案在 `.demo-state/<project_id>.state.json`（已列入 `.gitignore`）按專案記錄 `project_id`、`project_number`、`ownership_mode`（`dedicated` / `reused`）、`dataset_created_by_demo` 與每一筆由 Demo 建立之精確資源 ID：

1. **拒絕隱式目標**：`setup.sh`、各 phase 腳本與 `cleanup.sh` 皆不從 `.env` 或 shell 環境變數讀取 `PROJECT_ID`。
2. **首次寫入前預檢（Pre-Flight）**：若目標專案缺少所有權清單、`project_number` 與即時 GCP 不符，或任何同名資料表 / Aspect Type / Glossary / DataScan / Data Product 非本次 Demo 所建，腳本會於**第一筆寫入前立即停止**，保留原有資料不變。
3. **清場雙模式皆須 CLI 明示 `--project-id`、列出清場清單並輸入完整專案 ID 確認**（已移除盲目 `--yes`）：

```bash
# 模式 A：清理 Demo 擁有的資源（保留專案、共用 dataset 與任何第三方資料表）
./scripts/cleanup.sh --project-id <YOUR_PROJECT_ID> --mode clean-resources

# 模式 B：整案刪除專用 Demo 專案（僅限可透過本機清單 + project_number + 專用標籤證明由本 Demo 建立之專案；重用專案一律拒絕）
./scripts/cleanup.sh --project-id <YOUR_PROJECT_ID> --mode delete-project

# 兩種模式皆支援先以 --dry-run 檢視將刪除與將保留的項目
./scripts/cleanup.sh --project-id <YOUR_PROJECT_ID> --mode clean-resources --dry-run
```

### 既有舊版環境（升級前建立的專案）遷移限制

- 在本次 P0 所有權清單機制加入**之前**所建立的既有 Demo 專案，本機缺少 `.demo-state/<project_id>.state.json`，且 GCP 專案本身未帶入新的專用標籤（`managed-by=gcp-knowledge-catalog-demo`）。
- 基於安全原則，**舊版未追蹤專案無法直接由新版 `cleanup.sh` 自動刪除或由 `setup.sh` 無參數重用**（腳本會主動拒絕，避免誤認非 Demo 專案）。
- 如需清除舊版建立的專案，請先於 GCP Console 確認專案內容無誤後手動執行：
  ```bash
  gcloud projects delete <LEGACY_PROJECT_ID>
  ```

---

## 實機端對端驗證紀錄與實務注意事項

以下數據與踩坑筆記皆為實際在全新 GCP 專案上完整跑通 Phase 0–3 的真實量測結果：

### 1. 實測耗時與延遲基準

| 驗證項目 | 實測結果 | 實測耗時 / 數值 | 錄影 / 實務建議 |
|---|---|---|---|
| **Phase 0 建專案 + 綁計費 + 開 API** | PASS | ~35 秒 | 務必在執行任何 BigQuery CTAS **之前**開啟 `datalineage.googleapis.com`；同時啟用 Gemini 自動描述所需之 `cloudaicompanion.googleapis.com` 與 `geminidataanalytics.googleapis.com` |
| **Phase 1 6 張 BigQuery 表 + 對帳** | PASS | ~30 秒 | `$1,000,000` / `$990,000` / `$950,000` / `$982,500` 全數精準一致 |
| **Knowledge Catalog 索引 6/6 張表** | PASS | **76 秒**（32 秒達 5/6，76 秒達 6/6） | 建表後等約 1～1.5 分鐘即可在 Catalog 搜尋全部資料表 |
| **EP1 Gemini Data Documentation Scan** | PASS | 建立 **~13 秒**，執行並發布 **76–90 秒** | 結果自動發布至 Catalog `descriptions`（`userManaged: false`）並同步產出推薦 SQL `queries` |
| **Data Lineage 血緣圖浮現** | PASS | **~17～18 分鐘**（`orders_net` 17.5 分、`settlements`/`orders_gross` 18 分） | 官方 SLA 為 30 分鐘～24 小時；**錄 EP2 血緣畫面建議提前 20～30 分鐘跑完 `setup.sh`** |
| **Phase 2 Aspect Type + 貼標 + 反例驗證** | PASS | ~25 秒 | `pii_level="有點敏感"` 立即被 API 退回 `HTTP 400 INVALID_ARGUMENT` |
| **Phase 2 Glossary + 2 Terms + 欄位 EntryLink** | PASS | ~20 秒 | 成功透過 `entryLinks`（`definition`）直接將「淨營收」綁上 `orders_net.net_amount`、「結算款」綁上 `settlements.settlement_amount` |
| **Phase 2 Data Profile Scan (`raw_refunds`)** | PASS | 建立 ~2 分鐘，執行 **11–12 秒** | `order_id.nullRatio = 0.5`（50%），樣本值同步發布至 Catalog |
| **Phase 2 Data Quality Scan (`raw_refunds`)** | PASS | 建立 ~1 分鐘，執行 **128–130 秒** | `order-id-not-null` 規則如預期 **FAILED**（`passRatio=0.5 < 1.0`），Catalog 顯示 `qualityStatus: FAIL` |
| **Phase 3 Data Product (`finance-revenue-product`)** | PASS | ~25 秒 | Dataplex v1 REST API 已支援建立 Data Product 並掛載 `orders_net` 與 `settlements` |
| **Phase 3 Managed MCP 雙端點實測** | PASS | ~11 秒 | BigQuery MCP（9 tools）與 Dataplex MCP（13 tools）全數 HTTP 200 |

### 2. 實測發現的關鍵 API / CLI 細節（避坑清單）

1. **`gcloud beta services mcp enable` 已為 no-op（無須再執行）**
   - 在 Google Cloud SDK 582+ 中，執行 `gcloud beta services mcp enable` 會提示 `(REMOVED) MCP enablement is not required and this command is no-op`。直接透過 `gcloud services enable bigquery.googleapis.com dataplex.googleapis.com` 即可啟用對應的 Managed MCP 端點，並搭配 `roles/mcp.toolUser` 通過 MCP Gate。
2. **Managed MCP 實測可用工具清單**
   - `https://bigquery.googleapis.com/mcp`（9 個工具）：`list_dataset_ids`, `get_dataset_info`, `list_table_ids`, `get_table_info`, `execute_sql_readonly`, `execute_sql`, `get_query_results`, `cancel_job`, `get_job`
   - `https://dataplex.googleapis.com/mcp`（13 個工具）：`search_entries`, `get_operation`, `lookup_context`, `lookup_entry`, `lookup_entry_links`, `list_entries`, `get_glossary`, `create_entry_group`, `update_entry_group`, `upsert_entry`, `delete_entry`, `upsert_entry_link`, `delete_entry_link`
3. **`lookup_context` 與 `lookup_entry` 的互補分工**
   - `lookup_context`（參數為 `{projectId, location, resources, options}`）回傳 LLM 友善的精簡 YAML：自動聚合 **Schema、綁定在欄位上的 Glossary Term 定義、`qualityStatus: FAIL`、Data Profile 樣本值，以及關聯的 Data Product (`finance-revenue-product`)**。
   - 自訂 Aspect（如 `data-governance` 內的 `owner_team` / `certification` / `pii_level`）則透過 `lookup_entry`（帶入 `view: "ALL"`）完整取得。
4. **Data Quality Scan 的 Proto3 JSON 省略特性**
   - 當 DQ Scan 驗證失敗時，Protobuf3 JSON 序列化會省略值為 `false` 的 `passed` 欄位，且 `jq` 的 `//` 運算子也會將 `false` 視為 falsy；腳本已改用 `if .dataQualityResult.passed == true then "true" else "false" end` 精準判讀。
5. **Cloud Billing 自動偵測避免干擾其他專案**
   - 若直接執行 `gcloud billing accounts list`，會依賴使用者全域預設專案並可能提示在無關專案開啟 `cloudbilling.googleapis.com`。本專案改用 Cloud Billing REST API（不帶 `X-Goog-User-Project`）偵測並綁定計費帳號，確保零干擾。
6. **Data Products 目前為 REST API v1 支援（gcloud CLI 尚未收錄子指令）**
   - 在 gcloud SDK 582.0.0 中尚未提供 `gcloud dataplex data-products` 子指令，但 Dataplex REST API v1（`/v1/projects/{project}/locations/{location}/dataProducts` 與 `/dataAssets`）已完整可用，`04_mcp_and_product.sh` 已直接自動化建立。
7. **Gemini 自動描述（Data Documentation Scan）的前置 API 與行為**
   - 執行 `gcloud dataplex datascans create data-documentation` 前，專案必須同時啟用 `cloudaicompanion.googleapis.com`（Gemini for Google Cloud API）與 `geminidataanalytics.googleapis.com`（Gemini Data Analytics API），兩者均已納入 `scripts/00_init_project.sh`。
   - 實測建立 Data Documentation Scan 約 **~13 秒**，執行並發布結果約 **76–90 秒**；完成後會自動將表與欄位說明發布至 Catalog 的 `descriptions`（標記為 `userManaged: false`）並產出參考查詢 `queries`。

---

## 安全與費用說明

- **零機敏資料入庫**：`.gitignore` 已排除 `.env`、`*.local.json`（含短期 OAuth Access Token 的 `mcp-config-group-a.local.json`、`mcp-config-group-b.local.json`）與 `.demo-state/`（本機所有權清單）。切勿手動強制 `git add -f`。
- **極低成本設計**：僅建立 6 張微型 BigQuery 表（總計數十列）與按需執行（On-Demand）的 Dataplex Data Scans，無任何 VM、Cluster 或常駐串流作業。

## License

[MIT](./LICENSE)
