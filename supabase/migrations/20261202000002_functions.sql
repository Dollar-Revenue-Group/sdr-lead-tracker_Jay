-- =====================================================================
-- SDR Lead Tracker — 002 functions (RPC endpoints), v4
-- The front end calls these with supabase.rpc('<name>', {...}); the
-- scheduled sync (n8n or a Supabase function) calls the sync ones with
-- the service_role key.
-- =====================================================================

-- ---------------------------------------------------------------------
-- Helpers
-- ---------------------------------------------------------------------
create or replace function setting_num(p_key text, p_default numeric)
returns numeric language sql stable as $$
  select coalesce((select (value #>> '{}')::numeric from settings where key = p_key), p_default)
$$;

create or replace function setting_bool(p_key text, p_default boolean)
returns boolean language sql stable as $$
  select coalesce((select (value #>> '{}')::boolean from settings where key = p_key), p_default)
$$;

create or replace function app_tz()
returns text language sql stable as $$
  select coalesce((select value #>> '{}' from settings where key = 'timezone'), 'UTC')
$$;

create or replace function app_today()
returns date language sql stable as $$
  select (now() at time zone app_tz())::date
$$;

create or replace function is_working_day(p_day date)
returns boolean language sql stable as $$
  select extract(isodow from p_day) < 6
     and not exists (select 1 from holidays h where h.holiday_date = p_day)
$$;

-- p_n working days after p_start (p_n = 0 -> p_start itself if working, else the next working day)
create or replace function add_working_days(p_start date, p_n integer)
returns date language plpgsql stable as $$
declare d date := p_start; left_ integer := greatest(p_n, 0);
begin
  while not is_working_day(d) loop d := d + 1; end loop;
  while left_ > 0 loop
    d := d + 1;
    if is_working_day(d) then left_ := left_ - 1; end if;
  end loop;
  return d;
end $$;

-- The last p_n working days up to and including p_end
create or replace function last_working_days(p_end date, p_n integer)
returns table (day date) language plpgsql stable as $$
declare d date := p_end; found_ integer := 0;
begin
  while found_ < p_n and d > p_end - 400 loop
    if is_working_day(d) then day := d; return next; found_ := found_ + 1; end if;
    d := d - 1;
  end loop;
end $$;

-- Working days between two dates, inclusive
create or replace function working_days_between(p_from date, p_to date)
returns integer language sql stable as $$
  select count(*)::int from generate_series(p_from, p_to, interval '1 day') g(d)
   where p_from <= p_to and is_working_day(g.d::date)
$$;

create or replace function log_activity(p_actor text, p_action text, p_entity text, p_entity_id uuid, p_details jsonb)
returns void language sql as $$
  insert into activity_log (actor, action, entity, entity_id, details)
  values (coalesce(p_actor, 'admin'), p_action, p_entity, p_entity_id, coalesce(p_details, '{}'::jsonb))
$$;

-- Normalisers shared by lead lists and enrollments, so both sides match the same way
create or replace function norm_email(p text)
returns text language sql immutable as $$
  select case when lower(btrim(p)) ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then lower(btrim(p)) end
$$;

create or replace function norm_phone(p text)
returns text language sql immutable as $$
  select case when length(regexp_replace(split_part(coalesce(p,''), ',', 1), '[^0-9]', '', 'g')) >= 7
              then regexp_replace(split_part(p, ',', 1), '[^0-9]', '', 'g') end
$$;

create or replace function norm_linkedin(p text)
returns text language sql immutable as $$
  select nullif(lower(regexp_replace(btrim(coalesce(p,'')), '^https?://(www\.)?|/+$|\?.*$', '', 'g')), '')
$$;

-- Lower-case a JSON object's keys and strip non-alphanumerics: "First Name" -> "firstname"
create or replace function norm_keys(p jsonb)
returns jsonb language sql immutable as $$
  select coalesce(jsonb_object_agg(regexp_replace(lower(k), '[^a-z0-9]', '', 'g'), nullif(btrim(v), '')), '{}'::jsonb)
    from jsonb_each_text(p) as e(k, v)
$$;

-- Timestamp parser for platform data: ISO with offset, epoch (s or ms), or local
-- date/time without offset (read as US Eastern). Returns null if unparseable.
create or replace function parse_ts(p text)
returns timestamptz language plpgsql stable as $$
declare t text := btrim(p);
begin
  if t is null or t = '' then return null; end if;
  if t ~ '^\d{12,13}$' then return to_timestamp(t::numeric / 1000); end if;
  if t ~ '^\d{9,10}$'  then return to_timestamp(t::numeric); end if;
  if t ~ '\d{1,2}:\d{2}' and t ~ '(Z|z|[+-]\d{2}(:?\d{2})?)$' then return t::timestamptz; end if;
  return (t::timestamp) at time zone app_tz();
exception when others then return null;
end $$;

-- =====================================================================
-- LEAD LISTS (TAM)
-- =====================================================================

-- ---------------------------------------------------------------------
-- import_lead_batch: upload a lead list. The front end parses the CSV
-- (PapaParse) and sends the rows as a JSON array keyed by CSV headers.
-- Rows need a phone (setting) and an identifier; duplicates are skipped
-- within the file and against every list ever uploaded. Enrollments
-- that were "outside TAM" are re-matched against the new leads.
-- ---------------------------------------------------------------------
create or replace function import_lead_batch(
  p_file_name text,
  p_rows      jsonb,
  p_list_name text default null,
  p_notes     text default null,
  p_actor     text default 'admin'
) returns jsonb language plpgsql as $$
declare
  v_batch_id  uuid;
  v_total     integer;
  v_valid     integer;
  v_inserted  integer;
  v_req_phone boolean := setting_bool('require_phone', true);
  v_rematch   jsonb;
begin
  if p_rows is null or jsonb_typeof(p_rows) <> 'array' then
    raise exception 'p_rows must be a JSON array of row objects';
  end if;
  v_total := jsonb_array_length(p_rows);

  insert into lead_batches (file_name, list_name, notes, uploaded_by, total_rows)
  values (p_file_name, p_list_name, p_notes, coalesce(p_actor, 'admin'), v_total)
  returning id into v_batch_id;

  drop table if exists _staged;
  create temporary table _staged on commit drop as
  with src as (
    select ord, r as raw, norm_keys(r) as n
      from jsonb_array_elements(p_rows) with ordinality as t(r, ord)
  ), m as (
    select ord, raw,
      coalesce(n->>'firstname', n->>'first')                                     as first_name,
      coalesce(n->>'lastname',  n->>'last', n->>'surname')                        as last_name,
      coalesce(n->>'fullname',  n->>'name', n->>'contactname')                    as full_name,
      norm_email(coalesce(n->>'email', n->>'emailaddress', n->>'workemail', n->>'contactemail',
                          n->>'businessemail', n->>'primaryemail'))               as email,
      coalesce(n->>'phone', n->>'phonenumber', n->>'mobile', n->>'mobilephone', n->>'mobilenumber',
               n->>'mobilephonenumber', n->>'cellphone', n->>'cell', n->>'personphone',
               n->>'directphone', n->>'directdial', n->>'directnumber', n->>'workphone',
               n->>'workdirectphone', n->>'phonenumbers', n->>'phones',
               n->>'corporatephone', n->>'companyphone', n->>'otherphone')        as phone,
      coalesce(n->>'company', n->>'companyname', n->>'account', n->>'accountname',
               n->>'organization', n->>'organizationname')                        as company,
      coalesce(n->>'title', n->>'jobtitle', n->>'position')                       as title,
      coalesce(n->>'linkedin', n->>'linkedinurl', n->>'personlinkedinurl',
               n->>'linkedinprofile', n->>'linkedinprofileurl')                   as linkedin_url,
      coalesce(n->>'country', n->>'personcountry', n->>'contactcountry')          as country
    from src
  )
  select m.*, norm_phone(m.phone) as phone_digits, norm_linkedin(m.linkedin_url) as linkedin_norm,
         case when m.email is not null then 'e:' || m.email
              when norm_phone(m.phone) is not null then 'p:' || norm_phone(m.phone)
              when norm_linkedin(m.linkedin_url) is not null then 'l:' || norm_linkedin(m.linkedin_url)
         end as dedupe_key
    from m;

  delete from _staged
   where dedupe_key is null or (v_req_phone and phone_digits is null);
  get diagnostics v_valid = row_count;
  v_valid := v_total - v_valid;

  insert into leads (batch_id, first_name, last_name, full_name, email, phone, phone_digits, company,
                     title, linkedin_url, linkedin_norm, country, raw, dedupe_key)
  select distinct on (dedupe_key)
         v_batch_id, first_name, last_name,
         coalesce(full_name, nullif(btrim(concat_ws(' ', first_name, last_name)), '')),
         email, phone, phone_digits, company, title, linkedin_url, linkedin_norm, country, raw, dedupe_key
    from _staged
   order by dedupe_key, ord
  on conflict (dedupe_key) do nothing;
  get diagnostics v_inserted = row_count;

  update lead_batches
     set inserted_rows = v_inserted, duplicate_rows = v_valid - v_inserted, invalid_rows = v_total - v_valid
   where id = v_batch_id;

  -- enrollments that arrived before this list was uploaded
  v_rematch := rematch_unmatched_enrollments();

  perform log_activity(p_actor, 'import_batch', 'lead_batches', v_batch_id,
    jsonb_build_object('file_name', p_file_name, 'total', v_total, 'inserted', v_inserted,
                       'duplicates', v_valid - v_inserted, 'invalid', v_total - v_valid,
                       'rematched_enrollments', v_rematch->'matched'));

  return jsonb_build_object(
    'batch_id', v_batch_id, 'total', v_total, 'inserted', v_inserted,
    'duplicates', v_valid - v_inserted, 'invalid', v_total - v_valid,
    'already_enrolled_now', (select count(*) from leads where batch_id = v_batch_id and status = 'enrolled'),
    'remaining_tam_now', (select count(*) from leads where status = 'not_enrolled'));
end $$;

-- =====================================================================
-- ENROLLMENTS (sync from the sequence platform)
-- =====================================================================

-- ---------------------------------------------------------------------
-- match_enrollments: link unmatched enrollments to TAM leads
-- email first, then phone, then LinkedIn. Returns the touched lead ids.
-- ---------------------------------------------------------------------
create or replace function match_enrollments(p_enrollment_ids uuid[])
returns uuid[] language plpgsql as $$
declare v_leads uuid[];
begin
  update enrollments e set lead_id = x.lid, matched_by = 'email', updated_at = now()
    from (select distinct on (e2.id) e2.id as eid, l.id as lid
            from enrollments e2 join leads l on l.email = e2.email
           where e2.id = any(p_enrollment_ids) and e2.lead_id is null and e2.email is not null
           order by e2.id, l.created_at) x
   where e.id = x.eid;

  update enrollments e set lead_id = x.lid, matched_by = 'phone', updated_at = now()
    from (select distinct on (e2.id) e2.id as eid, l.id as lid
            from enrollments e2 join leads l on l.phone_digits = e2.phone_digits
           where e2.id = any(p_enrollment_ids) and e2.lead_id is null and e2.phone_digits is not null
           order by e2.id, l.created_at) x
   where e.id = x.eid;

  update enrollments e set lead_id = x.lid, matched_by = 'linkedin', updated_at = now()
    from (select distinct on (e2.id) e2.id as eid, l.id as lid
            from enrollments e2 join leads l on l.linkedin_norm = e2.linkedin_norm
           where e2.id = any(p_enrollment_ids) and e2.lead_id is null and e2.linkedin_norm is not null
           order by e2.id, l.created_at) x
   where e.id = x.eid;

  select coalesce(array_agg(distinct lead_id), '{}') into v_leads
    from enrollments where id = any(p_enrollment_ids) and lead_id is not null;
  return v_leads;
end $$;

-- ---------------------------------------------------------------------
-- recompute_lead_consumption: a lead is consumed once, on its first
-- counted enrollment. Deleted enrollments don't count (setting).
-- ---------------------------------------------------------------------
create or replace function recompute_lead_consumption(p_lead_ids uuid[])
returns void language plpgsql as $$
declare v_rev boolean := setting_bool('reverse_deleted_enrollments', true);
begin
  if p_lead_ids is null or cardinality(p_lead_ids) = 0 then return; end if;

  drop table if exists _firsts;
  create temporary table _firsts on commit drop as
  select distinct on (lead_id) lead_id, id, enrolled_on
    from enrollments
   where lead_id = any(p_lead_ids) and (not is_deleted or not v_rev)
   order by lead_id, enrolled_at, id;

  update enrollments e
     set is_first_for_lead = exists (select 1 from _firsts f where f.id = e.id)
   where e.lead_id = any(p_lead_ids);

  update leads l
     set status              = case when f.id is null then 'not_enrolled'::lead_status else 'enrolled'::lead_status end,
         first_enrollment_id = f.id,
         first_enrolled_on   = f.enrolled_on
    from leads l2 left join _firsts f on f.lead_id = l2.id
   where l.id = l2.id and l2.id = any(p_lead_ids);
end $$;

-- ---------------------------------------------------------------------
-- start_sync / finish_sync: wrap every pull so the sync log is complete
-- ---------------------------------------------------------------------
create or replace function start_sync(p_platform text, p_source text default 'api')
returns uuid language sql as $$
  insert into sync_runs (platform, source) values (p_platform, coalesce(p_source, 'api')) returning id
$$;

create or replace function finish_sync(p_run_id uuid, p_error text default null)
returns jsonb language plpgsql as $$
declare r sync_runs;
begin
  update sync_runs
     set finished_at = now(),
         status = case when p_error is null then 'success' else 'failed' end,
         error = p_error
   where id = p_run_id
  returning * into r;
  if not found then raise exception 'Sync run % not found', p_run_id; end if;
  perform log_activity('sync', 'finish_sync', 'sync_runs', p_run_id, to_jsonb(r) - 'id');
  return to_jsonb(r);
end $$;

-- ---------------------------------------------------------------------
-- ingest_enrollments: save a page of enrollments from the platform.
-- Accepts JSON rows from the API connector OR rows of a CSV export; field
-- names are matched loosely. Idempotent: rows are upserted by the
-- platform's enrollment id (or a hash of user+contact+sequence+time when
-- an export has no id), so ingesting the same data twice changes nothing.
-- Field names understood (any case/spacing):
--   enrollment id : enrollmentid, id, sequenceenrollmentid, recordid
--   SDR / user    : userid, ownerid, enrolledbyid, senderid | useremail, owneremail, senderemail
--                   | username, ownername, enrolledby, sendername, sdr, sdrname
--   contact       : email, contactemail, emailaddress, prospectemail | phone, phonenumber, mobile,
--                   mobilephone, mobilephonenumber, contactphone, directphone | linkedin, linkedinurl
--                   | contactname, name, fullname, firstname + lastname
--   sequence      : sequenceid, campaignid | sequencename, sequence, campaignname, campaign
--   when          : enrolledat, enrollmentdate, enrolleddate, enrolledon, createdat, addedat, date
--   status        : status, enrollmentstatus, state      deleted: deleted, isdeleted, archived
-- ---------------------------------------------------------------------
create or replace function ingest_enrollments(
  p_rows     jsonb,
  p_platform text default 'sequence_platform',
  p_run_id   uuid default null,
  p_actor    text default 'sync'
) returns jsonb language plpgsql as $$
declare
  v_total     integer;
  v_rejected  integer;
  v_new       integer := 0;
  v_updated   integer := 0;
  v_deleted   integer := 0;
  v_touched   uuid[];
  v_leads     uuid[];
  v_old_leads uuid[];
  v_matched   integer;
  v_outside   integer;
  v_unmapped  integer;
begin
  if p_rows is null or jsonb_typeof(p_rows) <> 'array' then
    raise exception 'p_rows must be a JSON array of enrollment objects';
  end if;
  v_total := jsonb_array_length(p_rows);

  drop table if exists _enr;
  create temporary table _enr on commit drop as
  with src as (
    select ord, r as raw, norm_keys(r) as n
      from jsonb_array_elements(p_rows) with ordinality as t(r, ord)
  ), m as (
    select ord, raw,
      coalesce(n->>'enrollmentid', n->>'sequenceenrollmentid', n->>'id', n->>'recordid')      as pid,
      coalesce(n->>'userid', n->>'ownerid', n->>'enrolledbyid', n->>'senderid',
               lower(coalesce(n->>'useremail', n->>'owneremail', n->>'senderemail', n->>'enrolledbyemail')),
               n->>'username', n->>'ownername', n->>'enrolledby', n->>'sendername',
               n->>'sdr', n->>'sdrname')                                                       as user_key,
      coalesce(n->>'username', n->>'ownername', n->>'enrolledby', n->>'sendername',
               n->>'sdr', n->>'sdrname')                                                       as user_name,
      lower(coalesce(n->>'useremail', n->>'owneremail', n->>'senderemail', n->>'enrolledbyemail')) as user_email,
      norm_email(coalesce(n->>'email', n->>'contactemail', n->>'emailaddress', n->>'prospectemail',
                          n->>'leademail'))                                                    as email,
      norm_phone(coalesce(n->>'phone', n->>'phonenumber', n->>'mobile', n->>'mobilephone',
                          n->>'mobilephonenumber', n->>'contactphone', n->>'directphone'))      as phone_digits,
      norm_linkedin(coalesce(n->>'linkedin', n->>'linkedinurl', n->>'contactlinkedin'))         as linkedin_norm,
      coalesce(n->>'contactname', n->>'fullname', n->>'name',
               nullif(btrim(concat_ws(' ', n->>'firstname', n->>'lastname')), ''))             as contact_name,
      coalesce(n->>'sequenceid', n->>'campaignid')                                             as sequence_id,
      coalesce(n->>'sequencename', n->>'sequence', n->>'campaignname', n->>'campaign')          as sequence_name,
      parse_ts(coalesce(n->>'enrolledat', n->>'enrollmentdate', n->>'enrolleddate', n->>'enrolledon',
                        n->>'createdat', n->>'addedat', n->>'date'))                           as enrolled_at,
      coalesce(n->>'status', n->>'enrollmentstatus', n->>'state')                              as status,
      lower(coalesce(n->>'deleted', n->>'isdeleted', n->>'archived', 'false'))
        in ('true','t','yes','y','1')                                                          as is_deleted
    from src
  )
  select m.*,
         coalesce(m.pid, 'h:' || md5(concat_ws('|', m.user_key, m.email, m.phone_digits, m.linkedin_norm,
                                               m.sequence_id, m.sequence_name, m.enrolled_at::text))) as platform_enrollment_id,
         (m.enrolled_at at time zone app_tz())::date as enrolled_on
    from m;

  -- reject rows without a time or any way to identify the contact
  delete from _enr where enrolled_at is null or (email is null and phone_digits is null and linkedin_norm is null);
  get diagnostics v_rejected = row_count;

  -- keep the last copy of each enrollment in this payload
  delete from _enr a using _enr b
   where a.platform_enrollment_id = b.platform_enrollment_id and a.ord < b.ord;

  -- platform users (new ones arrive unmapped)
  insert into sdr_platform_users (platform, platform_user_id, display_name, email)
  select distinct on (user_key) p_platform, user_key, user_name, user_email
    from _enr where user_key is not null
   order by user_key, ord desc
  on conflict (platform, platform_user_id) do update
     set display_name = coalesce(excluded.display_name, sdr_platform_users.display_name),
         email        = coalesce(excluded.email, sdr_platform_users.email),
         last_seen_at = now();

  -- leads currently linked to enrollments in this payload (their first enrollment may change)
  select coalesce(array_agg(distinct e.lead_id), '{}') into v_old_leads
    from enrollments e join _enr s
      on s.platform_enrollment_id = e.platform_enrollment_id and e.platform = p_platform
   where e.lead_id is not null;

  with up as (
    insert into enrollments as e
      (platform, platform_enrollment_id, platform_user_id, sdr_id, contact_name, email, phone_digits,
       linkedin_norm, sequence_id, sequence_name, enrolled_at, enrolled_on, status, is_deleted, raw,
       first_seen_run, last_seen_run)
    select p_platform, s.platform_enrollment_id, s.user_key, u.sdr_id, s.contact_name, s.email, s.phone_digits,
           s.linkedin_norm, s.sequence_id, s.sequence_name, s.enrolled_at, s.enrolled_on, s.status, s.is_deleted,
           s.raw, p_run_id, p_run_id
      from _enr s
      left join sdr_platform_users u on u.platform = p_platform and u.platform_user_id = s.user_key
    on conflict (platform, platform_enrollment_id) do update
       set platform_user_id = excluded.platform_user_id,
           sdr_id           = excluded.sdr_id,
           contact_name     = excluded.contact_name,
           email            = excluded.email,
           phone_digits     = excluded.phone_digits,
           linkedin_norm    = excluded.linkedin_norm,
           sequence_id      = excluded.sequence_id,
           sequence_name    = excluded.sequence_name,
           enrolled_at      = excluded.enrolled_at,
           enrolled_on      = excluded.enrolled_on,
           status           = excluded.status,
           is_deleted       = excluded.is_deleted,
           raw              = excluded.raw,
           last_seen_run    = coalesce(excluded.last_seen_run, e.last_seen_run),
           -- contact details changed -> match again
           lead_id          = case when (e.email, e.phone_digits, e.linkedin_norm)
                                    is distinct from (excluded.email, excluded.phone_digits, excluded.linkedin_norm)
                                   then null else e.lead_id end,
           matched_by       = case when (e.email, e.phone_digits, e.linkedin_norm)
                                    is distinct from (excluded.email, excluded.phone_digits, excluded.linkedin_norm)
                                   then null else e.matched_by end,
           updated_at       = now()
     where (e.platform_user_id, e.sdr_id, e.contact_name, e.email, e.phone_digits, e.linkedin_norm,
            e.sequence_id, e.sequence_name, e.enrolled_at, e.status, e.is_deleted)
           is distinct from
           (excluded.platform_user_id, excluded.sdr_id, excluded.contact_name, excluded.email,
            excluded.phone_digits, excluded.linkedin_norm, excluded.sequence_id, excluded.sequence_name,
            excluded.enrolled_at, excluded.status, excluded.is_deleted)
    returning e.id, (xmax = 0) as inserted, e.is_deleted
  )
  select coalesce(array_agg(id), '{}'),
         count(*) filter (where inserted),
         count(*) filter (where not inserted),
         count(*) filter (where is_deleted)
    into v_touched, v_new, v_updated, v_deleted
    from up;

  v_leads := match_enrollments(v_touched);
  perform recompute_lead_consumption(array(select distinct unnest(v_leads || v_old_leads)));

  select count(*) filter (where lead_id is not null),
         count(*) filter (where lead_id is null),
         count(*) filter (where sdr_id is null)
    into v_matched, v_outside, v_unmapped
    from enrollments where id = any(v_touched);

  if p_run_id is not null then
    update sync_runs
       set rows_read     = rows_read + v_total,
           rows_new      = rows_new + v_new,
           rows_updated  = rows_updated + v_updated,
           rows_rejected = rows_rejected + v_rejected,
           rows_deleted  = rows_deleted + v_deleted,
           matched       = matched + v_matched,
           outside_tam   = outside_tam + v_outside,
           unmapped      = unmapped + v_unmapped
     where id = p_run_id;
  end if;

  return jsonb_build_object(
    'read', v_total, 'new', v_new, 'updated', v_updated, 'unchanged', v_total - v_rejected - v_new - v_updated,
    'rejected', v_rejected, 'deleted', v_deleted, 'matched', v_matched, 'outside_tam', v_outside,
    'unmapped', v_unmapped, 'remaining_tam_now', (select count(*) from leads where status = 'not_enrolled'));
end $$;

-- ---------------------------------------------------------------------
-- mark_enrollments_deleted: for connectors that report deletions as a list of ids
-- ---------------------------------------------------------------------
create or replace function mark_enrollments_deleted(p_platform text, p_enrollment_ids text[], p_run_id uuid default null)
returns jsonb language plpgsql as $$
declare v_ids uuid[]; v_leads uuid[];
begin
  with up as (
    update enrollments set is_deleted = true, updated_at = now(), last_seen_run = coalesce(p_run_id, last_seen_run)
     where platform = p_platform and platform_enrollment_id = any(p_enrollment_ids) and not is_deleted
    returning id, lead_id)
  select coalesce(array_agg(id), '{}'), coalesce(array_agg(distinct lead_id) filter (where lead_id is not null), '{}')
    into v_ids, v_leads from up;
  perform recompute_lead_consumption(v_leads);
  if p_run_id is not null then
    update sync_runs set rows_deleted = rows_deleted + cardinality(v_ids) where id = p_run_id;
  end if;
  return jsonb_build_object('deleted', cardinality(v_ids), 'leads_back_in_tam',
    (select count(*) from leads where id = any(v_leads) and status = 'not_enrolled'));
end $$;

-- ---------------------------------------------------------------------
-- rematch_unmatched_enrollments: try "outside TAM" enrollments again
-- (called automatically after every list upload)
-- ---------------------------------------------------------------------
create or replace function rematch_unmatched_enrollments()
returns jsonb language plpgsql as $$
declare v_ids uuid[]; v_leads uuid[];
begin
  select coalesce(array_agg(id), '{}') into v_ids from enrollments where lead_id is null;
  if cardinality(v_ids) = 0 then return jsonb_build_object('checked', 0, 'matched', 0); end if;
  v_leads := match_enrollments(v_ids);
  perform recompute_lead_consumption(v_leads);
  return jsonb_build_object('checked', cardinality(v_ids),
    'matched', (select count(*) from enrollments where id = any(v_ids) and lead_id is not null));
end $$;

-- ---------------------------------------------------------------------
-- map_platform_user: link a platform user to an SDR (or unlink with null).
-- Their existing enrollments are re-attributed straight away.
-- ---------------------------------------------------------------------
create or replace function map_platform_user(p_platform text, p_platform_user_id text, p_sdr_id uuid, p_actor text default 'admin')
returns jsonb language plpgsql as $$
declare v_n integer;
begin
  if p_sdr_id is not null and not exists (select 1 from sdrs where id = p_sdr_id) then
    raise exception 'SDR % not found', p_sdr_id;
  end if;
  update sdr_platform_users set sdr_id = p_sdr_id
   where platform = p_platform and platform_user_id = p_platform_user_id;
  if not found then
    insert into sdr_platform_users (platform, platform_user_id, sdr_id) values (p_platform, p_platform_user_id, p_sdr_id);
  end if;
  update enrollments set sdr_id = p_sdr_id, updated_at = now()
   where platform = p_platform and platform_user_id = p_platform_user_id;
  get diagnostics v_n = row_count;
  perform log_activity(p_actor, 'map_user', 'sdrs', p_sdr_id,
    jsonb_build_object('platform', p_platform, 'platform_user_id', p_platform_user_id, 'enrollments_updated', v_n));
  return jsonb_build_object('enrollments_updated', v_n);
end $$;
