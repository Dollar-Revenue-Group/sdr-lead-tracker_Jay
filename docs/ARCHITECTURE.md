# SDR Lead Tracker — Backend (v4)

The tracker shows lead stock (TAM), how many days it will last, and how fast the SDRs
(Regina Hirsch, Alexander Skodras, Duane Berry, Jimmy Oaks) use leads. It does **not** assign
leads: SDRs get leads through the sequence enrollment platform, and the tracker reads those
enrollments on a schedule.

- One-page visual: [`architecture-one-pager.html`](architecture-one-pager.html), with a PNG and PDF alongside it
- How to connect the platform: [`SYNC.md`](SYNC.md)

## Stack

| Layer | Choice |
|---|---|
| Database + API | Supabase (Postgres). Tables, views and functions are exposed through Supabase's REST API. |
| Logic | Postgres functions, so every client follows the same rules |
| Analytics | Postgres views, which are always current and need no cron jobs |
| Sync | A scheduled job (n8n or a Supabase function) calls the platform API, then `ingest_enrollments` |
| Front end | Web app, tested from GitHub (`staging` branch) first, then released on Netlify |

```mermaid
flowchart LR
  CSV[Lead list CSV] -->|import_lead_batch| DB[(Supabase)]
  PLAT[Sequence platform API] -->|scheduled sync: start_sync → ingest_enrollments → finish_sync| DB
  DB -->|views| FE[Web app: daily usage, TAM, SDRs, lists, sync]
```

## Data model

| Table | One row per | Notes |
|---|---|---|
| `lead_batches` | uploaded lead list | total / new / duplicate / invalid counts |
| `leads` | TAM lead | `status` is `not_enrolled` or `enrolled`; `first_enrollment_id`, `first_enrolled_on`; normalised email / phone / LinkedIn for matching |
| `enrollments` | enrollment in the platform | unique on (`platform`, `platform_enrollment_id`); SDR; contact; sequence; `enrolled_on` (US Eastern date); `status`; `is_deleted`; matched `lead_id`; `is_first_for_lead` |
| `sdr_platform_users` | platform user | maps to an SDR. New users arrive unmapped and aren't counted for any SDR until mapped. |
| `sync_runs` | sync run | read / new / updated / rejected / deleted / matched / outside-TAM / unmapped counts, plus the error if it failed |
| `sdrs`, `holidays`, `settings`, `activity_log` | | |

## Functions (RPC)

| Function | Purpose |
|---|---|
| `import_lead_batch(file_name, rows, list_name, notes, actor, batch_id)` | Upload a lead list. Column names are matched loosely, rows with no phone are rejected, and duplicates are matched on email, then phone, then LinkedIn, against every list. Afterwards, enrollments that were outside TAM are re-matched against the new leads. Pass `batch_id` to append a chunk to the same upload; the web app sends large files in chunks of 2,000 rows. |
| `start_sync(platform, source)` → run id | Opens a sync run. |
| `ingest_enrollments(rows, platform, run_id)` | Saves a page of enrollments from the API or a CSV export. It is idempotent (it upserts by platform ID, or by a hash when the data has no ID), records platform users, maps SDRs, matches each enrollment to a TAM lead, and recomputes which enrollment is each lead's first. |
| `mark_enrollments_deleted(platform, ids, run_id)` | Marks enrollments as deleted in the platform. Their leads go back to Not enrolled. |
| `finish_sync(run_id, error)` | Closes the run as success or failed. |
| `map_platform_user(platform, user_id, sdr_id)` | Maps a platform user to an SDR and re-attributes their enrollments. |
| `rematch_unmatched_enrollments()` | Retries enrollments that are outside TAM. It runs automatically after every list upload. |
| `runway_forecast(days)` | Day-by-day projection of remaining TAM. |

## Views (what the screens read)

| View | Screen |
|---|---|
| `v_team_runway` | Dashboard KPI row and TAM & runway: remaining and total TAM, % used, team rate, used today, last working day, change, week- and month-to-date vs pace, runway, run-out date, target, leads to add, weekly need, status, outside-TAM and unmapped counts, last sync |
| `v_usage_daily_team`, `v_usage_daily_sdr` | Daily usage chart and SDR × day grid |
| `v_usage_analytics` | Per day, for each SDR and the team: vs previous day, 7- and 15-day averages, same weekday last week, % vs average, and flags (`high` / `low` / `zero`) |
| `v_sdr_stats` | SDR table and SDR view: today, last day, 15-day totals, daily rate, 7-day average, trend, consume ratio, rate vs team average, share of today, re-enrollments, last flag |
| `v_tam_burn_daily` / `_weekly` / `_monthly` | TAM burn: per period, vs previous period, cumulative % of TAM used, and whether the period is still in progress |
| `v_burn_by_list` | Lead lists: size, used, remaining, % used, used today / this week / this month, 15-day daily average |
| `v_day_detail` | Day detail: the enrollments behind a day |
| `v_sync_status`, `v_platform_users` | Sync & settings |

## Definitions

- **TAM** = every lead in the uploaded lists. **Remaining TAM** = leads not enrolled yet.
- **Leads used (a day)** = TAM leads whose first enrollment falls on that day, credited to the SDR who made it. Re-enrollments add to the SDR's load (`enrollments`) but not to TAM burn.
- **SDR daily rate** = leads used over the last 15 completed working days, divided by the working days in that window since the SDR's first activity. A day with no usage counts as 0.
- **Team rate** = the sum of the active SDRs' rates. **Runway** = remaining TAM ÷ team rate, in working days.
- **Target stock** = team rate × 10. Status is Critical under 3 days, Low under 7, Healthy, or At target at 10 or more.
- **Consume ratio** = the SDR's share of the team's enrollments over 15 days, plus their rate vs the team average per SDR. *(Definition to confirm.)*
- **Flags** = a day 30% or more above or below the 15-day average is `high` or `low`; a working day with nothing used is `zero`. Flags need 5 or more prior working days and are never set for today. *(The 30% threshold is a setting to confirm.)*
- **Deleted enrollments** don't count, and the lead returns to the TAM. *(Rule to confirm; the setting is `reverse_deleted_enrollments`.)*
- **Days:** US Eastern time. Working days are Monday to Friday, minus `holidays`.

## Access

Signed-in users of the web app can read and write. The public anon key alone gets nothing. The sync uses the `service_role` key on the server only.

## Testing

`bash tests/run_local.sh` creates a throwaway Postgres database, applies the migrations and seed, and runs `tests/test_backend.sql`. That test covers:

- list import and dedupe
- 15 working days of simulated platform enrollments, sent in pages
- idempotent re-sync
- rates, consume ratio and flags
- unmapped users and mapping them
- deletions
- a late list re-matching outside-TAM enrollments
- CSV exports with no IDs
- every view

## Web app (`web/`)

Static HTML/JS in DRG branding: dark #0E0E0E, a green-to-lime gradient (#1BDF4D → #D9E021) and Montserrat. The charts use 4 SDR colours validated for colour-blind separation on the dark surface. Sign-in uses Supabase email and password; `?demo=1` shows a read-only sample.

| Screen | Reads | Writes |
|---|---|---|
| Daily usage | `v_team_runway`, `v_sdr_stats`, `v_usage_daily_sdr`, `v_usage_analytics`, `v_burn_by_list`, `v_day_detail` (when you click a day) | |
| TAM & runway | `v_team_runway`, `runway_forecast(10)` | |
| TAM burn | `v_tam_burn_daily` / `_weekly` / `_monthly` | |
| SDRs | `v_sdr_stats`, `v_usage_analytics` | |
| Lead lists | `v_burn_by_list` | `import_lead_batch` (in chunks) |
| Sync | `v_sync_status`, `settings.platform_name` | `start_sync` → `ingest_enrollments` (1,000 rows per call) → `finish_sync` |
| Settings | `v_platform_users`, `sdrs`, `holidays`, `settings` | `map_platform_user`, `sdrs`, `holidays`, `settings` |
