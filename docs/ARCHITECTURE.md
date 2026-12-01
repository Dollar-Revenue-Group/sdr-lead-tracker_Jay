# SDR Lead Tracker — Backend Architecture

An internal intelligence system for tracking the calling leads DRG assigns to its SDRs
(Regina Hirsch, Alexander Skodras, Duane Berry, Jimmy Oaks): what was uploaded, what was
assigned to whom, how fast each SDR uses their leads, and how many days of leads are left.

**Phase 1 (this repo now):** backend database + API. **Phase 2:** web frontend.
**Phase 3:** auto-assignment agent (and HubSpot sync for usage).

## Stack

| Layer | Choice | Why |
|---|---|---|
| Database + API | **Supabase (Postgres)** | Same as the ATS and the DRG data vault. Supabase exposes every table, view and function as a REST API automatically, so no separate server is needed. |
| Business logic | Postgres functions (RPC) | Rules live in one place and the frontend, n8n or the future agent all call the same functions. |
| Analytics | Postgres views | Always current with no cron jobs. The frontend just reads them. |
| Frontend (phase 2) | HTML/JS on Netlify, with Supabase Auth login | Same pattern as the ATS. CSVs are parsed in the browser with PapaParse. |
| Automation (phase 3) | n8n or a Python agent using the `service_role` key | It calls the same `assign_leads` / `log_usage` functions, with `p_actor = 'agent'`. |

```mermaid
flowchart LR
  CSV[CSV export<br/>Apollo / Clay / Prospeo /<br/>Forager / Moltsets / HubSpot] -->|PapaParse in browser| FE[Web app<br/>Netlify]
  FE -->|rpc import_lead_batch| DB[(Supabase Postgres)]
  FE -->|rpc assign_leads / assign_daily_split| DB
  FE -->|rpc log_usage| DB
  DB -->|views: v_team_runway, v_sdr_stats, ...| FE
  AGENT[Future agent / n8n] -.->|same RPCs, actor=agent| DB
  HS[HubSpot calls] -.->|future: auto usage sync| AGENT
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
| `data_providers` | source | Apollo, Clay, Prospeo, Forager and Moltsets (data providers) and HubSpot (CRM). Every upload must name one. |
| `sdrs` | SDR | name, email, `daily_target` (optional), `is_active` |
| `lead_batches` | CSV upload | file name, source (a provider), list name, total / inserted / duplicate / invalid counts |
| `leads` | lead in the pool | contact fields, `hubspot_contact_id` (HubSpot Record ID, when the CSV has one), original CSV row (`raw`), `dedupe_key`, `status` (available → assigned), assigned SDR |
| `assignments` | handover of N leads to an SDR on a date | `lead_count`, `source` = `pool` (real leads pulled), `manual` (count only), or `agent` |
| `usage_logs` | SDR per day | `leads_used`, plus optional dials, connects and meetings booked |
| `holidays` | company holiday | excluded from working-day maths, along with Saturday and Sunday |
| `settings` | tunable | timezone (**US Eastern**), default daily target (**400 per SDR**), lookback window (10 working days), buffer / critical thresholds (5 / 2 days), require phone (**on**) |
| `activity_log` | write action | who did what and when (Jay or the agent). Append-only. |

## API (RPC functions)

| Function | What it does |
|---|---|
| `import_lead_batch(p_file_name, p_rows, p_source, p_list_name, p_notes)` | Takes the CSV rows as JSON. The source must be a known provider. Matches headers loosely, so "First Name", "first_name" and "FirstName" all work, and the Apollo, Clay, Prospeo, Forager, Moltsets and HubSpot names for email, phone, LinkedIn and Record ID are recognised. If a cell holds several phone numbers, the first one is used. Dedupes within the file and against everything already uploaded, using email, then phone, then LinkedIn. Rejects rows with no phone. Returns `{total, inserted, duplicates, invalid, pool_available_now}`. |
| `assign_leads(p_sdr_id, p_count, p_assigned_on, p_from_pool, p_batch_id, p_allow_partial, p_notes)` | Assigns N leads to one SDR. By default it pulls the oldest available leads from the pool (first in, first out). If the pool is short it fails, unless `p_allow_partial` is set. With `p_from_pool = false` it records a count only. |
| `assign_daily_split(p_allocations, p_assigned_on, p_from_pool)` | Assigns the whole day's split in one call, e.g. `[{"sdr_id":…,"count":60}, …]`. All or nothing: if the pool can't cover the total, nothing is assigned. |
| `delete_assignment(p_assignment_id)` | Undoes a mistaken assignment. Its leads go back into the pool. |
| `log_usage(p_sdr_id, p_leads_used, p_usage_date, p_dials, p_connects, p_meetings_booked, p_notes)` | Records how many leads an SDR used that day. Logging the same SDR and day again overwrites it, so corrections are easy. |
| `runway_forecast(p_days)` | Projects stock day by day for the next N working days. |

## Analytics (views)

| View | Answers |
|---|---|
| `v_team_runway` | Headline KPIs: pool available, leads in SDRs' hands, team daily burn, runway in working days, projected run-out date, weekly requirement, shortfall for the next 5 days, leads needed to reach the buffer, and status (healthy / low / critical). |
| `runway_forecast(n)` | "Will our leads last 1 day, 2 days, 3 days?" Opening stock, projected use, closing stock, % covered, and the cumulative leads still to source, for each working day. |
| `v_sdr_stats` | Per SDR: total assigned and used, in hand, today / this week / this month, average daily use, days in hand, utilisation %, share of total assigned, connect rate, and data warnings. |
| `v_daily_activity` / `v_daily_team` | Day-by-day assigned vs used, per SDR and for the team. |
| `v_weekly_summary` | Week-by-week totals and average use per day, per SDR. |
| `v_batch_stats` | Per CSV upload: inserted, duplicates, invalid, still available, % consumed. |
| `v_pool_by_source` | Available leads broken down by source and list. |
| `v_provider_stats` | Provider quality: per provider, rows uploaded, new unique callable leads %, duplicate %, no-phone or invalid %, and available vs assigned. Shows which provider is worth the credits. |

### Key definitions

- **In hand** = leads assigned to an SDR minus leads they have logged as used.
- **Daily burn** = an SDR's average leads used per logged day, over the last 10 working days. Until an SDR has usage logged, their target is used instead (`burn_basis = 'target'`, default 400 per day, so 1,600 a day for the team and 8,000 a week).
- **Runway** = (pool + in hand) ÷ team daily burn, in working days (Monday to Friday, minus holidays).
- **Today** = the current date in US Eastern time.

## Security

- Row Level Security is on for every table. Only signed-in Supabase Auth users can read or write, so the public anon key alone gets nothing.
- The activity log is append-only.
- The future agent uses the `service_role` key, which stays server-side and is never shipped to the browser.

## Testing

`bash tests/run_local.sh` creates a throwaway local Postgres database, applies all migrations and the seed, and runs `tests/test_backend.sql`. That test covers CSV import and dedupe, re-upload overlap, daily splits, pool exhaustion, usage corrections, undo, and every view.

## Roadmap

1. **Frontend:** dashboard (KPIs and runway), daily assignment screen, usage logging, CSV upload with a preview, and history.
2. **HubSpot sync:** pull SDR call activity from HubSpot so usage doesn't need manual entry, and push assigned leads into HubSpot with the SDR as contact owner. Matching uses `hubspot_contact_id` or email.
3. **Agent:** each morning, read `v_sdr_stats`, decide each SDR's split from their burn rate and what they still have in hand, call `assign_daily_split`, and alert on Slack or Google Chat when runway is low.
