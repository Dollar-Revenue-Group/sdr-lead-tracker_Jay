-- End-to-end backend test (v4). Run via tests/run_local.sh (needs :rows1 = the lead list fixture).
\set ON_ERROR_STOP on
set client_min_messages = warning;

-- 1) Lead list upload: 503 rows -> 500 TAM leads, 2 duplicates, 1 invalid (no phone)
select import_lead_batch('sample_export.csv', :'rows1'::jsonb, 'US VP Sales') as list_a;
do $$ begin
  assert (select inserted_rows from lead_batches where file_name='sample_export.csv') = 500, 'expected 500 inserted';
  assert (select duplicate_rows from lead_batches where file_name='sample_export.csv') = 2,  'expected 2 duplicates';
  assert (select invalid_rows  from lead_batches where file_name='sample_export.csv') = 1,  'expected 1 invalid';
  assert (select count(*) from leads where status='not_enrolled') = 500, 'TAM should be 500';
end $$;

-- 2) Build 15 completed working days of platform enrollments (API-style JSON)
--    Regina 10/day (20 on one day), Alexander 10, Duane 5, Jimmy 5  -> 460 TAM leads
create temporary table t_payload (name text primary key, j jsonb);
do $$
declare d date; k int := 0; rows_ jsonb := '[]'; i int; u record; days_ date[]; idx int := 0; emails text[];
begin
  select array_agg(email order by email) into emails from leads;
  select array_agg(day order by day) into days_ from last_working_days(app_today() - 1, 15);
  foreach d in array days_ loop
    idx := idx + 1;
    for u in select * from (values
        ('u-regina', 'regina@drg.test', 'Regina H', case when idx = 11 then 20 else 10 end),
        ('u-alex',   'alex@drg.test',   'Alexander S', 10),
        ('u-duane',  'duane@drg.test',  'Duane B', 5),
        ('u-jimmy',  'jimmy@drg.test',  'Jimmy O', 5)) v(uid, uemail, uname, n) loop
      for i in 1..u.n loop
        k := k + 1;
        rows_ := rows_ || jsonb_build_object('id', 'enr-' || k, 'userId', u.uid, 'userEmail', u.uemail,
                 'userName', u.uname, 'contactEmail', emails[k], 'sequenceName', 'Cold call A',
                 'enrolledAt', to_char(d, 'YYYY-MM-DD') || 'T15:00:00Z', 'status', 'ACTIVE');
      end loop;
    end loop;
  end loop;
  insert into t_payload values ('main', rows_);

  -- extras: today (Regina 4), unknown user (3 TAM leads), a re-enrollment, 6 outside-TAM
  rows_ := '[]';
  for i in 1..4 loop
    k := k + 1;
    rows_ := rows_ || jsonb_build_object('id', 'enr-' || k, 'userId', 'u-regina', 'contactEmail', emails[k],
             'enrolledAt', to_char(app_today(), 'YYYY-MM-DD') || 'T15:00:00Z', 'status', 'ACTIVE');
  end loop;
  for i in 1..3 loop
    k := k + 1;
    rows_ := rows_ || jsonb_build_object('id', 'enr-' || k, 'userId', 'u-new-hire', 'userName', 'New Hire',
             'contactEmail', emails[k], 'enrolledAt', to_char(days_[15], 'YYYY-MM-DD') || 'T15:00:00Z');
  end loop;
  rows_ := rows_ || jsonb_build_object('id', 'enr-re-1', 'userId', 'u-duane', 'contactEmail', emails[450],
           'enrolledAt', to_char(days_[15], 'YYYY-MM-DD') || 'T16:00:00Z', 'sequenceName', 'Re-engage');
  for i in 1..6 loop
    rows_ := rows_ || jsonb_build_object('id', 'enr-out-' || i, 'userId', 'u-jimmy',
             'contactEmail', 'new' || i || '@outside.test',
             'enrolledAt', to_char(days_[13 + (i - 1) / 2], 'YYYY-MM-DD') || 'T15:00:00Z');
  end loop;
  insert into t_payload values ('extras', rows_);
end $$;

-- SDR mapping for the four known platform users
do $$ begin
  insert into sdr_platform_users (platform, platform_user_id, sdr_id) values
    ('test', 'u-regina', (select id from sdrs where full_name='Regina Hirsch')),
    ('test', 'u-alex',   (select id from sdrs where full_name='Alexander Skodras')),
    ('test', 'u-duane',  (select id from sdrs where full_name='Duane Berry')),
    ('test', 'u-jimmy',  (select id from sdrs where full_name='Jimmy Oaks'));
end $$;

-- 3) Sync run with two pages
select start_sync('test', 'api') as run1 \gset
select ingest_enrollments((select j from t_payload where name='main'), 'test', :'run1') as page_1;
select ingest_enrollments((select j from t_payload where name='extras'), 'test', :'run1') as page_2;
select finish_sync(:'run1') ->> 'status' as run1_status;
do $$ begin
  assert (select rows_new from sync_runs order by started_at desc limit 1) = 474, 'expected 474 new enrollments';
  assert (select outside_tam from sync_runs order by started_at desc limit 1) = 6, 'expected 6 outside TAM';
  assert (select unmapped from sync_runs order by started_at desc limit 1) = 3, 'expected 3 unmapped';
  assert (select count(*) from leads where status='not_enrolled') = 33, 'remaining TAM should be 33 (500-460-4-3)';
end $$;

-- 4) Idempotency: the same page again changes nothing
select ingest_enrollments((select j from t_payload where name='main'), 'test') as page_1_again;
do $$ begin
  assert (select count(*) from enrollments) = 474, 'no duplicate enrollments';
end $$;

-- 5) Rates, consume ratio, flags
do $$ begin
  assert (select daily_rate from v_sdr_stats where full_name='Regina Hirsch') = 10.7, 'Regina rate 160/15 = 10.7';
  assert (select daily_rate from v_sdr_stats where full_name='Alexander Skodras') = 10, 'Alexander rate 10';
  assert (select daily_rate from v_sdr_stats where full_name='Jimmy Oaks') = 5, 'Jimmy rate 5 (outside TAM not counted as used)';
  assert (select team_daily_rate from v_team_runway) = 30.7, 'team rate 30.7';
  assert (select reenrollments from v_sdr_stats where full_name='Duane Berry') = 1, 'Duane has 1 re-enrollment';
  assert (select enrollments_15d from v_sdr_stats where full_name='Duane Berry') = 76, 'Duane load 75 + 1 re-enrollment';
  assert (select used_today from v_team_runway) = 4, 'used today 4';
  assert (select stock_status from v_team_runway) = 'critical', '33 / 30.7 = 1.1 days -> critical';
  assert (select leads_to_add from v_team_runway) = 274, 'target 307 - 33';
  assert (select flag from v_usage_analytics a join sdrs s on s.id=a.sdr_id
           where s.full_name='Regina Hirsch' and a.leads_used = 20) = 'high', 'Regina 20-lead day flagged high';
  assert (select unmapped_users from v_team_runway) = 1, 'one unmapped platform user';
end $$;

-- 6) Mapping the new hire to Jimmy re-attributes their 3 leads
select map_platform_user('test', 'u-new-hire', (select id from sdrs where full_name='Jimmy Oaks')) as mapped;
do $$ begin
  assert (select daily_rate from v_sdr_stats where full_name='Jimmy Oaks') = 5.2, 'Jimmy (75+3)/15 = 5.2';
  assert (select unmapped_users from v_team_runway) = 0, 'no unmapped users';
end $$;

-- 7) Deletions: by id list, and via a deleted flag in a page -> leads back in TAM
select mark_enrollments_deleted('test', array['enr-1']) as deleted_by_id;
select ingest_enrollments('[{"id":"enr-2","userId":"u-regina","contactEmail":"x","deleted":"true"}]'::jsonb, 'test') as bad_row;
select ingest_enrollments(jsonb_build_array((select j->1 from t_payload where name='main') || '{"isDeleted":true}'), 'test') as deleted_by_flag;
do $$ begin
  assert (select count(*) from leads where status='not_enrolled') = 35, 'two leads back in TAM';
end $$;

-- 8) A list uploaded after its leads were enrolled: outside-TAM enrollments are re-matched
select import_lead_batch('late_list.csv',
  (select jsonb_agg(jsonb_build_object('Email', 'new' || i || '@outside.test', 'Phone', '+1 222 333 ' || (4000 + i))) from generate_series(1, 6) i),
  'Late list') as late_list;
do $$ begin
  assert (select inserted_rows from lead_batches where file_name='late_list.csv') = 6, '6 new leads';
  assert (select count(*) from leads l join lead_batches b on b.id=l.batch_id where b.file_name='late_list.csv' and l.status='enrolled') = 6, 'all 6 already enrolled';
  assert (select count(*) from enrollments where lead_id is null) = 0, 'nothing outside TAM now';
  assert (select count(*) from leads where status='not_enrolled') = 35, 'remaining TAM unchanged';
end $$;

-- 9) CSV export without enrollment ids: hashed ids keep it idempotent; bad dates rejected
select ingest_enrollments('[{"Enrolled By":"Regina H","Email":"csv1@outside.test","Sequence":"S1","Enrollment Date":"12/01/2026 09:30"},
                            {"Enrolled By":"Regina H","Email":"csv2@outside.test","Sequence":"S1","Enrollment Date":"not a date"}]'::jsonb,
                          'test', null, 'csv') as csv_1;
select ingest_enrollments('[{"Enrolled By":"Regina H","Email":"csv1@outside.test","Sequence":"S1","Enrollment Date":"12/01/2026 09:30"}]'::jsonb,
                          'test', null, 'csv') as csv_again;
do $$ begin
  assert (select count(*) from enrollments where email='csv1@outside.test') = 1, 'hashed id idempotent';
  assert (select enrolled_on from enrollments where email='csv1@outside.test') = date '2026-12-01', 'local time read as US Eastern';
  assert not exists (select 1 from enrollments where email='csv2@outside.test'), 'unparseable date rejected';
end $$;

-- 10) Chunked upload: two chunks land in one upload record
select (import_lead_batch('chunked.csv', '[{"Email":"c1@chunk.test","Phone":"+1 777 100 0001"},{"Email":"c2@chunk.test","Phone":"+1 777 100 0002"}]'::jsonb, 'Chunked')->>'batch_id') as chunk_batch \gset
select import_lead_batch('chunked.csv', '[{"Email":"c3@chunk.test","Phone":"+1 777 100 0003"},{"Email":"c1@chunk.test","Phone":"+1 777 100 0001"},{"Email":"nophone@chunk.test"}]'::jsonb, 'Chunked', null, 'admin', :'chunk_batch') as chunk_2;
do $$ begin
  assert (select count(*) from lead_batches where file_name='chunked.csv') = 1, 'one upload record';
  assert (select total_rows from lead_batches where file_name='chunked.csv') = 5, 'total 5';
  assert (select inserted_rows from lead_batches where file_name='chunked.csv') = 3, 'inserted 3';
  assert (select duplicate_rows from lead_batches where file_name='chunked.csv') = 1, 'duplicate 1';
  assert (select invalid_rows from lead_batches where file_name='chunked.csv') = 1, 'invalid 1';
  assert (select value #>> '{}' from settings where key='platform_name') = 'sequence_platform', 'platform_name setting';
end $$;

\echo '=== v_team_runway (KPI row) ==='
\x on
select today, total_tam, remaining_tam, pct_tam_used, team_daily_rate, used_today, used_last_day, change_vs_last_day,
       used_wtd, expected_wtd, pace_wtd, used_mtd, expected_mtd, pace_mtd, runway_days, projected_run_out_date,
       target_stock, leads_to_add, weekly_requirement, stock_status, outside_tam_15d, unmapped_users, last_sync_status
  from v_team_runway;
\x off

\echo '=== v_sdr_stats (SDR table) ==='
select full_name, used_today, used_last_day, used_15d, enrollments_15d, daily_rate, avg_7, trend,
       consume_ratio_pct, rate_vs_team_avg_pct, share_of_today_pct, reenrollments, outside_tam_15d, last_day_flag
  from v_sdr_stats order by full_name;

\echo '=== v_usage_analytics (Team, last 6 working days) ==='
select day, leads_used, prev_day_used, change_vs_prev, avg_7, avg_15, same_weekday_last_week, pct_vs_avg_15, flag
  from v_usage_analytics where sdr_id is null order by day desc limit 6;

\echo '=== flags ==='
select day, full_name, leads_used, avg_15, pct_vs_avg_15, flag from v_usage_analytics where flag is not null order by day;

\echo '=== v_tam_burn_weekly ==='
select * from v_tam_burn_weekly order by week_start;

\echo '=== v_tam_burn_monthly ==='
select * from v_tam_burn_monthly order by month_start;

\echo '=== v_burn_by_list ==='
select list_name, tam_leads, used, remaining, pct_used, used_today, used_wtd, avg_daily_used_15d from v_burn_by_list order by uploaded_at;

\echo '=== runway_forecast(5) ==='
select * from runway_forecast(5);

\echo '=== v_sync_status ==='
select platform, source, status, rows_read, rows_new, rows_updated, rows_rejected, matched, outside_tam, unmapped from v_sync_status;

\echo 'ALL TESTS PASSED'
