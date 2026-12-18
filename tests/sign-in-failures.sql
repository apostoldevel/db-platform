-- Run as kernel on a disposable initialized database with an internal browser client.
-- Failed sign-ins: the account counter and lock on every road (SignIn as the token
-- grant calls it, /sign/in, HTTP Basic), its reset by a successful login, and the
-- automatic block of an address by db.iptable.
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

  -- C2. /api/v1/sign/in through a session request: counted as well; the 5th failure locks the account.
  FOR i IN 1..2 LOOP
    SELECT r INTO answer FROM daemon.session_fetch(admin_session, session_secret(admin_session), 'POST', '/api/v1/sign/in',
           '{"username":"signin_probe","password":"wrong","host":"203.0.113.7"}', 'probe', '10.0.0.1') AS r;
    ASSERT answer->'error'->>'code' = '401', 'C2 refused';
  END LOOP;
  SELECT max(input_error) INTO n FROM db.profile WHERE userid = user_id;
  ASSERT n = 5, format('C2 /sign/in failures counted: %s', n);
  SELECT lock_date INTO locked FROM db.user WHERE id = user_id;
  ASSERT locked > now(), 'C2 account locked after 5 failures';
  ASSERT NOT EXISTS (SELECT FROM db.iptable WHERE userid = user_id), 'C2 below the address threshold: no deny entry';
  -- the address is the transport's, not the one the request body names
  ASSERT NOT EXISTS (SELECT FROM db.log WHERE scope = 'auth' AND event = 'failure' AND text = '203.0.113.7'), 'C2 body host ignored';

  PERFORM set_config('daemon.client_host', '', true);

  -- C3. An expired lock does not stand in the way; a successful login resets the counter and its time.
  UPDATE db.user SET lock_date = now() - interval '1 second' WHERE id = user_id;
  ASSERT SignIn(CreateSystemOAuth2(), 'signin_probe', 'right-password', 'probe', '10.0.0.2') IS NOT NULL, 'C3 login after the lock expired';
  ASSERT NOT EXISTS (SELECT FROM db.profile WHERE userid = user_id AND (input_error <> 0 OR input_error_last IS NOT NULL)),
         'C3 counter and its time reset in every profile';
  ASSERT (SELECT lock_date FROM db.user WHERE id = user_id) IS NULL, 'C3 lock date cleared';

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

  -- C9. Nor does a host named in a sign-in nested in a batch (/run).
  SELECT r INTO answer FROM daemon.session_fetch(admin_session, session_secret(admin_session), 'POST', '/api/v1/run',
         '[{"path":"/api/v1/sign/in","payload":{"username":"signin_ro","password":"right-password","host":"10.0.0.9"}}]', 'probe', '10.0.0.1') AS r;
  PERFORM set_config('daemon.client_host', '', true);
  ASSERT NOT EXISTS (SELECT FROM db.session WHERE userid = readonly_id AND host = '10.0.0.9'),
         format('C9 nested sign-in does not choose its address: %s', answer);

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

  -- C10. A malformed client host does not turn the refusal into an error.
  PERFORM set_config('daemon.client_host', 'not-an-address', true);
  ASSERT SignIn(CreateSystemOAuth2(), 'signin_probe', 'wrong', 'probe', '10.0.0.6') IS NULL, 'C10 refused';
  PERFORM set_config('daemon.client_host', '', true);
END;
$$;
ROLLBACK;
