-- Run as kernel on a disposable initialized database with an internal browser client.
-- Failed sign-ins: the network counter and lock on every road (SignIn as the token
-- grant calls it, /sign/in, HTTP Basic, the password of /su), its reset by a
-- successful login, what the lock closes and what it does not, the accounts it
-- does not apply to, and the automatic block of an address by db.iptable.
-- One transaction: a daemon entry leaves its client host set (SetClientHost is
-- transaction-local), so the test clears it after each one.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL plpgsql.check_asserts = on;

DO $$
DECLARE
  audience_id integer;
  scope_code text := current_scope_code();
  admin_session text;
  user_id uuid;
  readonly_id uuid;
  answer json;
  i integer;
  n integer;
  locked timestamptz;
  entry integer;
  manual integer;
  su_id uuid;
  su_session text;
  su_right_id uuid;
  su_right_session text;
  su_batch_id uuid;
  su_batch_session text;
  batch jsonb;
  client record;
  context jsonb;
  lock_id uuid;
  lock_session text;
  token text;
BEGIN
  SELECT a.id INTO STRICT audience_id
    FROM oauth2.audience a JOIN oauth2.application p ON p.id = a.application
   WHERE p.type IN ('W', 'N') AND a.id = GetInternalAudience(a.code)
   ORDER BY a.id LIMIT 1;
  admin_session := GetSession(GetUser('admin'), CreateOAuth2(audience_id, ARRAY[scope_code], 'online', null, null),
                              'sign-in test', '127.0.0.1', true, false);
  ASSERT admin_session IS NOT NULL;

  user_id := CreateUser('signin_probe', 'right-password', 'probe', pPasswordChange => false);
  readonly_id := CreateUser('signin_ro', 'right-password', 'read-only probe', pPasswordChange => false);
  UPDATE db.user SET readonly = true WHERE id = readonly_id;
  PERFORM RegSetValueInteger('CURRENT_CONFIG', 'CONFIG\Security\SignIn', 'Failures', 8);

  -- C1. HTTP Basic: the failure survives the rollback of the request.
  FOR i IN 1..3 LOOP
    SELECT r INTO answer FROM daemon.authorized_fetch('signin_probe', 'wrong', 'GET', '/whoami', null, 'probe', '10.0.0.1') AS r;
    ASSERT answer->'error'->>'code' = '401', 'C1 refused';
  END LOOP;
  SELECT max(input_error) INTO n FROM db.profile WHERE userid = user_id;
  ASSERT n = 3, format('C1 Basic failures counted: %s', n);
  PERFORM set_config('daemon.client_host', '', true);

  -- C2. /api/v1/sign/in through a session request: counted as well; the 5th failure locks the network.
  FOR i IN 1..2 LOOP
    SELECT r INTO answer FROM daemon.session_fetch(admin_session, session_secret(admin_session), 'POST', '/api/v1/sign/in',
           '{"username":"signin_probe","password":"wrong","host":"203.0.113.7"}', 'probe', '10.0.0.1') AS r;
    ASSERT answer->'error'->>'code' = '401', 'C2 refused';
  END LOOP;
  SELECT max(input_error) INTO n FROM db.profile WHERE userid = user_id;
  ASSERT n = 5, format('C2 /sign/in failures counted: %s', n);
  SELECT locked_until INTO locked FROM db.signin_failure WHERE userid = user_id;
  ASSERT locked > now(), 'C2 network locked after 5 failures';
  ASSERT NOT EXISTS (SELECT FROM db.iptable WHERE userid = user_id), 'C2 below the address threshold: no deny entry';
  -- the address is the transport's, not the one the request body names
  ASSERT NOT EXISTS (SELECT FROM db.log WHERE scope = 'auth' AND event = 'failure' AND text = '203.0.113.7'), 'C2 body host ignored';

  PERFORM set_config('daemon.client_host', '', true);

  -- C3. An expired lock does not stand in the way; a successful login resets the counter and its time.
  UPDATE db.signin_failure SET locked_until = now() - interval '1 second' WHERE userid = user_id;
  ASSERT SignIn(CreateSystemOAuth2(), 'signin_probe', 'right-password', 'probe', '10.0.0.1') IS NOT NULL, 'C3 login after the lock expired';
  ASSERT NOT EXISTS (SELECT FROM db.profile WHERE userid = user_id AND (input_error <> 0 OR input_error_last IS NOT NULL)),
         'C3 counter and its time reset in every profile';
  ASSERT (SELECT locked_until FROM db.signin_failure WHERE userid = user_id) IS NULL, 'C3 lock date cleared';

  -- C4. A read-only account is not locked; the address is, at the threshold (8 failures from 10.0.0.1).
  FOR i IN 1..3 LOOP
    ASSERT SignIn(CreateSystemOAuth2(), 'signin_ro', 'wrong', 'probe', '10.0.0.1') IS NULL;
  END LOOP;
  ASSERT (SELECT lock_date FROM db.user WHERE id = readonly_id) IS NULL, 'C4 read-only account not locked';
  ASSERT EXISTS (SELECT FROM db.iptable WHERE userid = readonly_id AND type = 'D' AND addr = '10.0.0.1' AND range = 1),
         'C4 address denied to the account at the threshold';
  ASSERT SignIn(CreateSystemOAuth2(), 'signin_ro', 'right-password', 'probe', '10.0.0.1') IS NULL, 'C4 right password from the blocked address refused';
  ASSERT SignIn(CreateSystemOAuth2(), 'signin_ro', 'right-password', 'probe', '10.0.0.2') IS NOT NULL, 'C4 right password from another address passes';
  -- the address checked is the transport's: a host named in the request body does not lift the block
  SELECT r INTO answer FROM daemon.session_fetch(admin_session, session_secret(admin_session), 'POST', '/api/v1/sign/in',
         '{"username":"signin_ro","password":"right-password","host":"10.0.0.9"}', 'probe', '10.0.0.1') AS r;
  ASSERT answer->'error'->>'code' = '401', format('C4 body host does not lift the block: %s', answer);
  PERFORM set_config('daemon.client_host', '', true);

  -- C9. A sign-in nested in a batch (/run) is refused unrun, the right password too: no session, no failure.
  SELECT count(*) INTO n FROM db.session WHERE userid = readonly_id;
  SELECT r INTO answer FROM daemon.session_fetch(admin_session, session_secret(admin_session), 'POST', '/api/v1/run',
         '[{"path":"/api/v1/sign/in","payload":{"username":"signin_ro","password":"right-password","host":"10.0.0.9"}}]', 'probe', '10.0.0.12') AS r;
  PERFORM set_config('daemon.client_host', '', true);
  ASSERT answer->'payload'->0->'error'->>'error' = 'ERR-400-001', format('C9 nested sign-in refused: %s', answer);
  ASSERT (SELECT count(*) FROM db.session WHERE userid = readonly_id) = n, format('C9 no session from a batch: %s', answer);
  ASSERT NOT EXISTS (SELECT FROM db.log WHERE scope = 'auth' AND text = '10.0.0.12'), 'C9 nothing recorded for the address';
  -- control: the same sign-in as a request of its own opens a session (rolled back)
  BEGIN
    SELECT r INTO answer FROM daemon.session_fetch(admin_session, session_secret(admin_session), 'POST', '/api/v1/sign/in',
           '{"username":"signin_ro","password":"right-password"}', 'probe', '10.0.0.12') AS r;
    ASSERT (SELECT count(*) FROM db.session WHERE userid = readonly_id) = n + 1, format('C9 control: a session opened: %s', answer);
    RAISE EXCEPTION USING ERRCODE = 'P0099', MESSAGE = 'C9 control rolled back';
  EXCEPTION WHEN SQLSTATE 'P0099' THEN NULL;
  END;

  -- C5. The block expires: its log record older than the block period.
  UPDATE db.log SET datetime = datetime - interval '1 hour' WHERE scope = 'auth' AND event = 'block' AND username = 'signin_ro';
  ASSERT SignIn(CreateSystemOAuth2(), 'signin_ro', 'right-password', 'probe', '10.0.0.1') IS NOT NULL, 'C5 block expired';
  ASSERT NOT EXISTS (SELECT FROM db.iptable WHERE userid = readonly_id), 'C5 deny entry removed';

  -- C8. The failures from 10.0.0.1 are still over the threshold: the next one blocks again; once that block
  -- expires, a failure through the route (rolled back and recorded again) replaces it with a new one.
  SELECT r INTO answer FROM daemon.session_fetch(admin_session, session_secret(admin_session), 'POST', '/api/v1/sign/in',
         '{"username":"signin_ro","password":"wrong"}', 'probe', '10.0.0.1') AS r;
  PERFORM set_config('daemon.client_host', '', true);
  SELECT id INTO entry FROM db.iptable WHERE userid = readonly_id AND type = 'D' AND addr = '10.0.0.1' AND range = 1;
  ASSERT entry IS NOT NULL, 'C8 blocked again';
  UPDATE db.log SET datetime = datetime - interval '1 hour' WHERE scope = 'auth' AND event = 'block' AND username = 'signin_ro';
  SELECT r INTO answer FROM daemon.session_fetch(admin_session, session_secret(admin_session), 'POST', '/api/v1/sign/in',
         '{"username":"signin_ro","password":"wrong"}', 'probe', '10.0.0.1') AS r;
  PERFORM set_config('daemon.client_host', '', true);
  ASSERT NOT EXISTS (SELECT FROM db.iptable WHERE id = entry), 'C8 expired entry removed';
  ASSERT EXISTS (SELECT FROM db.iptable WHERE userid = readonly_id AND type = 'D' AND addr = '10.0.0.1' AND range = 1),
         'C8 block set again after expiry';

  -- C6. A deny entry entered by hand is never removed by the expiry, even for the address of an expired
  -- automatic one.
  UPDATE db.log SET datetime = datetime - interval '1 hour' WHERE scope = 'auth' AND event = 'block' AND username = 'signin_ro';
  INSERT INTO db.iptable (type, userid, addr, range) VALUES ('D', readonly_id, '10.0.0.1', 1) RETURNING id INTO manual;
  ASSERT SignIn(CreateSystemOAuth2(), 'signin_ro', 'right-password', 'probe', '10.0.0.1') IS NULL, 'C6 manual deny holds';
  ASSERT EXISTS (SELECT FROM db.iptable WHERE id = manual), 'C6 manual deny kept';
  ASSERT (SELECT count(*) FROM db.iptable WHERE userid = readonly_id) = 1, 'C6 expired automatic entry removed';

  -- C7. The whitelist is never blocked, a malformed entry in it aside; an unknown login counts by address but denies nothing.
  PERFORM RegSetValueString('CURRENT_CONFIG', 'CONFIG\Security\SignIn', 'Whitelist', '192.168.1.1/33, 10.9.0.0/16');
  FOR i IN 1..9 LOOP
    PERFORM SignIn(CreateSystemOAuth2(), 'signin_ro', 'wrong', 'probe', '10.9.1.1');
    PERFORM SignIn(CreateSystemOAuth2(), 'no_such_login', 'wrong', 'probe', '10.0.0.4');
  END LOOP;
  ASSERT NOT EXISTS (SELECT FROM db.iptable WHERE addr IN ('10.9.1.1', '10.0.0.4')), 'C7 nothing denied';
  SELECT count(*) INTO n FROM db.log WHERE scope = 'auth' AND event = 'failure' AND text = '10.0.0.4';
  ASSERT n = 9, format('C7 unknown login counted by address: %s', n);
  -- the malformed entry does not stop the block of an address outside the list
  FOR i IN 1..8 LOOP
    PERFORM SignIn(CreateSystemOAuth2(), 'signin_ro', 'wrong', 'probe', '10.0.0.5');
  END LOOP;
  ASSERT EXISTS (SELECT FROM db.iptable WHERE userid = readonly_id AND addr = '10.0.0.5'), 'C7 address outside the list blocked';

  -- C11. /api/v1/su: a wrong password of the session's own user is a failed sign-in of that user, recorded again
  -- after the rollback of the route, and counted by the client address: the 5th locks the network, and /su
  -- refuses even the right password from then on.
  su_id := CreateUser('signin_su', 'right-password', 'su probe', pPasswordChange => false);
  su_session := GetSession(su_id, CreateOAuth2(audience_id, ARRAY[scope_code], 'online', null, null),
                           'sign-in test', '127.0.0.1', true, false);
  FOR i IN 1..5 LOOP
    SELECT r INTO answer FROM daemon.session_fetch(su_session, session_secret(su_session), 'POST', '/api/v1/su',
           '{"username":"signin_probe","password":"wrong"}', 'probe', '10.0.0.8') AS r;
    PERFORM set_config('daemon.client_host', '', true);
    ASSERT answer->'error'->>'error' = 'ERR-403-000', format('C11 /su refused (%s): %s', i, answer);
  END LOOP;
  SELECT max(input_error) INTO n FROM db.profile WHERE userid = su_id;
  ASSERT n = 5, format('C11 /su failures counted: %s', n);
  ASSERT (SELECT locked_until FROM db.signin_failure WHERE userid = su_id) > now(), 'C11 network locked after 5 failures';
  SELECT count(*) INTO n FROM db.log WHERE scope = 'auth' AND event = 'failure' AND username = 'signin_su' AND text = '10.0.0.8';
  ASSERT n = 5, format('C11 /su failures counted by the client address: %s', n);
  ASSERT (SELECT userid FROM db.session WHERE code = su_session) = su_id, 'C11 the session keeps its user';
  SELECT r INTO answer FROM daemon.session_fetch(su_session, session_secret(su_session), 'POST', '/api/v1/su',
         '{"username":"signin_probe","password":"right-password"}', 'probe', '10.0.0.8') AS r;
  PERFORM set_config('daemon.client_host', '', true);
  ASSERT answer->'error'->>'code' = '401', format('C11 /su from the locked network refused: %s', answer);
  ASSERT (SELECT userid FROM db.session WHERE code = su_session) = su_id, 'C11 nothing substituted while locked';
  -- the address threshold (8) counts /su failures with the others: three more from 10.0.0.8 deny the address
  FOR i IN 1..3 LOOP
    PERFORM SignIn(CreateSystemOAuth2(), 'signin_su', 'wrong', 'probe', '10.0.0.8');
  END LOOP;
  ASSERT EXISTS (SELECT FROM db.iptable WHERE userid = su_id AND type = 'D' AND addr = '10.0.0.8' AND range = 1),
         'C11 address denied at the threshold';

  -- C12. The right password of /su counts nothing and resets nothing.
  su_right_id := CreateUser('signin_su_right', 'right-password', 'su probe', pPasswordChange => false);
  su_right_session := GetSession(su_right_id, CreateOAuth2(audience_id, ARRAY[scope_code], 'online', null, null),
                                 'sign-in test', '127.0.0.1', true, false);
  SELECT r INTO answer FROM daemon.session_fetch(su_right_session, session_secret(su_right_session), 'POST', '/api/v1/su',
         '{"username":"signin_su_right","password":"wrong"}', 'probe', '10.0.0.10') AS r;
  PERFORM set_config('daemon.client_host', '', true);
  SELECT count(*) INTO n FROM db.log WHERE scope = 'auth' AND event = 'failure' AND text = '10.0.0.10';
  ASSERT n = 1, format('C12 one failure from the address: %s', n);
  SELECT r INTO answer FROM daemon.session_fetch(su_right_session, session_secret(su_right_session), 'POST', '/api/v1/su',
         '{"username":"signin_probe","password":"right-password"}', 'probe', '10.0.0.10') AS r;
  PERFORM set_config('daemon.client_host', '', true);
  ASSERT answer->>'success' = 'true', format('C12 /su passed: %s', answer);
  ASSERT (SELECT userid FROM db.session WHERE code = su_right_session) = GetUser('signin_probe'), 'C12 substituted';
  SELECT max(input_error) INTO n FROM db.profile WHERE userid = su_right_id;
  ASSERT n = 1, format('C12 counter unchanged by the right password: %s', n);
  SELECT count(*) INTO n FROM db.log WHERE scope = 'auth' AND event = 'failure' AND text = '10.0.0.10';
  ASSERT n = 1, format('C12 no failure recorded for the right password: %s', n);

  -- C13. /su and /sign/in inside a /run batch are refused unrun, in every spelling the dispatcher accepts: a failure
  -- they recorded would be rolled back with a batch that fails later. The counter stays untouched, nobody is
  -- substituted; the other elements of the batch run as before.
  su_batch_id := CreateUser('signin_su_batch', 'right-password', 'su probe', pPasswordChange => false);
  su_batch_session := GetSession(su_batch_id, CreateOAuth2(audience_id, ARRAY[scope_code], 'online', null, null),
                                 'sign-in test', '127.0.0.1', true, false);
  SELECT jsonb_agg('{"path":"/api/v1/su","payload":{"username":"signin_probe","password":"wrong"}}'::jsonb) INTO batch
    FROM generate_series(1, 7);
  batch := batch || '[{"key":"whoami","path":"/api/v1/whoami","payload":{}},
                      {"path":"/api/v1//SU/","payload":{"username":"signin_probe","password":"wrong"}},
                      {"path":"/api/v1/Sign/In","payload":{"username":"signin_su_batch","password":"wrong"}},
                      {"path":"/api/v1/run","payload":[{"path":"/api/v1/su","payload":{"username":"signin_probe","password":"wrong"}}]},
                      {"path":"/api/v1/su","payload":{"username":"signin_probe","password":"right-password"}}]'::jsonb;
  SELECT json_agg(r) INTO answer FROM daemon.session_fetch(su_batch_session, session_secret(su_batch_session), 'POST',
         '/api/v1/run', batch, 'probe', '10.0.0.11') AS r;
  PERFORM set_config('daemon.client_host', '', true);
  ASSERT json_array_length(answer) = 12, format('C13 one answer per element: %s', answer);
  SELECT count(*) INTO n FROM json_array_elements(answer) AS a
   WHERE a->>'key' IS DISTINCT FROM 'whoami' AND a->>'path' NOT ILIKE '%/run'
     AND a->'payload'->0->'error'->>'error' = 'ERR-400-001' AND json_array_length(a->'payload') = 1;
  ASSERT n = 10, format('C13 every /su and /sign/in element refused: %s of 10: %s', n, answer);
  ASSERT (SELECT a->'payload'->0->'payload'->0->'error'->>'error' FROM json_array_elements(answer) AS a
           WHERE a->>'path' ILIKE '%/run') = 'ERR-400-001', 'C13 /su in a nested batch refused';
  ASSERT (SELECT a->'payload'->0->>'userid' FROM json_array_elements(answer) AS a WHERE a->>'key' = 'whoami') = su_batch_id::text,
         'C13 another route of the batch runs as before';
  ASSERT (SELECT userid FROM db.session WHERE code = su_batch_session) = su_batch_id, 'C13 nothing substituted';
  ASSERT NOT EXISTS (SELECT FROM db.profile WHERE userid = su_batch_id AND input_error <> 0), 'C13 counter untouched';
  ASSERT NOT EXISTS (SELECT FROM db.log WHERE scope = 'auth' AND text = '10.0.0.11'), 'C13 no failure recorded';

  -- C14. The account of an OAuth 2.0 client is neither counted nor locked, whatever its application or provider;
  -- the failures are logged by the address. The system client goes on signing in.
  n := 0;
  FOR client IN SELECT u.id, a.code, a.secret FROM oauth2.audience a JOIN db.user u ON u.type = 'U' AND lower(u.username) = lower(a.code)
  LOOP
    n := n + 1;
    FOR i IN 1..6 LOOP
      ASSERT SignIn(CreateSystemOAuth2(), client.code, 'wrong', 'probe', ('10.1.0.' || n)::inet) IS NULL, 'C14 refused';
    END LOOP;
    ASSERT (SELECT lock_date FROM db.user WHERE id = client.id) IS NULL, format('C14 client %s not locked', n);
    ASSERT NOT EXISTS (SELECT FROM db.profile WHERE userid = client.id AND input_error <> 0), format('C14 client %s not counted', n);
    ASSERT (SELECT count(*) FROM db.log WHERE scope = 'auth' AND event = 'failure' AND text = '10.1.0.' || n) = 6,
           format('C14 failures of client %s logged by the address', n);
  END LOOP;
  ASSERT n > 0, 'C14 there is a client';
  context := EnterSystemContext('apibot', 'system', ARRAY[session_user::text]);
  ASSERT current_username() = 'apibot', 'C14 the system context opens';
  PERFORM LeaveSystemContext(context);

  -- C15. An attempt the lock refused leaves the counter and the lock as they are, on every road; the address is counted
  -- as before. A checked password is counted under the lock too: here by the reason alone, and by requests of their own
  -- connections in sign-in-failures-race.sh.
  lock_id := CreateUser('signin_lock', 'right-password', 'lock probe', pPasswordChange => false);
  lock_session := GetSession(lock_id, CreateOAuth2(audience_id, ARRAY[scope_code], 'online', null, null),
                             'sign-in test', '127.0.0.1', true, false);
  FOR i IN 1..5 LOOP
    PERFORM SignIn(CreateSystemOAuth2(), 'signin_lock', 'wrong', 'probe', '2001:db8:2::13');
  END LOOP;
  SELECT locked_until INTO locked FROM db.signin_failure WHERE userid = lock_id;
  ASSERT locked = now() + interval '1 minute', format('C15 the first lock is a minute: %s', locked - now());
  ASSERT GetErrorReason() = 'wrong_password', 'C15 the reason of a checked password';
  FOR i IN 1..18 LOOP
    PERFORM SignIn(CreateSystemOAuth2(), 'signin_lock', 'wrong', 'probe', ('2001:db8:2::' || (i + 1) / 2)::inet);
    ASSERT GetErrorReason() IS NULL, 'C15 no reason: the password was not checked';
  END LOOP;
  -- an empty password is refused before the lock is read, and is not checked either
  ASSERT SignIn(CreateSystemOAuth2(), 'signin_lock', '', 'probe', '2001:db8:2::17') IS NULL AND GetErrorReason() IS NULL, 'C15 empty password';
  -- the roads that record the failure again; a reason left by an earlier request does not count it
  PERFORM SetErrorReason('wrong_password');
  SELECT r INTO answer FROM daemon.authorized_fetch('signin_lock', 'wrong', 'GET', '/whoami', null, 'probe', '2001:db8:2::10') AS r;
  PERFORM set_config('daemon.client_host', '', true);
  ASSERT answer->'error'->>'code' = '401', format('C15 HTTP Basic refused: %s', answer);
  PERFORM SetErrorReason('wrong_password');
  SELECT r INTO answer FROM daemon.session_fetch(admin_session, session_secret(admin_session), 'POST', '/api/v1/sign/in',
         '{"username":"signin_lock","password":"wrong"}', 'probe', '2001:db8:2::10') AS r;
  PERFORM set_config('daemon.client_host', '', true);
  ASSERT answer->'error'->>'code' = '401', format('C15 /sign/in refused: %s', answer);
  ASSERT (SELECT locked_until FROM db.signin_failure WHERE userid = lock_id) = locked, 'C15 the lock does not grow while it stands';
  SELECT max(input_error) INTO n FROM db.profile WHERE userid = lock_id;
  ASSERT n = 5, format('C15 the counter does not grow while the lock stands: %s', n);
  SELECT count(*) INTO n FROM db.log WHERE scope = 'auth' AND event = 'failure' AND username = 'signin_lock' AND text LIKE '2001:db8:2::%' AND text <> '2001:db8:2::13' AND text <> '2001:db8:2::17';
  ASSERT n = 20, format('C15 every failure logged by the address: %s', n);

  FOR i IN 1..5 LOOP
    PERFORM SetErrorReason('wrong_password');
    PERFORM SignInFailed('signin_lock', '2001:db8:2::17', 'checked before the lock was set');
  END LOOP;
  SELECT max(input_error) INTO n FROM db.profile WHERE userid = lock_id;
  ASSERT n = 10, format('C15 checked passwords are counted under the lock: %s', n);
  ASSERT (SELECT locked_until FROM db.signin_failure WHERE userid = lock_id) = now() + interval '5 minutes', 'C15 and the lock grows with them';
  SELECT locked_until INTO locked FROM db.signin_failure WHERE userid = lock_id;

  -- C16. The temporary lock closes the sign-in by a password and /su, and nothing else.
  ASSERT SignIn(CreateSystemOAuth2(), 'signin_lock', 'right-password', 'probe', '2001:db8:2::14') IS NULL, 'C16 sign-in by the password refused';
  SELECT r INTO answer FROM daemon.authorized_fetch('signin_lock', 'right-password', 'GET', '/whoami', null, 'probe', '2001:db8:2::14') AS r;
  PERFORM set_config('daemon.client_host', '', true);
  ASSERT answer->'error'->>'code' = '401', format('C16 HTTP Basic refused: %s', answer);
  SELECT r INTO answer FROM daemon.session_fetch(admin_session, session_secret(admin_session), 'POST', '/api/v1/sign/in',
         '{"username":"signin_lock","password":"right-password"}', 'probe', '2001:db8:2::14') AS r;
  PERFORM set_config('daemon.client_host', '', true);
  ASSERT answer->'error'->>'code' = '401', format('C16 /sign/in refused: %s', answer);
  SELECT r INTO answer FROM daemon.session_fetch(lock_session, session_secret(lock_session), 'GET', '/api/v1/whoami', null, 'probe', '2001:db8:2::14') AS r;
  PERFORM set_config('daemon.client_host', '', true);
  ASSERT answer->>'userid' = lock_id::text, format('C16 the open session goes on: %s', answer);
  SELECT r INTO answer FROM daemon.session_fetch(lock_session, session_secret(lock_session), 'POST', '/api/v1/su',
         '{"username":"signin_probe","password":"right-password"}', 'probe', '2001:db8:2::14') AS r;
  PERFORM set_config('daemon.client_host', '', true);
  ASSERT answer->'error'->>'code' = '401', format('C16 /su refused: %s', answer);
  ASSERT (SELECT userid FROM db.session WHERE code = lock_session) = lock_id, 'C16 nothing substituted';
  -- an event of an open socket: the first enters the session, the second finds the connection carrying it
  FOR i IN 1..2 LOOP
    PERFORM FROM daemon.observer('notify', lock_session, 'probe', '{"id":0}', 'probe', '2001:db8:2::14') AS r WHERE r->'error' IS NOT NULL;
    ASSERT NOT FOUND, format('C16 event %s of an open socket passes', i);
    PERFORM set_config('daemon.client_host', '', true);
  END LOOP;
  ASSERT GetSession(lock_id, CreateSystemOAuth2(), 'probe', '127.0.0.1', true, false) IS NOT NULL, 'C16 a session without a password opens';
  -- a sign-in through an external provider, where the database has one
  SELECT i.code AS iss, a.id, a.code, a.secret INTO client
    FROM oauth2.audience a JOIN oauth2.provider p ON p.id = a.provider JOIN oauth2.issuer i ON i.provider = p.id
   WHERE p.type = 'E' AND EXISTS (SELECT FROM oauth2.audience o WHERE o.provider = GetProvider('default') AND o.application = a.application)
   ORDER BY a.id LIMIT 1;
  IF FOUND THEN
    INSERT INTO db.auth (userid, audience, code) VALUES (lock_id, client.id, 'signin-lock-probe');
    token := sign(json_build_object('iss', client.iss, 'aud', client.code, 'sub', 'signin-lock-probe',
                                    'exp', trunc(extract(epoch FROM now())) + 600), client.secret);
    SELECT r INTO answer FROM daemon.login(token, 'probe', '2001:db8:2::14') AS r;
    PERFORM set_config('daemon.client_host', '', true);
    ASSERT answer->>'access_token' IS NOT NULL, format('C16 the sign-in through a provider passes: %s', answer);
  ELSE
    RAISE NOTICE 'C16 no external provider here: the sign-in through one is not checked';
  END IF;
  ASSERT (SELECT locked_until FROM db.signin_failure WHERE userid = lock_id) = locked, 'C16 the lock stands as it was';

  -- C17. A large counter keeps the longest lock.
  FOREACH n IN ARRAY ARRAY[24, 89, 1000000] LOOP
    UPDATE db.signin_failure SET locked_until = null, failures = n WHERE userid = lock_id;
    UPDATE db.profile SET input_error = n WHERE userid = lock_id;
    PERFORM SignIn(CreateSystemOAuth2(), 'signin_lock', 'wrong', 'probe', '2001:db8:2::15');
    ASSERT (SELECT max(input_error) FROM db.profile WHERE userid = lock_id) = n + 1, format('C17 failure %s counted', n + 1);
    ASSERT (SELECT locked_until FROM db.signin_failure WHERE userid = lock_id) = now() + interval '10 hour', format('C17 failure %s locks for 10 hours', n + 1);
  END LOOP;

  -- C18. The lock of an administrator closes the open sessions as well.
  PERFORM UserLock(lock_id);
  SELECT r INTO answer FROM daemon.session_fetch(lock_session, session_secret(lock_session), 'GET', '/api/v1/whoami', null, 'probe', '10.0.0.16') AS r;
  PERFORM set_config('daemon.client_host', '', true);
  ASSERT answer->'error'->>'code' = '401', format('C18 the open session refused: %s', answer);
  BEGIN
    PERFORM GetSession(lock_id, CreateSystemOAuth2(), 'probe', '127.0.0.1', true, false);
    ASSERT false, 'C18 a session without a password opened';
  EXCEPTION WHEN raise_exception THEN
    ASSERT SQLERRM LIKE '%ERR-401-002%', format('C18 GetSession refused by the lock: %s', SQLERRM);
  END;
  ASSERT SignIn(CreateSystemOAuth2(), 'signin_lock', 'right-password', 'probe', '10.0.0.16') IS NULL, 'C18 sign-in by the password refused';

  -- C10. A malformed client host does not turn the refusal into an error.
  PERFORM set_config('daemon.client_host', 'not-an-address', true);
  ASSERT SignIn(CreateSystemOAuth2(), 'signin_probe', 'wrong', 'probe', '10.0.0.6') IS NULL, 'C10 refused';
  PERFORM set_config('daemon.client_host', '', true);
END;
$$;
ROLLBACK;
