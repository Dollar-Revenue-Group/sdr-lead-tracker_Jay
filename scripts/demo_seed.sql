-- Demo data for the web app's demo mode (?demo=1). Run on a THROWAWAY local database only.
-- 2 lead lists (8,300 leads), ~30 working days of enrollments for the 4 SDRs with natural variation,
-- a few re-enrollments, outside-TAM enrollments, one unmapped user and a failed sync run.
\set ON_ERROR_STOP on
set client_min_messages = warning;
select setseed(0.42);

select import_lead_batch('fintech_vp_sales.csv',
  (select jsonb_agg(jsonb_build_object('First Name', 'Lead', 'Last Name', i::text, 'Email', 'lead' || i || '@fintech.example',
                                       'Phone', '+1 555 ' || lpad(i::text, 7, '0'), 'Company', 'Fintech Co ' || (i % 300),
                                       'Title', 'VP Sales'))
     from generate_series(1, 5000) i), 'Fintech VP Sales - Nov');
select import_lead_batch('saas_cro_list.csv',
  (select jsonb_agg(jsonb_build_object('First Name', 'Lead', 'Last Name', i::text, 'Email', 'lead' || i || '@saas.example',
                                       'Phone', '+1 666 ' || lpad(i::text, 7, '0'), 'Company', 'SaaS Co ' || (i % 250),
                                       'Title', 'CRO'))
     from generate_series(1, 3300) i), 'SaaS CROs - Dec');

insert into sdr_platform_users (platform, platform_user_id, display_name, sdr_id) values
  ('sequence_platform', 'u-regina', 'Regina Hirsch',     (select id from sdrs where full_name = 'Regina Hirsch')),
  ('sequence_platform', 'u-alex',   'Alexander Skodras', (select id from sdrs where full_name = 'Alexander Skodras')),
  ('sequence_platform', 'u-duane',  'Duane Berry',       (select id from sdrs where full_name = 'Duane Berry')),
  ('sequence_platform', 'u-jimmy',  'Jimmy Oaks',        (select id from sdrs where full_name = 'Jimmy Oaks'));

create temporary table t_payload (j jsonb);
do $$
declare d date; k int := 0; rows_ jsonb := '[]'; u record; n int; emails text[]; days_ date[]; idx int := 0; i int;
begin
  select array_agg(email order by batch_id desc, email) into emails from leads;  -- older list first
  select array_agg(day order by day) into days_ from last_working_days(app_today(), 31);
  foreach d in array days_ loop
    idx := idx + 1;
    for u in select * from (values ('u-regina', 70), ('u-alex', 62), ('u-duane', 48), ('u-jimmy', 40)) v(uid, base) loop
      n := greatest(0, round(u.base * (0.8 + random() * 0.4)))::int;
      if u.uid = 'u-alex'  and idx = 24 then n := 0; end if;                     -- a zero day
      if u.uid = 'u-regina' and idx = 27 then n := 105; end if;                  -- a spike
      if d = app_today() then n := round(n * 0.45)::int; end if;                 -- today in progress
      for i in 1..n loop
        k := k + 1;
        exit when k > array_length(emails, 1);
        rows_ := rows_ || jsonb_build_object('id', 'demo-' || k, 'userId', u.uid, 'contactEmail', emails[k],
                 'sequenceName', case when k % 3 = 0 then 'Cold call B' else 'Cold call A' end,
                 'enrolledAt', to_char(d, 'YYYY-MM-DD') || 'T' || lpad((13 + k % 8)::text, 2, '0') || ':15:00Z', 'status', 'ACTIVE');
      end loop;
    end loop;
    -- a few re-enrollments and outside-TAM enrollments
    if idx % 5 = 0 then
      rows_ := rows_ || jsonb_build_object('id', 'demo-re-' || idx, 'userId', 'u-duane', 'contactEmail', emails[greatest(1, k - 200)],
               'sequenceName', 'Re-engage', 'enrolledAt', to_char(d, 'YYYY-MM-DD') || 'T20:00:00Z');
      rows_ := rows_ || jsonb_build_object('id', 'demo-out-' || idx, 'userId', 'u-jimmy', 'contactEmail', 'prospect' || idx || '@unlisted.example',
               'sequenceName', 'Cold call A', 'enrolledAt', to_char(d, 'YYYY-MM-DD') || 'T19:00:00Z');
    end if;
  end loop;
  -- an unmapped platform user (e.g. a new hire) on the last 2 days
  rows_ := rows_ || jsonb_build_object('id', 'demo-new-1', 'userId', 'u-new', 'userName', 'New SDR', 'contactEmail', emails[k + 1],
           'enrolledAt', to_char(days_[30], 'YYYY-MM-DD') || 'T15:00:00Z');
  rows_ := rows_ || jsonb_build_object('id', 'demo-new-2', 'userId', 'u-new', 'userName', 'New SDR', 'contactEmail', emails[k + 2],
           'enrolledAt', to_char(days_[31], 'YYYY-MM-DD') || 'T15:00:00Z');
  insert into t_payload values (rows_);
end $$;

select start_sync('sequence_platform', 'api') as run \gset
select ingest_enrollments((select j from t_payload), 'sequence_platform', :'run');
select finish_sync(:'run');
update sync_runs set started_at = now() - interval '26 hours', finished_at = now() - interval '26 hours' + interval '9 seconds' where id = :'run';

-- recent hourly runs (last one failed) so the sync screen has history
insert into sync_runs (platform, source, started_at, finished_at, status, rows_read, rows_new, rows_updated, matched)
select 'sequence_platform', 'api', now() - (h || ' hours')::interval, now() - (h || ' hours')::interval + interval '4 seconds',
       'success', 40 + h, 30 + h, 2, 28 + h
  from generate_series(2, 6) h;
insert into sync_runs (platform, source, started_at, finished_at, status, error)
values ('sequence_platform', 'api', now() - interval '40 minutes', now() - interval '39 minutes', 'failed', 'API rate limit (429) - will retry next run');

insert into holidays values ('2026-12-25', 'Christmas Day'), ('2027-01-01', 'New Year''s Day') on conflict do nothing;
