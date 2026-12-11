-- 廣告作戰台｜資料庫基準（Supabase 專案 wanpsjdnvkqaddzqyqyc）
--
-- 2026-12-12 從正在跑的資料庫匯出：ads_ 開頭的所有表格、索引、RLS、函式、權限和排程。
-- 只有結構，沒有資料。這個專案裡其他系統的表格（adaptive_reports、庫存等）不在這裡。
--
-- 用途：Supabase 專案不見或要搬家時，在新專案的 SQL Editor 從頭執行一次就能重建。
-- 在現有專案上「不要」執行（表格已經存在，會報錯）。
--
-- 重建後還要手動做的事（見 supabase/README.md）：
--   1. vault 新增秘密 ads_service_role_key（新專案的 service_role 金鑰）
--   2. 函式 URL 裡的專案代號 wanpsjdnvkqaddzqyqyc 換成新專案的
--   3. 部署 tools/ 底下的 Edge Functions，設定 META_TOKEN 等 secrets
--   4. ads_google_config 填入 Google Ads Script 金鑰的 SHA-256
--   5. 打開作戰台網頁，重新設定共用密碼（ads_init）

create extension if not exists pgcrypto with schema extensions;
create extension if not exists pg_net;
create extension if not exists pg_cron;

-- ============================================================
-- 表格
-- ============================================================

-- 作戰台本體：整份狀態存成一個 JSON，版本號防止兩台裝置互相覆蓋
create table public.ads_vault (
  id integer default 1 not null,
  pw_hash text not null,
  state jsonb default '{}'::jsonb not null,
  version bigint default 0 not null,
  updated_at timestamp with time zone default now() not null,
  constraint ads_vault_pkey primary key (id),
  constraint ads_vault_id_check check ((id = 1))
);

create table public.ads_vault_snapshots (
  id bigserial not null,
  taken_at timestamp with time zone default now() not null,
  version bigint not null,
  state jsonb not null,
  note text,
  constraint ads_vault_snapshots_pkey primary key (id)
);

-- 登入：共用密碼換一個 session token（30 天沒用就失效）
create table public.ads_sessions (
  token uuid default extensions.gen_random_uuid() not null,
  created_at timestamp with time zone default now() not null,
  last_seen timestamp with time zone default now() not null,
  constraint ads_sessions_pkey primary key (token)
);

-- 密碼錯誤計數：15 分鐘內錯 10 次就鎖
create table public.ads_login_attempts (
  id integer default 1 not null,
  window_start timestamp with time zone default now() not null,
  fails integer default 0 not null,
  constraint ads_login_attempts_pkey primary key (id),
  constraint ads_login_attempts_id_check check ((id = 1))
);

-- Meta 行銷活動 ↔ 作戰台檔期
create table public.ads_meta_map (
  meta_campaign_id text not null,
  vault_campaign_id text not null,
  label text,
  enabled boolean default true not null,
  created_at timestamp with time zone default now() not null,
  constraint ads_meta_map_pkey primary key (meta_campaign_id)
);

create table public.ads_sync_log (
  id bigserial not null,
  ran_at timestamp with time zone default now() not null,
  ok boolean not null,
  days_written integer default 0 not null,
  detail jsonb,
  constraint ads_sync_log_pkey primary key (id)
);

-- 每日廣告 agent 的報告
create table public.ads_agent_reports (
  id bigserial not null,
  created_at timestamp with time zone default now() not null,
  report_date date not null,
  light text not null,
  title text not null,
  summary text default ''::text not null,
  todo jsonb default '[]'::jsonb not null,
  metrics jsonb default '{}'::jsonb not null,
  conversations jsonb default '[]'::jsonb not null,
  suggestions jsonb default '[]'::jsonb not null,
  constraint ads_agent_reports_pkey primary key (id),
  constraint ads_agent_reports_light_check check ((light = any (array['green'::text, 'amber'::text, 'red'::text, 'grey'::text])))
);

-- Google 搜尋廣告：gads-ingest 驗證用的金鑰雜湊，以及每日數字
create table public.ads_google_config (
  id integer default 1 not null,
  ingest_key_sha256 text not null,
  updated_at timestamp with time zone default now() not null,
  constraint ads_google_config_pkey primary key (id),
  constraint ads_google_config_id_check check ((id = 1))
);

create table public.ads_google_daily (
  date date not null,
  campaign_id text not null,
  campaign_name text default ''::text not null,
  status text,
  cost numeric default 0 not null,
  impressions integer default 0 not null,
  clicks integer default 0 not null,
  conv_booking numeric default 0 not null,
  conv_phone numeric default 0 not null,
  conv_line numeric default 0 not null,
  updated_at timestamp with time zone default now() not null,
  constraint ads_google_daily_pkey primary key (date, campaign_id)
);

create index ads_agent_reports_date_idx on public.ads_agent_reports using btree (report_date desc, id desc);
create index ads_sync_log_ran_at_idx on public.ads_sync_log using btree (ran_at desc);

-- RLS 全開、沒有任何 policy：前端讀不到表格，只能透過下面的 ads_ 函式（先驗 session token）
alter table public.ads_vault enable row level security;
alter table public.ads_vault_snapshots enable row level security;
alter table public.ads_sessions enable row level security;
alter table public.ads_login_attempts enable row level security;
alter table public.ads_meta_map enable row level security;
alter table public.ads_sync_log enable row level security;
alter table public.ads_agent_reports enable row level security;
alter table public.ads_google_config enable row level security;
alter table public.ads_google_daily enable row level security;

-- ============================================================
-- 內部函式（只給 service_role）
-- ============================================================

create or replace function public.ads_check(tok uuid)
 returns void
 language plpgsql
 security definer
 set search_path to ''
as $function$
begin
  delete from public.ads_sessions where last_seen < now() - interval '30 days';
  if not exists (select 1 from public.ads_sessions where token = tok) then
    raise exception 'invalid_session';
  end if;
  update public.ads_sessions set last_seen = now() where token = tok;
end $function$;

create or replace function public.ads_fail()
 returns void
 language plpgsql
 security definer
 set search_path to ''
as $function$
begin
  insert into public.ads_login_attempts(id, window_start, fails) values (1, now(), 1)
  on conflict (id) do update set fails = public.ads_login_attempts.fails + 1;
end $function$;

create or replace function public.ads_guard()
 returns void
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare a public.ads_login_attempts%rowtype;
begin
  select * into a from public.ads_login_attempts where id = 1;
  if not found then
    insert into public.ads_login_attempts(id, window_start, fails) values (1, now(), 0);
    return;
  end if;
  if a.window_start < now() - interval '15 minutes' then
    update public.ads_login_attempts set window_start = now(), fails = 0 where id = 1;
    return;
  end if;
  if a.fails >= 10 then
    raise exception 'too_many_attempts';
  end if;
end $function$;

create or replace function public.ads_merge_meta_days(rows jsonb)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare
  st jsonb; cur bigint; nc jsonb; camp jsonb; days jsonb; newdays jsonb;
  d jsonb; r jsonb; i int; found boolean; upd int := 0; patch jsonb; data_end text;
begin
  select state, version into st, cur from public.ads_vault where id = 1 for update;
  if st is null then raise exception 'not_initialized'; end if;
  if jsonb_typeof(st->'campaigns') <> 'array' then
    return jsonb_build_object('ok', false, 'reason', 'no_campaigns');
  end if;

  nc := '[]'::jsonb;
  for camp in select value from jsonb_array_elements(st->'campaigns') loop
    days := case when jsonb_typeof(camp->'days') = 'array' then camp->'days' else '[]'::jsonb end;

    -- 資料收集截止 = 活動結束日 + 1 天
    data_end := case
                  when camp->>'end' is null then null
                  else to_char(((camp->>'end')::date + 1), 'YYYY-MM-DD')
                end;

    for r in select value from jsonb_array_elements(rows) loop
      continue when coalesce(r->>'vault_campaign_id','') <> coalesce(camp->>'id','');
      continue when camp->>'start' is not null and (r->>'date') < (camp->>'start');
      continue when data_end is not null and (r->>'date') > data_end;

      patch := jsonb_build_object(
        'spend', r->'spend', 'cpm', r->'cpm', 'ctr', r->'ctr',
        'freq',  r->'freq',  'msgs', r->'msgs');

      found := false;
      newdays := '[]'::jsonb;
      for i in 0 .. greatest(jsonb_array_length(days) - 1, -1) loop
        d := days->i;
        if d->>'date' = r->>'date' then
          d := d || patch;
          found := true;
        end if;
        newdays := newdays || jsonb_build_array(d);
      end loop;

      if not found then
        newdays := newdays || jsonb_build_array(jsonb_build_object('date', r->>'date') || patch);
      end if;

      upd := upd + 1;
      days := newdays;
    end loop;

    select coalesce(jsonb_agg(x order by x->>'date'), '[]'::jsonb) into days
      from jsonb_array_elements(days) x;

    nc := nc || jsonb_build_array(jsonb_set(camp, '{days}', days));
  end loop;

  st := jsonb_set(st, '{campaigns}', nc);
  update public.ads_vault set state = st, version = cur + 1, updated_at = now() where id = 1;

  return jsonb_build_object('ok', true, 'version', cur + 1, 'days_written', upd);
end
$function$;

-- 每天由 pg_cron 呼叫：帶 vault 裡的 service_role 金鑰叫 meta-sync
create or replace function public.ads_meta_sync_tick(lookback integer default 7)
 returns bigint
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare k text; rid bigint;
begin
  select decrypted_secret into k
    from vault.decrypted_secrets
   where name = 'ads_service_role_key'
   limit 1;

  if k is null or k = '' then
    insert into public.ads_sync_log(ok, days_written, detail)
    values (false, 0, jsonb_build_object('error', 'vault_secret_missing', 'name', 'ads_service_role_key'));
    raise exception 'vault secret ads_service_role_key not set';
  end if;

  select net.http_post(
    url                  => 'https://wanpsjdnvkqaddzqyqyc.supabase.co/functions/v1/meta-sync?days=' || lookback::text,
    body                 => '{}'::jsonb,
    headers              => jsonb_build_object(
                              'Content-Type', 'application/json',
                              'Authorization', 'Bearer ' || k),
    timeout_milliseconds => 60000
  ) into rid;

  return rid;
end
$function$;

-- 試跑（dry=1，不寫入）
create or replace function public.ads_meta_sync_dry(lookback integer default 7)
 returns bigint
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare k text; rid bigint;
begin
  select decrypted_secret into k from vault.decrypted_secrets
   where name = 'ads_service_role_key' limit 1;
  if k is null or k = '' then
    raise exception 'vault secret ads_service_role_key not set';
  end if;

  select net.http_post(
    url                  => 'https://wanpsjdnvkqaddzqyqyc.supabase.co/functions/v1/meta-sync?dry=1&days=' || lookback::text,
    body                 => '{}'::jsonb,
    headers              => jsonb_build_object('Content-Type','application/json','Authorization','Bearer '||k),
    timeout_milliseconds => 60000
  ) into rid;
  return rid;
end
$function$;

create or replace function public.ads_meta_sync_result(rid bigint default null::bigint)
 returns table(id bigint, status_code integer, body text, error_msg text, created timestamp with time zone)
 language sql
 security definer
 set search_path to ''
as $function$
  select r.id, r.status_code, r.content, r.error_msg, r.created
    from net._http_response r
   where rid is null or r.id = rid
   order by r.id desc
   limit 1;
$function$;

-- ============================================================
-- 前端呼叫的函式（anon 可呼叫，除了登入相關以外都要先過 ads_check）
-- ============================================================

create or replace function public.ads_is_initialized()
 returns boolean
 language sql
 security definer
 set search_path to ''
as $function$
  select exists (select 1 from public.ads_vault where id = 1);
$function$;

create or replace function public.ads_init(pw text)
 returns uuid
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare t uuid;
begin
  if length(coalesce(pw,'')) < 8 then
    raise exception 'password_too_short';
  end if;
  if exists (select 1 from public.ads_vault where id = 1) then
    raise exception 'already_initialized';
  end if;
  insert into public.ads_vault(id, pw_hash, state, version)
  values (1, extensions.crypt(pw, extensions.gen_salt('bf', 10)), '{}'::jsonb, 0);
  insert into public.ads_sessions default values returning token into t;
  return t;
end $function$;

create or replace function public.ads_login(pw text)
 returns uuid
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare h text; t uuid;
begin
  perform public.ads_guard();          -- 鎖定時在這裡 raise too_many_attempts
  select pw_hash into h from public.ads_vault where id = 1;
  if h is null then raise exception 'not_initialized'; end if;
  if extensions.crypt(pw, h) <> h then
    perform public.ads_fail();          -- 不 raise，計數才會留下來
    return null;
  end if;
  update public.ads_login_attempts set fails = 0, window_start = now() where id = 1;
  insert into public.ads_sessions default values returning token into t;
  return t;
end $function$;

create or replace function public.ads_logout(tok uuid)
 returns boolean
 language plpgsql
 security definer
 set search_path to ''
as $function$
begin
  delete from public.ads_sessions where token = tok;
  return true;
end $function$;

create or replace function public.ads_change_password(tok uuid, old_pw text, new_pw text)
 returns boolean
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare h text;
begin
  perform public.ads_check(tok);
  if length(coalesce(new_pw,'')) < 8 then raise exception 'password_too_short'; end if;
  select pw_hash into h from public.ads_vault where id = 1;
  if extensions.crypt(old_pw, h) <> h then raise exception 'bad_password'; end if;
  update public.ads_vault set pw_hash = extensions.crypt(new_pw, extensions.gen_salt('bf', 10)) where id = 1;
  delete from public.ads_sessions where token <> tok;
  return true;
end $function$;

create or replace function public.ads_pull(tok uuid)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare v public.ads_vault%rowtype;
begin
  perform public.ads_check(tok);
  select * into v from public.ads_vault where id = 1;
  return jsonb_build_object('state', v.state, 'version', v.version, 'updated_at', v.updated_at);
end $function$;

create or replace function public.ads_push(tok uuid, new_state jsonb, base_version bigint)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare cur bigint;
begin
  perform public.ads_check(tok);
  select version into cur from public.ads_vault where id = 1 for update;
  if cur is null then raise exception 'not_initialized'; end if;
  if base_version <> cur then
    return jsonb_build_object('ok', false, 'reason', 'conflict', 'version', cur);
  end if;
  update public.ads_vault
     set state = new_state, version = cur + 1, updated_at = now()
   where id = 1;
  return jsonb_build_object('ok', true, 'version', cur + 1);
end $function$;

create or replace function public.ads_agent_latest(tok uuid)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare r public.ads_agent_reports%rowtype;
begin
  perform public.ads_check(tok);
  select * into r from public.ads_agent_reports order by report_date desc, id desc limit 1;
  if r.id is null then return null; end if;
  return to_jsonb(r);
end $function$;

create or replace function public.ads_agent_mark(tok uuid, report_id bigint, sid text, new_status text)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare s jsonb;
begin
  perform public.ads_check(tok);
  if new_status not in ('applied','skipped','pending') then raise exception 'bad_status'; end if;
  select coalesce(jsonb_agg(case when e->>'id' = sid
            then jsonb_set(e, '{status}', to_jsonb(new_status)) || jsonb_build_object('decided_at', now())
            else e end), '[]'::jsonb)
    into s
    from public.ads_agent_reports r, jsonb_array_elements(r.suggestions) e
   where r.id = report_id;
  update public.ads_agent_reports set suggestions = s where id = report_id;
  return jsonb_build_object('ok', true);
end $function$;

create or replace function public.ads_google_pull(tok uuid, days integer default 90)
 returns jsonb
 language plpgsql
 security definer
 set search_path to ''
as $function$
declare res jsonb;
begin
  perform public.ads_check(tok);
  select coalesce(jsonb_agg(to_jsonb(g) order by g.date, g.campaign_name), '[]'::jsonb)
    into res
    from public.ads_google_daily g
   where g.date >= (now() at time zone 'Asia/Taipei')::date - greatest(least(days, 400), 1);
  return jsonb_build_object(
    'rows', res,
    'last_sync', (select max(updated_at) from public.ads_google_daily)
  );
end $function$;

-- ============================================================
-- 權限（與 2026-12-12 線上的設定相同）
-- ============================================================

do $$
declare f text;
begin
  -- 內部函式：只給 service_role
  foreach f in array array[
    'ads_check(uuid)', 'ads_fail()', 'ads_guard()', 'ads_merge_meta_days(jsonb)',
    'ads_meta_sync_tick(integer)', 'ads_meta_sync_dry(integer)', 'ads_meta_sync_result(bigint)'
  ] loop
    execute format('revoke execute on function public.%s from public, anon, authenticated', f);
    execute format('grant execute on function public.%s to service_role', f);
  end loop;

  -- 前端用的函式：anon 可以呼叫（函式內部自己驗 session token）
  foreach f in array array[
    'ads_is_initialized()', 'ads_init(text)', 'ads_login(text)', 'ads_logout(uuid)',
    'ads_change_password(uuid, text, text)', 'ads_pull(uuid)', 'ads_push(uuid, jsonb, bigint)',
    'ads_agent_latest(uuid)', 'ads_agent_mark(uuid, bigint, text, text)', 'ads_google_pull(uuid, integer)'
  ] loop
    execute format('revoke execute on function public.%s from public', f);
    execute format('grant execute on function public.%s to anon, authenticated, service_role', f);
  end loop;
end;
$$;

-- ============================================================
-- 排程：每天台北 09:00 同步 Meta 數字
-- ============================================================

select cron.schedule('ads-meta-sync-daily', '0 1 * * *', $$ select public.ads_meta_sync_tick(7); $$);
