#!/bin/bash
# Run on an initialized disposable database (the script commits): ./tests/area-clear-race.sh <dbname> [psql args]
# An expired area held by another session while clear_area runs:
#   - the holder extends its validity: the area survives the clear;
#   - the holder leaves it expired: the clear waits for the lock and removes the area.
set -u
DB="${1:?database name}"; shift
PSQL=(psql -U kernel -d "$DB" -X -q -At -v ON_ERROR_STOP=1 "$@")
SIGN="SELECT SignIn(CreateSystemOAuth2(), oauth2_system_client_id(), (SELECT secret FROM oauth2.audience WHERE code = oauth2_system_client_id()))"

new_area() {   # $1 name: an area without documents whose validity is over
  local id
  id=$("${PSQL[@]}" <<SQL
$SIGN IS NOT NULL;
SELECT api.add_area(NULL, NULL, current_scope(), '$1', 'Race');
SQL
  ) || exit 3
  id=$(echo "$id" | tail -1)
  "${PSQL[@]}" -c "UPDATE db.area SET validtodate = Now() - interval '1 day' WHERE id = '$id'" >/dev/null || exit 3
  echo "$id"
}

run() {   # $1 mode: extend | keep
  local mode="$1" NAME="clear-race-$RANDOM$RANDOM" AREA FREE SET_B W line APID
  AREA=$(new_area "$NAME") || exit 3
  # A control nobody holds: an expired area without documents that the clear must remove.
  FREE=$(new_area "$NAME-free") || exit 3
  case "$mode" in
    extend) SET_B="validtodate = Now() + interval '1 day'" ;;
    keep)   SET_B="validtodate = validtodate" ;;
  esac

  # Session B changes the area and keeps the transaction open.
  coproc B { "${PSQL[@]}"; }
  echo "BEGIN; UPDATE db.area SET $SET_B WHERE id = '$AREA'; SELECT 'locked';" >&"${B[1]}"
  read -r -u "${B[0]}" line
  [ "$line" = "locked" ] || { echo "session B did not take the lock: $line"; exit 3; }

  # Session A clears the areas while B holds the row.
  "${PSQL[@]}" >"${TMPDIR:-/tmp}/$NAME.out" <<SQL &
$SIGN IS NOT NULL;
SELECT api.clear_area();
SQL
  APID=$!
  # Ordered by the lock, not by a sleep: wait until A has finished or is waiting on a lock.
  local waited=0
  for _ in $(seq 1 100); do
    kill -0 "$APID" 2>/dev/null || break
    W=$("${PSQL[@]}" -c "SELECT count(*) FROM pg_stat_activity WHERE datname = current_database() AND wait_event_type = 'Lock' AND query LIKE '%clear_area%'")
    [ "$W" != "0" ] && { waited=1; break; }
    sleep 0.1
  done
  [ "$waited" = 1 ] || { echo "FAIL ($mode): the clearing session was never seen waiting on the lock"; exit 3; }
  echo "COMMIT; SELECT 'done';" >&"${B[1]}"
  read -r -u "${B[0]}" line
  wait "$APID" || { echo "FAIL ($mode): the clearing session failed"; exit 3; }
  echo '\q' >&"${B[1]}"; wait "$B_PID" 2>/dev/null

  [ "$("${PSQL[@]}" -c "SELECT count(*) FROM db.area WHERE id = '$FREE'")" = "0" ] \
    || { echo "FAIL ($mode): the control area was not cleared, the clear did not run"; exit 3; }
  local left
  left=$("${PSQL[@]}" -c "SELECT count(*) FROM db.area WHERE id = '$AREA'")
  case "$mode" in
    extend)
      [ "$("${PSQL[@]}" -c "SELECT count(*) FROM db.area WHERE id = '$AREA' AND validtodate > Now()")" = "1" ] \
        || { echo "FAIL (extend): the area whose validity was extended is gone"; exit 1; }
      echo "ok (extend): the extended area survived the clear" ;;
    keep)
      [ "$left" = "0" ] || { echo "FAIL (keep): the expired area that was only held stayed"; exit 1; }
      echo "ok (keep): the expired area was removed once the lock was released" ;;
  esac
}

rc=0
run extend || rc=1
run keep || rc=1
exit $rc
