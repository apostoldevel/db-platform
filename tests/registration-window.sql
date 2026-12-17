-- Run as kernel on a disposable, initialized database with a web or native client.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL plpgsql.check_asserts = on;

CREATE OR REPLACE FUNCTION kernel.ChallengeRegistrationDocuments() RETURNS json
LANGUAGE sql AS $$ SELECT '[{"code":"terms","required":true}]'::json $$;

-- The incomplete-consent case only reads the documents.
CREATE OR REPLACE FUNCTION kernel.ChallengeRegistration(
  pPhone text, pName jsonb, pEmail text, pConsents text[], pHost inet, pAgent text
) RETURNS uuid LANGUAGE sql AS $$ SELECT null::uuid $$;

DO $$
DECLARE
  client text;
  audience_id integer;
  session_key text := gen_random_uuid()::text;
  session_hash_value text := encode(digest(session_key, 'sha256'), 'hex');
  otp_request jsonb := jsonb_build_object('auth_session', session_key, 'otp', '123456');
  issued_deadline timestamptz := clock_timestamp() + interval '10 seconds';
  saved_deadline timestamptz;
  challenge_id bigint;
  answer jsonb;
BEGIN
  SELECT a.code, a.id INTO STRICT client, audience_id
    FROM oauth2.audience a JOIN oauth2.application p ON a.application = p.id
   WHERE p.type IN ('N', 'W') AND a.id = GetInternalAudience(a.code) LIMIT 1;
  UPDATE oauth2.audience SET authorization_challenge = true, challenge_registration = true WHERE id = audience_id;
  PERFORM RegSetValueString('CURRENT_CONFIG', 'CONFIG\OAuth2\Challenge', 'RegistrationWindow', '12 minutes', null);

  INSERT INTO db.auth_challenge(session_hash, audience, phone_hash, code_hash, code_challenge, scopes,
                                created, expires, registration_phone, registration_scope)
  VALUES (session_hash_value, audience_id, 'test', encode(hmac('123456:' || session_hash_value, GetSecretKey(), 'sha256'), 'hex'),
          repeat('a', 43), ARRAY[current_database()::text], issued_deadline - interval '5 minutes',
          issued_deadline, pgp_sym_encrypt('70000000000', session_key), gen_random_uuid())
  RETURNING id INTO challenge_id;

  answer := daemon.authorization_challenge(client, otp_request || '{"otp":"000000"}', 'window test', '127.0.0.1');
  ASSERT answer#>>'{body,error}' = 'insufficient_authorization';
  ASSERT (SELECT expires = issued_deadline AND verified IS NULL FROM db.auth_challenge WHERE id = challenge_id);

  answer := daemon.authorization_challenge(client, otp_request, 'window test', '127.0.0.1');
  ASSERT answer#>>'{body,registration_required}' = 'true', 'Expected registration documents';
  ASSERT (answer#>>'{body,expires_in}')::int BETWEEN 719 AND 720, 'Expected configured registration window';
  SELECT expires INTO STRICT saved_deadline FROM db.auth_challenge WHERE id = challenge_id;
  ASSERT saved_deadline <= issued_deadline + interval '12 minutes';
  ASSERT (SELECT code_expires = issued_deadline FROM db.auth_challenge WHERE id = challenge_id);

  answer := daemon.authorization_challenge(client, otp_request, 'window test', '127.0.0.1');
  ASSERT answer#>>'{body,registration_required}' = 'true';
  ASSERT (SELECT expires = saved_deadline FROM db.auth_challenge WHERE id = challenge_id);

  UPDATE db.auth_challenge SET code_expires = clock_timestamp() - interval '1 second' WHERE id = challenge_id;
  answer := daemon.authorization_challenge(client, otp_request, 'window test', '127.0.0.1');
  ASSERT answer#>>'{body,error}' = 'invalid_session', 'Expected the original OTP deadline';
  answer := daemon.authorization_challenge(client, jsonb_build_object('auth_session', session_key, 'registration',
             '{"name":{"first":"A","last":"B"},"consents":[]}'::jsonb), 'window test', '127.0.0.1');
  ASSERT answer#>>'{body,registration_required}' = 'true', 'Expected the registration session to remain open';
END;
$$;

-- Supply the optional invitation relation in this disposable transaction.
ALTER TABLE IF EXISTS db.tenant_invite RENAME TO registration_window_saved_invites;
CREATE TABLE db.tenant_invite (ticket uuid PRIMARY KEY);

DO $$
DECLARE
  ticket_id uuid;
  owner_id uuid := GetUser('admin');
  key_path constant text := 'CONFIG\CurrentProject\Ticket';
  result_ok boolean;
  value text;
BEGIN
  FOREACH value IN ARRAY ARRAY['', 'invalid', '0', '-5 minutes', '30', ' +30.5 '] LOOP
    PERFORM RegSetValueString('CURRENT_CONFIG', key_path, 'RegistrationWindow', value, null);
    ASSERT RegGetPositiveInterval(key_path, 'RegistrationWindow', interval '30 minutes') = interval '30 minutes';
  END LOOP;
  FOREACH value IN ARRAY ARRAY['30 days', '31 days', '90 days', '1 month'] LOOP
    PERFORM RegSetValueString('CURRENT_CONFIG', key_path, 'RegistrationWindow', value, null);
    ASSERT RegGetPositiveInterval(key_path, 'RegistrationWindow', interval '30 minutes')::text = '30 days',
           'Expected a maximum of 30 days';
  END LOOP;
  PERFORM RegSetValueString('CURRENT_CONFIG', key_path, 'RegistrationWindow', '15 minutes', null);
  PERFORM RegSetValueInteger('CURRENT_CONFIG', key_path, 'Attempts', 2, null);
  ticket_id := NewRecoveryTicket(owner_id, '456789', 'registration test', Now(), Now() + interval '2 minutes');
  UPDATE db.recovery_ticket SET type = 'V' WHERE ticket = ticket_id;
  SELECT result INTO result_ok FROM api.check_registration_code(ticket_id, '111111');
  ASSERT result_ok IS FALSE;
  ASSERT (SELECT attempts = 1 AND code_expires IS NULL FROM db.recovery_ticket WHERE ticket = ticket_id);
  SELECT result INTO result_ok FROM api.check_registration_code(ticket_id, '456789');
  ASSERT result_ok IS TRUE;
  ASSERT (SELECT validToDate = Now() + interval '15 minutes' AND code_expires = Now() + interval '2 minutes'
            FROM db.recovery_ticket WHERE ticket = ticket_id);
  PERFORM RegSetValueString('CURRENT_CONFIG', key_path, 'RegistrationWindow', '1 hour', null);
  SELECT result INTO result_ok FROM api.check_registration_code(ticket_id, '456789');
  ASSERT result_ok IS TRUE;
  ASSERT (SELECT validToDate = Now() + interval '15 minutes' FROM db.recovery_ticket WHERE ticket = ticket_id);
  UPDATE db.recovery_ticket SET code_expires = Now() - interval '1 second' WHERE ticket = ticket_id;
  SELECT result INTO result_ok FROM api.check_registration_code(ticket_id, '456789');
  ASSERT result_ok IS FALSE;
  ASSERT CheckRecoveryTicket(ticket_id, '456789', 'V') = owner_id, 'Ticket remains available for signup';
  UPDATE db.recovery_ticket SET attempts = 2 WHERE ticket = ticket_id;
  ASSERT CheckRecoveryTicket(ticket_id, '456789', 'V') IS NULL;

  ticket_id := NewRecoveryTicket(owner_id, '654321', 'invitation test', Now(), Now() + interval '2 minutes');
  UPDATE db.recovery_ticket SET type = 'V' WHERE ticket = ticket_id;
  INSERT INTO db.tenant_invite (ticket) VALUES (ticket_id);
  SELECT result INTO result_ok FROM api.check_registration_code(ticket_id, '654321');
  ASSERT result_ok IS TRUE;
  ASSERT (SELECT validToDate = Now() + interval '2 minutes' AND code_expires IS NULL
            FROM db.recovery_ticket WHERE ticket = ticket_id), 'Invitation keeps its original deadline';
END;
$$;
DO $$
DECLARE
  key_path constant text := 'CONFIG\CurrentProject\Ticket';
  phone constant text := '70000000178';
  system_client text := oauth2_system_client_id();
  client_secret text;
  session_code text;
  ticket_id uuid;
  next_id uuid;
  recovery_id uuid;
  other_id uuid;
BEGIN
  SELECT secret INTO STRICT client_secret FROM oauth2.audience WHERE code = system_client;
  session_code := SignIn(CreateSystemOAuth2(), system_client, client_secret, 'registration test', '127.0.0.1');
  ASSERT session_code IS NOT NULL;
  PERFORM RegSetValueString('CURRENT_CONFIG', key_path, 'EmailLifetime', '8 minutes', null);
  ticket_id := api.registration_code_by_email('registration-window@example.test');
  ASSERT (SELECT validToDate - validFromDate = interval '8 minutes' FROM db.recovery_ticket WHERE ticket = ticket_id),
         'Expected configured email lifetime';

  PERFORM RegSetValueString('CURRENT_CONFIG', key_path, 'PhoneLifetime', '30 seconds', null);
  PERFORM RegSetValueString('CURRENT_CONFIG', key_path, 'PhoneResendInterval', '1 minute', null);
  ticket_id := api.registration_code_by_phone(phone);
  ASSERT (SELECT issued_expires = validToDate AND validToDate - validFromDate = interval '30 seconds'
            FROM db.recovery_ticket WHERE ticket = ticket_id), 'Expected configured phone lifetime';
  UPDATE db.recovery_ticket SET validFromDate = Now() - interval '40 seconds',
         validToDate = Now() - interval '10 seconds', issued_expires = Now() - interval '10 seconds' WHERE ticket = ticket_id;
  next_id := api.registration_code_by_phone(phone);
  ASSERT NOT EXISTS (SELECT FROM db.recovery_ticket WHERE ticket = next_id), 'Resend interval still active';
  ASSERT (SELECT used IS NULL FROM db.recovery_ticket WHERE ticket = ticket_id), 'Suppressed resend preserves ticket';
  UPDATE db.recovery_ticket SET validFromDate = Now() - interval '70 seconds',
         validToDate = Now() + interval '2 minutes', issued_expires = Now() + interval '2 minutes' WHERE ticket = ticket_id;
  recovery_id := NewRecoveryTicket(GetUser('admin'), '123456', encode(digest(phone, 'sha1'), 'hex'),
                                  Now() - interval '1 hour', Now() + interval '1 hour');
  other_id := NewRecoveryTicket(GetUser('admin'), '123456', 'another phone', Now(), Now() + interval '3 minutes');
  UPDATE db.recovery_ticket SET type = 'V' WHERE ticket = other_id;
  next_id := api.registration_code_by_phone(phone);
  ASSERT EXISTS (SELECT FROM db.recovery_ticket WHERE ticket = next_id), 'Resend interval elapsed';
  ASSERT (SELECT used IS NOT NULL FROM db.recovery_ticket WHERE ticket = ticket_id), 'Previous phone ticket closed';
  ASSERT (SELECT count(*) = 3 FROM db.recovery_ticket WHERE ticket IN (next_id, recovery_id, other_id) AND used IS NULL),
         'New ticket, recovery ticket and other phone remain available';
  UPDATE db.recovery_ticket SET validFromDate = Now() - interval '1 seconds', validToDate = Now() WHERE ticket = next_id;
  next_id := api.registration_code_by_phone(phone);
  ASSERT EXISTS (SELECT FROM db.recovery_ticket WHERE ticket = next_id), 'Early closure releases resend';
  UPDATE db.recovery_ticket SET validFromDate = Now() - interval '2 seconds', validToDate = Now() WHERE ticket = next_id;
  PERFORM RegSetValueInteger('CURRENT_CONFIG', key_path, 'PhoneRequestLimit', 1, null);
  INSERT INTO db.api_log(path, session, json) VALUES ('/user/registration/code', session_code, jsonb_build_object('phone', phone));
  next_id := api.registration_code_by_phone(phone);
  ASSERT EXISTS (SELECT FROM db.recovery_ticket WHERE ticket = next_id), 'Threshold allows the boundary count';
  UPDATE db.recovery_ticket SET validFromDate = Now() - interval '3 seconds', validToDate = Now() WHERE ticket = next_id;
  INSERT INTO db.api_log(path, session, json) VALUES ('/user/registration/code', session_code, jsonb_build_object('phone', phone));
  BEGIN
    PERFORM api.registration_code_by_phone(phone);
    RAISE EXCEPTION 'Expected the threshold to refuse the next request';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'ERR-429-364:%' THEN RAISE; END IF;
  END;
  ASSERT current_session() = session_code AND EXISTS (SELECT FROM db.session WHERE code = session_code),
         'A refused request keeps the session';
END;
$$;

-- Several numbers in one session, through the route and its journal.
DO $$
DECLARE
  key_path constant text := 'CONFIG\CurrentProject\Ticket';
  system_client text := oauth2_system_client_id();
  client_secret text;
  session_code text;
  answer jsonb;
  step record;
BEGIN
  SELECT secret INTO STRICT client_secret FROM oauth2.audience WHERE code = system_client;
  PERFORM RegSetValueInteger('CURRENT_CONFIG', key_path, 'PhoneRequestLimit', 3, null);
  session_code := SignIn(CreateSystemOAuth2(), system_client, client_secret, 'registration numbers', '127.0.0.1');
  ASSERT session_code IS NOT NULL;

  FOR step IN
    SELECT * FROM (VALUES
      (1, '70000000201', true,  'the first number'),
      (2, '70000000202', true,  'a corrected number'),
      (3, '70000000203', true,  'the third number'),
      (4, '70000000204', false, 'the fourth number'),
      (5, '70000000205', false, 'one more number'),
      (6, '70000000201', true,  'a known number after a refusal'),
      (7, '+7 000 000-02-01', true, 'another spelling of a known number'),
      (8, '70000000201', false, 'the fourth request for one number'),
      (9, '70000000202', true,  'another known number after that refusal')
    ) AS x(id, phone, granted, title) ORDER BY id
  LOOP
    -- The resend interval of the earlier codes is over.
    UPDATE db.recovery_ticket t SET validFromDate = Now() - (step.id * 1000 + n.num) * interval '1 second'
      FROM (SELECT ticket, row_number() OVER () AS num FROM db.recovery_ticket WHERE type = 'V') n
     WHERE t.ticket = n.ticket;

    SELECT r::jsonb INTO STRICT answer
      FROM api.run('POST', '/api/v1/user/registration/code', jsonb_build_object('phone', step.phone)) r;

    IF step.granted THEN
      ASSERT EXISTS (SELECT FROM db.recovery_ticket WHERE ticket = (answer->>'ticket')::uuid AND type = 'V'),
             format('Expected a ticket for %s, got %s', step.title, answer);
    ELSE
      ASSERT answer#>>'{error,code}' = '429' AND answer#>>'{error,error}' = 'ERR-429-364',
             format('Expected a refusal for %s, got %s', step.title, answer);
    END IF;
    ASSERT current_session() = session_code AND EXISTS (SELECT FROM db.session WHERE code = session_code),
           format('The session is open after %s', step.title);
  END LOOP;

  PERFORM RegSetValueInteger('CURRENT_CONFIG', key_path, 'PhoneNumberLimit', 4, null);
  UPDATE db.recovery_ticket SET validFromDate = Now() - interval '10 hours' WHERE ticket = (answer->>'ticket')::uuid;
  SELECT r::jsonb INTO STRICT answer
    FROM api.run('POST', '/api/v1/user/registration/code', '{"phone":"70000000204"}') r;
  ASSERT EXISTS (SELECT FROM db.recovery_ticket WHERE ticket = (answer->>'ticket')::uuid),
         format('PhoneNumberLimit sets the limit, got %s', answer);

  -- A new session starts its own count.
  PERFORM RegSetValueInteger('CURRENT_CONFIG', key_path, 'PhoneNumberLimit', 3, null);
  UPDATE db.recovery_ticket SET validFromDate = Now() - interval '11 hours' WHERE ticket = (answer->>'ticket')::uuid;
  session_code := SignIn(CreateSystemOAuth2(), system_client, client_secret, 'registration numbers', '127.0.0.1');
  SELECT r::jsonb INTO STRICT answer
    FROM api.run('POST', '/api/v1/user/registration/code', '{"phone":"70000000205"}') r;
  ASSERT EXISTS (SELECT FROM db.recovery_ticket WHERE ticket = (answer->>'ticket')::uuid), 'A new session has its own count';
END;
$$;
ROLLBACK;
