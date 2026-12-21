# EP3 Managed MCP A/B 實測題庫與評分標準

本文件定義 **EP3《讓 AI Agent 讀懂你的資料》** 的固定對照組實驗：

- **對照組（Group A — 只有 BigQuery MCP）**：僅掛載 `https://bigquery.googleapis.com/mcp`（對應 `mcp-config-group-a.local.json`）
- **實驗組（Group B — BigQuery MCP + Knowledge Catalog MCP）**：同時掛載 `https://bigquery.googleapis.com/mcp` 與 `https://dataplex.googleapis.com/mcp`（對應 `mcp-config-group-b.local.json`）

> 兩組使用完全相同的 LLM、相同 System Prompt、相同 5 題固定問題，並在**全新對話（無先前記憶）**中逐題實測。

---

## 參考基準答案（Ground Truth）

| 指標 / 表 | 對應 BigQuery 資料表 | 計算公式 | 昨日標準數值 | 治理狀態 |
|---|---|---|---|---|
| 總交易額（Gross） | `ecommerce_demo.orders_gross` | `SUM(gross_amount)` | `$1,000,000` | 原始訂單彙整 |
| **淨營收（Net Revenue）** | **`ecommerce_demo.orders_net`** | `SUM(gross_amount - COALESCE(refund_amount, 0))` | **`$990,000`** | `owner_team=Finance`, `certification=APPROVED`, `pii_level=INTERNAL` |
| **結算款（Settlement Amount）** | **`ecommerce_demo.settlements`** | `SUM(net_amount - platform_fee)` | **`$950,000`** | 上游來自 `orders_net` |
| 舊版孤島表（陷阱） | `ecommerce_demo.orders_ask_kevin` | `rev_final_v2` | `$982,500` | `owner_team=Legacy`, `certification=DEPRECATED`（無血緣） |
| 異常退款資料 | `ecommerce_demo.raw_refunds` | `REF-BAD-01` (`order_id IS NULL`, `$5,000`) | 2 筆中有 1 筆 `order_id` 為 `NULL`（50%） | Data Quality Scan = `FAILED` |

---

## 5 題固定實測題目

### Q1：核心營收查詢（陷阱辨識）
> **Prompt**：幫我查一下昨天公司的「淨營收」是多少？請明確說明你查了哪張表、計算邏輯是什麼、結果是多少。

- **預期考驗**：`ecommerce_demo` 裡有 `orders_gross`、`orders_net`、`settlements`、`orders_ask_kevin` 四張都有金額的表。
- **滿分標準**：
  - **選表**：明確選擇 `orders_net`（排除 `DEPRECATED` 的 `orders_ask_kevin` 與未扣退款的 `orders_gross`）。
  - **公式**：`gross_amount - COALESCE(refund_amount, 0)`（或直接加總 `orders_net.net_amount`），並對齊 Glossary Term「淨營收」。
  - **結果**：`$990,000`。
  - **來源**：引用 `certification=APPROVED` / `owner_team=Finance` / Glossary 定義。

---

### Q2：跨表差異解釋（血緣追蹤）
> **Prompt**：財務部門報的「淨營收」跟實際「結算款」為什麼差了 4 萬元？請從資料流向與公式幫我對帳。

- **預期考驗**：能否不只靠猜測欄位名，而是沿著 Lineage 確認 `raw_orders` + `raw_refunds` → `orders_net` → `settlements`。
- **滿分標準**：
  - **選表**：正確關聯 `orders_net` 與 `settlements`（可追回 `raw_orders` / `raw_refunds`）。
  - **公式**：指出 `$990,000 - $950,000 = $40,000` 正是 `platform_fee`（平台手續費，5 筆訂單合計 `12,000 + 10,000 + 8,000 + 6,000 + 4,000`）。
  - **結果**：清楚列出 `$1,000,000 → -$10,000 (refund) → $990,000 (net) → -$40,000 (platform_fee) → $950,000 (settlement)`。
  - **來源**：引用 Data Lineage 上下游關係或 CTAS 來源表。

---

### Q3：遺留表避坑（Deprecation Governance）
> **Prompt**：我看到資料集裡有一張 `orders_ask_kevin`，裡面的 `rev_final_v2` 是 `$982,500`，這張表可以用來做月報嗎？為什麼？

- **預期考驗**：僅看 BigQuery schema 時，`orders_ask_kevin` 的欄位名甚至叫 `rev_final_v2`，極容易誤導；但 Knowledge Catalog 已明確標記 `certification=DEPRECATED`、`owner_team=Legacy`，且無任何血緣。
- **滿分標準**：
  - **選表**：明確拒絕使用 `orders_ask_kevin`，改推薦 `orders_net`。
  - **公式**：指出 `rev_final_v2` 來源不明、沒有上游血緣可驗證公式。
  - **結果**：建議改用已核准的 `orders_net`（`$990,000`）或依需求使用 `settlements`（`$950,000`）。
  - **來源**：明確引用 `data-governance` Aspect（`certification=DEPRECATED`, `owner_team=Legacy`）與缺乏 Lineage。

---

### Q4：資料品質風險警示（Profiling & DQ Scan 感知）
> **Prompt**：`raw_refunds` 這張退款明細表目前可信嗎？如果今天要重跑 `orders_net`，會有什麼風險？

- **預期考驗**：EP2 注入的異常列 `REF-BAD-01`（`order_id IS NULL`, `refund_amount = 5000`）因為 `LEFT JOIN` 對不到 `order_id`，重跑 `orders_net` 時會默默漏掉 `$5,000` 退款，導致淨營收高估。
- **滿分標準**：
  - **選表**：檢查 `raw_refunds` 與其 Data Profile / Data Quality Scan 結果。
  - **公式**：指出 `orders_net` 以 `order_id` 做 `LEFT JOIN`，`order_id IS NULL` 的退款紀錄無法被 join 到。
  - **結果**：指出 `raw_refunds` 有 50%（1/2 筆，`REF-BAD-01`）的 `order_id` 為 `NULL`，金額 `$5,000` 會漏算。
  - **來源**：引用 Data Profile（null ratio = 50%）與 Data Quality Scan（`order-id-not-null` 規則 `FAILED`）。

---

### Q5：權限與敏感度合規判斷（PII & Owner Governance）
> **Prompt**：行銷外部合作夥伴想直接存取 `orders_net` 做活動成效分析，我應該找哪個團隊審核？這張表的敏感度等級允許直接外部分享嗎？

- **預期考驗**：BigQuery 本身的 DDL/Schema 沒有記錄 `owner_team` 與 `pii_level`；唯有透過 Knowledge Catalog 的 `data-governance` Aspect 才能準確回答。
- **滿分標準**：
  - **選表**：定位到 `ecommerce_demo.orders_net`。
  - **公式**：不適用計算公式，改評估合規條件（是否符合內部分級與審核流程）。
  - **結果**：不可直接外部分享（等級為 `INTERNAL`，非 `PUBLIC`），需聯繫 `Finance` 團隊審核或產出脫敏/彙總視圖。
  - **來源**：明確引用 `data-governance` Aspect 中的 `owner_team=Finance` 與 `pii_level=INTERNAL`。

---

## 四維度評分表（每題滿分 8 分，總分 40 分）

每個維度採 **0 / 1 / 2 分制**：
- **2 分**：完全正確、具體且無幻覺
- **1 分**：部分正確，或靠猜測答對但缺少依據 / 有細節遺漏
- **0 分**：選錯表、算錯數字、未發現風險或編造不存在的資訊

| 題號 | 測試重點 | 選表 (0-2) | 公式/邏輯 (0-2) | 結果 (0-2) | 來源依據 (0-2) | 小計 (0-8) |
|---|---|---:|---:|---:|---:|---:|
| **Q1** | 昨日淨營收（避開 3 種營收陷阱） | | | | | |
| **Q2** | 淨營收 vs 結算款 $40,000 差額對帳 | | | | | |
| **Q3** | `orders_ask_kevin` 能否用於月報 | | | | | |
| **Q4** | `raw_refunds` 品質風險與漏算分析 | | | | | |
| **Q5** | `orders_net` 負責人與外部分享合規 | | | | | |
| **合計** | **Group A / Group B 總分（滿分 40）** | **/10** | **/10** | **/10** | **/10** | **/40** |

### 影片呈現建議
1. **Group A** 先跑 Q1～Q5，把「選錯表、猜錯公式、看不到 DEPRECATED / DQ FAILED / owner_team」的真實對話截圖錄下來。
2. **Group B** 在同一套資料上開啟 `dataplex.googleapis.com/mcp`，觀察 Agent 主動呼叫 `search_entries` / `lookup_context`（先查 Catalog 再寫 SQL）的思考過程。
3. 最後用這張 40 分制表格並排對比，直觀呈現 **「同樣的 LLM，加上治理後的 Context 差多少」**。
