#!/bin/sh
# Concatenates the SQL files into one script to paste in the Supabase SQL editor, then runs resolution once.
cd "$(dirname "$0")/../supabase"
{ for f in 01_schema 02_normalise 03_resolve 04_views 05_security 06_seed 07_segments 08_write_api; do echo "-- ===== $f.sql"; cat "$f.sql"; echo; done
  echo "select resolve_identities();"; } > setup_all.sql
echo "supabase/setup_all.sql: $(wc -c < setup_all.sql) bytes"
