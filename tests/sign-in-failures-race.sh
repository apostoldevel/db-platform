#!/bin/bash
# Run on an initialized disposable database (the script commits): ./tests/sign-in-failures-race.sh <dbname> [psql args]
# Failed sign-ins of one account over several connections, by SignIn, HTTP Basic, /sign/in and /su:
#   - window: a password found wrong by a request that ran beside the one which set the lock is counted;
#   - stream: two connections of attempts one after another: the counter is the number of checked passwords, the
#     attempts the lock refused add nothing.
set -u
DB="${1:?database name}"; shift
PSQL=(psql -U kernel -d "$DB" -X -q -At -v ON_ERROR_STOP=1 "$@")
RUN="race_$RANDOM$RANDOM"
rc=0
warnings=$(mktemp) || exit 1
trap 'rm -f "$warnings"' EXIT

fail() { echo "FAIL: $*"; rc=1; }
counter() { "${PSQL[@]}" -c "SELECT max(p.input_error) FROM db.profile p JOIN db.user u ON u.id = p.userid WHERE u.username = '$1'"; }

new_user() {   # $1 name: prints three sessions of the account; requests of one session wait for each other before the check
  "${PSQL[@]}" <<SQL | tail -3
SELECT CreateUser('$1', 'right-password', 'race probe', pPasswordChange => false);
SELECT GetSession(GetUser('$1'), CreateOAuth2(a.id, ARRAY[current_scope_code()], 'online', null, null), 'race', '127.0.0.1', true, false)
  FROM (SELECT a.id FROM oauth2.audience a JOIN oauth2.application p ON p.id = a.application
         WHERE p.type IN ('W', 'N') AND a.id = GetInternalAudience(a.code) ORDER BY a.id LIMIT 1) a, generate_series(1, 3);
SQL
}

attempt() {   # $1 road, $2 account, $3 its session, $4 address: the statement of one wrong password
  case "$1" in
    signin) echo "SELECT SignIn(CreateSystemOAuth2(), '$2', 'wrong', 'race', '$4');" ;;
    basic)  echo "SELECT daemon.authorized_fetch('$2', 'wrong', 'GET', '/whoami', null, 'race', '$4');" ;;
    route)  echo "SELECT daemon.session_fetch('$3', session_secret('$3'), 'POST', '/api/v1/sign/in', '{\"username\":\"$2\",\"password\":\"wrong\"}', 'race', '$4');" ;;
    su)     echo "SELECT daemon.session_fetch('$3', session_secret('$3'), 'POST', '/api/v1/su', '{\"username\":\"$2\",\"password\":\"wrong\"}', 'race', '$4');" ;;
  esac
}

window() {   # $1 road, $2 requests that wait for the row of the account
  local net="2001:db8:$((RANDOM % 9999 + 1))" road="$1" name="${RUN}_w_$1" sessions line holder n i want=$((5 + $2)) pids=()
  mapfile -t sessions < <(new_user "$name")
  [ "${#sessions[@]}" = 3 ] || { fail "$road: no sessions"; return; }
  for i in 1 2 3 4; do attempt signin "$name" "" "${net}::$i"; done | "${PSQL[@]}" >/dev/null

  # The fifth failure locks the network; its transaction stays open.
  coproc B { "${PSQL[@]}"; }
  holder=$B_PID
  echo "BEGIN; $(attempt signin "$name" "" "${net}::5") SELECT 'held';" >&"${B[1]}"
  while read -r -u "${B[0]}" line; do [ "$line" = held ] && break; done

  for ((i = 1; i <= $2; i++)); do
    attempt "$road" "$name" "${sessions[(i - 1) % 3]}" "${net}::1:$i" | PGAPPNAME="$name" "${PSQL[@]}" >/dev/null & pids+=($!)
  done
  # Ordered by the lock, not by a sleep: until all of them wait for the row of the account.
  for i in $(seq 1 100); do
    n=$("${PSQL[@]}" -c "SELECT count(*) FROM pg_stat_activity WHERE application_name = '$name' AND wait_event_type = 'Lock'")
    [ "$n" = "$2" ] && break; sleep 0.1
  done
  [ "$n" = "$2" ] || fail "window $road: $n of $2 attempts seen waiting"
  echo "COMMIT;" >&"${B[1]}"; echo '\q' >&"${B[1]}"
  wait "${pids[@]}"; wait "$holder" 2>/dev/null

  n=$(counter "$name")
  if [ "$n" = "$want" ]; then echo "ok (window $road): $want passwords checked, counter $n"; else fail "window $road: $want passwords checked, counter $n"; fi
  local totals
  totals=$("${PSQL[@]}" -c "SELECT failures, cardinality(attempts) FROM db.signin_failure WHERE userid = GetUser('$name')")
  [ "$totals" = "$want|$want" ] || fail "window $road: network and account totals $totals, expected $want each"
  # the lock stands: attempts of their own transactions add nothing
  for i in 1 2 3 4 5; do attempt "$road" "$name" "${sessions[0]}" "${net}::2:$i"; done | "${PSQL[@]}" >/dev/null
  n=$(counter "$name")
  if [ "$n" = "$want" ]; then echo "ok (window $road): refused by the lock, counter $n"; else fail "window $road: refused by the lock, counter $n"; fi
}

stream() {   # $1 road, $2 attempts of a connection
  local net="2001:db8:$((RANDOM % 9999 + 1))" road="$1" name="${RUN}_s_$1" sessions n checked refused c i pids=()
  mapfile -t sessions < <(new_user "$name")
  [ "${#sessions[@]}" = 3 ] || { fail "$road: no sessions"; return; }
  for c in 1 2; do
    for ((i = 1; i <= $2; i++)); do attempt "$road" "$name" "${sessions[c]}" "${net}::$c:$((i % 250 + 1))"; done | "${PSQL[@]}" >/dev/null & pids+=($!)
  done
  wait "${pids[@]}"
  n=$(counter "$name")
  # Where the attempt ended is the error context SignIn logs beside the failure.
  checked=$("${PSQL[@]}" -c "SELECT count(*) FROM db.log WHERE username = '$name' AND scope = 'auth' AND event = 'context' AND text ~* 'function loginerror'")
  refused=$("${PSQL[@]}" -c "SELECT count(*) FROM db.log WHERE username = '$name' AND scope = 'auth' AND event = 'context' AND text ~* 'function usertemplockerror'")
  if [ "$road" = signin ]; then
    [ "$refused" -gt 0 ] || fail "stream $road: the lock refused nothing"
    if [ "$n" = "$checked" ]; then echo "ok (stream $road): checked $checked, refused $refused, counter $n"; else fail "stream $road: checked $checked, refused $refused, counter $n"; fi
  else   # the context is rolled back with the request; two connections check at most one password beyond the fifth
    if [ "$n" -ge 5 ] && [ "$n" -le 6 ]; then echo "ok (stream $road): $((2 * $2)) attempts, counter $n"; else fail "stream $road: $((2 * $2)) attempts, counter $n"; fi
  fi
}

# The Basic handler records the same result again after rolling back the request.
# Count every connection held at the fifth check, including the two account totals.
{
window basic 8

window signin 3
for road in route su; do window "$road" 1; done
for road in signin basic route; do stream "$road" 60; done
} 2>"$warnings"
cat "$warnings" >&2
if grep -Eq 'SignInFailed:|deadlock detected|ERROR:|FATAL:' "$warnings"; then
  fail "unexpected database diagnostics"
fi
exit $rc
