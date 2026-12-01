-- End-to-end backend test. Run via tests/run_local.sh (needs :rows1 and :rows2 psql vars).
\set ON_ERROR_STOP on
set client_min_messages = warning;

-- 1) CSV import: 503 rows -> 500 inserted, 2 in-file duplicates, 1 invalid (no phone/email)
select import_lead_batch('sample_apollo_export.csv', :'rows1'::jsonb, 'Apollo', 'US VP Sales') as import_1_result;
do $$ begin
  assert (select inserted_rows from lead_batches where file_name='sample_apollo_export.csv') = 500, 'expected 500 inserted';
  assert (select duplicate_rows from lead_batches where file_name='sample_apollo_export.csv') = 2,  'expected 2 duplicates';
  assert (select invalid_rows  from lead_batches where file_name='sample_apollo_export.csv') = 1,  'expected 1 invalid';
end $$;

-- 2) Re-uploading overlapping data: second file has 100 old + 50 new leads
select import_lead_batch('second_upload.csv', :'rows2'::jsonb, 'Clay', 'US VP Sales') as import_2_result;
do $$ begin
  assert (select inserted_rows from lead_batches where file_name='second_upload.csv') = 50,  'expected 50 new';
  assert (select duplicate_rows from lead_batches where file_name='second_upload.csv') = 100, 'expected 100 dupes vs DB';
  assert (select count(*) from leads where status='available') = 550, 'pool should be 550';
end $$;

-- 3) Assign over 3 working days: split 4 ways (Regina/Alexander 60, Duane/Jimmy 40) = 200/day
do $$
declare d date; i int; r uuid; a uuid; du uuid; j uuid;
begin
  select id into r  from sdrs where full_name='Regina Hirsch';
  select id into a  from sdrs where full_name='Alexander Skodras';
  select id into du from sdrs where full_name='Duane Berry';
  select id into j  from sdrs where full_name='Jimmy Oaks';
  for i in reverse 2..0 loop
    select min(day) into d from last_working_days(app_today() - 1, i + 1);  -- 3 prior working days
    perform assign_daily_split(jsonb_build_array(
      jsonb_build_object('sdr_id', r,  'count', 60),
      jsonb_build_object('sdr_id', a,  'count', 60),
      jsonb_build_object('sdr_id', du, 'count', 40),
      jsonb_build_object('sdr_id', j,  'count', 40)), d, false);   -- count-only (manual) records
  end loop;
  -- plus one real pool assignment today for Regina
  perform assign_leads(r, 50);
  -- usage: everyone used ~ their batch except Jimmy, who used 25/day
  for d in select day from last_working_days(app_today() - 1, 3) loop
    perform log_usage(r,  55, d, 80, 12, 2);
    perform log_usage(a,  60, d, 90, 15, 1);
    perform log_usage(du, 40, d, 50, 6, 0);
    perform log_usage(j,  25, d, 30, 3, 0);
  end loop;
end $$;

do $$ begin
  assert (select count(*) from leads where status='assigned') = 50, 'pool assignment should move 50 leads';
  assert (select count(*) from leads where status='available') = 500, 'pool should be 500 after assignment';
end $$;

-- 4) Over-assigning from pool must fail cleanly
do $$ begin
  perform assign_leads((select id from sdrs where full_name='Jimmy Oaks'), 9999);
  raise exception 'should not reach here';
exception when others then
  assert sqlerrm like 'Only % leads available%', 'unexpected error: ' || sqlerrm;
end $$;

-- 5) Usage upsert overwrites the same day
select log_usage((select id from sdrs where full_name='Jimmy Oaks'), 25,
                 (select max(day) from last_working_days(app_today()-1,1)), 30, 4, 1, 'corrected');
do $$ begin
  assert (select count(*) from usage_logs where notes='corrected') = 1, 'upsert failed';
end $$;

-- 6) Undo an assignment returns its leads to the pool
select delete_assignment((select id from assignments where source='pool' limit 1)) as undo;
do $$ begin
  assert (select count(*) from leads where status='available') = 550, 'undo should restore pool to 550';
end $$;
select assign_leads((select id from sdrs where full_name='Regina Hirsch'), 50) as reassign;

\echo '=== v_sdr_stats ==='
select full_name, total_assigned, total_used, in_hand, avg_daily_used, daily_burn, burn_basis,
       days_in_hand, utilisation_pct, share_of_assigned_pct, connect_rate_pct
  from v_sdr_stats order by full_name;

\echo '=== v_team_runway ==='
\x on
select * from v_team_runway;
\x off

\echo '=== runway_forecast(7) ==='
select * from runway_forecast(7);

\echo '=== v_daily_team ==='
select * from v_daily_team order by day;

\echo '=== v_weekly_summary ==='
select week_start, full_name, assigned, used, days_logged, avg_used_per_day from v_weekly_summary order by 1, 3;

\echo '=== v_batch_stats ==='
select file_name, source, total_rows, inserted_rows, duplicate_rows, invalid_rows, available, assigned, pct_consumed
  from v_batch_stats order by uploaded_at;

-- 7) Unknown provider is rejected
do $$ begin
  perform import_lead_batch('x.csv', '[]'::jsonb, 'ZoomInfo');
  raise exception 'should not reach here';
exception when others then
  assert sqlerrm like 'Unknown source%', 'unexpected error: ' || sqlerrm;
end $$;

-- 8) HubSpot export headers: Record ID, Mobile Phone Number, multi-phone cell
select import_lead_batch('hubspot_export.csv',
  '[{"Record ID":"90001","First Name":"Hub","Last Name":"Spot","Email":"hub.spot@example.net","Mobile Phone Number":"+1 777 123 4567, +1 777 000 0000","Company Name":"HSCo"}]'::jsonb,
  'HubSpot') as hubspot_import;
do $$ begin
  assert (select hubspot_contact_id from leads where email='hub.spot@example.net') = '90001', 'HubSpot Record ID not captured';
  assert (select dedupe_key from leads where email='hub.spot@example.net') = 'e:hub.spot@example.net', 'bad dedupe key';
  assert (select value #>> '{}' from settings where key='timezone') = 'America/New_York', 'timezone';
  assert (select setting_num('default_daily_target', 0)) = 400, 'default target';
end $$;

\echo '=== v_provider_stats ==='
select provider, kind, uploads, rows_uploaded, new_leads, duplicates, invalid,
       unique_callable_pct, duplicate_pct, no_phone_or_invalid_pct, available, assigned
  from v_provider_stats order by provider;

\echo '=== v_pool_by_source ==='
select * from v_pool_by_source;

\echo '=== activity_log (latest 5) ==='
select actor, action, details from activity_log order by id desc limit 5;

\echo 'ALL TESTS PASSED'
