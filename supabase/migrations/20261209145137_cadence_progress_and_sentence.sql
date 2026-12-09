create or replace function public.cadence_progress(
  p_kinds text[],
  p_levels text[],
  p_today date,
  p_from date,
  p_due_before timestamptz,
  p_upcoming_until timestamptz,
  p_weakest_limit integer
) returns jsonb
language sql
stable
security invoker
set search_path = ''
as $$
with
scoped_states as materialized (
  select s.card_id, c.kind, c.level, s.stability, s.due, s.last_review, s.lapses
  from public.card_states s
  join public.cards c on c.owner_id = s.owner_id and c.id = s.card_id
  where s.owner_id = (select auth.uid())
    and (cardinality(p_kinds) = 0 or c.kind = any(p_kinds))
    and (cardinality(p_levels) = 0 or c.level = any(p_levels))
),
catalog_counts as (
  -- A1 舊卡要算在總數裡。從已有狀態的列補進來，避免整份題庫接上狀態再分組。
  select c.kind, count(*)::int total
  from public.cards c
  where c.owner_id = (select auth.uid())
    and (cardinality(p_kinds) = 0 or c.kind = any(p_kinds))
    and c.level = any(case when cardinality(p_levels) = 0 then array['A2','B1','B2'] else p_levels end)
  group by c.kind
  union all
  select kind, count(*)::int from scoped_states
  where cardinality(p_levels) = 0 and level not in ('A2','B1','B2')
  group by kind
),
state_counts as (
  select kind, count(*)::int seen, count(*) filter (where stability >= 21)::int mature,
    count(*) filter (where due < p_due_before)::int due
  from scoped_states group by kind
),
kind_counts as (
  select c.kind, c.total, coalesce(s.seen, 0) seen, coalesce(s.mature, 0) mature, coalesce(s.due, 0) due
  from (select kind, sum(total)::int total from catalog_counts group by kind) c
  left join state_counts s using (kind)
),
latest_corrections as (
  select distinct on (target_event_id) target_event_id, rating
  from public.review_events
  where owner_id = (select auth.uid()) and event_type = 'rating-correction' and target_event_id is not null
  order by target_event_id, at desc, event_id desc
),
scoped_reviews as materialized (
  select e.event_id, e.card_id, e.at, e.study_day, e.reason,
    case when r.target_event_id is null then e.correct
      else coalesce(coalesce(r.rating, e.rating) > 1, false) end correct
  from public.review_events e
  join public.cards c on c.owner_id = e.owner_id and c.id = e.card_id
  left join latest_corrections r on r.target_event_id = e.event_id
  where e.owner_id = (select auth.uid()) and e.event_type = 'review' and e.card_id <> ''
    and (cardinality(p_kinds) = 0 or c.kind = any(p_kinds))
    and (case when cardinality(p_levels) = 0 then
      c.level in ('A2','B1','B2') or c.id in (select card_id from scoped_states)
      else c.level = any(p_levels) end)
),
-- 與 cadence_dashboard 的連續天數同口徑：跨科、含更正事件，已撤回的打卡不計。
folded_checkins as (
  select distinct on (skill, study_day) skill, study_day, done
  from public.checkin_events
  where owner_id = (select auth.uid()) and study_day <= p_today
  order by skill, study_day, at desc, created_at desc
),
activity_dates as (
  select study_day as day from public.review_events where owner_id = (select auth.uid()) and study_day <= p_today
  union
  select study_day from folded_checkins where done
  union
  select study_day from public.practice_events where owner_id = (select auth.uid()) and study_day <= p_today
),
streak as (
  select count(*)::int value
  from (select day, row_number() over (order by day desc)::int rn from activity_dates) a
  where day = p_today - (rn - 1)
),
totals as (
  select coalesce(sum(total), 0)::int total, coalesce(sum(seen), 0)::int seen,
    coalesce(sum(mature), 0)::int mature, coalesce(sum(due), 0)::int due
  from kind_counts
),
review_counts as (
  select count(*)::int total, count(*) filter (where study_day = p_today)::int today,
    count(*) filter (where study_day = p_today and correct)::int today_correct
  from scoped_reviews
),
daily_counts as (
  select study_day as day, count(*)::int count, count(*) filter (where correct)::int correct
  from scoped_reviews where study_day >= p_from
  group by study_day
),
upcoming_counts as (
  select (due at time zone 'Asia/Taipei')::date as day, count(*)::int count
  -- JS Date.parse 忽略小於一毫秒的部分；保留舊版包含終點毫秒的行為。
  from scoped_states where due < p_upcoming_until + interval '1 millisecond'
  group by (due at time zone 'Asia/Taipei')::date
),
weak_states as (
  -- 舊版先按卡 id 讀入，再用毫秒精度穩定排序。分數與時間相同時仍保留原先的次序。
  select card_id, lapses, date_trunc('milliseconds', last_review) reviewed
  from scoped_states where lapses > 0
  order by lapses desc, reviewed desc, card_id
  limit greatest(1, least(coalesce(p_weakest_limit, 24), 100))
),
weakest as (
  select w.*, c.payload card, r.reason
  from weak_states w
  join public.cards c on c.owner_id = (select auth.uid()) and c.id = w.card_id
  left join lateral (
    select reason from scoped_reviews where card_id = w.card_id order by at desc, event_id desc limit 1
  ) r on true
),
errors as (
  select reason, count(*)::int count from scoped_reviews
  where correct is false and reason <> ''
  group by reason
)
select jsonb_build_object(
  'summary', (select jsonb_build_object(
    'totalCards', t.total, 'seenCards', t.seen, 'matureCards', t.mature, 'dueNow', t.due,
    'newCount', t.total - t.seen, 'newCards', t.total - t.seen,
    'todayReviews', r.today, 'todayCorrect', r.today_correct, 'totalReviews', r.total,
    'streakDays', (select value from streak)
  ) from totals t cross join review_counts r),
  'byKind', coalesce((select jsonb_agg(jsonb_build_object(
    'kind', kind, 'total', total, 'seen', seen, 'mature', mature, 'due', due, 'fresh', total - seen
  ) order by kind collate "C") from kind_counts), '[]'::jsonb),
  'daily', coalesce((select jsonb_agg(to_jsonb(d) order by day) from daily_counts d), '[]'::jsonb),
  'upcoming', jsonb_build_object(
    'backlog', coalesce((select sum(count)::int from upcoming_counts where day <= p_today), 0),
    'days', coalesce((select jsonb_agg(to_jsonb(u) order by day) from upcoming_counts u where day > p_today), '[]'::jsonb)
  ),
  'weakest', coalesce((select jsonb_agg(jsonb_build_object(
    'lapses', lapses, 'lastReason', reason, 'card', card
  ) order by lapses desc, reviewed desc, card_id) from weakest), '[]'::jsonb),
  'errorProfile', coalesce((select jsonb_agg(to_jsonb(e)) from errors e), '[]'::jsonb)
);
$$;

create or replace function public.cadence_sentence_pick(p_index text)
returns jsonb
language sql
stable
security invoker
set search_path = ''
as $$
with candidates as (
  select c.id, c.kind,
    nullif(case when c.kind = 'pick' then c.payload #>> '{front,prompt}' else c.payload->>'answer' end, '') text,
    c.payload #> '{front,src}' src
  from public.cards c
  where c.owner_id = (select auth.uid()) and (
    c.kind = 'pick' or (c.kind = 'rw' and c.id in (
      select card_id from public.card_states where owner_id = (select auth.uid())
    ))
  )
), pool as (
  select * from candidates where text is not null
), chosen_index as (
  -- 先取餘數再轉整數：前端允許負索引及超過 int 上限的整數。
  select total, mod(mod(p_index::numeric, nullif(total, 0)) + total, nullif(total, 0))::int idx
  from (select count(*)::int total from pool) p
)
select jsonb_build_object(
  'total', total,
  'index', idx,
  'sentence', case when idx is not null then (
    select to_jsonb(p) from pool p order by id offset idx limit 1
  ) end
) from chosen_index;
$$;

create or replace function public.cadence_sentence_words(p_words text[])
returns jsonb
language sql
stable
security invoker
set search_path = ''
as $$
  -- 同一原形可以有多個詞性；判定熟悉度取所有認讀卡中最高的那張。
  with headwords as materialized (
    -- 先從索引找出命中的原形，避免為了大小寫比對讀整份題庫的卡片列。
    select distinct headword
    from public.cards
    where owner_id = (select auth.uid()) and lower(headword) = any(p_words)
  )
  select coalesce(jsonb_agg(to_jsonb(w)), '[]'::jsonb)
  from (
    select c.headword, max(s.stability) stability
    from headwords h
    join public.cards c on c.owner_id = (select auth.uid()) and c.headword = h.headword
    left join public.card_states s on s.owner_id = c.owner_id and s.card_id = c.id
    where c.kind = 'vocab-recall'
    group by c.headword
  ) w;
$$;

revoke all on function public.cadence_progress(text[], text[], date, date, timestamptz, timestamptz, integer) from public, anon;
revoke all on function public.cadence_sentence_pick(text) from public, anon;
revoke all on function public.cadence_sentence_words(text[]) from public, anon;
grant execute on function public.cadence_progress(text[], text[], date, date, timestamptz, timestamptz, integer) to authenticated;
grant execute on function public.cadence_sentence_pick(text) to authenticated;
grant execute on function public.cadence_sentence_words(text[]) to authenticated;
