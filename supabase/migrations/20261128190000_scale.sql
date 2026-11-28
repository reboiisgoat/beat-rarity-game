-- Beat Rarity · scale: keep the cost per player flat however many people play.
--  1. Running tallies for the daily crowd. day_pool used to re-count every run of the day on every call
--     (and send every player's score); now each run adds itself to small tally tables as it's saved,
--     and day_pool just reads them. Same numbers — scores are stored to 0.1, so a count per score is exact.
--  2. Usage events become daily totals (+ one row per player per day). Only rare events keep a raw row.
-- Safe to run more than once. Takes effect immediately; no Edge Function redeploy needed.

-- ---------- 1. crowd tallies ----------
create table if not exists public.pool_counts  (day int not null, game text not null, token text not null, c int not null default 0, primary key (day, game, token));
create table if not exists public.pool_weights (day int not null, game text not null, w numeric(7,1) not null, c int not null default 0, primary key (day, game, w));
create table if not exists public.pool_runs    (day int not null, game text not null, n int not null default 0, primary key (day, game));
alter table public.pool_counts enable row level security;
alter table public.pool_weights enable row level security;
alter table public.pool_runs enable row level security;
revoke all on public.pool_counts, public.pool_weights, public.pool_runs from anon, authenticated;
grant all on public.pool_counts, public.pool_weights, public.pool_runs to service_role;

-- add (sign = 1) or remove (sign = -1) one run from the tallies
create or replace function public.br_tally(p_day int, p_game text, p_beat jsonb, p_total numeric, sign int)
returns void language plpgsql security definer set search_path = public as $$
begin
  insert into pool_runs (day, game, n) values (p_day, p_game, sign)
    on conflict (day, game) do update set n = pool_runs.n + sign;
  insert into pool_weights (day, game, w, c) values (p_day, p_game, p_total, sign)
    on conflict (day, game, w) do update set c = pool_weights.c + sign;
  insert into pool_counts (day, game, token, c)
    select p_day, p_game, l.lane || ':' || (n->>'step') || ':' || (n->>'row'), count(*) * sign
    from jsonb_each(p_beat) as l(lane, notes), jsonb_array_elements(l.notes) as n
    where jsonb_typeof(l.notes) = 'array'
    group by 3
    on conflict (day, game, token) do update set c = pool_counts.c + excluded.c;
end $$;
revoke all on function public.br_tally(int, text, jsonb, numeric, int) from public, anon, authenticated;

create or replace function public.br_runs_tally() returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then perform br_tally(new.day, new.game, new.beat, new.total, 1); return new; end if;
  perform br_tally(old.day, old.game, old.beat, old.total, -1); return old;     -- deleted account: its runs leave the crowd
end $$;
revoke all on function public.br_runs_tally() from public, anon, authenticated;
drop trigger if exists runs_tally on public.runs;
create trigger runs_tally after insert or delete on public.runs for each row execute function public.br_runs_tally();

-- rebuild the tallies from the runs already saved (only when they're empty, so re-running is safe)
do $$ begin
  if not exists (select 1 from public.pool_runs) then                -- set-based, so it's quick however many runs exist
    insert into public.pool_runs (day, game, n) select day, game, count(*) from public.runs group by 1, 2;
    insert into public.pool_weights (day, game, w, c) select day, game, total, count(*) from public.runs group by 1, 2, 3;
    insert into public.pool_counts (day, game, token, c)
      select r.day, r.game, l.lane || ':' || (n->>'step') || ':' || (n->>'row'), count(*)
      from public.runs r, jsonb_each(r.beat) as l(lane, notes), jsonb_array_elements(l.notes) as n
      where jsonb_typeof(l.notes) = 'array' group by 1, 2, 3;
  end if;
end $$;

-- same answer as before, read from the tallies: n, counts {token: c}, and wh [[score, how many], ...]
create or replace function public.day_pool(p_day int, p_game text) returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object(
    'n', coalesce((select n from pool_runs where day = p_day and game = p_game), 0),
    'wh', coalesce((select jsonb_agg(jsonb_build_array(w, c) order by w) from pool_weights where day = p_day and game = p_game and c > 0), '[]'::jsonb),
    'counts', coalesce((select jsonb_object_agg(token, c) from pool_counts where day = p_day and game = p_game and c > 0), '{}'::jsonb));
$$;
revoke all on function public.day_pool(int, text) from public;
grant execute on function public.day_pool(int, text) to anon, authenticated, service_role;

-- ---------- 2. usage events as daily totals ----------
create table if not exists public.event_daily (d int not null, e text not null, c bigint not null default 0, primary key (d, e));
create table if not exists public.user_day    (d int not null, user_id uuid not null references auth.users on delete cascade, c int not null default 0, primary key (d, user_id));
alter table public.event_daily enable row level security;
alter table public.user_day enable row level security;
revoke all on public.event_daily, public.user_day from anon, authenticated;
grant all on public.event_daily, public.user_day to service_role;

create or replace function public.br_event_in() returns trigger language plpgsql security definer set search_path = public as $$
declare n int; day int := coalesce(new.d, public.br_today());
begin
  if new.user_id is null then return null; end if;
  insert into user_day (d, user_id, c) values (day, new.user_id, 1)
    on conflict (d, user_id) do update set c = user_day.c + 1 returning c into n;
  if n > 400 then return null; end if;                            -- spam cap: 400 events per player per day
  insert into event_daily (d, e, c) values (day, new.e, 1) on conflict (d, e) do update set c = event_daily.c + 1;
  if new.e in ('club_join', 'checkout_start', 'email_saved', 'sign_in', 'tip', 'milestone') then return new; end if;   -- rare: keep the detail
  return null;                                                    -- common: counted above, no raw row
end $$;
revoke all on function public.br_event_in() from public, anon, authenticated;
drop trigger if exists events_cap on public.events;               -- replaced by the counter above
drop trigger if exists events_in on public.events;
create trigger events_in before insert on public.events for each row execute function public.br_event_in();

-- carry the events already stored into the totals (only when the totals are empty)
do $$ begin
  if not exists (select 1 from public.event_daily) then
    insert into public.event_daily (d, e, c) select coalesce(d, 0), e, count(*) from public.events group by 1, 2;
    insert into public.user_day (d, user_id, c) select coalesce(d, 0), user_id, count(*) from public.events where user_id is not null group by 1, 2
      on conflict do nothing;
  end if;
end $$;

-- ---------- metrics, read from the totals ----------
drop view if exists public.daily_metrics;
create view public.daily_metrics with (security_invoker = true) as
with days as (select g as day, date '2026-11-18' + g - 1 as date from generate_series(1, public.br_today()) g),
ev as (select d, e, c from event_daily)
select d.day, d.date,
  (select count(*) from user_day u where u.d = d.day)                                                          as players_active,
  (select count(*) from profiles p where (p.created_at at time zone 'utc')::date = d.date)                      as new_players,
  (select count(*) from auth.users u where (u.email_confirmed_at at time zone 'utc')::date = d.date)           as emails_saved,
  coalesce((select c from ev where ev.d = d.day and ev.e = 'start'), 0)                                         as starts,
  coalesce((select c from ev where ev.d = d.day and ev.e = 'finish'), 0)                                        as finishes,
  coalesce((select n from pool_runs r where r.day = d.day and r.game = 'day'), 0)                               as scored_runs,
  coalesce((select n from pool_runs r where r.day = d.day and r.game = 'mode'), 0)                              as mode_runs,
  (select count(distinct r.user_id) from runs r where r.day = d.day
     and exists (select 1 from runs q where q.user_id = r.user_id and q.day = d.day + 1))                      as back_next_day,
  (select round(100.0 * count(distinct r.user_id) filter (where exists (select 1 from runs q where q.user_id = r.user_id and q.day = d.day + 1))
          / nullif(count(distinct r.user_id), 0)) from runs r where r.day = d.day)                              as back_next_day_pct,
  coalesce((select sum(c) from ev where ev.d = d.day and ev.e in ('share', 'clip')), 0)                         as shares,
  coalesce((select c from ev where ev.d = d.day and ev.e = 'export'), 0)                                        as exports,
  coalesce((select c from ev where ev.d = d.day and ev.e = 'club_view'), 0)                                     as club_views,
  coalesce((select c from ev where ev.d = d.day and ev.e = 'checkout_start'), 0)                                as checkouts_started,
  coalesce((select c from ev where ev.d = d.day and ev.e = 'club_join'), 0)                                     as new_members,
  (select count(*) from memberships m where m.status in ('active', 'trialing', 'past_due'))                     as members_now
from days d
order by d.day desc;
revoke all on public.daily_metrics from anon, authenticated;
create index if not exists runs_user_day on public.runs (user_id, day);

-- the old raw usage rows aren't needed beyond 30 days (the totals above keep the history)
delete from public.events where created_at < now() - interval '30 days'
  and e not in ('club_join', 'checkout_start', 'email_saved', 'sign_in', 'tip', 'milestone');
