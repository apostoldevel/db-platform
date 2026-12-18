-- Run as kernel on a disposable, initialized database with a web or native client.
-- The hook kernel.ChallengeFixedCode(phone, userid): absent or NULL — the usual random
-- code sent by SMS; a value — that code for an existing user, nothing sent, the limits
-- and the attempts as usual. The SMS is caught in a temporary table, not sent.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL plpgsql.check_asserts = on;

CREATE TEMP TABLE sms_caught (id serial, phone text, message text);
GRANT ALL ON TABLE sms_caught TO PUBLIC;
GRANT ALL ON SEQUENCE sms_caught_id_seq TO PUBLIC;

CREATE OR REPLACE FUNCTION kernel.SendSMS(pParent uuid, pProfile text, pMessage text, pUserId uuid DEFAULT current_userid()) RETURNS uuid
LANGUAGE sql AS $$ INSERT INTO pg_temp.sms_caught (phone, message) SELECT phone, pMessage FROM db.user WHERE id = pUserId RETURNING gen_random_uuid() $$;

CREATE OR REPLACE FUNCTION kernel.SendSMSToPhone(pParent uuid, pProfile text, pMessage text, pPhone text) RETURNS uuid
LANGUAGE sql AS $$ INSERT INTO pg_temp.sms_caught (phone, message) VALUES (pPhone, pMessage) RETURNING gen_random_uuid() $$;

CREATE FUNCTION pg_temp.step1(pClient text, pPhone text) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT daemon.authorization_challenge(pClient, jsonb_build_object('response_type', 'code', 'scope', current_scope_code(),
         'code_challenge', repeat('a', 43), 'code_challenge_method', 'S256', 'login_hint', pPhone), 'fixed test', '127.0.0.1')::jsonb
$f$;

CREATE FUNCTION pg_temp.step2(pClient text, pSession text, pOtp text) RETURNS jsonb
LANGUAGE sql AS $f$
  SELECT daemon.authorization_challenge(pClient, jsonb_build_object('auth_session', pSession, 'otp', pOtp), 'fixed test', '127.0.0.1')::jsonb
$f$;

DO $$
DECLARE
  key constant text := 'CONFIG\OAuth2\Challenge';
  client text;
  audience_id integer;
  u uuid;
  answer jsonb;
  step jsonb;
  sess text;
  sent text;
  v_phone constant text := '79990002201';
  v_other constant text := '79990002202';
  v_nobody constant text := '79990002203';
  i integer;
  admin_session text;
BEGIN
  SELECT a.code, a.id INTO STRICT client, audience_id
    FROM oauth2.audience a JOIN oauth2.application p ON a.application = p.id
   WHERE p.type IN ('N', 'W') AND a.id = GetInternalAudience(a.code) LIMIT 1;
  UPDATE oauth2.audience SET authorization_challenge = true, challenge_registration = false WHERE id = audience_id;

  PERFORM RegSetValueInteger('CURRENT_CONFIG', key, 'PerHour', 1000, null);
  PERFORM RegSetValueInteger('CURRENT_CONFIG', key, 'PerDay', 1000, null);
  PERFORM RegSetValueInteger('CURRENT_CONFIG', key, 'HostPerHour', 1000, null);
  PERFORM RegSetValueInteger('CURRENT_CONFIG', key, 'Interval', 1, null);
  PERFORM RegSetValueInteger('CURRENT_CONFIG', key, 'Attempts', 3, null);
  PERFORM RegSetValueInteger('CURRENT_CONFIG', key, 'Length', 6, null);

  admin_session := GetSession(GetUser('admin'), CreateOAuth2(audience_id, ARRAY[current_scope_code()], 'online', null, null),
                              'fixed test', '127.0.0.1', true, false);
  ASSERT admin_session IS NOT NULL;
  u := CreateUser('fixed-code-1', 'Fixed-test-1', 'fixed-code-1', v_phone, null, pPasswordChange => false);
  UPDATE db.profile SET phone_verified = true WHERE userid = u;
  u := CreateUser('fixed-code-2', 'Fixed-test-2', 'fixed-code-2', v_other, null, pPasswordChange => false);
  UPDATE db.profile SET phone_verified = true WHERE userid = u;

  -- A: no hook at all — a random code is sent.
  ASSERT to_regprocedure('kernel.ChallengeFixedCode(text,uuid)') IS NULL, 'A: the platform ships no hook body';
  step := pg_temp.step1(client, v_phone);
  ASSERT step->>'code' = '403', format('A: step 1 answered %s', step);
  SELECT substring(message FROM '[0-9]+') INTO STRICT sent FROM sms_caught WHERE phone = v_phone ORDER BY id DESC LIMIT 1;
  ASSERT length(sent) = 6, 'A: the code sent has 6 digits';
  answer := pg_temp.step2(client, step#>>'{body,auth_session}', sent);
  ASSERT answer->>'code' = '200', format('A: the code sent answered %s', answer);
  RAISE NOTICE 'A ok';

  -- B: hook returns NULL (and an empty string) — the same.
  CREATE FUNCTION kernel.ChallengeFixedCode(pPhone text, pUserId uuid) RETURNS text
  LANGUAGE sql AS $f$ SELECT NULL::text $f$;
  PERFORM pg_sleep(1.1);
  DELETE FROM sms_caught;
  step := pg_temp.step1(client, v_phone);
  ASSERT step->>'code' = '403', format('B: step 1 answered %s', step);
  ASSERT (SELECT count(*) FROM sms_caught WHERE phone = v_phone) = 1, 'B: a NULL hook sends the SMS';
  CREATE OR REPLACE FUNCTION kernel.ChallengeFixedCode(pPhone text, pUserId uuid) RETURNS text
  LANGUAGE sql AS $f$ SELECT ''::text $f$;
  PERFORM pg_sleep(1.1);
  step := pg_temp.step1(client, v_phone);
  ASSERT (SELECT count(*) FROM sms_caught WHERE phone = v_phone) = 2, 'B: an empty hook sends the SMS';
  RAISE NOTICE 'B ok';

  -- C: hook gives a code for one number — no SMS for it, the code is taken; another number keeps the SMS.
  CREATE OR REPLACE FUNCTION kernel.ChallengeFixedCode(pPhone text, pUserId uuid) RETURNS text
  LANGUAGE sql AS $f$ SELECT CASE WHEN pPhone IN ('79990002201', '79990002203') THEN '424242' END $f$;
  PERFORM pg_sleep(1.1);
  DELETE FROM sms_caught;
  step := pg_temp.step1(client, v_phone);
  sess := step#>>'{body,auth_session}';
  ASSERT step->>'code' = '403' AND sess IS NOT NULL, format('C: step 1 answered %s', step);
  ASSERT (SELECT count(*) FROM sms_caught) = 0, 'C: nothing is sent for a fixed code';
  ASSERT (SELECT code_hash IS NOT NULL AND userid IS NOT NULL FROM db.auth_challenge WHERE session_hash = encode(digest(sess, 'sha256'), 'hex')), 'C: the row holds a code hash and the user';
  ASSERT (SELECT count(*) FROM db.auth_challenge WHERE code_hash = '424242') = 0, 'C: the code is not stored in the clear';
  ASSERT (SELECT code_hash = encode(hmac('424242' || ':' || session_hash, GetSecretKey(), 'sha256'), 'hex') FROM db.auth_challenge WHERE session_hash = encode(digest(sess, 'sha256'), 'hex')), 'C: the stored value is the keyed hash';
  answer := pg_temp.step2(client, sess, '000000');
  ASSERT answer->>'code' = '403', format('C: a wrong code answered %s', answer);
  answer := pg_temp.step2(client, sess, '424242');
  ASSERT answer->>'code' = '200' AND answer#>>'{body,authorization_code}' IS NOT NULL, format('C: the fixed code answered %s', answer);
  answer := pg_temp.step2(client, sess, '424242');
  ASSERT answer#>>'{body,error}' = 'invalid_session', format('C: the fixed code taken twice answered %s', answer);
  PERFORM pg_sleep(1.1);
  step := pg_temp.step1(client, v_other);
  ASSERT (SELECT count(*) FROM sms_caught WHERE phone = v_other) = 1, 'C: a number the hook leaves alone gets the SMS';
  RAISE NOTICE 'C ok';

  -- D: the attempts hold: Attempts wrong codes kill the session, the right one too.
  PERFORM pg_sleep(1.1);
  step := pg_temp.step1(client, v_phone);
  sess := step#>>'{body,auth_session}';
  FOR i IN 1 .. 3 LOOP
    answer := pg_temp.step2(client, sess, lpad(i::text, 6, '0'));
    ASSERT answer->>'code' = '403', format('D: wrong code %s answered %s', i, answer);
  END LOOP;
  answer := pg_temp.step2(client, sess, '424242');
  ASSERT answer#>>'{body,error}' = 'invalid_session', format('D: the fixed code after the attempts answered %s', answer);
  RAISE NOTICE 'D ok';

  -- E: the interval holds.
  PERFORM RegSetValueInteger('CURRENT_CONFIG', key, 'Interval', 600, null);
  PERFORM pg_sleep(1.1);
  step := pg_temp.step1(client, v_phone);
  step := pg_temp.step1(client, v_phone);
  ASSERT step->>'code' = '429', format('E: the second request answered %s', step);
  PERFORM RegSetValueInteger('CURRENT_CONFIG', key, 'Interval', 1, null);
  RAISE NOTICE 'E ok';

  -- F: a number nobody holds: the hook is not asked, the fixed code gives nothing.
  PERFORM pg_sleep(1.1);
  DELETE FROM sms_caught;
  step := pg_temp.step1(client, v_nobody);
  sess := step#>>'{body,auth_session}';
  ASSERT step->>'code' = '403', format('F: step 1 answered %s', step);
  ASSERT (SELECT count(*) FROM sms_caught) = 0, 'F: no SMS for an unknown number';
  answer := pg_temp.step2(client, sess, '424242');
  ASSERT answer->>'code' <> '200', format('F: the fixed code of an unknown number answered %s', answer);
  RAISE NOTICE 'F ok';

  -- G: a hook answer of the wrong length, or an error in the hook, leaves the random code and the SMS.
  CREATE OR REPLACE FUNCTION kernel.ChallengeFixedCode(pPhone text, pUserId uuid) RETURNS text
  LANGUAGE sql AS $f$ SELECT '12'::text $f$;
  PERFORM pg_sleep(1.1);
  DELETE FROM sms_caught;
  step := pg_temp.step1(client, v_phone);
  ASSERT step->>'code' = '403', format('G: step 1 answered %s', step);
  ASSERT (SELECT count(*) FROM sms_caught WHERE phone = v_phone) = 1, 'G: a short answer sends the SMS';
  ASSERT pg_temp.step2(client, step#>>'{body,auth_session}', '12')->>'code' <> '200', 'G: the short code is not accepted';
  CREATE OR REPLACE FUNCTION kernel.ChallengeFixedCode(pPhone text, pUserId uuid) RETURNS text
  LANGUAGE plpgsql AS $f$ BEGIN RAISE EXCEPTION 'broken hook'; END $f$;
  PERFORM pg_sleep(1.1);
  step := pg_temp.step1(client, v_phone);
  ASSERT step->>'code' = '403', format('G: step 1 with a broken hook answered %s', step);
  ASSERT (SELECT count(*) FROM sms_caught WHERE phone = v_phone) = 2, 'G: a broken hook sends the SMS';
  RAISE NOTICE 'G ok';
END;
$$;

ROLLBACK;
