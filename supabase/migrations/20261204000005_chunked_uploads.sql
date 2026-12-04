-- =====================================================================
-- SDR Lead Tracker — 005 chunked list uploads + platform name setting
-- * import_lead_batch gains p_batch_id: the web app sends big CSVs in
--   chunks of 2,000 rows that all land in ONE upload record.
-- * settings.platform_name: the name used for the sequence platform's
--   enrollments (CSV imports and the API connector must use the same one).
-- =====================================================================

insert into settings (key, value, description) values
  ('platform_name', '"sequence_platform"', 'Name stored on every enrollment from the sequence platform (CSV import and API connector must match)')
on conflict (key) do nothing;

drop function if exists import_lead_batch(text, jsonb, text, text, text);

create or replace function import_lead_batch(
  p_file_name text,
  p_rows      jsonb,
  p_list_name text default null,
  p_notes     text default null,
  p_actor     text default 'admin',
  p_batch_id  uuid default null      -- append this chunk to an existing upload (large files are sent in chunks)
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

  if p_batch_id is null then
    insert into lead_batches (file_name, list_name, notes, uploaded_by, total_rows)
    values (p_file_name, p_list_name, p_notes, coalesce(p_actor, 'admin'), v_total)
    returning id into v_batch_id;
  else
    update lead_batches set total_rows = total_rows + v_total where id = p_batch_id returning id into v_batch_id;
    if v_batch_id is null then raise exception 'Upload % not found', p_batch_id; end if;
  end if;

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
     set inserted_rows  = inserted_rows + v_inserted,
         duplicate_rows = duplicate_rows + (v_valid - v_inserted),
         invalid_rows   = invalid_rows + (v_total - v_valid)
   where id = v_batch_id;

  -- enrollments that arrived before this list was uploaded
  v_rematch := rematch_unmatched_enrollments();

  perform log_activity(p_actor, 'import_batch', 'lead_batches', v_batch_id,
    jsonb_build_object('file_name', p_file_name, 'total', v_total, 'inserted', v_inserted,
                       'duplicates', v_valid - v_inserted, 'invalid', v_total - v_valid,
                       'rematched_enrollments', v_rematch->'matched'));

  return jsonb_build_object(
    'batch_id', v_batch_id, 'chunk_total', v_total, 'total', v_total, 'inserted', v_inserted,
    'duplicates', v_valid - v_inserted, 'invalid', v_total - v_valid,
    'already_enrolled_now', (select count(*) from leads where batch_id = v_batch_id and status = 'enrolled'),
    'remaining_tam_now', (select count(*) from leads where status = 'not_enrolled'));
end $$;

grant execute on function import_lead_batch(text, jsonb, text, text, text, uuid) to authenticated;
revoke execute on function import_lead_batch(text, jsonb, text, text, text, uuid) from anon;
