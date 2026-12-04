-- =====================================================================
-- SDR Lead Tracker — 003 analytics (read-only views + forecast), v4
-- Read with supabase.from('<view>').select()
--
-- Definitions
--   leads used (a day)  = TAM leads whose FIRST counted enrollment is on that
--                         day (US Eastern). Credited to that enrollment's SDR.
--   enrollments (a day) = all counted enrollments that day, re-enrollments and
--                         outside-TAM included (an SDR's load).
--   counted enrollment  = not deleted in the platform (setting
--                         reverse_deleted_enrollments; when off, all count).
--   SDR daily rate      = leads used over the last 15 completed working days,
--                         divided by the working days in that window since the
--                         SDR's first activity. Days with nothing count as 0.
--   team rate           = sum of active SDRs' daily rates
--   consume ratio       = SDR's share of the team's enrollments (15 days), and
--                         their rate vs the team average per SDR
--   runway              = remaining TAM / team rate, in working days
--   target stock        = team rate x target_days (10); Low < 7, Critical < 3
-- =====================================================================

create or replace function counts_enrollment(p_is_deleted boolean)
returns boolean language sql stable as $$
  select not p_is_deleted or not setting_bool('reverse_deleted_enrollments', true)
$$;

-- Completed working days used for rates (most recent first)
create or replace function rate_window()
returns table (day date) language sql stable as $$
  select day from last_working_days(app_today() - 1, (setting_num('lookback_days', 15))::int)
$$;

-- ---------------------------------------------------------------------
-- Consumed leads, one row per TAM lead that has been used
-- ---------------------------------------------------------------------
create or replace view v_consumed_leads with (security_invoker = true) as
select l.id as lead_id, l.batch_id, l.first_enrolled_on as day, e.sdr_id, e.id as enrollment_id
  from leads l join enrollments e on e.id = l.first_enrollment_id
 where l.status = 'enrolled';

-- ---------------------------------------------------------------------
-- Daily usage per SDR — one row per SDR per working day from their first
-- activity to today (plus any weekend/holiday day that had activity)
-- ---------------------------------------------------------------------
create or replace view v_usage_daily_sdr with (security_invoker = true) as
with used as (
  select sdr_id, day, count(*) as n from v_consumed_leads where sdr_id is not null group by 1, 2
), enr as (
  select sdr_id, enrolled_on as day, count(*) as n, count(*) filter (where lead_id is null) as outside
    from enrollments where sdr_id is not null and counts_enrollment(is_deleted) group by 1, 2
), starts as (
  select sdr_id, min(day) as start from (select sdr_id, day from used union all select sdr_id, day from enr) x group by 1
), days as (
  select st.sdr_id, g::date as day
    from starts st, generate_series(st.start, greatest(st.start, app_today()), interval '1 day') g
)
select d.day, s.id as sdr_id, s.full_name, s.is_active, is_working_day(d.day) as is_working_day,
       coalesce(u.n, 0) as leads_used, coalesce(en.n, 0) as enrollments, coalesce(en.outside, 0) as outside_tam
  from days d
  join sdrs s on s.id = d.sdr_id
  left join used u on u.sdr_id = d.sdr_id and u.day = d.day
  left join enr en on en.sdr_id = d.sdr_id and en.day = d.day
 where is_working_day(d.day) or coalesce(u.n, 0) + coalesce(en.n, 0) > 0;

-- ---------------------------------------------------------------------
-- Daily usage for the team (all consumption, including unmapped users)
-- ---------------------------------------------------------------------
create or replace view v_usage_daily_team with (security_invoker = true) as
with used as (
  select day, count(*) as n, count(*) filter (where sdr_id is null) as unmapped from v_consumed_leads group by 1
), enr as (
  select enrolled_on as day, count(*) as n, count(*) filter (where lead_id is null) as outside,
         count(*) filter (where sdr_id is null) as unmapped
    from enrollments where counts_enrollment(is_deleted) group by 1
), b as (
  select least((select min(day) from used), (select min(day) from enr)) as start
), days as (
  select g::date as day from b, generate_series(b.start, greatest(b.start, app_today()), interval '1 day') g
   where b.start is not null
)
select d.day, is_working_day(d.day) as is_working_day,
       coalesce(u.n, 0) as leads_used, coalesce(en.n, 0) as enrollments,
       coalesce(en.outside, 0) as outside_tam, coalesce(u.unmapped, 0) as leads_used_unmapped,
       coalesce(en.unmapped, 0) as enrollments_unmapped,
       (select count(*) from v_usage_daily_sdr x where x.day = d.day and x.leads_used > 0) as sdrs_active
  from days d
  left join used u on u.day = d.day
  left join enr en on en.day = d.day
 where is_working_day(d.day) or coalesce(u.n, 0) + coalesce(en.n, 0) > 0;

-- ---------------------------------------------------------------------
-- Usage analytics per working day, for each SDR and the team (sdr_id null)
--   vs previous working day, 7- and 15-working-day trailing averages,
--   same weekday last week, % vs 15-day average, and a flag:
--   'high' / 'low' (flag_threshold_pct vs 15-day average), 'zero'.
--   Flags need 5+ prior working days and are not set for today (incomplete).
-- ---------------------------------------------------------------------
create or replace view v_usage_analytics with (security_invoker = true) as
with rows_ as (
  select day, sdr_id, full_name, leads_used, enrollments from v_usage_daily_sdr where is_working_day
  union all
  select day, null::uuid, 'Team', leads_used, enrollments from v_usage_daily_team where is_working_day
), w as (
  select r.*,
         lag(leads_used) over p                                              as prev_day_used,
         avg(leads_used) over (p rows between 7 preceding and 1 preceding)   as avg_7,
         avg(leads_used) over (p rows between 15 preceding and 1 preceding)  as avg_15,
         count(*)        over (p rows between 15 preceding and 1 preceding)  as prior_days
    from rows_ r
  window p as (partition by sdr_id order by day)
)
select w.day, w.sdr_id, w.full_name, w.leads_used, w.enrollments,
       w.prev_day_used,
       w.leads_used - w.prev_day_used                                        as change_vs_prev,
       round(w.avg_7, 1)                                                     as avg_7,
       round(w.avg_15, 1)                                                    as avg_15,
       lw.leads_used                                                         as same_weekday_last_week,
       round(100.0 * (w.leads_used - w.avg_15) / nullif(w.avg_15, 0), 1)     as pct_vs_avg_15,
       case when w.day >= app_today() or w.prior_days < 5 then null
            when w.leads_used = 0 and coalesce(w.avg_15, 0) > 0 then 'zero'
            when w.avg_15 > 0 and w.leads_used >= w.avg_15 * (1 + setting_num('flag_threshold_pct', 30) / 100) then 'high'
            when w.avg_15 > 0 and w.leads_used <= w.avg_15 * (1 - setting_num('flag_threshold_pct', 30) / 100) then 'low'
       end                                                                   as flag
  from w
  left join rows_ lw on lw.day = w.day - 7 and lw.sdr_id is not distinct from w.sdr_id;

-- ---------------------------------------------------------------------
-- Per-SDR stats (SDR table, SDR view)
-- ---------------------------------------------------------------------
create or replace view v_sdr_stats with (security_invoker = true) as
with p as (
  select app_today() as today,
         date_trunc('week', app_today())::date  as week_start,
         date_trunc('month', app_today())::date as month_start,
         (select min(day) from rate_window())   as win_start,
         (select max(day) from rate_window())   as win_end,
         (select max(day) from last_working_days(app_today() - 1, 1)) as last_day
), last7 as (select day from last_working_days(app_today() - 1, 7)),
d as (
  select u.sdr_id,
         min(u.day) filter (where u.leads_used + u.enrollments > 0)                     as first_activity_on,
         max(u.day) filter (where u.leads_used + u.enrollments > 0)                     as last_activity_on,
         sum(u.leads_used)                                                              as total_used,
         sum(u.enrollments)                                                             as total_enrollments,
         sum(u.leads_used)  filter (where u.day = p.today)                              as used_today,
         sum(u.enrollments) filter (where u.day = p.today)                              as enrollments_today,
         sum(u.leads_used)  filter (where u.day = p.last_day)                           as used_last_day,
         sum(u.leads_used)  filter (where u.day >= p.week_start)                        as used_wtd,
         sum(u.leads_used)  filter (where u.day >= p.month_start)                       as used_mtd,
         sum(u.leads_used)  filter (where u.day between p.win_start and p.win_end)      as used_15d,
         sum(u.enrollments) filter (where u.day between p.win_start and p.win_end)      as enrollments_15d,
         sum(u.outside_tam) filter (where u.day between p.win_start and p.win_end)      as outside_tam_15d,
         sum(u.leads_used)  filter (where u.day in (select day from last7))             as used_7d
    from v_usage_daily_sdr u, p group by u.sdr_id
), base as (
  select s.id as sdr_id, s.full_name, s.is_active,
         (select count(*) from sdr_platform_users m where m.sdr_id = s.id)              as platform_users,
         d.first_activity_on, d.last_activity_on,
         coalesce(d.total_used, 0) as total_used, coalesce(d.total_enrollments, 0) as total_enrollments,
         coalesce(d.used_today, 0) as used_today, coalesce(d.enrollments_today, 0) as enrollments_today,
         coalesce(d.used_last_day, 0) as used_last_day,
         coalesce(d.used_wtd, 0) as used_wtd, coalesce(d.used_mtd, 0) as used_mtd,
         coalesce(d.used_15d, 0) as used_15d, coalesce(d.enrollments_15d, 0) as enrollments_15d,
         coalesce(d.outside_tam_15d, 0) as outside_tam_15d,
         (select count(*) from rate_window() w where d.first_activity_on is not null and w.day >= d.first_activity_on) as rate_days,
         (select count(*) from last7 w where d.first_activity_on is not null and w.day >= d.first_activity_on)       as days_7,
         coalesce(d.used_7d, 0) as used_7d,
         (select count(*) from enrollments e where e.sdr_id = s.id and counts_enrollment(e.is_deleted)
             and e.lead_id is not null and not e.is_first_for_lead)                     as reenrollments
    from sdrs s left join d on d.sdr_id = s.id
), r as (
  select b.*,
         round(b.used_15d::numeric / nullif(b.rate_days, 0), 1) as daily_rate,
         round(b.used_7d::numeric  / nullif(b.days_7, 0), 1)    as avg_7
    from base b
), team as (
  select sum(daily_rate) filter (where is_active)                          as team_rate,
         count(*) filter (where is_active and daily_rate is not null)      as sdrs_with_rate,
         sum(enrollments_15d) filter (where is_active)                     as team_enrollments_15d,
         sum(used_today) filter (where is_active)                          as team_used_today
    from r
)
select r.*,
       round(100.0 * r.enrollments_15d / nullif(t.team_enrollments_15d, 0), 1)              as consume_ratio_pct,
       round(100.0 * r.daily_rate / nullif(t.team_rate / nullif(t.sdrs_with_rate, 0), 0), 1) as rate_vs_team_avg_pct,
       round(100.0 * r.used_today / nullif(t.team_used_today, 0), 1)                         as share_of_today_pct,
       case when r.daily_rate is null or r.avg_7 is null then null
            when r.avg_7 > r.daily_rate * 1.1 then 'up'
            when r.avg_7 < r.daily_rate * 0.9 then 'down'
            else 'flat' end                                                                  as trend,
       (select a.flag from v_usage_analytics a
         where a.sdr_id = r.sdr_id and a.day < app_today() order by a.day desc limit 1)      as last_day_flag
  from r cross join team t;

-- ---------------------------------------------------------------------
-- Team KPIs (dashboard KPI row + TAM & runway screen) — one row
-- ---------------------------------------------------------------------
create or replace view v_team_runway with (security_invoker = true) as
with p as (
  select app_today() as today,
         date_trunc('week', app_today())::date  as week_start,
         date_trunc('month', app_today())::date as month_start,
         (select max(day) from last_working_days(app_today() - 1, 1)) as last_day,
         (select min(day) from rate_window()) as win_start
), s as (
  select coalesce(sum(daily_rate) filter (where is_active), 0)                as team_daily_rate,
         count(*) filter (where is_active)                                     as active_sdrs,
         count(*) filter (where is_active and daily_rate is not null)          as sdrs_with_rate
    from v_sdr_stats
), t as (
  select coalesce(sum(leads_used) filter (where day = p.today), 0)            as used_today,
         coalesce(sum(enrollments) filter (where day = p.today), 0)           as enrollments_today,
         coalesce(sum(leads_used) filter (where day = p.last_day), 0)         as used_last_day,
         coalesce(sum(leads_used) filter (where day >= p.week_start), 0)      as used_wtd,
         coalesce(sum(leads_used) filter (where day >= p.month_start), 0)     as used_mtd,
         coalesce(sum(outside_tam) filter (where day >= p.win_start), 0)      as outside_tam_15d,
         coalesce(sum(enrollments_unmapped) filter (where day >= p.win_start), 0) as unmapped_enrollments_15d
    from v_usage_daily_team, p
), tam as (
  select count(*) as total_tam, count(*) filter (where status = 'not_enrolled') as remaining_tam from leads
), sync as (
  select (select started_at from sync_runs order by started_at desc limit 1)                   as last_sync_at,
         (select status from sync_runs order by started_at desc limit 1)                       as last_sync_status,
         (select finished_at from sync_runs where status = 'success' order by started_at desc limit 1) as last_success_at
), c as (
  select p.today, s.*, t.*, tam.*, sync.*,
         round(100.0 * (tam.total_tam - tam.remaining_tam) / nullif(tam.total_tam, 0), 1) as pct_tam_used,
         working_days_between(p.week_start, p.today)  as working_days_wtd,
         working_days_between(p.month_start, p.today) as working_days_mtd,
         setting_num('target_days', 10)               as target_days,
         setting_num('low_days', 7)                   as low_days,
         setting_num('critical_days', 3)              as critical_days,
         (select count(*) from sdr_platform_users where sdr_id is null) as unmapped_users,
         round(tam.remaining_tam / nullif(s.team_daily_rate, 0), 1)     as runway_days
    from p, s, t, tam, sync
)
select c.*,
       c.used_today - c.used_last_day                                          as change_vs_last_day,
       round(100.0 * c.used_today / nullif(c.team_daily_rate, 0), 1)          as today_vs_rate_pct,
       round(c.team_daily_rate * c.working_days_wtd)                            as expected_wtd,
       c.used_wtd - round(c.team_daily_rate * c.working_days_wtd)               as pace_wtd,
       round(c.team_daily_rate * c.working_days_mtd)                            as expected_mtd,
       c.used_mtd - round(c.team_daily_rate * c.working_days_mtd)               as pace_mtd,
       round(c.team_daily_rate * 5)                                             as weekly_requirement,
       round(c.team_daily_rate * c.target_days)                                 as target_stock,
       greatest(0, round(c.team_daily_rate * c.target_days) - c.remaining_tam) as leads_to_add,
       case when c.runway_days is null then null
            else add_working_days(c.today, floor(c.runway_days)::int) end      as projected_run_out_date,
       case when c.runway_days is null           then 'no data'
            when c.runway_days < c.critical_days then 'critical'
            when c.runway_days < c.low_days      then 'low'
            when c.runway_days < c.target_days   then 'healthy'
            else 'at target' end                                               as stock_status
  from c;

-- ---------------------------------------------------------------------
-- TAM burn by day / week / month (vs previous period, cumulative % used)
-- ---------------------------------------------------------------------
create or replace view v_tam_burn_daily with (security_invoker = true) as
select day, is_working_day, leads_used, enrollments,
       lag(leads_used) over (order by day)                                    as prev_period_used,
       leads_used - lag(leads_used) over (order by day)                       as change,
       sum(leads_used) over (order by day)                                    as cumulative_used,
       round(100.0 * sum(leads_used) over (order by day) / nullif((select count(*) from leads), 0), 1) as pct_tam_used
  from v_usage_daily_team;

create or replace view v_tam_burn_weekly with (security_invoker = true) as
with w as (
  select date_trunc('week', day)::date as week_start, sum(leads_used) as leads_used,
         sum(enrollments) as enrollments, count(*) filter (where is_working_day) as working_days
    from v_usage_daily_team group by 1
)
select w.*,
       (w.week_start = date_trunc('week', app_today())::date)                 as in_progress,
       round(w.leads_used::numeric / nullif(w.working_days, 0), 1)             as avg_per_working_day,
       lag(w.leads_used) over (order by week_start)                            as prev_period_used,
       round(100.0 * (w.leads_used - lag(w.leads_used) over (order by week_start))
             / nullif(lag(w.leads_used) over (order by week_start), 0), 1)    as change_pct,
       sum(w.leads_used) over (order by week_start)                            as cumulative_used,
       round(100.0 * sum(w.leads_used) over (order by week_start) / nullif((select count(*) from leads), 0), 1) as pct_tam_used
  from w;

create or replace view v_tam_burn_monthly with (security_invoker = true) as
with m as (
  select date_trunc('month', day)::date as month_start, sum(leads_used) as leads_used,
         sum(enrollments) as enrollments, count(*) filter (where is_working_day) as working_days
    from v_usage_daily_team group by 1
)
select m.*,
       (m.month_start = date_trunc('month', app_today())::date)               as in_progress,
       round(m.leads_used::numeric / nullif(m.working_days, 0), 1)             as avg_per_working_day,
       lag(m.leads_used) over (order by month_start)                           as prev_period_used,
       round(100.0 * (m.leads_used - lag(m.leads_used) over (order by month_start))
             / nullif(lag(m.leads_used) over (order by month_start), 0), 1)   as change_pct,
       sum(m.leads_used) over (order by month_start)                           as cumulative_used,
       round(100.0 * sum(m.leads_used) over (order by month_start) / nullif((select count(*) from leads), 0), 1) as pct_tam_used
  from m;

-- ---------------------------------------------------------------------
-- Lead lists — size, used, remaining, and burn per list
-- ---------------------------------------------------------------------
create or replace view v_burn_by_list with (security_invoker = true) as
with p as (
  select app_today() as today, date_trunc('week', app_today())::date as week_start,
         date_trunc('month', app_today())::date as month_start, (select min(day) from rate_window()) as win_start,
         (select max(day) from rate_window()) as win_end
)
select b.id as batch_id, b.file_name, b.list_name, b.uploaded_at, b.uploaded_by,
       b.total_rows, b.inserted_rows, b.duplicate_rows, b.invalid_rows,
       count(l.id)                                                     as tam_leads,
       count(l.id) filter (where l.status = 'enrolled')                as used,
       count(l.id) filter (where l.status = 'not_enrolled')            as remaining,
       round(100.0 * count(l.id) filter (where l.status = 'enrolled') / nullif(count(l.id), 0), 1) as pct_used,
       count(l.id) filter (where l.first_enrolled_on = p.today)        as used_today,
       count(l.id) filter (where l.first_enrolled_on >= p.week_start)  as used_wtd,
       count(l.id) filter (where l.first_enrolled_on >= p.month_start) as used_mtd,
       round(count(l.id) filter (where l.first_enrolled_on between p.win_start and p.win_end)::numeric
             / nullif(working_days_between(p.win_start, p.win_end), 0), 1) as avg_daily_used_15d
  from lead_batches b cross join p
  left join leads l on l.batch_id = b.id
 group by b.id, p.today, p.week_start, p.month_start, p.win_start, p.win_end;

-- ---------------------------------------------------------------------
-- Day detail — the enrollments behind any day
-- ---------------------------------------------------------------------
create or replace view v_day_detail with (security_invoker = true) as
select e.enrolled_on as day, e.enrolled_at, e.platform, e.platform_enrollment_id,
       coalesce(s.full_name, 'Unmapped') as sdr, e.platform_user_id,
       e.contact_name, e.email, e.sequence_name, e.status,
       b.list_name, b.file_name,
       e.is_first_for_lead            as counted_as_lead_used,
       (e.lead_id is null)            as outside_tam,
       e.is_deleted, e.matched_by
  from enrollments e
  left join sdrs s on s.id = e.sdr_id
  left join leads l on l.id = e.lead_id
  left join lead_batches b on b.id = l.batch_id;

-- ---------------------------------------------------------------------
-- Sync status and platform-user mapping
-- ---------------------------------------------------------------------
create or replace view v_sync_status with (security_invoker = true) as
select id, platform, source, started_at, finished_at, status, rows_read, rows_new, rows_updated,
       rows_rejected, rows_deleted, matched, outside_tam, unmapped, error,
       round(extract(epoch from (finished_at - started_at))::numeric, 1) as seconds
  from sync_runs order by started_at desc;

create or replace view v_platform_users with (security_invoker = true) as
select u.platform, u.platform_user_id, u.display_name, u.email, u.sdr_id, s.full_name as sdr,
       u.first_seen_at, u.last_seen_at,
       (select count(*) from enrollments e where e.platform = u.platform and e.platform_user_id = u.platform_user_id) as enrollments
  from sdr_platform_users u left join sdrs s on s.id = u.sdr_id;

-- ---------------------------------------------------------------------
-- runway_forecast: day-by-day projection of remaining TAM (next N working days)
-- Today only counts what is still expected (today's enrollments already left the TAM).
-- ---------------------------------------------------------------------
create or replace function runway_forecast(p_days integer default 10)
returns table (
  day_number      integer,
  forecast_date   date,
  opening_tam     numeric,
  expected_use    numeric,
  closing_tam     numeric,
  covered_pct     numeric,
  leads_to_source numeric
) language plpgsql stable as $$
declare
  v_stock numeric; v_rate numeric; v_today numeric; v_need numeric;
  d date; i integer := 1; v_short numeric := 0; v_use numeric;
begin
  select remaining_tam, team_daily_rate, used_today into v_stock, v_rate, v_today from v_team_runway;
  v_stock := coalesce(v_stock, 0); v_rate := coalesce(v_rate, 0);
  d := add_working_days(app_today(), 0);
  while i <= greatest(p_days, 1) loop
    v_need := case when d = app_today() then greatest(v_rate - coalesce(v_today, 0), 0) else v_rate end;
    day_number := i; forecast_date := d; opening_tam := v_stock; expected_use := v_need;
    v_use := least(v_stock, v_need);
    v_short := v_short + (v_need - v_use);
    v_stock := v_stock - v_use;
    closing_tam := v_stock;
    covered_pct := case when v_need = 0 then 100 else round(100 * v_use / v_need, 0) end;
    leads_to_source := round(v_short);
    return next;
    i := i + 1; d := add_working_days(d + 1, 0);
  end loop;
end $$;
