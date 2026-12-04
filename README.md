# SDR Lead Tracker

DRG's internal system for tracking the calling leads assigned to SDRs: uploads, daily
assignments, consumption, and how many days of leads are left.

- Process flow (visual): [docs/architecture.html](docs/architecture.html) / `docs/SDR-Lead-Tracker-Architecture-v4-draft.png`
- Architecture, data model, API and analytics: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)
- Database migrations: `supabase/migrations/`
- Seed data (SDR roster): `supabase/seed.sql`
- Local test: `bash tests/run_local.sh` (needs a local Postgres)

## Deploying the backend to Supabase

Use either option:

1. **Supabase CLI:** run `supabase link --project-ref <ref>` and then `supabase db push`.
   After that, run `supabase/seed.sql` in the SQL editor.
2. **SQL editor:** paste the files in `supabase/migrations/` in order, then paste `seed.sql`.

## Status

- [x] Phase 1: backend (schema, RPC API, analytics views, tests)
- [ ] Phase 2: web frontend
