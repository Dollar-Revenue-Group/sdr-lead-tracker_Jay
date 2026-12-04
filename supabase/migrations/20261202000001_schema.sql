-- =====================================================================
-- SDR Lead Tracker — 001 core schema (v4)
-- The tracker never assigns leads. SDRs get leads through the sequence
-- enrollment platform; the tracker reads those enrollments and measures
-- lead stock (TAM), runway and usage.
--   TAM          = every lead in the uploaded lead lists
--   consumption  = a TAM lead's FIRST enrollment in a sequence
-- =====================================================================

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------------
-- Settings (key/value)
-- ---------------------------------------------------------------------
create table if not exists settings (
  key         text primary key,
  value       jsonb not null,
  description text,
  updated_at  timestamptz not null default now()
);

insert into settings (key, value, description) values
  ('timezone',                    '"America/New_York"', 'Timezone that decides what "today" is and which day an enrollment falls on (US Eastern)'),
  ('lookback_days',               '15',    'Working days used for each SDR''s daily rate'),
  ('target_days',                 '10',    'Target stock: enough TAM for this many working days'),
  ('low_days',                    '7',     'Runway (working days) below which stock is LOW'),
  ('critical_days',               '3',     'Runway (working days) below which stock is CRITICAL'),
  ('require_phone',               'true',  'Reject lead-list rows that have no phone number'),
  ('flag_threshold_pct',          '30',    'A day this % above/below the 15-day average is flagged high/low (to confirm)'),
  ('reverse_deleted_enrollments', 'true',  'An enrollment deleted in the platform no longer counts; its lead returns to Not enrolled (to confirm)')
on conflict (key) do nothing;

-- ---------------------------------------------------------------------
-- SDRs
-- ---------------------------------------------------------------------
create table if not exists sdrs (
  id         uuid primary key default gen_random_uuid(),
  full_name  text not null unique,
  email      text unique,
  is_active  boolean not null default true,
  created_at timestamptz not null default now()
);

-- ---------------------------------------------------------------------
-- Platform users -> SDRs. Every user seen in an enrollment is recorded;
-- sdr_id stays null (= unmapped, not counted for any SDR) until mapped.
-- ---------------------------------------------------------------------
create table if not exists sdr_platform_users (
  platform         text not null,
  platform_user_id text not null,            -- user id, else email, else name from the platform
  display_name     text,
  email            text,
  sdr_id           uuid references sdrs(id) on delete set null,
  first_seen_at    timestamptz not null default now(),
  last_seen_at     timestamptz not null default now(),
  primary key (platform, platform_user_id)
);

-- ---------------------------------------------------------------------
-- Company holidays (skipped in working-day maths, like Sat/Sun)
-- ---------------------------------------------------------------------
create table if not exists holidays (
  holiday_date date primary key,
  name         text not null
);

-- ---------------------------------------------------------------------
-- Lead lists — one row per CSV upload. Together they form the TAM.
-- ---------------------------------------------------------------------
create table if not exists lead_batches (
  id             uuid primary key default gen_random_uuid(),
  file_name      text not null,
  list_name      text,
  uploaded_by    text not null default 'admin',
  uploaded_at    timestamptz not null default now(),
  total_rows     integer not null default 0,
  inserted_rows  integer not null default 0,
  duplicate_rows integer not null default 0,
  invalid_rows   integer not null default 0,
  notes          text
);

-- ---------------------------------------------------------------------
-- Leads (TAM). status flips to 'enrolled' when the lead's first
-- (non-deleted) enrollment is found.
-- ---------------------------------------------------------------------
do $$ begin
  create type lead_status as enum ('not_enrolled','enrolled');
exception when duplicate_object then null; end $$;

create table if not exists leads (
  id                  uuid primary key default gen_random_uuid(),
  batch_id            uuid not null references lead_batches(id) on delete cascade,
  first_name          text,
  last_name           text,
  full_name           text,
  email               text,          -- lower-cased
  phone               text,
  phone_digits        text,          -- first number, digits only
  company             text,
  title               text,
  linkedin_url        text,
  linkedin_norm       text,          -- linkedin.com/in/xyz, lower-cased
  country             text,
  raw                 jsonb not null default '{}'::jsonb,
  dedupe_key          text not null unique,   -- e:<email> | p:<digits> | l:<linkedin>
  status              lead_status not null default 'not_enrolled',
  first_enrollment_id uuid,
  first_enrolled_on   date,
  created_at          timestamptz not null default now()
);
create index if not exists leads_status_idx   on leads (status);
create index if not exists leads_batch_idx    on leads (batch_id, status);
create index if not exists leads_email_idx    on leads (email)         where email is not null;
create index if not exists leads_phone_idx    on leads (phone_digits)  where phone_digits is not null;
create index if not exists leads_linkedin_idx on leads (linkedin_norm) where linkedin_norm is not null;
create index if not exists leads_first_on_idx on leads (first_enrolled_on);

-- ---------------------------------------------------------------------
-- Sync runs — one row per pull from the platform (API or CSV export)
-- ---------------------------------------------------------------------
create table if not exists sync_runs (
  id             uuid primary key default gen_random_uuid(),
  platform       text not null,
  source         text not null default 'api' check (source in ('api','csv','manual')),
  started_at     timestamptz not null default now(),
  finished_at    timestamptz,
  status         text not null default 'running' check (status in ('running','success','failed')),
  rows_read      integer not null default 0,
  rows_new       integer not null default 0,
  rows_updated   integer not null default 0,
  rows_rejected  integer not null default 0,
  rows_deleted   integer not null default 0,
  matched        integer not null default 0,
  outside_tam    integer not null default 0,
  unmapped       integer not null default 0,
  error          text
);
create index if not exists sync_runs_started_idx on sync_runs (started_at desc);

-- ---------------------------------------------------------------------
-- Enrollments — copied from the sequence platform. Stored once per
-- platform enrollment id, so re-syncing never double counts.
-- ---------------------------------------------------------------------
create table if not exists enrollments (
  id                     uuid primary key default gen_random_uuid(),
  platform               text not null,
  platform_enrollment_id text not null,
  platform_user_id       text,
  sdr_id                 uuid references sdrs(id) on delete set null,   -- from sdr_platform_users
  contact_name           text,
  email                  text,
  phone_digits           text,
  linkedin_norm          text,
  sequence_id            text,
  sequence_name          text,
  enrolled_at            timestamptz not null,
  enrolled_on            date not null,          -- enrolled_at as a US Eastern date
  status                 text,                   -- raw platform status (active, finished, unenrolled...)
  is_deleted             boolean not null default false,
  lead_id                uuid references leads(id) on delete set null,
  matched_by             text check (matched_by in ('email','phone','linkedin')),
  is_first_for_lead      boolean not null default false,
  raw                    jsonb not null default '{}'::jsonb,
  first_seen_run         uuid references sync_runs(id) on delete set null,
  last_seen_run          uuid references sync_runs(id) on delete set null,
  created_at             timestamptz not null default now(),
  updated_at             timestamptz not null default now(),
  unique (platform, platform_enrollment_id)
);
create index if not exists enrollments_day_idx   on enrollments (enrolled_on);
create index if not exists enrollments_sdr_idx   on enrollments (sdr_id, enrolled_on);
create index if not exists enrollments_lead_idx  on enrollments (lead_id);
create index if not exists enrollments_user_idx  on enrollments (platform, platform_user_id);
create index if not exists enrollments_email_idx on enrollments (email) where lead_id is null;

alter table leads drop constraint if exists leads_first_enrollment_fk;
alter table leads add constraint leads_first_enrollment_fk
  foreign key (first_enrollment_id) references enrollments(id) on delete set null;

-- ---------------------------------------------------------------------
-- Activity log — audit trail of every write
-- ---------------------------------------------------------------------
create table if not exists activity_log (
  id          bigint generated always as identity primary key,
  occurred_at timestamptz not null default now(),
  actor       text not null,           -- 'admin', 'sync', ...
  action      text not null,           -- 'import_batch', 'ingest_enrollments', 'map_user', ...
  entity      text,
  entity_id   uuid,
  details     jsonb not null default '{}'::jsonb
);
create index if not exists activity_log_time_idx on activity_log (occurred_at desc);
