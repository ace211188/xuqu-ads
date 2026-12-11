// 序曲音樂學院｜廣告作戰台 — Meta Insights 每日自動同步
// 只覆寫 spend / cpm / ctr / freq / msgs，手填欄位（booked, showed, enrolled, lost…）一律保留。
//
// 需要的 Edge Function Secrets：
//   META_TOKEN            系統用戶權杖（ads_read，永不過期）
//   META_AD_ACCOUNT_ID    廣告帳戶 ID，可填 act_1234 或 1234
//   META_API_VERSION      選填，預設 v23.0
// 自動注入：SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY
//
// 每天台北 09:00 由 pg_cron 呼叫 ads_meta_sync_tick()，再由它帶 vault 的 ads_service_role_key 呼叫這支。
// 這份原始碼是 2026-12-12 從 Supabase 上正在跑的版本（第 8 版）複製進 repo 的；
// 唯一的改動是金鑰檢查改成「逐字等於 SRK」（原本也接受只解碼、沒驗簽章的 JWT）。

import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "jsr:@supabase/supabase-js@2";

const GRAPH_VER = Deno.env.get("META_API_VERSION") ?? "v23.0";
const MSG_ACTION = "onsite_conversion.messaging_conversation_started_7d";
const SRK = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;

const num = (v: unknown) => {
  const n = Number(v);
  return Number.isFinite(n) ? n : 0;
};

// 台北時區的日期字串（Meta 依廣告帳戶時區解讀 time_range）
function tpeDate(offsetDays = 0): string {
  const t = Date.now() + 8 * 3600_000 + offsetDays * 86_400_000;
  return new Date(t).toISOString().slice(0, 10);
}

function pickMsgs(actions: unknown): number {
  if (!Array.isArray(actions)) return 0;
  const exact = actions.find((a) => a?.action_type === MSG_ACTION);
  if (exact) return num(exact.value);
  const loose = actions.find(
    (a) =>
      typeof a?.action_type === "string" &&
      a.action_type.includes("messaging_conversation_started"),
  );
  return loose ? num(loose.value) : 0;
}

type Acc = {
  spend: number;
  impr: number;
  clicks: number;
  msgs: number;
  freqW: number; // sum(frequency * impressions)
};

Deno.serve(async (req) => {
  const sb = createClient(Deno.env.get("SUPABASE_URL")!, SRK, {
    auth: { persistSession: false },
  });

  const fail = async (status: number, detail: unknown) => {
    if (status !== 401) {
      await sb.from("ads_sync_log").insert({ ok: false, detail });
    }
    return new Response(JSON.stringify({ ok: false, ...(detail as object) }), {
      status,
      headers: { "Content-Type": "application/json" },
    });
  };

  // --- 只允許 service_role 呼叫（前端公開的 anon key 過不了） ---
  // 只認「逐字等於」本專案的 service_role 金鑰；不再只解碼 JWT 看 role（沒驗簽章，閘道的 JWT 驗證一旦關掉就能被偽造）
  const bearer = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "");
  if (!SRK || bearer !== SRK) {
    return new Response(JSON.stringify({ ok: false, error: "forbidden" }), {
      status: 401,
      headers: { "Content-Type": "application/json" },
    });
  }

  const url = new URL(req.url);
  const lookback = Math.min(Math.max(Number(url.searchParams.get("days") ?? 7), 1), 37);
  const dry = url.searchParams.get("dry") === "1";

  const token = Deno.env.get("META_TOKEN");
  const rawAcct = Deno.env.get("META_AD_ACCOUNT_ID");
  if (!token || !rawAcct) {
    return await fail(400, { error: "missing_secrets", need: ["META_TOKEN", "META_AD_ACCOUNT_ID"] });
  }
  const acct = rawAcct.startsWith("act_") ? rawAcct : `act_${rawAcct}`;

  // --- 1. 讀對應表 ---
  const { data: maps, error: mapErr } = await sb
    .from("ads_meta_map")
    .select("meta_campaign_id, vault_campaign_id")
    .eq("enabled", true);
  if (mapErr) return await fail(500, { error: "map_read_failed", detail: mapErr.message });
  if (!maps?.length) return await fail(400, { error: "ads_meta_map_empty" });

  const toVault = new Map(maps.map((m) => [String(m.meta_campaign_id), String(m.vault_campaign_id)]));

  // --- 2. 抓 Meta Insights（近 N 天，逐日） ---
  const since = tpeDate(-lookback);
  const until = tpeDate(0);
  const params = new URLSearchParams({
    level: "campaign",
    time_increment: "1",
    time_range: JSON.stringify({ since, until }),
    fields: "campaign_id,campaign_name,date_start,spend,impressions,clicks,frequency,actions",
    filtering: JSON.stringify([
      { field: "campaign.id", operator: "IN", value: [...toVault.keys()] },
    ]),
    limit: "500",
    access_token: token,
  });

  let next: string | null = `https://graph.facebook.com/${GRAPH_VER}/${acct}/insights?${params}`;
  const rows: Record<string, unknown>[] = [];
  const seenActions = new Set<string>();

  for (let page = 0; next && page < 20; page++) {
    const res = await fetch(next);
    const body = await res.json().catch(() => null);
    if (!res.ok || body?.error) {
      return await fail(502, {
        error: "meta_api_error",
        status: res.status,
        meta: body?.error ?? body,
      });
    }
    for (const r of body.data ?? []) {
      rows.push(r);
      if (Array.isArray(r.actions)) {
        for (const a of r.actions) if (a?.action_type) seenActions.add(a.action_type);
      }
    }
    next = body.paging?.next ?? null;
  }

  // --- 3. 聚合成 作戰台活動 × 日期（多個 Meta 活動用曝光加權，不能直接相加） ---
  const agg = new Map<string, Acc>();
  for (const r of rows) {
    const vid = toVault.get(String(r.campaign_id));
    if (!vid) continue;
    const key = `${vid}|${r.date_start}`;
    const a = agg.get(key) ?? { spend: 0, impr: 0, clicks: 0, msgs: 0, freqW: 0 };
    const impr = num(r.impressions);
    a.spend += num(r.spend);
    a.impr += impr;
    a.clicks += num(r.clicks);
    a.msgs += pickMsgs(r.actions);
    a.freqW += num(r.frequency) * impr;
    agg.set(key, a);
  }

  const payload = [...agg.entries()].map(([key, a]) => {
    const [vault_campaign_id, date] = key.split("|");
    return {
      vault_campaign_id,
      date,
      spend: Math.round(a.spend),
      cpm: a.impr ? Math.round((a.spend / a.impr) * 1000) : 0,
      ctr: a.impr ? Number(((a.clicks / a.impr) * 100).toFixed(2)) : 0,
      freq: a.impr ? Number((a.freqW / a.impr).toFixed(2)) : 0,
      msgs: Math.round(a.msgs),
    };
  }).sort((x, y) => x.date.localeCompare(y.date));

  if (dry) {
    return new Response(
      JSON.stringify({ ok: true, dry: true, since, until, rows: rows.length, seenActions: [...seenActions], payload }, null, 2),
      { headers: { "Content-Type": "application/json" } },
    );
  }

  if (!payload.length) {
    await sb.from("ads_sync_log").insert({
      ok: true, days_written: 0,
      detail: { since, until, note: "no_rows_from_meta", seenActions: [...seenActions] },
    });
    return new Response(JSON.stringify({ ok: true, days_written: 0, note: "no_rows_from_meta" }), {
      headers: { "Content-Type": "application/json" },
    });
  }

  // --- 4. 原子合併回 ads_vault（前端 ads_pull 就會拿到） ---
  const { data: merged, error: mErr } = await sb.rpc("ads_merge_meta_days", { rows: payload });
  if (mErr) return await fail(500, { error: "merge_failed", detail: mErr.message });

  await sb.from("ads_sync_log").insert({
    ok: true,
    days_written: (merged as { days_written?: number })?.days_written ?? payload.length,
    detail: { since, until, version: (merged as { version?: number })?.version, seenActions: [...seenActions] },
  });

  return new Response(JSON.stringify({ ok: true, since, until, ...(merged as object) }), {
    headers: { "Content-Type": "application/json" },
  });
});
