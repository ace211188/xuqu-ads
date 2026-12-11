// 序曲音樂學院｜廣告作戰台 — Google Ads 每日數據寫入
// 由 Google Ads Script（帳戶內排程）POST 過來；用 x-ingest-key 驗證（雜湊存在 ads_google_config）。
// 自動注入：SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY
//
// 部署時 verify_jwt 要關（Google Ads Script 不帶 Supabase JWT），見 supabase/config.toml。
// 這份原始碼是 2026-12-12 從 Supabase 上正在跑的版本（第 1 版）複製進 repo 的。

import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";

const json = (status: number, body: unknown) =>
  new Response(JSON.stringify(body), { status, headers: { "Content-Type": "application/json" } });

const num = (v: unknown) => { const n = Number(v); return Number.isFinite(n) ? n : 0; };

async function sha256hex(s: string) {
  const d = await crypto.subtle.digest("SHA-256", new TextEncoder().encode(s));
  return [...new Uint8Array(d)].map((b) => b.toString(16).padStart(2, "0")).join("");
}

Deno.serve(async (req) => {
  if (req.method !== "POST") return json(405, { ok: false, error: "method" });

  const sb = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!, {
    auth: { persistSession: false },
  });

  const key = req.headers.get("x-ingest-key") ?? "";
  const { data: cfg } = await sb.from("ads_google_config").select("ingest_key_sha256").eq("id", 1).maybeSingle();
  if (!key || !cfg || (await sha256hex(key)) !== cfg.ingest_key_sha256) {
    return json(401, { ok: false, error: "forbidden" });
  }

  const body = await req.json().catch(() => null);
  const rows = Array.isArray(body?.rows) ? body.rows : null;
  if (!rows) return json(400, { ok: false, error: "rows_required" });
  if (rows.length > 5000) return json(400, { ok: false, error: "too_many_rows" });

  const now = new Date().toISOString();
  const clean = rows
    .filter((r: any) => /^\d{4}-\d{2}-\d{2}$/.test(String(r?.date)) && r?.campaign_id)
    .map((r: any) => ({
      date: String(r.date),
      campaign_id: String(r.campaign_id).slice(0, 40),
      campaign_name: String(r.campaign_name ?? "").slice(0, 200),
      status: r.status ? String(r.status).slice(0, 30) : null,
      cost: Math.round(num(r.cost) * 100) / 100,
      impressions: Math.round(num(r.impressions)),
      clicks: Math.round(num(r.clicks)),
      conv_booking: num(r.conv_booking),
      conv_phone: num(r.conv_phone),
      conv_line: num(r.conv_line),
      updated_at: now,
    }));

  if (clean.length) {
    const { error } = await sb.from("ads_google_daily").upsert(clean, { onConflict: "date,campaign_id" });
    if (error) {
      await sb.from("ads_sync_log").insert({ ok: false, detail: { source: "google", error: error.message } });
      return json(500, { ok: false, error: "upsert_failed" });
    }
  }

  await sb.from("ads_sync_log").insert({
    ok: true,
    days_written: clean.length,
    detail: { source: "google", since: body?.since ?? null, until: body?.until ?? null, received: rows.length },
  });

  return json(200, { ok: true, written: clean.length });
});
