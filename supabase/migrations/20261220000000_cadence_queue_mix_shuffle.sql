-- 每一批保留新卡名額，並打散出題順序。
--
-- 為什麼要改（2026-12-20 用 cadence-data 備份實查）：
-- 舊版到期卡依 due 由舊到新排、同分再比 id，到期卡全部排完才輪到新卡，整個排序沒有任何隨機成分。
-- 只要使用斷斷續續、到期卡清不完，每次打開都是同一批最舊的卡站在最前面，新卡一張都出不來。
-- 11-25 與 12-10 兩天各只做了 4、5 題就關掉，正是這個狀況。
--
-- 改了三件事，回傳格式不變，所以前端不用跟著改：
-- 1. 每批最多保留 ceil(n/4) 個名額給新卡（20 張的一批是 5 張）。到期卡不夠時，新卡補滿剩下的位置。
-- 2. 到期卡從**全部到期卡**裡隨機抽，不再取最舊的那幾張。到期卡都已經低於目標保留率，
--    誰先誰後對記憶的影響很小；固定順序造成的「永遠那幾題」卻直接讓人不想打開。
-- 3. 抽出來的這一批再整體打散，新卡穿插在到期卡之間，不是全部擠在最後。
--
-- 新卡仍照舊依「題型內頻率由高到低、逐題型輪流」挑，只是在批內的位置是隨機的。
-- 另外補上每日新卡上限：舊版 SQL 回傳 newLimit 卻沒有拿它擋新卡（本機版 db.mjs 有擋），
-- 這裡比照本機版，額度用完就不再出新卡；daily_new_limit 為 null 時不設上限。
--
-- 弱點練習（p_weak）的行為不變：依最近一次答錯排序，不補新卡。
--
-- 用了 random()，所以函式從 stable 改成 volatile。PostgREST 對 volatile 函式只接受 POST，
-- learning.mjs 的 rpc() 本來就是 POST。

create or replace function public.cadence_queue(
  p_limit integer,
  p_kinds text[],
  p_levels text[],
  p_due_before timestamptz,
  p_today date,
  p_weak boolean default false
) returns jsonb
language sql
volatile
security invoker
set search_path = ''
as $$
with
settings as (
  select case
    when exists (select 1 from public.user_settings where owner_id=auth.uid())
      then (select daily_new_limit from public.user_settings where owner_id=auth.uid())
    else 15
  end daily_new_limit
),
first_reviews as (
  select card_id,min(study_day) first_day
  from public.review_events
  where owner_id=auth.uid() and event_type='review' and card_id is not null
  group by card_id
),
new_today as (
  select count(*)::int n from first_reviews where first_day=p_today
),
scoped as (
  select c.id, c.kind, c.level, c.freq, c.payload, s.stability, s.due
  from public.cards c
  left join public.card_states s on s.owner_id=c.owner_id and s.card_id=c.id
  where c.owner_id=auth.uid()
    and (coalesce(cardinality(p_kinds),0)=0 or c.kind=any(p_kinds))
    and (
      (coalesce(cardinality(p_levels),0)>0 and c.level=any(p_levels))
      or
      (coalesce(cardinality(p_levels),0)=0 and (c.level in ('A2','B1','B2') or s.card_id is not null))
    )
),
due_candidates as (
  select id, payload from scoped where due < p_due_before
),
fresh_base as (
  select *, row_number() over(partition by kind order by freq desc, id) round_no
  from scoped s
  where stability is null
    and (
      kind <> 'vocab-produce'
      or exists (
        select 1 from public.card_states prereq
        where prereq.owner_id=auth.uid()
          and prereq.card_id=left(s.id,length(s.id)-1)||'r'
      )
    )
),
fresh_candidates as (
  select id, payload, round_no,
         case kind
           when 'vocab-recall' then 1 when 'vocab-produce' then 2
           when 'connector' then 3 when 'pick' then 4 when 'rw' then 5 when 'nom' then 6 else 7 end kind_no
  from fresh_base
),
sizes as (
  select
    greatest(1,least(coalesce(p_limit,20),200)) n,
    (select count(*)::int from due_candidates) due_n,
    (select count(*)::int from fresh_candidates) fresh_n,
    -- 額度用 n 當「不設上限」：一批最多也只出 n 張，不必真的算到無限大。
    case
      when (select daily_new_limit from settings) is null then greatest(1,least(coalesce(p_limit,20),200))
      else greatest(0,(select daily_new_limit from settings)-(select n from new_today))
    end budget
),
plan as (
  -- reserve：先替新卡留的位置；due_take：到期卡拿剩下的；fresh_take：到期卡不夠時新卡補滿。
  -- 例：到期 277、新卡充足、不設上限、n=20 → 到期 15、新卡 5。
  --     到期 3 → 到期 3、新卡 17。額度用完 → 到期 20、新卡 0。
  select n, due_take,
         least(fresh_n, budget, n-due_take) fresh_take
  from (
    select n, fresh_n, budget,
           least(due_n, n-least(fresh_n, budget, ceil(n/4.0)::int)) due_take
    from sizes
  ) x
),
due_pick as (
  select id, payload, row_number() over(order by random()) rn
  from due_candidates
  where not p_weak
),
fresh_pick as (
  select id, payload, row_number() over(order by round_no, kind_no, id) rn
  from fresh_candidates
  where not p_weak
),
weak_candidates as (
  select s.id, s.payload, max(r.at) last_wrong
  from scoped s
  join public.review_events r on r.owner_id=auth.uid() and r.card_id=s.id and r.event_type='review'
  where p_weak and r.correct is false
  group by s.id, s.payload
),
weak_pick as (
  select id, payload, row_number() over(order by last_wrong desc nulls last, id) rn
  from weak_candidates
),
picked as materialized (
  -- 一般模式：抽中的到期卡與新卡合在一起，再用 random() 整批打散。
  select d.id, d.payload, random() sort_key
  from due_pick d cross join plan p
  where d.rn <= p.due_take
  union all
  select f.id, f.payload, random() sort_key
  from fresh_pick f cross join plan p
  where f.rn <= p.fresh_take
  union all
  -- 弱點模式：保留原本的排序。
  select w.id, w.payload, w.rn::double precision sort_key
  from weak_pick w cross join plan p
  where w.rn <= p.n
)
select jsonb_build_object(
  'cards', coalesce((select jsonb_agg(payload order by sort_key, id) from picked), '[]'::jsonb),
  'remaining', jsonb_build_object(
    'due', (select due_n from sizes),
    'new', (select fresh_n from sizes)
  ),
  'newToday', (select n from new_today),
  'newLimit', (select daily_new_limit from settings)
);
$$;

revoke all on function public.cadence_queue(integer,text[],text[],timestamptz,date,boolean) from public;
grant execute on function public.cadence_queue(integer,text[],text[],timestamptz,date,boolean) to authenticated;
