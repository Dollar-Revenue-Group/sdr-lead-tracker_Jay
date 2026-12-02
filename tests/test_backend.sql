-- End-to-end backend test. Run via tests/run_local.sh (needs :rows1 and :rows2 psql vars).
\set ON_ERROR_STOP on
set client_min_messages = warning;

-- 1) CSV import: 503 rows -> 500 inserted, 2 in-file duplicates, 1 invalid (no phone/email)
select import_lead_batch('sample_export.csv', :'rows1'::jsonb, 'List A', 'US VP Sales') as import_1_result;
do $$ begin
  assert (select inserted_rows from lead_batches where file_name='sample_export.csv') = 500, 'expected 500 inserted';
  assert (select duplicate_rows from lead_batches where file_name='sample_export.csv') = 2,  'expected 2 duplicates';
  assert (select invalid_rows  from lead_batches where file_name='sample_export.csv') = 1,  'expected 1 invalid';
end $$;

-- 2) Re-uploading overlapping data: second file has 100 old + 50 new leads
select import_lead_batch('second_upload.csv', :'rows2'::jsonb, 'List B', 'US VP Sales') as import_2_result;
do $$ begin
  assert (select inserted_rows from lead_batches where file_name='second_upload.csv') = 50,  'expected 50 new';
  assert (select duplicate_rows from lead_batches where file_name='second_upload.csv') = 100, 'expected 100 dupes vs DB';
  assert (select count(*) from leads where status='available') = 550, 'pool should be 550';
end $$;

-- 3) Manual assignment, one SDR at a time, over the 3 previous working days
--    (Regina/Alexander 60, Duane/Jimmy 40), recorded as count-only
do $$
declare d date; r uuid; a uuid; du uuid; j uuid;
begin
  select id into r  from sdrs where full_name='Regina Hirsch';
  select id into a  from sdrs where full_name='Alexander Skodras';
  select id into du from sdrs where full_name='Duane Berry';
  select id into j  from sdrs where full_name='Jimmy Oaks';
  for d in select day from last_working_days(app_today() - 1, 3) order by day loop
    perform assign_leads(r,  60, d, false);
    perform assign_leads(a,  60, d, false);
    perform assign_leads(du, 40, d, false);
    -- Jimmy gets 80 every other day (a 2-day batch) -> rate should still be 40/day-ish
  end loop;
  perform assign_leads(j, 80, (select min(day) from last_working_days(app_today() - 1, 3)), false);
  perform assign_leads(j, 40, (select max(day) from last_working_days(app_today() - 1, 3)), false);
  -- plus one real pool assignment today for Regina (today is not in the rate window)
  perform assign_leads(r, 50);
end $$;

do $$ begin
  assert not exists (select 1 from pg_proc where proname in ('log_usage','assign_daily_split','sdr_in_hand')), 'removed functions must not exist';
  assert to_regclass('usage_logs') is null, 'usage_logs must not exist';
  assert (select daily_rate from v_sdr_stats where full_name='Regina Hirsch') = 60, 'Regina rate 60';
  assert (select daily_rate from v_sdr_stats where full_name='Jimmy Oaks') = 40, 'Jimmy rate 40 (batch spread over days)';
  assert (select team_daily_rate from v_team_runway) = 200, 'team rate 200';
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

-- 6) Undo (return to pool)
-- 6a) Partial: return 20 of Regina's 50 pool leads
select return_assignment((select id from assignments where source='pool'), 'Too many for today', 20) as partial_return;
do $$ begin
  assert (select count(*) from leads where status='available') = 520, 'pool should be 520 after partial return';
  assert (select status from assignments where source='pool') = 'partially_returned', 'status should be partially_returned';
  assert (select net_count from assignments where source='pool') = 30, 'net should be 30';
end $$;

-- 6b) Reason is required
do $$ begin
  perform return_assignment((select id from assignments where source='pool'), '  ');
  raise exception 'should not reach here';
exception when others then
  assert sqlerrm like 'A reason is required%', 'unexpected error: ' || sqlerrm;
end $$;

-- 6d) Full revert of the rest; then a second revert is refused
select return_assignment((select id from assignments where source='pool'), 'Assigned to wrong SDR') as full_revert;
do $$ begin
  assert (select count(*) from leads where status='available') = 550, 'pool should be back to 550';
  assert (select status from assignments where source='pool') = 'reverted', 'status should be reverted';
  assert (select count(*) from assignment_returns) = 2, 'two return records expected';
end $$;
do $$ begin
  perform return_assignment((select id from assignments where source='pool'), 'again');
  raise exception 'should not reach here';
exception when others then
  assert sqlerrm like '%already been fully returned%', 'unexpected error: ' || sqlerrm;
end $$;

select assign_leads((select id from sdrs where full_name='Regina Hirsch'), 50) as reassign;

\echo '=== v_sdr_stats ==='
select full_name, total_assigned, total_returned, assigned_today, days_assigned, window_days,
       window_assigned, daily_rate, avg_per_assigned_day, share_of_assigned_pct
  from v_sdr_stats order by full_name;

\echo '=== v_team_runway ==='
\x on
select * from v_team_runway;
\x off

\echo '=== runway_forecast(10) ==='
select * from runway_forecast(10);

\echo '=== v_daily_team ==='
select * from v_daily_team order by day;

\echo '=== v_weekly_summary ==='
select week_start, full_name, assigned, returned, days_assigned, avg_per_assigned_day from v_weekly_summary order by 1, 3;

\echo '=== v_batch_stats ==='
select file_name, source, total_rows, inserted_rows, duplicate_rows, invalid_rows, available, assigned, pct_consumed
  from v_batch_stats order by uploaded_at;

-- 7) Settings: US Eastern, no default target; any (or no) source label accepted
select import_lead_batch('no_label.csv',
  '[{"First Name":"No","Last Name":"Label","Email":"no.label@example.net","Mobile Phone Number":"+1 777 123 4567, +1 777 000 0000"}]'::jsonb) as unlabeled_import;
do $$ begin
  assert (select value #>> '{}' from settings where key='timezone') = 'America/New_York', 'timezone';
  assert setting_num('lookback_days',0)=15 and setting_num('target_days',0)=10
     and setting_num('low_days',0)=7 and setting_num('critical_days',0)=3, 'stock settings';
  assert (select dedupe_key from leads where email='no.label@example.net') = 'e:no.label@example.net', 'bad dedupe key';
end $$;

-- 8) A brand-new SDR with no assignments has no rate (no default target)
insert into sdrs (full_name) values ('Test New SDR');
do $$ begin
  assert (select daily_rate from v_sdr_stats where full_name='Test New SDR') is null, 'new SDR should have no rate';
end $$;
delete from sdrs where full_name='Test New SDR';

\echo '=== v_pool_by_source ==='
select * from v_pool_by_source;

\echo '=== assignment_returns ==='
select returned_count, reason, returned_by from assignment_returns order by returned_at;

\echo '=== activity_log (latest 5) ==='
select actor, action, details from activity_log order by id desc limit 5;

\echo 'ALL TESTS PASSED'
