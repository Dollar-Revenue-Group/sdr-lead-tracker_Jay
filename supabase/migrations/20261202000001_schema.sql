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
  ('usage_lookback_days',  '15',             'Working days of usage history used to compute the average daily burn rate'),
  ('target_days',          '10',             'Target stock: enough leads for this many working days of use'),
  ('low_days',             '7',              'Runway (working days) below which stock is flagged LOW'),
  ('critical_days',        '3',              'Runway (working days) below which stock is flagged CRITICAL'),
  ('require_phone',        'true',           'Reject CSV rows that have no phone number (calling leads need one)')
on conflict (key) do nothing;

-- ---------------------------------------------------------------------
-- SDRs
-- ---------------------------------------------------------------------
create table if not exists sdrs (
  id           uuid primary key default gen_random_uuid(),
  full_name    text not null unique,
  email        text unique,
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
-- Lead batches — one row per CSV upload
-- ---------------------------------------------------------------------
create table if not exists lead_batches (
  id             uuid primary key default gen_random_uuid(),
  file_name      text not null,
  source         text,                 -- optional free-text label for where the list came from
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
-- Assignments — one row each time Jay manually hands leads to an SDR
-- source = 'pool'       -> specific leads pulled from the lead pool (linked via leads.assignment_id)
--          'count_only' -> a count only (leads handed over outside this system)
-- returned_count = leads later sent back to the pool (see assignment_returns)
-- ---------------------------------------------------------------------
create table if not exists assignments (
  id          uuid primary key default gen_random_uuid(),
  sdr_id      uuid not null references sdrs(id) on delete restrict,
  assigned_on date not null,
  lead_count  integer not null check (lead_count > 0),
  returned_count integer not null default 0,
  net_count   integer generated always as (lead_count - returned_count) stored,
  status      text generated always as (
                case when returned_count = 0 then 'active'
                     when returned_count = lead_count then 'reverted'
                     else 'partially_returned' end) stored,
  source      text not null default 'pool' check (source in ('pool','count_only')),
  batch_id    uuid references lead_batches(id) on delete set null,
  notes       text,
  created_by  text not null default 'jay',
  created_at  timestamptz not null default now(),
  check (returned_count between 0 and lead_count)
);
create index if not exists assignments_sdr_date_idx on assignments (sdr_id, assigned_on);
create index if not exists assignments_date_idx     on assignments (assigned_on);

-- ---------------------------------------------------------------------
-- Assignment returns — every undo (full or partial), with its reason
-- ---------------------------------------------------------------------
create table if not exists assignment_returns (
  id             uuid primary key default gen_random_uuid(),
  assignment_id  uuid not null references assignments(id) on delete restrict,
  returned_count integer not null check (returned_count > 0),
  reason         text not null check (length(btrim(reason)) > 0),
  returned_by    text not null default 'jay',
  returned_at    timestamptz not null default now()
);
create index if not exists assignment_returns_assignment_idx on assignment_returns (assignment_id);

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
-- Activity log — audit trail of every write
-- ---------------------------------------------------------------------
create table if not exists activity_log (
  id          bigint generated always as identity primary key,
  occurred_at timestamptz not null default now(),
  actor       text not null,           -- who did it, e.g. 'jay'
  action      text not null,           -- 'import_batch', 'assign', 'log_usage', ...
  entity      text,
  entity_id   uuid,
  details     jsonb not null default '{}'::jsonb
);
create index if not exists activity_log_time_idx on activity_log (occurred_at desc);
