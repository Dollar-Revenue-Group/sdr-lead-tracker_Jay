# SDR Lead Tracker — Backend Architecture

An internal intelligence system for tracking the calling leads DRG assigns to its SDRs
(Regina Hirsch, Alexander Skodras, Duane Berry, Jimmy Oaks): what was uploaded, what was
assigned to whom, how fast each SDR uses their leads, and how many days of leads are left.

**Phase 1 (this repo now):** backend database + API. **Phase 2:** web frontend.
Assignment is **manual only**: Jay assigns each SDR separately. The visual process flow is in `docs/architecture.html`, with a PNG copy beside it.

## Stack

| Layer | Choice | Why |
|---|---|---|
| Database + API | **Supabase (Postgres)** | Same as the ATS and the DRG data vault. Supabase exposes every table, view and function as a REST API automatically, so no separate server is needed. |
| Business logic | Postgres functions (RPC) | Rules live in one place and every screen calls the same functions. |
| Analytics | Postgres views | Always current with no cron jobs. The frontend just reads them. |
| Frontend (phase 2) | HTML/JS on Netlify, with Supabase Auth login | Same pattern as the ATS. CSVs are parsed in the browser with PapaParse. |

No data providers or CRM are connected. Leads come in only through CSV upload, and usage is logged by hand.

```mermaid
flowchart LR
  CSV[Lead CSV] -->|PapaParse in browser| FE[Web app<br/>Netlify]
  FE -->|rpc import_lead_batch| DB[(Supabase Postgres)]
  FE -->|rpc assign_leads (manual, one SDR)| DB
  FE -->|rpc return_assignment (undo)| DB
  FE -->|rpc log_usage| DB
  DB -->|views: v_team_runway, v_sdr_stats, ...| FE
```

## Data model

```mermaid
erDiagram
  lead_batches ||--o{ leads : contains
  sdrs ||--o{ assignments : receives
  assignments ||--o{ leads : "links (pool assignments)"
  sdrs ||--o{ usage_logs : logs
  lead_batches ||--o{ assignments : "optional source"
```

| Table | One row per | Key columns |
|---|---|---|
| `sdrs` | SDR | name, email, `is_active` |
| `lead_batches` | CSV upload | file name, optional source label, list name, total / inserted / duplicate / invalid counts |
| `leads` | lead in the pool | contact fields, original CSV row (`raw`), `dedupe_key`, `status` (available → assigned), assigned SDR |
| `assignments` | manual handover of N leads to one SDR on a date | `lead_count`, `returned_count`, `net_count`, `status` (active / partially_returned / reverted), `source` = `pool` or `count_only` |
| `assignment_returns` | undo | count returned, reason (required), who, when. Append-only. |
| `usage_logs` | SDR per day | `leads_used`, plus optional dials, connects and meetings booked |
| `holidays` | company holiday | excluded from working-day maths, along with Saturday and Sunday |
| `settings` | tunable | timezone (**US Eastern**), burn-rate lookback (**15 working days**), target stock (**10 days**), Low under **7 days**, Critical under **3 days**, require phone (**on**) |
| `activity_log` | write action | who did what and when. Append-only. |

## API (RPC functions)

| Function | What it does |
|---|---|
| `import_lead_batch(p_file_name, p_rows, p_source, p_list_name, p_notes)` | Takes the CSV rows as JSON. Matches headers loosely, so "First Name", "first_name" and "FirstName" all work, and the common variants of the email, phone and LinkedIn column names are recognised. If a cell holds several phone numbers, the first one is used. Dedupes within the file and against everything already uploaded, using email, then phone, then LinkedIn. Rejects rows with no phone. Returns `{total, inserted, duplicates, invalid, pool_available_now}`. |
| `assign_leads(p_sdr_id, p_count, p_assigned_on, p_from_pool, p_batch_id, p_allow_partial, p_notes)` | Assigns N leads to one SDR. By default it pulls the oldest available leads from the pool (first in, first out). If the pool is short it fails, unless `p_allow_partial` is set. With `p_from_pool = false` it records a count only. |
| `return_assignment(p_assignment_id, p_reason, p_count)` | Undo. Returns some or all of an assignment to the pool. A reason is required. The count can't be more than what's still on the assignment, or more than the SDR's unused leads in hand. For pool assignments, the leads go back to Available in their original queue place, last-assigned first. The assignment is kept with a new status, and the return is recorded in `assignment_returns` and the activity log. |
| `log_usage(p_sdr_id, p_leads_used, p_usage_date, p_dials, p_connects, p_meetings_booked, p_notes)` | Records how many leads an SDR used that day. Logging the same SDR and day again overwrites it, so corrections are easy. |
| `runway_forecast(p_days)` | Projects stock day by day for the next N working days. |

## Analytics (views)

| View | Answers |
|---|---|
| `v_team_runway` | Headline KPIs: pool available, leads in SDRs' hands, team daily burn, runway in working days, projected run-out date, weekly requirement, target stock (burn × 10 days), leads needed to reach target, and status (Critical under 3 days, Low under 7, else Healthy). |
| `runway_forecast(n)` | "Will our leads last 1 day, 2 days, 3 days?" Opening stock, projected use, closing stock, % covered, and the cumulative leads still to source, for each working day. |
| `v_sdr_stats` | Per SDR: total assigned and used, in hand, today / this week / this month, average daily use, days in hand, utilisation %, share of total assigned, connect rate, and data warnings. |
| `v_daily_activity` / `v_daily_team` | Day-by-day assigned vs used, per SDR and for the team. |
| `v_weekly_summary` | Week-by-week totals and average use per day, per SDR. |
| `v_batch_stats` | Per CSV upload: inserted, duplicates, invalid, still available, % consumed. |
| `v_pool_by_source` | Available leads broken down by source and list. |

### Key definitions

- **In hand** = leads assigned to an SDR minus leads they have logged as used.
- **Daily burn** = an SDR's average leads used per logged day, over the last 15 working days. There is no default target. An SDR with no usage logged yet has no burn rate and is left out of the runway maths until they do.
- **Runway** = (pool + in hand) ÷ team daily burn, in working days (Monday to Friday, minus holidays).
- **Today** = the current date in US Eastern time.

## Security

- Row Level Security is on for every table. Only signed-in Supabase Auth users can read or write, so the public anon key alone gets nothing.
- The activity log is append-only.

## Testing

`bash tests/run_local.sh` creates a throwaway local Postgres database, applies all migrations and the seed, and runs `tests/test_backend.sql`. That test covers CSV import and dedupe, re-upload overlap, daily splits, pool exhaustion, usage corrections, undo, and every view.

## Roadmap

1. **Frontend:** dashboard (KPIs and runway), daily assignment screen, usage logging, CSV upload with a preview, and history.
