-- =====================================================================
-- SDR Lead Tracker — 002 functions (RPC endpoints)
-- Every write the frontend makes goes through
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
  p_source    text default null,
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
      coalesce(n->>'country', n->>'personcountry', n->>'contactcountry')              as country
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
                     title, linkedin_url, country, raw, dedupe_key)
  select distinct on (dedupe_key)
         v_batch_id, first_name, last_name,
         coalesce(full_name, nullif(btrim(concat_ws(' ', first_name, last_name)), '')),
         email, phone, company, title, linkedin_url, country, raw, dedupe_key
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
-- assign_leads: MANUAL assignment — Jay hands N leads to one SDR for a given day.
-- There is no automatic or bulk split: each SDR is assigned separately by Jay.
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
    values (p_sdr_id, v_day, p_count, 'count_only', p_batch_id, p_notes, coalesce(p_actor,'jay'))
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
    values (p_sdr_id, v_day, v_take, 'pool', p_batch_id, p_notes, coalesce(p_actor,'jay'))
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
-- sdr_in_hand: leads an SDR holds that they have not logged as used
-- ---------------------------------------------------------------------
create or replace function sdr_in_hand(p_sdr_id uuid)
returns integer language sql stable as $$
  select (coalesce((select sum(net_count) from assignments where sdr_id = p_sdr_id), 0)
        - coalesce((select sum(leads_used) from usage_logs where sdr_id = p_sdr_id), 0))::int
$$;

-- ---------------------------------------------------------------------
-- return_assignment: UNDO — send some or all of an assignment back to the pool
--
-- Process:
--  1. Jay picks the assignment and enters how many leads to return
--     (blank = everything still outstanding on it) and a reason (required).
--  2. Checks: the assignment exists and still has leads outstanding; the count
--     is between 1 and what is outstanding; and the SDR still holds at least
--     that many unused leads (in hand). Leads an SDR has already logged as used
--     can't be taken back.
--  3. Pool assignments: that many of the assignment's leads go back to
--     Available, unlinked from the SDR. The last leads in the SDR's list go back
--     first, because an SDR works from the top. Each lead keeps its original
--     upload time, so it returns to its old place in the queue.
--     Count-only assignments: only the numbers change, as there are no lead
--     records to move.
--  4. The assignment is never deleted. Its returned_count goes up, and its
--     status becomes 'partially_returned' or 'reverted'. A row in
--     assignment_returns records the count, the reason, who did it and when.
--  5. The activity log records the return, and every total, runway figure and
--     forecast uses the assignment's net count from then on.
-- ---------------------------------------------------------------------
create or replace function return_assignment(
  p_assignment_id uuid,
  p_reason        text,
  p_count         integer default null,   -- null = return everything outstanding
  p_actor         text    default 'jay'
) returns jsonb language plpgsql as $$
declare
  v_row       assignments;
  v_remaining integer;
  v_count     integer;
  v_in_hand   integer;
  v_moved     integer := 0;
  v_name      text;
begin
  if p_reason is null or length(btrim(p_reason)) = 0 then
    raise exception 'A reason is required to return leads';
  end if;

  select * into v_row from assignments where id = p_assignment_id for update;
  if not found then raise exception 'Assignment % not found', p_assignment_id; end if;

  v_remaining := v_row.lead_count - v_row.returned_count;
  if v_remaining = 0 then raise exception 'This assignment has already been fully returned'; end if;

  v_count := coalesce(p_count, v_remaining);
  if v_count < 1 or v_count > v_remaining then
    raise exception 'You can return between 1 and % leads from this assignment', v_remaining;
  end if;

  v_in_hand := sdr_in_hand(v_row.sdr_id);
  if v_count > v_in_hand then
    select full_name into v_name from sdrs where id = v_row.sdr_id;
    raise exception '% has only % unused leads in hand, so % cannot be returned. Return % or fewer.',
      v_name, greatest(v_in_hand, 0), v_count, greatest(v_in_hand, 0);
  end if;

  if v_row.source = 'pool' then
    with picked as (
      select id from leads
       where assignment_id = p_assignment_id and status = 'assigned'
       order by created_at desc, id desc
       limit v_count
       for update
    )
    update leads l
       set status = 'available', assigned_sdr_id = null, assignment_id = null, assigned_at = null
      from picked where l.id = picked.id;
    get diagnostics v_moved = row_count;
  end if;

  update assignments set returned_count = returned_count + v_count where id = p_assignment_id;

  insert into assignment_returns (assignment_id, returned_count, reason, returned_by)
  values (p_assignment_id, v_count, btrim(p_reason), coalesce(p_actor, 'jay'));

  perform log_activity(p_actor, 'return_assignment', 'assignments', p_assignment_id,
    jsonb_build_object('sdr_id', v_row.sdr_id, 'assigned_on', v_row.assigned_on,
                       'returned', v_count, 'leads_back_in_pool', v_moved, 'reason', btrim(p_reason)));

  return jsonb_build_object(
    'assignment_id', p_assignment_id,
    'returned', v_count,
    'leads_back_in_pool', v_moved,
    'still_assigned', v_remaining - v_count,
    'status', (select status from assignments where id = p_assignment_id),
    'pool_available_now', (select count(*) from leads where status = 'available'));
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
