-- 側欄和複習頁的計數不需要選題、排序或讀卡片的 payload。
create or replace function public.cadence_queue_status(
  p_kinds text[],
  p_levels text[],
  p_due_before timestamptz,
  p_due_from timestamptz,
  p_today date,
  p_include_budget boolean
) returns jsonb
language sql
stable
security invoker
set search_path = ''
as $$
  select jsonb_build_object('remaining', jsonb_build_object('due', case
    -- 已有排程的 A1 卡照常複習。無篩選時，外鍵已保證每個狀態都指向一張卡。
    when coalesce(cardinality(p_kinds), 0) = 0 and coalesce(cardinality(p_levels), 0) = 0 then (
      select count(*)::int from public.card_states s
      where s.owner_id = (select auth.uid()) and s.due < p_due_before
        and (p_due_from is null or s.due >= p_due_from)
    )
    else (
      select count(*)::int
      from public.card_states s
      join public.cards c on c.owner_id = s.owner_id and c.id = s.card_id
      where s.owner_id = (select auth.uid()) and s.due < p_due_before
        and (p_due_from is null or s.due >= p_due_from)
        and (coalesce(cardinality(p_kinds), 0) = 0 or c.kind = any(p_kinds))
        and (coalesce(cardinality(p_levels), 0) = 0 or c.level = any(p_levels))
    )
  end)) || case when p_include_budget then
    -- 額度跨題型共用。更正是追加事件，不會把同一張卡再算成今天新學。
    jsonb_build_object('newToday', (
      select count(*)::int from (
        select card_id
        from public.review_events
        where owner_id = (select auth.uid()) and event_type = 'review'
          and card_id is not null and study_day <= p_today
        group by card_id
        having min(study_day) = p_today
      ) first_reviews
    )) || coalesce((
      select jsonb_build_object('newLimit', daily_new_limit)
      from public.user_settings where owner_id = (select auth.uid())
    ), '{"newLimit": 15}'::jsonb)
  else '{}'::jsonb end;
$$;

revoke all on function public.cadence_queue_status(text[], text[], timestamptz, timestamptz, date, boolean) from public, anon;
grant execute on function public.cadence_queue_status(text[], text[], timestamptz, timestamptz, date, boolean) to authenticated;
