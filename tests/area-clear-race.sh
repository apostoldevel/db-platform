#!/bin/bash
# Run on an initialized disposable database (the script commits): ./tests/area-clear-race.sh <dbname> [psql args]
# An expired area whose validity another session extends, uncommitted, while clear_area runs must survive the clear.
set -u
DB="${1:?database name}"; shift
PSQL=(psql -U kernel -d "$DB" -X -q -At -v ON_ERROR_STOP=1 "$@")
NAME="clear-race-$RANDOM$RANDOM"

AREA=$("${PSQL[@]}" <<SQL
SELECT SignIn(CreateSystemOAuth2(), oauth2_system_client_id(), (SELECT secret FROM oauth2.audience WHERE code = oauth2_system_client_id())) IS NOT NULL;
SELECT api.add_area(NULL, NULL, current_scope(), '$NAME', 'Race');
SQL
) || exit 3
AREA=$(echo "$AREA" | tail -1)
# A control nobody holds: an expired area without documents that the clear must remove.
FREE=$("${PSQL[@]}" <<SQL
SELECT SignIn(CreateSystemOAuth2(), oauth2_system_client_id(), (SELECT secret FROM oauth2.audience WHERE code = oauth2_system_client_id())) IS NOT NULL;
SELECT api.add_area(NULL, NULL, current_scope(), '$NAME-free', 'Free');
SQL
) || exit 3
FREE=$(echo "$FREE" | tail -1)
"${PSQL[@]}" -c "UPDATE db.area SET validtodate = Now() - interval '1 day' WHERE id = '$FREE'" >/dev/null || exit 3
"${PSQL[@]}" -c "UPDATE db.area SET validtodate = Now() - interval '1 day' WHERE id = '$AREA'" >/dev/null || exit 3

# Session B extends the validity and keeps the transaction open.
coproc B { "${PSQL[@]}"; }
echo "BEGIN; UPDATE db.area SET validtodate = Now() + interval '1 day' WHERE id = '$AREA'; SELECT 'locked';" >&"${B[1]}"
read -r -u "${B[0]}" line   # BEGIN has no output in -q -At; the first line is 'locked'
[ "$line" = "locked" ] || { echo "session B did not take the lock: $line"; exit 3; }

# Session A clears the areas while B holds the row.
"${PSQL[@]}" >"${TMPDIR:-/tmp}/$NAME.out" <<SQL &
SELECT SignIn(CreateSystemOAuth2(), oauth2_system_client_id(), (SELECT secret FROM oauth2.audience WHERE code = oauth2_system_client_id())) IS NOT NULL;
SELECT api.clear_area();
SQL
APID=$!
# Wait until session A finishes or is observed waiting on a lock.
for _ in $(seq 1 100); do
  kill -0 "$APID" 2>/dev/null || break
  W=$("${PSQL[@]}" -c "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock' AND query LIKE '%clear_area%'")
  [ "$W" != "0" ] && break
  sleep 0.1
done
echo "COMMIT; SELECT 'done';" >&"${B[1]}"
read -r -u "${B[0]}" line
wait "$APID" || { echo "FAIL: the clearing session failed"; exit 3; }
echo '\q' >&"${B[1]}"; wait "$B_PID" 2>/dev/null

GONE=$("${PSQL[@]}" -c "SELECT count(*) FROM db.area WHERE id = '$FREE'")
[ "$GONE" = "0" ] || { echo "FAIL: the control area was not cleared, the clear did not run"; exit 3; }
KEPT=$("${PSQL[@]}" -c "SELECT count(*) FROM db.area WHERE id = '$AREA' AND validtodate > Now()")
if [ "$KEPT" = "1" ]; then echo "ok: the extended area survived the clear"; exit 0; fi
echo "FAIL: the area whose validity was extended is gone"; exit 1
