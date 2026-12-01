#!/usr/bin/env bash
# Spins up a throwaway local Postgres database, applies all migrations + seed,
# and runs the end-to-end backend test. Usage: bash tests/run_local.sh
set -euo pipefail
cd "$(dirname "$0")/.."

DB=sdr_lead_tracker_test
PSQL="psql -X -q -v ON_ERROR_STOP=1 -d $DB"

dropdb --if-exists "$DB"
createdb "$DB"

# Supabase roles, so the security migration applies exactly as in production
psql -X -q -d "$DB" -c "do \$\$ begin
  if not exists (select from pg_roles where rolname='anon') then create role anon nologin; end if;
  if not exists (select from pg_roles where rolname='authenticated') then create role authenticated nologin; end if;
end \$\$;"

for f in supabase/migrations/*.sql; do echo "applying $f"; $PSQL -f "$f"; done
$PSQL -f supabase/seed.sql

# CSV -> JSON (the frontend does the same with PapaParse)
FIX=tests/fixtures/sample_apollo_export.csv
ROWS1=$(python3 scripts/csv_to_json.py "$FIX")
ROWS2=$(python3 - "$FIX" <<'EOF'
import csv, json, sys
rows = list(csv.DictReader(open(sys.argv[1])))[:100]           # 100 already-uploaded leads
for i in range(50):                                            # + 50 brand-new leads
    rows.append({"first_name": "New", "last_name": f"Lead{i}", "email": f"new.lead{i}@example.org",
                 "Phone Number": f"+1 444 555 {1000+i}", "Company": "Newco"})
print(json.dumps(rows))
EOF
)

$PSQL -v rows1="$ROWS1" -v rows2="$ROWS2" -f tests/test_backend.sql
