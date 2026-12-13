-- Run on an initialized disposable database without delivery workers.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL search_path = kernel, public, pg_temp;
SET LOCAL plpgsql.check_asserts = on;

DO $$
DECLARE
  email text := gen_random_uuid() || '@example.test';
  phone text := '7999' || lpad((random() * 9999999)::integer::text, 7, '0');
  ticket_id uuid;
  client text := oauth2_system_client_id();
  client_secret text;
BEGIN
  SELECT secret INTO STRICT client_secret FROM oauth2.audience WHERE code = client;
  ASSERT SignIn(CreateSystemOAuth2(), client, client_secret, 'quota test', '127.0.0.1') IS NOT NULL;
  PERFORM RegSetValueInteger('CURRENT_CONFIG', 'CONFIG\CurrentProject\Ticket', 'RecipientHourlyLimit', 5, null);

  FOR i IN 1..4 LOOP
    ticket_id := api.recovery_password(upper(email));
    ASSERT ticket_id IS NOT NULL AND NOT EXISTS (SELECT FROM db.recovery_ticket WHERE ticket = ticket_id);
  END LOOP;
  ticket_id := api.registration_code_by_email(email);
  ASSERT EXISTS (SELECT FROM db.recovery_ticket WHERE ticket = ticket_id AND type = 'V');
  BEGIN
    PERFORM api.recovery_password(email);
    RAISE EXCEPTION 'Expected sixth request to be refused';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'ERR-429-364:%' THEN RAISE; END IF;
  END;
  BEGIN
    PERFORM api.registration_code_by_email(email);
    RAISE EXCEPTION 'Expected email registration to respect the shared limit';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'ERR-429-364:%' THEN RAISE; END IF;
  END;
  RAISE NOTICE 'Fifth request issued a registration ticket; both email routes refused the sixth';

  FOR i IN 1..5 LOOP
    ticket_id := api.recovery_password('+' || phone);
    ASSERT ticket_id IS NOT NULL AND NOT EXISTS (SELECT FROM db.recovery_ticket WHERE ticket = ticket_id);
  END LOOP;
  BEGIN
    PERFORM api.registration_code_by_phone(phone);
    RAISE EXCEPTION 'Expected phone registration to respect opaque recoveries';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'ERR-429-364:%' THEN RAISE; END IF;
  END;
  RAISE NOTICE 'Independent phone allowance exhausted by opaque recoveries across number formats';

  phone := '7888' || right(phone, 7);
  ticket_id := api.registration_code_by_phone(phone);
  ASSERT EXISTS (SELECT FROM db.recovery_ticket WHERE ticket = ticket_id AND type = 'V');
  FOR i IN 1..4 LOOP
    ASSERT api.recovery_password(phone) IS NOT NULL;
  END LOOP;
  BEGIN
    PERFORM api.recovery_password(phone);
    RAISE EXCEPTION 'Expected issued SMS to use one recovery slot';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM NOT LIKE 'ERR-429-364:%' THEN RAISE; END IF;
  END;
  RAISE NOTICE 'Issued registration SMS used one slot for subsequent recovery';

  UPDATE db.log SET datetime = clock_timestamp() - interval '1 hour'
   WHERE id = (SELECT min(id) FROM db.log WHERE scope = 'auth.delivery'
                AND event = encode(hmac('mail:' || email, GetSecretKey(), 'sha256'), 'hex'));
  ASSERT FOUND;
  ASSERT api.recovery_password(email) IS NOT NULL;
  RAISE NOTICE 'An expired entry released one slot';
END;
$$;
ROLLBACK;
