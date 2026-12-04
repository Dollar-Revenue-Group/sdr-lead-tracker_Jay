# SDR Lead Tracker

DRG's internal tracker for calling leads. It shows how much lead stock (TAM) is left, how many days it will last, and how fast each SDR uses leads, measured day by day, week by week and month by month. It reads enrollments from the sequence enrollment platform and never assigns leads itself.

- Architecture, one page: `docs/architecture-one-pager.html` (also as `.png` and `.pdf`)
- Backend reference: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)
- Connecting the platform: [docs/SYNC.md](docs/SYNC.md)
- Database: `supabase/migrations/` (apply in order), then `supabase/seed.sql`
- Local test: `bash tests/run_local.sh` (needs a local Postgres)
- Web app: `web/`, static HTML/JS in DRG branding (Supabase JS, Chart.js, PapaParse from CDNs, no build step)
  - Run locally: `cd web && python3 -m http.server 8765`, then open http://localhost:8765
  - Sample-data mode, no login and read-only: open `?demo=1`. The snapshot is rebuilt with `bash scripts/export_demo.sh`.

## Environments

- **Database:** Supabase project "SDR Lead Tracker" in the Techjays (TJ) organisation, ref `uzxrvxxtnisfzrzahhxy`, region us-east-1. Migrations 001–004 and the seed were applied on 4 Dec 2026, and 005 (chunked uploads) after it, all through the SQL editor.

- **Staging web app (GitHub Pages):** https://dollar-revenue-group.github.io/sdr-lead-tracker_Jay/ (sample data: add `?demo=1`). The `gh-pages` branch is the `web/` folder of `staging`. To update it: `git subtree split --prefix=web -b gh-pages-build && git push -f origin gh-pages-build:gh-pages`

## Branches

- `staging`: work in progress and testing
- `gh-pages`: built from `web/` on `staging` (GitHub Pages)
- `main`: released, and goes to Netlify once staging is signed off

## Status

- [x] Backend v4: schema, list import, enrollment sync and matching, usage analytics, TAM burn, runway and forecast, tests
- [x] Deployed to Supabase (Techjays), with a rolled-back smoke test passing
- [ ] Platform connector (waiting on which platform, and API access)
- [x] Web app on staging: Daily usage dashboard, TAM & runway, TAM burn, SDRs, Lead lists (CSV upload), Sync (enrollment CSV import), Settings
- [ ] Logins created in Supabase Auth, public sign-ups turned off
- [ ] Hosting: Netlify, once staging is signed off
