-- 給每日排程用的最小查詢：只回資料庫時間，不讀任何資料表。
-- Supabase 免費專案一週內資料庫請求太少會被暫停。資料表都不開放給 anon，
-- 所以另外開這一支給未登入的排程呼叫。
create or replace function public.cadence_keepalive()
returns timestamptz
language sql
stable
security invoker
set search_path = ''
as $$
  select pg_catalog.now();
$$;

revoke all on function public.cadence_keepalive() from public;
grant execute on function public.cadence_keepalive() to anon, authenticated;
