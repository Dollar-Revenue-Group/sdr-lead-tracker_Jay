#!/usr/bin/env bash
# Builds web/demo/demo-data.json: a snapshot of every view the web app reads,
# taken from a throwaway local database seeded with scripts/demo_seed.sql.
# Usage: bash scripts/export_demo.sh   (needs a local Postgres; PGHOST/PGUSER/PGPASSWORD as for tests)
set -euo pipefail
cd "$(dirname "$0")/.."
DB=sdr_lead_tracker_demo
PSQL="psql -X -q -v ON_ERROR_STOP=1 -d $DB"
dropdb --if-exists "$DB"; createdb "$DB"
psql -X -q -d "$DB" -c "do \$\$ begin
  if not exists (select from pg_roles where rolname='anon') then create role anon nologin; end if;
  if not exists (select from pg_roles where rolname='authenticated') then create role authenticated nologin; end if;
end \$\$;"
for f in supabase/migrations/*.sql; do $PSQL -f "$f"; done
$PSQL -f supabase/seed.sql
$PSQL -f scripts/demo_seed.sql >/dev/null

q() { echo "coalesce((select jsonb_agg(t) from ($1) t), '[]'::jsonb)"; }
$PSQL -t -A -o web/demo/demo-data.json -c "select jsonb_build_object(
  'generated_at', now(),
  'v_team_runway',      $(q "select * from v_team_runway"),
  'v_sdr_stats',        $(q "select * from v_sdr_stats order by full_name"),
  'v_usage_daily_team', $(q "select * from v_usage_daily_team order by day"),
  'v_usage_daily_sdr',  $(q "select * from v_usage_daily_sdr order by day, full_name"),
  'v_usage_analytics',  $(q "select * from v_usage_analytics order by day, full_name"),
  'v_tam_burn_daily',   $(q "select * from v_tam_burn_daily order by day"),
  'v_tam_burn_weekly',  $(q "select * from v_tam_burn_weekly order by week_start"),
  'v_tam_burn_monthly', $(q "select * from v_tam_burn_monthly order by month_start"),
  'v_burn_by_list',     $(q "select * from v_burn_by_list order by uploaded_at"),
  'v_sync_status',      $(q "select * from v_sync_status"),
  'v_platform_users',   $(q "select * from v_platform_users order by platform_user_id"),
  'v_day_detail',       $(q "select * from v_day_detail where day >= app_today() - 3 order by enrolled_at desc"),
  'runway_forecast',    $(q "select * from runway_forecast(10)"),
  'sdrs',               $(q "select * from sdrs order by full_name"),
  'holidays',           $(q "select * from holidays order by holiday_date"),
  'settings',           $(q "select key, value, description from settings order by key"))"
echo "wrote web/demo/demo-data.json ($(wc -c < web/demo/demo-data.json) bytes)"
