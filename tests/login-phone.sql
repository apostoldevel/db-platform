-- Run as kernel on a disposable initialized database that has an external
-- provider (oauth2.provider.type = 'E') with an issuer and an audience.
--
-- daemon.login and the phone number of an external provider's token:
--   P1  a confirmed number that nobody holds is stored on the new account and
--       marked confirmed; an unconfirmed one is neither stored nor used;
--   A1  phone_required and no number                   -> ERR-400-075
--   A2  phone_required, the claim says "not verified"  -> ERR-400-075, phone_trusted does not override it
--   A3  phone_required + phone_trusted, nested path    -> signed in, number stored
--   A4  a malformed number is no number, not an exception
--   B1  a confirmed number of an account that confirmed it -> that account, linked; the second login lands there too
--   B2  the holder never confirmed the number          -> a new account, without the number
--   B3  the provider does not confirm the number       -> a new account, no link
--   P0  a provider whose rule names no phone key: the number is not read
--   G1  the address finds one account, the number another -> the address wins, as before
--   G2  the number's account holds another address                 -> ERR-400-076
--   G3  the number's account has another identity of this provider -> ERR-400-076
--   E1  linking by a confirmed address alone is unchanged
--   E2  the address and the number lead to the same account -> that account
--
-- One transaction, rolled back.
--   psql -h <host> -p <port> -U kernel -d <db> -v ON_ERROR_STOP=1 -f tests/login-phone.sql
\set ON_ERROR_STOP on
\pset pager off

SET search_path TO kernel, pg_temp;

BEGIN;

DO $$
BEGIN
  ASSERT false;
  RAISE EXCEPTION 'plpgsql.check_asserts is off: this test would prove nothing';
EXCEPTION WHEN assert_failure THEN
  NULL;
END $$;

CREATE TABLE pg_temp.ctx (provider integer, issuer text, audience text, secret text, base jsonb);

INSERT INTO pg_temp.ctx
SELECT p.id, i.code, a.code, a.secret, coalesce(c.claims, '{}'::jsonb)
  FROM oauth2.provider p
 INNER JOIN oauth2.issuer i ON i.provider = p.id
 INNER JOIN oauth2.audience a ON a.provider = p.id
  LEFT JOIN oauth2.provider_claim c ON c.provider = p.id
 WHERE p.type = 'E'
 ORDER BY p.id, i.id, a.id
 LIMIT 1;

DO $$ BEGIN ASSERT (SELECT count(*) FROM pg_temp.ctx) = 1, 'fixture: no external provider'; END $$;

-- The provider's claim rule: its own mapping plus the given keys.
CREATE FUNCTION pg_temp.rule(pKeys jsonb) RETURNS void AS $$
  INSERT INTO oauth2.provider_claim (provider, claims)
  SELECT provider, base || pKeys FROM pg_temp.ctx
  ON CONFLICT (provider) DO UPDATE SET claims = EXCLUDED.claims;
$$ LANGUAGE sql;

-- A login with the given claims; the address goes under the provider's own claim name.
CREATE FUNCTION pg_temp.login(pSub text, pClaims jsonb, pEmail text DEFAULT null, pEmailVerified boolean DEFAULT null) RETURNS json AS $$
DECLARE
  c   record;
  r   json;
  t   jsonb;
BEGIN
  SELECT * INTO c FROM pg_temp.ctx;
  t := jsonb_build_object('iss', c.issuer, 'aud', c.audience, 'sub', pSub,
                          'exp', extract(epoch FROM now() + interval '10 minutes')::bigint) || pClaims;
  IF pEmail IS NOT NULL THEN
    t := t || jsonb_build_object(coalesce(c.base->>'email', 'email'), pEmail);
  END IF;
  IF pEmailVerified IS NOT NULL THEN
    t := t || jsonb_build_object(coalesce(c.base->>'email_verified', 'email_verified'), pEmailVerified);
  END IF;
  SELECT x INTO r FROM daemon.login(sign(t::json, c.secret), 'phone test', '127.0.0.1') AS x LIMIT 1;
  PERFORM set_config('daemon.client_host', '', true);
  RETURN r;
END;
$$ LANGUAGE plpgsql;

CREATE FUNCTION pg_temp.linked(pSub text) RETURNS uuid AS $$
  SELECT a.userid FROM db.auth a INNER JOIN pg_temp.ctx c ON true
   INNER JOIN oauth2.audience au ON au.id = a.audience AND au.provider = c.provider
   WHERE a.code = pSub;
$$ LANGUAGE sql;

CREATE FUNCTION pg_temp.holder(pName text, pPhone text, pConfirmed boolean, pEmail text DEFAULT null) RETURNS uuid AS $$
DECLARE
  u uuid;
BEGIN
  u := CreateUser(pName, 'Phone-test-1', pName, pPhone, pEmail, pPasswordChange => false);
  UPDATE db.profile SET phone_verified = pConfirmed WHERE userid = u;
  ASSERT FOUND, 'fixture: the holder has no profile';
  RETURN u;
END;
$$ LANGUAGE plpgsql;

DO $$
DECLARE
  r       json;
  u       uuid;
  h       uuid;
  h2      uuid;
  n0      bigint;
  n1      bigint;
BEGIN
  -- P0
  PERFORM pg_temp.rule('{}');
  r := pg_temp.login('phone-p0', '{"phone_number": "+7 999 000-11-00", "phone_number_verified": true}');
  ASSERT r->>'access_token' IS NOT NULL, format('P0 signed in: %s', r->'error');
  ASSERT (SELECT phone FROM db.user WHERE id = pg_temp.linked('phone-p0')) IS NULL, 'P0 number not read without a rule';
  RAISE NOTICE 'P0 ok';

  -- P1
  PERFORM pg_temp.rule('{"phone": "phone_number"}');
  r := pg_temp.login('phone-p1', '{"phone_number": "+7 999 000-11-01", "phone_number_verified": true}');
  ASSERT r->>'access_token' IS NOT NULL, format('P1 signed in: %s', r);
  u := pg_temp.linked('phone-p1');
  ASSERT (SELECT phone FROM db.user WHERE id = u) = '79990001101', 'P1 number stored';
  ASSERT (SELECT bool_and(phone_verified) FROM db.profile WHERE userid = u), 'P1 number confirmed';

  r := pg_temp.login('phone-p1b', '{"phone_number": "+7 999 000-11-02", "phone_number_verified": false}');
  ASSERT r->>'access_token' IS NOT NULL, format('P1 unconfirmed signed in: %s', r);
  u := pg_temp.linked('phone-p1b');
  ASSERT (SELECT phone FROM db.user WHERE id = u) IS NULL, 'P1 unconfirmed number not stored';
  ASSERT NOT EXISTS (SELECT FROM db.user WHERE phone = '79990001102'), 'P1 unconfirmed number nowhere';
  ASSERT NOT (SELECT bool_or(phone_verified) FROM db.profile WHERE userid = u), 'P1 unconfirmed not marked';
  RAISE NOTICE 'P1 ok';

  -- A1
  PERFORM pg_temp.rule('{"phone_required": true}');
  r := pg_temp.login('phone-a1', '{}');
  ASSERT r->'error'->>'error' = 'ERR-400-075', format('A1 refused: %s', r->>'error');
  ASSERT pg_temp.linked('phone-a1') IS NULL, 'A1 no identity';
  RAISE NOTICE 'A1 ok';

  -- A2
  PERFORM pg_temp.rule('{"phone_required": true, "phone_trusted": true}');
  r := pg_temp.login('phone-a2', '{"phone_number": "79990001104", "phone_number_verified": "false"}');
  ASSERT r->'error'->>'error' = 'ERR-400-075', format('A2 refused: %s', r->>'error');
  ASSERT pg_temp.linked('phone-a2') IS NULL, 'A2 no identity';
  RAISE NOTICE 'A2 ok';

  -- A3
  PERFORM pg_temp.rule('{"phone_required": true, "phone_trusted": true, "phone": ["default_phone", "number"]}');
  r := pg_temp.login('phone-a3', '{"default_phone": {"id": 1, "number": "+79990001103"}}');
  ASSERT r->>'access_token' IS NOT NULL, format('A3 signed in: %s', r);
  ASSERT (SELECT phone FROM db.user WHERE id = pg_temp.linked('phone-a3')) = '79990001103', 'A3 nested number stored';
  RAISE NOTICE 'A3 ok';

  -- A4
  r := pg_temp.login('phone-a4', '{"default_phone": {"number": "12-34"}}');
  ASSERT r->'error'->>'error' = 'ERR-400-075', format('A4 malformed under phone_required: %s', r);
  PERFORM pg_temp.rule('{"phone_trusted": true, "phone": ["default_phone", "number"]}');
  r := pg_temp.login('phone-a4', '{"default_phone": {"number": "12-34"}}');
  ASSERT r->>'access_token' IS NOT NULL, format('A4 malformed number ignored: %s', r);
  -- an empty path is no path: not the whole payload read as a number
  PERFORM pg_temp.rule('{"phone_required": true, "phone_trusted": true, "phone": []}');
  r := pg_temp.login('phone-a4b', '{"x": "79990001199"}');
  ASSERT r->'error'->>'error' = 'ERR-400-075', format('A4 empty path: %s', r);
  RAISE NOTICE 'A4 ok';

  -- B1
  PERFORM pg_temp.rule('{"phone_trusted": true, "phone": ["default_phone", "number"]}');
  h := pg_temp.holder('phone-b1-holder', '79990001201', true);
  SELECT count(*) INTO n0 FROM db.user;
  r := pg_temp.login('phone-b1', '{"default_phone": {"number": "+7 (999) 000-12-01"}}');
  ASSERT r->>'access_token' IS NOT NULL, format('B1 signed in: %s', r);
  ASSERT pg_temp.linked('phone-b1') = h, 'B1 linked to the holder';
  SELECT count(*) INTO n1 FROM db.user;
  ASSERT n1 = n0, 'B1 no new account';
  r := pg_temp.login('phone-b1', '{"default_phone": {"number": "+79990001201"}}');
  ASSERT r->>'access_token' IS NOT NULL, format('B1 second login: %s', r);
  ASSERT (SELECT count(*) FROM db.auth WHERE userid = h) = 1, 'B1 one identity';
  RAISE NOTICE 'B1 ok';

  -- B2
  h := pg_temp.holder('phone-b2-holder', '79990001202', false);
  r := pg_temp.login('phone-b2', '{"default_phone": {"number": "+79990001202"}}');
  ASSERT r->>'access_token' IS NOT NULL, format('B2 signed in: %s', r);
  u := pg_temp.linked('phone-b2');
  ASSERT u IS DISTINCT FROM h, 'B2 not linked to the unconfirmed holder';
  ASSERT (SELECT phone FROM db.user WHERE id = u) IS NULL, 'B2 new account without the number';
  ASSERT NOT EXISTS (SELECT FROM db.auth WHERE userid = h), 'B2 holder untouched';
  RAISE NOTICE 'B2 ok';

  -- B3
  PERFORM pg_temp.rule('{"phone": ["default_phone", "number"]}');
  h := pg_temp.holder('phone-b3-holder', '79990001203', true);
  r := pg_temp.login('phone-b3', '{"default_phone": {"number": "+79990001203"}}');
  ASSERT r->>'access_token' IS NOT NULL, format('B3 signed in: %s', r);
  ASSERT pg_temp.linked('phone-b3') IS DISTINCT FROM h, 'B3 not linked without confirmation';
  ASSERT NOT EXISTS (SELECT FROM db.auth WHERE userid = h), 'B3 holder untouched';
  RAISE NOTICE 'B3 ok';

  -- G1
  PERFORM pg_temp.rule('{"phone_trusted": true, "phone": ["default_phone", "number"]}');
  h  := pg_temp.holder('phone-g1-phone', '79990001301', true);
  h2 := CreateUser('phone-g1-mail', 'Phone-test-1', 'g1', null, 'phone-g1@example.invalid', pPasswordChange => false);
  r := pg_temp.login('phone-g1', '{"default_phone": {"number": "+79990001301"}}', 'phone-g1@example.invalid', true);
  ASSERT r->>'access_token' IS NOT NULL, format('G1 signed in: %s', r->'error');
  ASSERT pg_temp.linked('phone-g1') = h2, 'G1 linked by the address';
  ASSERT NOT EXISTS (SELECT FROM db.auth WHERE userid = h), 'G1 the number holder untouched';
  RAISE NOTICE 'G1 ok';

  -- G2
  h := pg_temp.holder('phone-g2-phone', '79990001302', true, 'phone-g2-own@example.invalid');
  r := pg_temp.login('phone-g2', '{"default_phone": {"number": "+79990001302"}}', 'phone-g2-other@example.invalid', true);
  ASSERT r->'error'->>'error' = 'ERR-400-076', format('G2 refused: %s', r->>'error');
  ASSERT pg_temp.linked('phone-g2') IS NULL, 'G2 no identity';
  RAISE NOTICE 'G2 ok';

  -- G3
  h := pg_temp.holder('phone-g3-phone', '79990001303', true);
  INSERT INTO db.auth (userid, audience, code)
  SELECT h, a.id, 'phone-g3-earlier' FROM oauth2.audience a INNER JOIN pg_temp.ctx c ON a.code = c.audience AND a.provider = c.provider;
  r := pg_temp.login('phone-g3', '{"default_phone": {"number": "+79990001303"}}');
  ASSERT r->'error'->>'error' = 'ERR-400-076', format('G3 refused: %s', r->>'error');
  ASSERT pg_temp.linked('phone-g3') IS NULL, 'G3 no identity';
  RAISE NOTICE 'G3 ok';

  -- E1
  h := CreateUser('phone-e1', 'Phone-test-1', 'e1', null, 'phone-e1@example.invalid', pPasswordChange => false);
  r := pg_temp.login('phone-e1', '{}', 'phone-e1@example.invalid', true);
  ASSERT r->>'access_token' IS NOT NULL, format('E1 signed in: %s', r);
  ASSERT pg_temp.linked('phone-e1') = h, 'E1 linked by address';
  RAISE NOTICE 'E1 ok';

  -- E2
  h := pg_temp.holder('phone-e2', '79990001401', true, 'phone-e2@example.invalid');
  r := pg_temp.login('phone-e2', '{"default_phone": {"number": "+79990001401"}}', 'phone-e2@example.invalid', true);
  ASSERT r->>'access_token' IS NOT NULL, format('E2 signed in: %s', r);
  ASSERT pg_temp.linked('phone-e2') = h, 'E2 linked to the one account';
  RAISE NOTICE 'E2 ok';
END $$;

ROLLBACK;
