# 資料庫與函式

作戰台的後端在 Supabase 專案 `wanpsjdnvkqaddzqyqyc`。這個資料夾記錄它的結構，讓專案不見時可以重建。

| 檔案 | 內容 |
|---|---|
| `migrations/20261212000000_ads_baseline.sql` | 所有 `ads_` 表格、RLS、登入與存讀函式、權限、每日 Meta 同步排程（只有結構，沒有資料） |
| `config.toml` | 每支 Edge Function 的 `verify_jwt` 設定 |
| `../tools/*/index.ts` | Edge Functions 原始碼 |

## Edge Functions

| 函式 | 誰呼叫 | 驗證 |
|---|---|---|
| `meta-sync` | pg_cron 每天 09:00（`ads_meta_sync_tick`） | service_role 金鑰（逐字比對） |
| `ads-metrics`、`fb-inbox` | 每日廣告 agent（`agent/每日報告指令.md`） | service_role 金鑰（逐字比對） |
| `meta-diag` | 平常是停用版（回 410），診斷時才部署 | service_role 金鑰（逐字比對） |
| `gads-ingest` | Google Ads Script | `x-ingest-key`（雜湊存在 `ads_google_config`） |

只接受 service_role 的函式，部署時 `verify_jwt` 一律開著（`config.toml`）。

## 從零重建

1. 新專案 SQL Editor 執行 `migrations/20261212000000_ads_baseline.sql`。
2. 把裡面 `wanpsjdnvkqaddzqyqyc` 換成新專案代號（`ads_meta_sync_tick`、`ads_meta_sync_dry` 兩個函式）。
3. Vault 新增秘密 `ads_service_role_key` = 新專案的 service_role 金鑰。
4. 部署 `tools/` 的函式，設定 secrets：`META_TOKEN`、`META_AD_ACCOUNT_ID`、`META_PAGE_TOKEN`、`META_API_VERSION`（選填）。
5. `ads_google_config` 新增一列：`insert into ads_google_config (ingest_key_sha256) values ('<Google Ads Script 金鑰的 SHA-256>');`
6. `index.html` 裡的 `SB_URL`、`SB_KEY` 換成新專案的網址和 anon key。
7. 打開作戰台網頁，重新設定共用密碼；`ads_meta_map` 重新填 Meta 行銷活動對照。

## 改結構時

在 `migrations/` 新增一個檔案（檔名開頭用日期時間），寫下這次改了什麼，不要改舊檔。
