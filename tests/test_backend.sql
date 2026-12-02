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

-- 3) Manual assignment, one SDR at a time, over 3 working days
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
    perform assign_leads(j,  40, d, false);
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
  assert not exists (select 1 from pg_proc where proname = 'assign_daily_split'), 'daily split must not exist';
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

-- 6c) Can't take back leads the SDR already used (Alexander has 0 in hand)
do $$ begin
  perform return_assignment((select a.id from assignments a join sdrs s on s.id=a.sdr_id
                              where s.full_name='Alexander Skodras' limit 1), 'test');
  raise exception 'should not reach here';
exception when others then
  assert sqlerrm like 'Alexander Skodras has only 0 unused leads%', 'unexpected error: ' || sqlerrm;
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
select full_name, total_assigned, total_returned, total_used, in_hand, avg_daily_used, daily_burn,
       days_in_hand, utilisation_pct, share_of_assigned_pct, connect_rate_pct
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
select week_start, full_name, assigned, used, days_logged, avg_used_per_day from v_weekly_summary order by 1, 3;

\echo '=== v_batch_stats ==='
select file_name, source, total_rows, inserted_rows, duplicate_rows, invalid_rows, available, assigned, pct_consumed
  from v_batch_stats order by uploaded_at;

-- 7) Settings: US Eastern, no default target; any (or no) source label accepted
select import_lead_batch('no_label.csv',
  '[{"First Name":"No","Last Name":"Label","Email":"no.label@example.net","Mobile Phone Number":"+1 777 123 4567, +1 777 000 0000"}]'::jsonb) as unlabeled_import;
do $$ begin
  assert (select value #>> '{}' from settings where key='timezone') = 'America/New_York', 'timezone';
  assert setting_num('usage_lookback_days',0)=15 and setting_num('target_days',0)=10
     and setting_num('low_days',0)=7 and setting_num('critical_days',0)=3, 'stock settings';
  assert (select dedupe_key from leads where email='no.label@example.net') = 'e:no.label@example.net', 'bad dedupe key';
end $$;

-- 8) A brand-new SDR with no usage logged has no burn rate (no default target)
insert into sdrs (full_name) values ('Test New SDR');
do $$ begin
  assert (select daily_burn from v_sdr_stats where full_name='Test New SDR') is null, 'new SDR should have no burn';
end $$;
delete from sdrs where full_name='Test New SDR';

\echo '=== v_pool_by_source ==='
select * from v_pool_by_source;

\echo '=== assignment_returns ==='
select returned_count, reason, returned_by from assignment_returns order by returned_at;

\echo '=== activity_log (latest 5) ==='
select actor, action, details from activity_log order by id desc limit 5;

\echo 'ALL TESTS PASSED'
