#!/bin/bash
# Run as kernel on an initialized disposable database (the script commits and removes what it wrote):
#   ./tests/notify-priority-race.sh <dbname> [psql args]
# Two takes of one key of an ordered channel at the same time: a row of priority -1 is taken by session B and
# not yet committed; a row of priority 0 of the same key is then written and offered to session A. A sees the
# first row still waiting (B has not committed) and of a lower priority, so without a lock of the key it would
# take its row too: two taken rows of one key. With the lock A waits for B and hands out nothing.
set -u
DB="${1:?database name}"; shift
PSQL=(psql -U kernel -d "$DB" -X -q -At -v ON_ERROR_STOP=1 "$@")
CH="tt_pr_race_$RANDOM$RANDOM"
OUT="${TMPDIR:-/tmp}/$CH.out"

cleanup() {
  "${PSQL[@]}" >/dev/null 2>&1 <<SQL
DELETE FROM notify.queue WHERE channel = '$CH';
DELETE FROM notify.subscriber WHERE channel = '$CH';
DELETE FROM notify.channel WHERE code = '$CH';
SQL
  rm -f "$OUT"
}
trap cleanup EXIT

SUB=$("${PSQL[@]}" <<SQL
INSERT INTO notify.channel (code, mode, affinity) VALUES ('$CH', 'single', 'key');
SELECT notify.subscribe('node-race', '$CH');
SQL
) || exit 3
LOW=$("${PSQL[@]}" -c "SELECT notify.send('$CH', 'report', 'K', null, null, -1)") || exit 3

# Session B takes the low row and keeps the transaction open.
coproc B { "${PSQL[@]}"; }
echo "BEGIN; SELECT 'taken:' || count(*) FROM notify.take($LOW, $SUB);" >&"${B[1]}"
read -r -u "${B[0]}" line
[ "$line" = "taken:1" ] || { echo "session B did not take the low row: $line"; exit 3; }

HIGH=$("${PSQL[@]}" -c "SELECT notify.send('$CH', 'start', 'K')") || exit 3

# Session A offers the high row while B holds the low one.
"${PSQL[@]}" -c "SELECT count(*) FROM notify.take($HIGH, $SUB)" >"$OUT" 2>&1 &
APID=$!
waited=0
for _ in $(seq 1 100); do
  kill -0 "$APID" 2>/dev/null || break
  W=$("${PSQL[@]}" -c "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event = 'advisory' AND query LIKE '%notify.take($HIGH,%'")
  [ "$W" != "0" ] && { waited=1; break; }
  sleep 0.1
done

echo "COMMIT; SELECT 'done';" >&"${B[1]}"
read -r -u "${B[0]}" line
wait "$APID" || { echo "FAIL: session A failed: $(cat "$OUT")"; exit 3; }
echo '\q' >&"${B[1]}"; wait "$B_PID" 2>/dev/null

GOT=$(cat "$OUT")
TAKEN=$("${PSQL[@]}" -c "SELECT count(*) FROM notify.queue WHERE channel = '$CH' AND key = 'K' AND state = 1")
echo "A waited on the key lock: $waited; A handed out: $GOT; taken rows of the key: $TAKEN"
[ "$TAKEN" = "1" ] || { echo "FAIL: $TAKEN rows of one key taken at once"; exit 1; }
[ "$GOT" = "0" ] || { echo "FAIL: session A handed out the high row while the low one was taken"; exit 1; }
[ "$waited" = 1 ] || { echo "FAIL: session A was never seen waiting on the key lock"; exit 1; }
echo "ok"
