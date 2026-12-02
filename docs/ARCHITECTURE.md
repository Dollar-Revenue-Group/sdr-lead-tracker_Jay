# SDR Lead Tracker — Backend Architecture

An internal intelligence system for tracking the calling leads DRG assigns to its SDRs
(Regina Hirsch, Alexander Skodras, Duane Berry, Jimmy Oaks): what was uploaded, what was
assigned to whom, how fast each SDR uses their leads, and how many days of leads are left.

**Phase 1 (this repo now):** backend database + API. **Phase 2:** web frontend.
Assignment is **manual only**: each SDR is assigned separately. The visual process flow is in `docs/architecture.html`, with a PNG copy beside it.

## Stack

| Layer | Choice | Why |
|---|---|---|
| Database + API | **Supabase (Postgres)** | Same as the ATS and the DRG data vault. Supabase exposes every table, view and function as a REST API automatically, so no separate server is needed. |
| Business logic | Postgres functions (RPC) | Rules live in one place and every screen calls the same functions. |
| Analytics | Postgres views | Always current with no cron jobs. The frontend just reads them. |
| Frontend (phase 2) | HTML/JS on Netlify, with Supabase Auth login | Same pattern as the ATS. CSVs are parsed in the browser with PapaParse. |

No data providers or CRM are connected. Leads come in only through CSV upload. There is **no usage logging**: every lead assigned to an SDR counts as consumed on the day it was assigned, and returned leads stop counting.

```mermaid
flowchart LR
  CSV[Lead CSV] -->|PapaParse in browser| FE[Web app<br/>Netlify]
  FE -->|rpc import_lead_batch| DB[(Supabase Postgres)]
  FE -->|rpc assign_leads (manual, one SDR)| DB
  FE -->|rpc return_assignment (undo)| DB
  DB -->|views: v_team_runway, v_sdr_stats, ...| FE
```

## Data model

```mermaid
erDiagram
  lead_batches ||--o{ leads : contains
  sdrs ||--o{ assignments : receives
  assignments ||--o{ leads : "links (pool assignments)"
  lead_batches ||--o{ assignments : "optional source"
```

| Table | One row per | Key columns |
|---|---|---|
| `sdrs` | SDR | name, email, `is_active` |
| `lead_batches` | CSV upload | file name, optional source label, list name, total / inserted / duplicate / invalid counts |
| `leads` | lead in the pool | contact fields, original CSV row (`raw`), `dedupe_key`, `status` (available → assigned), assigned SDR |
| `assignments` | manual handover of N leads to one SDR on a date | `lead_count`, `returned_count`, `net_count`, `status` (active / partially_returned / reverted), `source` = `pool` or `count_only` |
| `assignment_returns` | undo | count returned, reason (required), who, when. Append-only. |
| `holidays` | company holiday | excluded from working-day maths, along with Saturday and Sunday |
| `settings` | tunable | timezone (**US Eastern**), consumption-rate lookback (**15 working days**), target stock (**10 days**), Low under **7 days**, Critical under **3 days**, require phone (**on**) |
| `activity_log` | write action | who did what and when. Append-only. |

## API (RPC functions)

| Function | What it does |
|---|---|
| `import_lead_batch(p_file_name, p_rows, p_source, p_list_name, p_notes)` | Takes the CSV rows as JSON. Matches headers loosely, so "First Name", "first_name" and "FirstName" all work, and the common variants of the email, phone and LinkedIn column names are recognised. If a cell holds several phone numbers, the first one is used. Dedupes within the file and against everything already uploaded, using email, then phone, then LinkedIn. Rejects rows with no phone. Returns `{total, inserted, duplicates, invalid, pool_available_now}`. |
| `assign_leads(p_sdr_id, p_count, p_assigned_on, p_from_pool, p_batch_id, p_allow_partial, p_notes)` | Assigns N leads to one SDR. By default it pulls the oldest available leads from the pool (first in, first out). If the pool is short it fails, unless `p_allow_partial` is set. With `p_from_pool = false` it records a count only. |
| `return_assignment(p_assignment_id, p_reason, p_count)` | Undo. Returns some or all of an assignment to the pool. A reason is required. The count can't be more than what's still on the assignment. The admin confirms the SDR hasn't called the returned leads. For pool assignments, the leads go back to Available in their original queue place, last-assigned first. The assignment is kept with a new status, and the return is recorded in `assignment_returns` and the activity log. |
| `runway_forecast(p_days)` | Projects stock day by day for the next N working days. |

## Analytics (views)

| View | Answers |
|---|---|
| `v_team_runway` | Headline KPIs: pool available, team daily rate, assigned today / this week / this month, runway in working days, projected run-out date, weekly requirement, target stock (rate × 10 days), leads needed to reach target, and status (Critical under 3 days, Low under 7, Healthy, At target at 10 or more). |
| `runway_forecast(n)` | "Will our leads last 1 day, 2 days, 3 days?" Opening stock, projected use, closing stock, % covered, and the cumulative leads still to source, for each working day. |
| `v_sdr_stats` | Per SDR: net assigned, returned, today / this week / this month, days assigned, first and last assignment date, daily rate (15 working days), average per assigned day, and share of all leads assigned. |
| `v_daily_activity` / `v_daily_team` | Day-by-day assigned vs used, per SDR and for the team. |
| `v_weekly_summary` | Week-by-week totals and average use per day, per SDR. |
| `v_batch_stats` | Per CSV upload: inserted, duplicates, invalid, still available, % consumed. |
| `v_pool_by_source` | Available leads broken down by source and list. |

### Key definitions

- **Consumption** = leads assigned (net of returns). Nobody logs usage.
- **SDR daily rate** = net leads assigned over the last 15 completed working days, divided by the working days in that window since the SDR's first assignment. A day with no assignment counts as 0, so a batch meant to last several days is spread across them. Today isn't included.
- **Team rate** = the sum of the active SDRs' daily rates.
- **Runway** = leads in the pool ÷ team rate, in working days (Monday to Friday, minus holidays). Target stock is the team rate × 10. Status is Critical under 3 days and Low under 7.
- **Today** = the current date in US Eastern time.

## Security

- Row Level Security is on for every table. Only signed-in Supabase Auth users can read or write, so the public anon key alone gets nothing.
- The activity log is append-only.

## Testing

`bash tests/run_local.sh` creates a throwaway local Postgres database, applies all migrations and the seed, and runs `tests/test_backend.sql`. That test covers CSV import and dedupe, re-upload overlap, manual assignment, pool exhaustion, rate maths (including multi-day batches), partial and full undo, and every view.

## Roadmap

1. **Frontend:** dashboard (KPIs and runway), manual assignment screen, returns (undo), CSV upload with a preview, and history.
