-- =====================================================================
-- SDR Lead Tracker — 003 analytics layer (read-only views + forecast)
-- The frontend reads these directly: supabase.from('v_sdr_stats').select()
--
-- Consumption is measured from ASSIGNMENTS. There is no usage logging: every
-- lead Jay assigns to an SDR (minus any returned to the pool) counts as consumed
-- on the day it was assigned.
--
-- Key definitions
--   net assigned   = leads assigned minus leads returned (undo)
--   daily rate     = an SDR's net leads assigned per working day over the last
--                    `lookback_days` (15) completed working days (today is not
--                    included). Only working days on or after the SDR's first
--                    assignment count, so a new SDR isn't diluted. A day with no
--                    assignment counts as 0. A lead batch meant to last several
--                    days is therefore spread across them.
--   team rate      = the sum of active SDRs' daily rates
--   runway (days)  = leads available in the pool / team rate, in working days
--                    (Mon-Fri, US Eastern, minus holidays)
--   target stock   = team rate x target_days (10)
--   status         = Critical under critical_days (3), Low under low_days (7)
-- =====================================================================

-- Completed working days used for the rate (most recent first)
create or replace function rate_window()
returns table (day date) language sql stable as $$
  select day from last_working_days(app_today() - 1, (setting_num('lookback_days', 15))::int)
$$;

-- ---------------------------------------------------------------------
-- Per-SDR stats
-- ---------------------------------------------------------------------
create or replace view v_sdr_stats with (security_invoker = true) as
with p as (
  select app_today()                            as today,
         date_trunc('week', app_today())::date  as week_start,
         date_trunc('month', app_today())::date as month_start
),
w as (select day from rate_window()),
a as (
  select sdr_id,
         sum(net_count)                                                          as total_assigned,
         sum(returned_count)                                                     as total_returned,
         count(*) filter (where net_count > 0)                                   as assignments,
         sum(net_count) filter (where assigned_on = (select today from p))       as assigned_today,
         sum(net_count) filter (where assigned_on >= (select week_start from p)) as assigned_this_week,
         sum(net_count) filter (where assigned_on >= (select month_start from p)) as assigned_this_month,
         sum(net_count) filter (where assigned_on in (select day from w))        as window_assigned,
         count(distinct assigned_on) filter (where net_count > 0)                as days_assigned,
         min(assigned_on) filter (where net_count > 0)                           as first_assigned_on,
         max(assigned_on) filter (where net_count > 0)                           as last_assigned_on
    from assignments group by sdr_id
),
base as (
  select s.id as sdr_id, s.full_name, s.is_active,
         coalesce(a.total_assigned, 0)      as total_assigned,
         coalesce(a.total_returned, 0)      as total_returned,
         coalesce(a.assignments, 0)         as assignments,
         coalesce(a.assigned_today, 0)      as assigned_today,
         coalesce(a.assigned_this_week, 0)  as assigned_this_week,
         coalesce(a.assigned_this_month, 0) as assigned_this_month,
         coalesce(a.days_assigned, 0)       as days_assigned,
         a.first_assigned_on, a.last_assigned_on,
         coalesce(a.window_assigned, 0)     as window_assigned,
         (select count(*) from w where a.first_assigned_on is not null
                                   and w.day >= a.first_assigned_on)          as window_days
    from sdrs s left join a on a.sdr_id = s.id
)
select b.*,
       round(b.window_assigned::numeric / nullif(b.window_days, 0), 1)      as daily_rate,
       round(b.total_assigned::numeric / nullif(b.days_assigned, 0), 1)     as avg_per_assigned_day,
       round(100.0 * b.total_assigned / nullif(sum(b.total_assigned) over (), 0), 1) as share_of_assigned_pct
  from base b;

-- ---------------------------------------------------------------------
-- Team runway — single row of headline KPIs for the dashboard
-- ---------------------------------------------------------------------
create or replace view v_team_runway with (security_invoker = true) as
with s as (
  select count(*)                                       as active_sdrs,
         count(*) filter (where daily_rate is not null)  as sdrs_with_rate,
         coalesce(sum(daily_rate), 0)                    as team_daily_rate,
         coalesce(sum(assigned_today), 0)                as assigned_today,
         coalesce(sum(assigned_this_week), 0)            as assigned_this_week,
         coalesce(sum(assigned_this_month), 0)           as assigned_this_month
    from v_sdr_stats where is_active
),
pool as (
  select count(*) filter (where status = 'available') as pool_available,
         count(*)                                     as total_leads_uploaded
    from leads
),
calc as (
  select s.*, pool.*,
         app_today()                        as today,
         setting_num('target_days', 10)     as target_days,
         setting_num('low_days', 7)         as low_days,
         setting_num('critical_days', 3)    as critical_days,
         round(pool.pool_available / nullif(s.team_daily_rate, 0), 1) as runway_days
    from s cross join pool
)
select c.*,
       round(c.team_daily_rate * 5)                                    as weekly_requirement,
       round(c.team_daily_rate * c.target_days)                        as target_stock,
       greatest(0, round(c.team_daily_rate * c.target_days) - c.pool_available) as leads_needed_to_target,
       case when c.runway_days is null then null
            else add_working_days(c.today, floor(c.runway_days)::int) end as projected_run_out_date,
       case when c.runway_days is null          then 'no data'
            when c.runway_days < c.critical_days then 'critical'
            when c.runway_days < c.low_days      then 'low'
            when c.runway_days < c.target_days   then 'healthy'
            else 'at target' end                                        as stock_status
  from calc c;

-- ---------------------------------------------------------------------
-- Runway forecast — day-by-day projection of the pool for the next N working days
-- "How many days will the leads we have last?"
-- Starts with today if today is a working day.
-- ---------------------------------------------------------------------
create or replace function runway_forecast(p_days integer default 10)
returns table (
  day_number      integer,
  forecast_date   date,
  opening_stock   numeric,
  projected_use   numeric,
  closing_stock   numeric,
  covered_pct     numeric,
  leads_to_source numeric   -- cumulative leads still needed to fully cover up to this day
) language plpgsql stable as $$
declare
  v_stock numeric; v_rate numeric; v_today numeric; v_need numeric;
  d date; i integer := 1; v_short numeric := 0; v_use numeric;
begin
  select pool_available, team_daily_rate, assigned_today into v_stock, v_rate, v_today from v_team_runway;
  v_stock := coalesce(v_stock, 0); v_rate := coalesce(v_rate, 0);
  d := add_working_days(app_today(), 0);
  while i <= greatest(p_days, 1) loop
    -- today: only what is still left to assign (today's assignments already left the pool)
    v_need := case when d = app_today() then greatest(v_rate - coalesce(v_today, 0), 0) else v_rate end;
    day_number := i; forecast_date := d; opening_stock := v_stock; projected_use := v_need;
    v_use := least(v_stock, v_need);
    v_short := v_short + (v_need - v_use);
    v_stock := v_stock - v_use;
    closing_stock := v_stock;
    covered_pct := case when v_need = 0 then 100 else round(100 * v_use / v_need, 0) end;
    leads_to_source := round(v_short);
    return next;
    i := i + 1; d := add_working_days(d + 1, 0);
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- Daily activity — one row per SDR per day they were assigned leads
-- ---------------------------------------------------------------------
create or replace view v_daily_activity with (security_invoker = true) as
select a.assigned_on        as day,
       s.id                 as sdr_id,
       s.full_name,
       sum(a.net_count)      as assigned,
       sum(a.returned_count) as returned,
       count(*)              as assignments
  from assignments a join sdrs s on s.id = a.sdr_id
 group by 1, 2, 3;

-- Team totals per day
create or replace view v_daily_team with (security_invoker = true) as
select day,
       sum(assigned)                        as assigned,
       sum(returned)                        as returned,
       count(*) filter (where assigned > 0) as sdrs_assigned
  from v_daily_activity group by day;

-- ---------------------------------------------------------------------
-- Weekly summary per SDR (weeks start Monday)
-- ---------------------------------------------------------------------
create or replace view v_weekly_summary with (security_invoker = true) as
select date_trunc('week', day)::date                     as week_start,
       sdr_id, full_name,
       sum(assigned)                                     as assigned,
       sum(returned)                                     as returned,
       count(*) filter (where assigned > 0)              as days_assigned,
       round(sum(assigned)::numeric / nullif(count(*) filter (where assigned > 0), 0), 1) as avg_per_assigned_day
  from v_daily_activity
 group by 1, 2, 3;

-- ---------------------------------------------------------------------
-- Batches (CSV uploads) — how much of each upload is left
-- ---------------------------------------------------------------------
create or replace view v_batch_stats with (security_invoker = true) as
select b.id as batch_id, b.file_name, b.source, b.list_name, b.uploaded_at, b.uploaded_by,
       b.total_rows, b.inserted_rows, b.duplicate_rows, b.invalid_rows,
       count(l.id) filter (where l.status = 'available')  as available,
       count(l.id) filter (where l.status <> 'available') as assigned,
       round(100.0 * count(l.id) filter (where l.status <> 'available')
             / nullif(count(l.id), 0), 1)                  as pct_consumed
  from lead_batches b
  left join leads l on l.batch_id = b.id
 group by b.id;

-- Available pool broken down by source / list
create or replace view v_pool_by_source with (security_invoker = true) as
select coalesce(b.source, '—')       as source,
       coalesce(b.list_name, '—')    as list_name,
       count(*)                      as available
  from leads l join lead_batches b on b.id = l.batch_id
 where l.status = 'available'
 group by 1, 2;

