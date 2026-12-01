-- =====================================================================
-- SDR Lead Tracker — 002 functions (RPC endpoints)
-- Every write the frontend (and later the agent) makes goes through
-- one of these functions, so the rules live in one place.
-- Call from the frontend with supabase.rpc('<name>', {...}).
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

create or replace function app_today()
returns date language sql stable as $$
  select (now() at time zone coalesce(
            (select value #>> '{}' from settings where key = 'timezone'), 'UTC'))::date
$$;

create or replace function is_working_day(p_day date)
returns boolean language sql stable as $$
  select extract(isodow from p_day) < 6
     and not exists (select 1 from holidays h where h.holiday_date = p_day)
$$;

-- The date that is p_n working days after p_start (p_n = 0 -> p_start itself if working)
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

create or replace function log_activity(p_actor text, p_action text, p_entity text, p_entity_id uuid, p_details jsonb)
returns void language sql as $$
  insert into activity_log (actor, action, entity, entity_id, details)
  values (coalesce(p_actor, 'jay'), p_action, p_entity, p_entity_id, coalesce(p_details, '{}'::jsonb))
$$;

-- ---------------------------------------------------------------------
-- import_lead_batch: CSV upload
-- The frontend parses the CSV (PapaParse) and sends the rows as a JSON array
-- of objects keyed by the CSV headers. Header names are matched loosely
-- ("First Name", "first_name", "FirstName" all work).
-- Dedupes within the file and against every lead already in the database.
-- ---------------------------------------------------------------------
create or replace function import_lead_batch(
  p_file_name text,
  p_rows      jsonb,
  p_source    text,
  p_list_name text default null,
  p_notes     text default null,
  p_actor     text default 'jay'
) returns jsonb language plpgsql as $$
declare
  v_batch_id   uuid;
  v_total      integer;
  v_valid      integer;
  v_inserted   integer;
  v_req_phone  boolean := setting_bool('require_phone', true);
begin
  if p_rows is null or jsonb_typeof(p_rows) <> 'array' then
    raise exception 'p_rows must be a JSON array of row objects';
  end if;

  if not exists (select 1 from data_providers where name = p_source and is_active) then
    raise exception 'Unknown source "%". Use one of: %', p_source,
      (select string_agg(name, ', ' order by name) from data_providers where is_active);
  end if;

  v_total := jsonb_array_length(p_rows);

  insert into lead_batches (file_name, source, list_name, notes, uploaded_by, total_rows)
  values (p_file_name, p_source, p_list_name, p_notes, coalesce(p_actor,'jay'), v_total)
  returning id into v_batch_id;

  drop table if exists _staged;
  create temporary table _staged on commit drop as
  with src as (
    select ord, r as raw,
           (select coalesce(jsonb_object_agg(regexp_replace(lower(k), '[^a-z0-9]', '', 'g'),
                                             nullif(btrim(v), '')), '{}'::jsonb)
              from jsonb_each_text(r) as e(k, v)) as n
    from jsonb_array_elements(p_rows) with ordinality as t(r, ord)
  ), mapped as (
    select ord, raw,
      coalesce(n->>'firstname', n->>'first')                                         as first_name,
      coalesce(n->>'lastname',  n->>'last', n->>'surname')                            as last_name,
      coalesce(n->>'fullname',  n->>'name', n->>'contactname')                        as full_name,
      lower(coalesce(n->>'email', n->>'emailaddress', n->>'workemail', n->>'contactemail',
                     n->>'businessemail', n->>'primaryemail'))                        as email,
      coalesce(n->>'phone', n->>'phonenumber', n->>'mobile', n->>'mobilephone', n->>'mobilenumber',
               n->>'mobilephonenumber', n->>'cellphone', n->>'cell', n->>'personphone',
               n->>'directphone', n->>'directdial', n->>'directnumber', n->>'workphone',
               n->>'workdirectphone', n->>'phonenumbers', n->>'phones',
               n->>'corporatephone', n->>'companyphone', n->>'otherphone')            as phone,
      coalesce(n->>'company', n->>'companyname', n->>'account', n->>'accountname',
               n->>'organization', n->>'organizationname')                            as company,
      coalesce(n->>'title', n->>'jobtitle', n->>'position')                           as title,
      coalesce(n->>'linkedin', n->>'linkedinurl', n->>'personlinkedinurl',
               n->>'linkedinprofile', n->>'linkedinprofileurl')                       as linkedin_url,
      coalesce(n->>'country', n->>'personcountry', n->>'contactcountry')              as country,
      coalesce(n->>'recordid', n->>'hubspotrecordid', n->>'hubspotcontactid',
               n->>'contactid', n->>'hsobjectid')                                     as hubspot_contact_id
    from src
  )
  select m.*,
         nullif(regexp_replace(split_part(coalesce(m.phone,''), ',', 1), '[^0-9]', '', 'g'), '') as phone_digits,
         case
           when m.email ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then 'e:' || m.email
           when length(regexp_replace(split_part(coalesce(m.phone,''), ',', 1), '[^0-9]', '', 'g')) >= 7
             then 'p:' || regexp_replace(split_part(m.phone, ',', 1), '[^0-9]', '', 'g')
           when m.linkedin_url is not null
             then 'l:' || lower(regexp_replace(m.linkedin_url, '^https?://(www\.)?|/+$', '', 'g'))
         end as dedupe_key
  from mapped m;

  -- valid = has an identifier, and has a phone if require_phone is on
  delete from _staged
   where dedupe_key is null
      or (v_req_phone and (phone_digits is null or length(phone_digits) < 7));
  get diagnostics v_valid = row_count;     -- rows removed (invalid)
  v_valid := v_total - v_valid;            -- rows remaining (valid)

  insert into leads (batch_id, first_name, last_name, full_name, email, phone, company,
                     title, linkedin_url, country, hubspot_contact_id, raw, dedupe_key)
  select distinct on (dedupe_key)
         v_batch_id, first_name, last_name,
         coalesce(full_name, nullif(btrim(concat_ws(' ', first_name, last_name)), '')),
         email, phone, company, title, linkedin_url, country, hubspot_contact_id, raw, dedupe_key
    from _staged
   order by dedupe_key, ord
  on conflict (dedupe_key) do nothing;
  get diagnostics v_inserted = row_count;

  update lead_batches
     set inserted_rows  = v_inserted,
         duplicate_rows = v_valid - v_inserted,
         invalid_rows   = v_total - v_valid
   where id = v_batch_id;

  perform log_activity(p_actor, 'import_batch', 'lead_batches', v_batch_id,
    jsonb_build_object('file_name', p_file_name, 'total', v_total, 'inserted', v_inserted,
                       'duplicates', v_valid - v_inserted, 'invalid', v_total - v_valid));

  return jsonb_build_object(
    'batch_id',   v_batch_id,
    'total',      v_total,
    'inserted',   v_inserted,
    'duplicates', v_valid - v_inserted,
    'invalid',    v_total - v_valid,
    'pool_available_now', (select count(*) from leads where status = 'available'));
end $$;

-- ---------------------------------------------------------------------
-- assign_leads: hand N leads to an SDR for a given day
--   p_from_pool = true  -> pulls the oldest available leads (FIFO), optionally only from p_batch_id
--   p_from_pool = false -> count-only record (leads given outside the system)
--   p_allow_partial     -> if the pool is short, assign what is there instead of failing
-- ---------------------------------------------------------------------
create or replace function assign_leads(
  p_sdr_id        uuid,
  p_count         integer,
  p_assigned_on   date    default null,
  p_from_pool     boolean default true,
  p_batch_id      uuid    default null,
  p_allow_partial boolean default false,
  p_notes         text    default null,
  p_actor         text    default 'jay'
) returns jsonb language plpgsql as $$
declare
  v_day       date := coalesce(p_assigned_on, app_today());
  v_available integer;
  v_take      integer;
  v_assign_id uuid;
begin
  if p_count is null or p_count <= 0 then raise exception 'Lead count must be greater than 0'; end if;
  if not exists (select 1 from sdrs where id = p_sdr_id and is_active) then
    raise exception 'SDR % not found or inactive', p_sdr_id;
  end if;

  if not p_from_pool then
    insert into assignments (sdr_id, assigned_on, lead_count, source, batch_id, notes, created_by)
    values (p_sdr_id, v_day, p_count, 'manual', p_batch_id, p_notes, coalesce(p_actor,'jay'))
    returning id into v_assign_id;
    v_take := p_count;
  else
    select count(*) into v_available from leads
     where status = 'available' and (p_batch_id is null or batch_id = p_batch_id);

    if v_available = 0 then raise exception 'No available leads in the pool'; end if;
    if v_available < p_count and not p_allow_partial then
      raise exception 'Only % leads available in the pool, % requested', v_available, p_count;
    end if;
    v_take := least(v_available, p_count);

    insert into assignments (sdr_id, assigned_on, lead_count, source, batch_id, notes, created_by)
    values (p_sdr_id, v_day, v_take,
            case when coalesce(p_actor,'jay') = 'agent' then 'agent' else 'pool' end,
            p_batch_id, p_notes, coalesce(p_actor,'jay'))
    returning id into v_assign_id;

    with picked as (
      select id from leads
       where status = 'available' and (p_batch_id is null or batch_id = p_batch_id)
       order by created_at, id
       limit v_take
       for update skip locked
    )
    update leads l
       set status = 'assigned', assigned_sdr_id = p_sdr_id,
           assignment_id = v_assign_id, assigned_at = now()
      from picked where l.id = picked.id;
  end if;

  perform log_activity(p_actor, 'assign', 'assignments', v_assign_id,
    jsonb_build_object('sdr_id', p_sdr_id, 'count', v_take, 'requested', p_count,
                       'assigned_on', v_day, 'from_pool', p_from_pool));

  return jsonb_build_object('assignment_id', v_assign_id, 'assigned', v_take,
                            'requested', p_count, 'assigned_on', v_day,
                            'pool_available_now', (select count(*) from leads where status = 'available'));
end $$;

-- ---------------------------------------------------------------------
-- assign_daily_split: assign to several SDRs in one go
-- p_allocations = [{"sdr_id": "...", "count": 120}, ...]
-- All-or-nothing: if the pool can't cover the total, nothing is assigned.
-- ---------------------------------------------------------------------
create or replace function assign_daily_split(
  p_allocations jsonb,
  p_assigned_on date    default null,
  p_from_pool   boolean default true,
  p_notes       text    default null,
  p_actor       text    default 'jay'
) returns jsonb language plpgsql as $$
declare
  a        jsonb;
  v_total  integer;
  v_pool   integer;
  results  jsonb := '[]'::jsonb;
begin
  select coalesce(sum((x->>'count')::int), 0) into v_total from jsonb_array_elements(p_allocations) x;
  if p_from_pool then
    select count(*) into v_pool from leads where status = 'available';
    if v_pool < v_total then
      raise exception 'Pool has % leads, split needs %', v_pool, v_total;
    end if;
  end if;
  for a in select * from jsonb_array_elements(p_allocations) loop
    if coalesce((a->>'count')::int, 0) > 0 then
      results := results || assign_leads((a->>'sdr_id')::uuid, (a->>'count')::int,
                                         p_assigned_on, p_from_pool, null, false, p_notes, p_actor);
    end if;
  end loop;
  return jsonb_build_object('total_assigned', v_total, 'assignments', results);
end $$;

-- ---------------------------------------------------------------------
-- delete_assignment: undo a mistaken assignment; its leads go back to the pool
-- ---------------------------------------------------------------------
create or replace function delete_assignment(p_assignment_id uuid, p_actor text default 'jay')
returns jsonb language plpgsql as $$
declare v_returned integer; v_row assignments;
begin
  select * into v_row from assignments where id = p_assignment_id;
  if not found then raise exception 'Assignment % not found', p_assignment_id; end if;

  update leads set status = 'available', assigned_sdr_id = null, assignment_id = null, assigned_at = null
   where assignment_id = p_assignment_id and status = 'assigned';
  get diagnostics v_returned = row_count;

  delete from assignments where id = p_assignment_id;
  perform log_activity(p_actor, 'delete_assignment', 'assignments', p_assignment_id,
    jsonb_build_object('sdr_id', v_row.sdr_id, 'lead_count', v_row.lead_count,
                       'assigned_on', v_row.assigned_on, 'returned_to_pool', v_returned));
  return jsonb_build_object('deleted', p_assignment_id, 'returned_to_pool', v_returned);
end $$;

-- ---------------------------------------------------------------------
-- log_usage: record (or correct) how many leads an SDR used on a day.
-- Upsert: calling it again for the same SDR + day overwrites that day.
-- ---------------------------------------------------------------------
create or replace function log_usage(
  p_sdr_id          uuid,
  p_leads_used      integer,
  p_usage_date      date    default null,
  p_dials           integer default null,
  p_connects        integer default null,
  p_meetings_booked integer default null,
  p_notes           text    default null,
  p_actor           text    default 'jay'
) returns jsonb language plpgsql as $$
declare v_day date := coalesce(p_usage_date, app_today()); v_id uuid;
begin
  if p_leads_used is null or p_leads_used < 0 then raise exception 'leads_used must be >= 0'; end if;
  if not exists (select 1 from sdrs where id = p_sdr_id) then raise exception 'SDR % not found', p_sdr_id; end if;

  insert into usage_logs (sdr_id, usage_date, leads_used, dials, connects, meetings_booked, notes, logged_by)
  values (p_sdr_id, v_day, p_leads_used, p_dials, p_connects, p_meetings_booked, p_notes, coalesce(p_actor,'jay'))
  on conflict (sdr_id, usage_date) do update
     set leads_used = excluded.leads_used, dials = excluded.dials, connects = excluded.connects,
         meetings_booked = excluded.meetings_booked, notes = excluded.notes,
         logged_by = excluded.logged_by, updated_at = now()
  returning id into v_id;

  perform log_activity(p_actor, 'log_usage', 'usage_logs', v_id,
    jsonb_build_object('sdr_id', p_sdr_id, 'usage_date', v_day, 'leads_used', p_leads_used));
  return jsonb_build_object('usage_log_id', v_id, 'usage_date', v_day, 'leads_used', p_leads_used);
end $$;
