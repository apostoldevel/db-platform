-- Run as kernel on a disposable, initialized database with a web or native client.
-- The length of the sign-in code (CONFIG\OAuth2\Challenge, Length) and the cap of
-- Attempts for a short code. The SMS is caught in a temporary table, not sent.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL plpgsql.check_asserts = on;

CREATE TEMP TABLE sms_caught (id serial, phone text, message text);
GRANT ALL ON TABLE sms_caught TO PUBLIC;
GRANT ALL ON SEQUENCE sms_caught_id_seq TO PUBLIC;

CREATE OR REPLACE FUNCTION kernel.ChallengeRegistrationAvailable() RETURNS boolean
LANGUAGE sql AS $$ SELECT true $$;

CREATE OR REPLACE FUNCTION kernel.ChallengeRegistrationDocuments() RETURNS json
LANGUAGE sql AS $$ SELECT '[{"code":"terms","required":true}]'::json $$;

CREATE OR REPLACE FUNCTION kernel.SendSMSToPhone(pParent uuid, pProfile text, pMessage text, pPhone text) RETURNS uuid
LANGUAGE sql AS $$ INSERT INTO pg_temp.sms_caught (phone, message) VALUES (pPhone, pMessage) RETURNING gen_random_uuid() $$;

DO $$
DECLARE
  key constant text := 'CONFIG\OAuth2\Challenge';
  client text;
  audience_id integer;
  n integer := 0;
  v text;
  expected integer;
  answer jsonb;
  step1 jsonb;
  session_key text;
  sent text;
  wrong text;
  k integer;
BEGIN
  SELECT a.code, a.id INTO STRICT client, audience_id
    FROM oauth2.audience a JOIN oauth2.application p ON a.application = p.id
   WHERE p.type IN ('N', 'W') AND a.id = GetInternalAudience(a.code) LIMIT 1;
  UPDATE oauth2.audience SET authorization_challenge = true, challenge_registration = true WHERE id = audience_id;

  -- Nothing but the length and the attempts is under test: the limits stay out of the way.
  PERFORM RegSetValueInteger('CURRENT_CONFIG', key, 'PerHour', 1000, null);
  PERFORM RegSetValueInteger('CURRENT_CONFIG', key, 'PerDay', 1000, null);
  PERFORM RegSetValueInteger('CURRENT_CONFIG', key, 'HostPerHour', 1000, null);
  PERFORM RegSetValueInteger('CURRENT_CONFIG', key, 'Interval', 1, null);
  PERFORM RegSetValueInteger('CURRENT_CONFIG', key, 'RegisterPerHour', 1000, null);

  -- The length of the code sent: the key (empty = missing) and the digits it must give.
  FOREACH v IN ARRAY ARRAY['', '0', '-3', '1', '3', '4', '5', '6', '7', '9', '12', '100'] LOOP
    expected := CASE WHEN v IN ('', '0', '-3') THEN 6 WHEN v::int < 4 THEN 4 WHEN v::int > 9 THEN 9 ELSE v::int END;
    IF v = '' THEN
      PERFORM RegDeleteKeyValue('CURRENT_CONFIG', key, 'Length', null);
    ELSE
      PERFORM RegSetValueInteger('CURRENT_CONFIG', key, 'Length', v::int, null);
    END IF;
    n := n + 1;
    answer := daemon.authorization_challenge(client, jsonb_build_object('response_type', 'code', 'scope', current_database(),
              'code_challenge', repeat('a', 43), 'code_challenge_method', 'S256', 'login_hint', '7000000' || lpad(n::text, 4, '0')),
              'length test', '127.0.0.1');
    ASSERT answer->>'code' = '403', format('Length %s: step 1 answered %s', v, answer);
    SELECT substring(message FROM '[0-9]+') INTO STRICT sent FROM sms_caught WHERE phone = '7000000' || lpad(n::text, 4, '0');
    ASSERT length(sent) = expected, format('Length "%s": code of %s digits, expected %s', v, length(sent), expected);
  END LOOP;

  -- Leading zeros are kept: draw 4-digit codes until one starts with 0 (10 % a draw), at most 300 draws.
  PERFORM RegSetValueInteger('CURRENT_CONFIG', key, 'Length', 4, null);
  k := 0;
  LOOP
    k := k + 1;
    n := n + 1;
    answer := daemon.authorization_challenge(client, jsonb_build_object('response_type', 'code', 'scope', current_database(),
              'code_challenge', repeat('a', 43), 'code_challenge_method', 'S256', 'login_hint', '7000000' || lpad(n::text, 4, '0')),
              'length test', '127.0.0.1');
    SELECT substring(message FROM '[0-9]+') INTO STRICT sent FROM sms_caught WHERE phone = '7000000' || lpad(n::text, 4, '0');
    ASSERT length(sent) = 4, format('Leading zero: code "%s" is not of 4 digits', sent);
    EXIT WHEN sent LIKE '0%';
    ASSERT k < 300, 'Leading zero: no code starting with 0 in 300 draws';
  END LOOP;

  -- The attempts: configured, the length, the wrong codes the session takes before it is dead.
  FOR k IN SELECT * FROM generate_series(1, 6) LOOP
    DECLARE
      cfg_attempts integer := (ARRAY[5, 5, 5, 2, 5, 8])[k];
      cfg_length   integer := (ARRAY[6, 4, 5, 4, 9, 4])[k];
      allowed      integer := CASE WHEN cfg_length < 6 THEN least(cfg_attempts, 3) ELSE cfg_attempts END;
      i integer;
    BEGIN
      PERFORM RegSetValueInteger('CURRENT_CONFIG', key, 'Attempts', cfg_attempts, null);
      PERFORM RegSetValueInteger('CURRENT_CONFIG', key, 'Length', cfg_length, null);
      n := n + 1;
      step1 := daemon.authorization_challenge(client, jsonb_build_object('response_type', 'code', 'scope', current_database(),
                'code_challenge', repeat('a', 43), 'code_challenge_method', 'S256', 'login_hint', '7000000' || lpad(n::text, 4, '0')),
                'length test', '127.0.0.1');
      session_key := step1#>>'{body,auth_session}';
      SELECT substring(message FROM '[0-9]+') INTO STRICT sent FROM sms_caught WHERE phone = '7000000' || lpad(n::text, 4, '0');
      ASSERT length(sent) = cfg_length;
      wrong := lpad(((sent::bigint + 1) % (10::bigint ^ cfg_length)::bigint)::text, cfg_length, '0');

      FOR i IN 1 .. allowed LOOP
        answer := daemon.authorization_challenge(client, jsonb_build_object('auth_session', session_key, 'otp', wrong), 'length test', '127.0.0.1');
        ASSERT answer->>'code' = '403' AND answer#>>'{body,error}' = 'insufficient_authorization',
               format('Length %s, Attempts %s: wrong code %s of %s answered %s', cfg_length, cfg_attempts, i, allowed, answer);
      END LOOP;

      -- One more, even the right code: the session is spent.
      answer := daemon.authorization_challenge(client, jsonb_build_object('auth_session', session_key, 'otp', wrong), 'length test', '127.0.0.1');
      ASSERT answer#>>'{body,error}' = 'invalid_session', format('Length %s, Attempts %s: wrong code %s answered %s', cfg_length, cfg_attempts, allowed + 1, answer);
      answer := daemon.authorization_challenge(client, jsonb_build_object('auth_session', session_key, 'otp', sent), 'length test', '127.0.0.1');
      ASSERT answer#>>'{body,error}' = 'invalid_session', format('Length %s, Attempts %s: the right code after the last attempt answered %s', cfg_length, cfg_attempts, answer);
    END;
  END LOOP;

  -- A short code that is right is taken (registration phone: the answer asks for the registration).
  PERFORM RegSetValueInteger('CURRENT_CONFIG', key, 'Attempts', 5, null);
  PERFORM RegSetValueInteger('CURRENT_CONFIG', key, 'Length', 4, null);
  n := n + 1;
  step1 := daemon.authorization_challenge(client, jsonb_build_object('response_type', 'code', 'scope', current_database(),
            'code_challenge', repeat('a', 43), 'code_challenge_method', 'S256', 'login_hint', '7000000' || lpad(n::text, 4, '0')),
            'length test', '127.0.0.1');
  session_key := step1#>>'{body,auth_session}';
  SELECT substring(message FROM '[0-9]+') INTO STRICT sent FROM sms_caught WHERE phone = '7000000' || lpad(n::text, 4, '0');
  answer := daemon.authorization_challenge(client, jsonb_build_object('auth_session', session_key, 'otp', sent), 'length test', '127.0.0.1');
  ASSERT answer#>>'{body,registration_required}' = 'true', format('The right 4-digit code answered %s', answer);
END;
$$;

ROLLBACK;
