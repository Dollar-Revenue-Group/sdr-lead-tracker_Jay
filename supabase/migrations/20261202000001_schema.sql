-- =====================================================================
-- SDR Lead Tracker — 001 core schema
-- Tracks: SDRs, uploaded lead batches (CSVs), the lead pool,
-- daily assignments to SDRs, and daily lead consumption (usage).
-- =====================================================================

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------------
-- App settings (key/value) — tunables used by the analytics layer
-- ---------------------------------------------------------------------
create table if not exists settings (
  key         text primary key,
  value       jsonb not null,
  description text,
  updated_at  timestamptz not null default now()
);

insert into settings (key, value, description) values
  ('timezone',             '"America/New_York"', 'Timezone used to decide what "today" is (US Eastern)'),
  ('default_daily_target', '400',            'Leads per SDR per working day, used until an SDR has real usage history'),
  ('usage_lookback_days',  '10',             'Working days of usage history used to compute the average daily burn'),
  ('buffer_days',          '5',              'Runway (working days) below which inventory is flagged LOW'),
  ('critical_days',        '2',              'Runway (working days) below which inventory is flagged CRITICAL'),
  ('require_phone',        'true',           'Reject CSV rows that have no phone number (calling leads need one)')
on conflict (key) do nothing;

-- ---------------------------------------------------------------------
-- SDRs
-- ---------------------------------------------------------------------
create table if not exists sdrs (
  id           uuid primary key default gen_random_uuid(),
  full_name    text not null unique,
  email        text unique,
  daily_target integer check (daily_target is null or daily_target > 0), -- null = use settings.default_daily_target
  is_active    boolean not null default true,
  started_on   date,
  created_at   timestamptz not null default now()
);

-- ---------------------------------------------------------------------
-- Company holidays (excluded from working-day runway maths, along with Sat/Sun)
-- ---------------------------------------------------------------------
create table if not exists holidays (
  holiday_date date primary key,
  name         text not null
);

-- ---------------------------------------------------------------------
-- Data providers & CRM — every CSV upload must name one of these as its source
-- ---------------------------------------------------------------------
create table if not exists data_providers (
  name       text primary key,
  kind       text not null default 'data_provider' check (kind in ('data_provider','crm','other')),
  is_active  boolean not null default true,
  created_at timestamptz not null default now()
);

insert into data_providers (name, kind) values
  ('Apollo',   'data_provider'),
  ('Clay',     'data_provider'),
  ('Prospeo',  'data_provider'),
  ('Forager',  'data_provider'),
  ('Moltsets', 'data_provider'),
  ('HubSpot',  'crm')
on conflict (name) do nothing;

-- ---------------------------------------------------------------------
-- Lead batches — one row per CSV upload
-- ---------------------------------------------------------------------
create table if not exists lead_batches (
  id             uuid primary key default gen_random_uuid(),
  file_name      text not null,
  source         text not null references data_providers(name) on update cascade,
  list_name      text,                 -- segment / campaign / ICP label
  uploaded_by    text not null default 'jay',
  uploaded_at    timestamptz not null default now(),
  total_rows     integer not null default 0,
  inserted_rows  integer not null default 0,
  duplicate_rows integer not null default 0,
  invalid_rows   integer not null default 0,
  notes          text
);

-- ---------------------------------------------------------------------
-- Assignments — one row each time leads are handed to an SDR
-- source = 'pool'   -> specific leads pulled from the lead pool (linked via leads.assignment_id)
--          'manual' -> count-only record (leads handed over outside this system)
--          'agent'  -> created by the future auto-assignment agent
-- ---------------------------------------------------------------------
create table if not exists assignments (
  id          uuid primary key default gen_random_uuid(),
  sdr_id      uuid not null references sdrs(id) on delete restrict,
  assigned_on date not null,
  lead_count  integer not null check (lead_count > 0),
  source      text not null default 'pool' check (source in ('pool','manual','agent')),
  batch_id    uuid references lead_batches(id) on delete set null,
  notes       text,
  created_by  text not null default 'jay',
  created_at  timestamptz not null default now()
);
create index if not exists assignments_sdr_date_idx on assignments (sdr_id, assigned_on);
create index if not exists assignments_date_idx     on assignments (assigned_on);

-- ---------------------------------------------------------------------
-- Leads — the pool. A lead is 'available' until assigned.
-- ---------------------------------------------------------------------
do $$ begin
  create type lead_status as enum ('available','assigned','used','returned');
exception when duplicate_object then null; end $$;

create table if not exists leads (
  id              uuid primary key default gen_random_uuid(),
  batch_id        uuid not null references lead_batches(id) on delete cascade,
  first_name      text,
  last_name       text,
  full_name       text,
  email           text,
  phone           text,
  company         text,
  title           text,
  linkedin_url    text,
  country         text,
  hubspot_contact_id text,                             -- HubSpot Record ID, when the CSV has one (for future CRM sync)
  raw             jsonb not null default '{}'::jsonb,  -- full original CSV row
  dedupe_key      text not null unique,                -- e:<email> | p:<digits> | l:<linkedin>
  status          lead_status not null default 'available',
  assigned_sdr_id uuid references sdrs(id) on delete set null,
  assignment_id   uuid references assignments(id) on delete set null,
  assigned_at     timestamptz,
  created_at      timestamptz not null default now()
);
create index if not exists leads_status_idx     on leads (status, created_at);
create index if not exists leads_batch_idx      on leads (batch_id, status);
create index if not exists leads_assignment_idx on leads (assignment_id);
create index if not exists leads_sdr_idx        on leads (assigned_sdr_id);
create index if not exists leads_hubspot_idx    on leads (hubspot_contact_id) where hubspot_contact_id is not null;

-- ---------------------------------------------------------------------
-- Usage logs — how many leads each SDR consumed per day (one row per SDR per day)
-- ---------------------------------------------------------------------
create table if not exists usage_logs (
  id              uuid primary key default gen_random_uuid(),
  sdr_id          uuid not null references sdrs(id) on delete restrict,
  usage_date      date not null,
  leads_used      integer not null default 0 check (leads_used >= 0),
  dials           integer check (dials >= 0),
  connects        integer check (connects >= 0),
  meetings_booked integer check (meetings_booked >= 0),
  notes           text,
  logged_by       text not null default 'jay',
  updated_at      timestamptz not null default now(),
  unique (sdr_id, usage_date)
);
create index if not exists usage_logs_date_idx on usage_logs (usage_date);

-- ---------------------------------------------------------------------
-- Activity log — audit trail of every write (human or agent)
-- ---------------------------------------------------------------------
create table if not exists activity_log (
  id          bigint generated always as identity primary key,
  occurred_at timestamptz not null default now(),
  actor       text not null,           -- 'jay', 'agent', ...
  action      text not null,           -- 'import_batch', 'assign', 'log_usage', ...
  entity      text,
  entity_id   uuid,
  details     jsonb not null default '{}'::jsonb
);
create index if not exists activity_log_time_idx on activity_log (occurred_at desc);
