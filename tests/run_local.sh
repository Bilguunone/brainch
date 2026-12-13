#!/usr/bin/env bash
# Run the engine tests against a throwaway local Postgres (needs pgvector installed).
# Usage: tests/run_local.sh   (PSQL defaults to `sudo -u postgres psql`)
set -euo pipefail
cd "$(dirname "$0")/.."
PSQL=${PSQL:-"sudo -u postgres psql"}
DB=brainch_test

$PSQL -q -c "drop database if exists $DB" -c "create database $DB" >/dev/null
run() { $PSQL -q -v ON_ERROR_STOP=1 -d "$DB" -f "$1" >/dev/null; }

run tests/local_supabase_stub.sql
for f in supabase/migrations/*.sql; do run "$f"; done
for t in tests/*_test.sql; do $PSQL -q -v ON_ERROR_STOP=1 -d "$DB" -f "$t"; done
echo "engine tests passed"
