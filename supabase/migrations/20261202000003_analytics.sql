-- =====================================================================
-- SDR Lead Tracker — 003 analytics layer (read-only views + forecast)
-- The frontend reads these directly: supabase.from('v_sdr_stats').select()
--
-- Key definitions
--   in_hand        = leads assigned to an SDR that they haven't used yet
--                    (total assigned - total used)
--   daily burn     = an SDR's average leads used per logged working day over the
--                    last `usage_lookback_days` working days. Until an SDR has
--                    any usage logged, their daily_target (or default_daily_target)
--                    is used instead -> burn_basis = 'target'
--   runway (days)  = stock / daily burn, counted in working days (Mon-Fri, minus holidays)
-- =====================================================================

-- ---------------------------------------------------------------------
-- Per-SDR stats
-- ---------------------------------------------------------------------
create or replace view v_sdr_stats with (security_invoker = true) as
with p as (
  select app_today()                                        as today,
         date_trunc('week', app_today())::date              as week_start,
         date_trunc('month', app_today())::date             as month_start,
         setting_num('default_daily_target', 100)           as default_target
),
lookback as (
  select day from last_working_days((select today from p),
                                    (setting_num('usage_lookback_days', 10))::int)
),
a as (
  select sdr_id,
         sum(lead_count)                                                         as total_assigned,
         sum(lead_count) filter (where assigned_on = (select today from p))      as assigned_today,
         sum(lead_count) filter (where assigned_on >= (select week_start from p)) as assigned_this_week,
         sum(lead_count) filter (where assigned_on >= (select month_start from p)) as assigned_this_month,
         count(distinct assigned_on)                                             as days_assigned,
         max(assigned_on)                                                        as last_assigned_on
    from assignments group by sdr_id
),
u as (
  select sdr_id,
         sum(leads_used)                                                         as total_used,
         sum(leads_used) filter (where usage_date = (select today from p))       as used_today,
         sum(leads_used) filter (where usage_date >= (select week_start from p)) as used_this_week,
         sum(leads_used) filter (where usage_date >= (select month_start from p)) as used_this_month,
         sum(leads_used) filter (where usage_date in (select day from lookback)) as lookback_used,
         count(*)        filter (where usage_date in (select day from lookback)) as lookback_days_logged,
         sum(dials)                                                              as total_dials,
         sum(connects)                                                           as total_connects,
         sum(meetings_booked)                                                    as total_meetings,
         max(usage_date)                                                         as last_usage_on
    from usage_logs group by sdr_id
),
base as (
  select s.id as sdr_id, s.full_name, s.is_active,
         coalesce(s.daily_target, (select default_target from p))::numeric       as daily_target,
         coalesce(a.total_assigned, 0)       as total_assigned,
         coalesce(u.total_used, 0)           as total_used,
         coalesce(a.assigned_today, 0)       as assigned_today,
         coalesce(u.used_today, 0)           as used_today,
         coalesce(a.assigned_this_week, 0)   as assigned_this_week,
         coalesce(u.used_this_week, 0)       as used_this_week,
         coalesce(a.assigned_this_month, 0)  as assigned_this_month,
         coalesce(u.used_this_month, 0)      as used_this_month,
         coalesce(a.days_assigned, 0)        as days_assigned,
         coalesce(u.lookback_days_logged, 0) as lookback_days_logged,
         case when coalesce(u.lookback_days_logged, 0) > 0
              then round(u.lookback_used::numeric / u.lookback_days_logged, 1) end as avg_daily_used,
         u.total_dials, u.total_connects, u.total_meetings,
         a.last_assigned_on, u.last_usage_on
    from sdrs s
    left join a on a.sdr_id = s.id
    left join u on u.sdr_id = s.id
)
select b.*,
       b.total_assigned - b.total_used                                         as in_hand,
       coalesce(b.avg_daily_used, b.daily_target)                              as daily_burn,
       case when b.avg_daily_used is null then 'target' else 'actual' end      as burn_basis,
       round((b.total_assigned - b.total_used)
             / nullif(coalesce(b.avg_daily_used, b.daily_target), 0), 1)      as days_in_hand,
       round(100.0 * b.total_used / nullif(b.total_assigned, 0), 1)           as utilisation_pct,
       round(100.0 * b.total_assigned
             / nullif(sum(b.total_assigned) over (), 0), 1)                    as share_of_assigned_pct,
       round(100.0 * b.total_connects / nullif(b.total_dials, 0), 1)          as connect_rate_pct,
       case when b.total_used > b.total_assigned then 'usage exceeds assigned — check logs' end as data_warning
  from base b;

-- ---------------------------------------------------------------------
-- Team runway — single row of headline KPIs for the dashboard
-- ---------------------------------------------------------------------
create or replace view v_team_runway with (security_invoker = true) as
with s as (
  select coalesce(sum(greatest(in_hand, 0)), 0)  as in_hand_total,
         coalesce(sum(daily_burn), 0)            as team_daily_burn,
         count(*)                                as active_sdrs,
         coalesce(sum(assigned_today), 0)        as assigned_today,
         coalesce(sum(used_today), 0)            as used_today,
         coalesce(sum(assigned_this_week), 0)    as assigned_this_week,
         coalesce(sum(used_this_week), 0)        as used_this_week
    from v_sdr_stats where is_active
),
pool as (
  select count(*) filter (where status = 'available') as pool_available,
         count(*)                                     as total_leads_uploaded
    from leads
),
calc as (
  select s.*, pool.*,
         app_today()                                         as today,
         setting_num('buffer_days', 5)                       as buffer_days,
         setting_num('critical_days', 2)                     as critical_days,
         round(pool.pool_available / nullif(s.team_daily_burn, 0), 1)                     as pool_runway_days,
         round((pool.pool_available + s.in_hand_total) / nullif(s.team_daily_burn, 0), 1) as total_runway_days
    from s cross join pool
)
select c.*,
       c.pool_available + c.in_hand_total                               as total_stock,
       round(c.team_daily_burn * 5)                                     as weekly_requirement,
       greatest(0, round(c.team_daily_burn * 5) - c.pool_available - c.in_hand_total)
                                                                         as shortfall_next_5_days,
       greatest(0, round(c.team_daily_burn * c.buffer_days) - c.pool_available - c.in_hand_total)
                                                                         as leads_needed_for_buffer,
       case when c.total_runway_days is null then null
            else add_working_days(c.today, floor(c.total_runway_days)::int) end
                                                                         as projected_run_out_date,
       case when c.total_runway_days is null           then 'no data'
            when c.total_runway_days < c.critical_days then 'critical'
            when c.total_runway_days < c.buffer_days   then 'low'
            else 'healthy' end                                          as stock_status
  from calc c;

-- ---------------------------------------------------------------------
-- Runway forecast — day-by-day projection of stock for the next N working days
-- "How many leads do we have that will run for 1 day, 2 days, 3 days..."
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
  v_stock numeric; v_burn numeric; d date; i integer := 1; v_short numeric := 0; v_use numeric;
begin
  select total_stock, team_daily_burn into v_stock, v_burn from v_team_runway;
  v_stock := coalesce(v_stock, 0); v_burn := coalesce(v_burn, 0);
  d := add_working_days(app_today(), 0);
  while i <= greatest(p_days, 1) loop
    day_number := i; forecast_date := d; opening_stock := v_stock; projected_use := v_burn;
    v_use := least(v_stock, v_burn);
    v_short := v_short + (v_burn - v_use);
    v_stock := v_stock - v_use;
    closing_stock := v_stock;
    covered_pct := case when v_burn = 0 then 100 else round(100 * v_use / v_burn, 0) end;
    leads_to_source := round(v_short);
    return next;
    i := i + 1; d := add_working_days(d + 1, 0);
  end loop;
end $$;

-- ---------------------------------------------------------------------
-- Daily activity — one row per SDR per day with assignments or usage
-- ---------------------------------------------------------------------
create or replace view v_daily_activity with (security_invoker = true) as
with a as (select sdr_id, assigned_on as day, sum(lead_count) as assigned
             from assignments group by 1, 2),
     u as (select sdr_id, usage_date as day, leads_used as used, dials, connects, meetings_booked
             from usage_logs)
select coalesce(a.day, u.day)           as day,
       s.id                             as sdr_id,
       s.full_name,
       coalesce(a.assigned, 0)          as assigned,
       coalesce(u.used, 0)              as used,
       u.dials, u.connects, u.meetings_booked,
       sum(coalesce(a.assigned, 0) - coalesce(u.used, 0))
         over (partition by s.id order by coalesce(a.day, u.day)) as in_hand_end_of_day
  from a full outer join u on u.sdr_id = a.sdr_id and u.day = a.day
  join sdrs s on s.id = coalesce(a.sdr_id, u.sdr_id);

-- Team totals per day
create or replace view v_daily_team with (security_invoker = true) as
select day,
       sum(assigned)                        as assigned,
       sum(used)                            as used,
       count(*) filter (where assigned > 0) as sdrs_assigned,
       count(*) filter (where used > 0)     as sdrs_logged
  from v_daily_activity group by day;

-- ---------------------------------------------------------------------
-- Weekly summary per SDR (weeks start Monday)
-- ---------------------------------------------------------------------
create or replace view v_weekly_summary with (security_invoker = true) as
select date_trunc('week', day)::date                     as week_start,
       sdr_id, full_name,
       sum(assigned)                                     as assigned,
       sum(used)                                         as used,
       count(*) filter (where used > 0)                  as days_logged,
       round(sum(used)::numeric / nullif(count(*) filter (where used > 0), 0), 1) as avg_used_per_day,
       sum(dials) as dials, sum(connects) as connects, sum(meetings_booked) as meetings_booked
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
select coalesce(b.source, 'unknown') as source,
       coalesce(b.list_name, '—')    as list_name,
       count(*)                      as available
  from leads l join lead_batches b on b.id = l.batch_id
 where l.status = 'available'
 group by 1, 2;

-- ---------------------------------------------------------------------
-- Provider quality — which source gives the most unique, callable leads
-- (Apollo, Clay, Prospeo, Forager, Moltsets, HubSpot)
-- ---------------------------------------------------------------------
create or replace view v_provider_stats with (security_invoker = true) as
with b as (
  select source,
         count(*)            as uploads,
         sum(total_rows)     as rows_uploaded,
         sum(inserted_rows)  as new_leads,
         sum(duplicate_rows) as duplicates,
         sum(invalid_rows)   as invalid,
         max(uploaded_at)    as last_upload_at
    from lead_batches group by source
), l as (
  select b2.source,
         count(*) filter (where l.status = 'available')  as available,
         count(*) filter (where l.status <> 'available') as assigned
    from leads l join lead_batches b2 on b2.id = l.batch_id
   group by b2.source
)
select p.name as provider, p.kind,
       coalesce(b.uploads, 0)       as uploads,
       coalesce(b.rows_uploaded, 0) as rows_uploaded,
       coalesce(b.new_leads, 0)     as new_leads,
       coalesce(b.duplicates, 0)    as duplicates,
       coalesce(b.invalid, 0)       as invalid,
       round(100.0 * b.new_leads  / nullif(b.rows_uploaded, 0), 1) as unique_callable_pct,
       round(100.0 * b.duplicates / nullif(b.rows_uploaded, 0), 1) as duplicate_pct,
       round(100.0 * b.invalid    / nullif(b.rows_uploaded, 0), 1) as no_phone_or_invalid_pct,
       coalesce(l.available, 0)     as available,
       coalesce(l.assigned, 0)      as assigned,
       b.last_upload_at
  from data_providers p
  left join b on b.source = p.name
  left join l on l.source = p.name;
