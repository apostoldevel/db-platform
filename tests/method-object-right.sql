-- Run as a superuser on a disposable, initialized database: with the platform
-- alone or with a configuration over it. Everything is rolled back.
--
-- The right on the object that running a method asks for besides the right on
-- the method: select for 'open', update for every other action. Everybody here
-- holds the right to execute both methods; they differ by the rights on the
-- object. The calls are made under the session role daemon, unless the case
-- names another.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL plpgsql.check_asserts = on;
SET SESSION AUTHORIZATION kernel;

CREATE SCHEMA method_test;
CREATE TABLE method_test.person (code text PRIMARY KEY, id uuid, session text);
CREATE TABLE method_test.thing (id uuid, open uuid, enable uuid);

INSERT INTO method_test.person (code, id)
SELECT code, CreateUser('method_test_' || code, gen_random_uuid()::text, 'Method test ' || code,
                        '1555000020' || n, 'method_test_' || code || '@example.com', null, false, true)
  FROM unnest(ARRAY['writer', 'reader', 'stranger', 'denied', 'admin']) WITH ORDINALITY u(code, n);

\o /dev/null
SELECT AddMemberToGroup(id, GetGroup('administrator')) FROM method_test.person WHERE code = 'admin';
UPDATE method_test.person SET session = GetSession(id, CreateSystemOAuth2(), 'method test', '127.0.0.1', true, false);

SELECT SessionIn(session, 'method test', '127.0.0.1') FROM method_test.person WHERE code = 'admin';
\o

-- A class of its own with two methods without a state and no event.
DO $$
DECLARE
  uClass   uuid;
  uObject  uuid := gen_random_uuid();
  uOpen    uuid;
  uEnable  uuid;
BEGIN
  uClass  := AddClass(null, AddEntity('method_test', 'Method test'), 'method_test', 'Method test', false);
  uOpen   := AddMethod(null, uClass, null, GetAction('open'));
  uEnable := AddMethod(null, uClass, null, GetAction('enable'));

  INSERT INTO db.object (id, type) VALUES (uObject, AddType(uClass, 'thing.method_test', 'Thing'));
  INSERT INTO method_test.thing VALUES (uObject, uOpen, uEnable);

  DELETE FROM db.amu WHERE method IN (uOpen, uEnable);
  INSERT INTO db.amu (method, userid, deny, allow)
  SELECT m, p.id, B'000', B'111' FROM method_test.person p, unnest(ARRAY[uOpen, uEnable]) m;

  DELETE FROM db.aou WHERE object = uObject;
  INSERT INTO db.aou (object, userid, deny, allow)
  SELECT uObject, p.id, r.deny, r.allow
    FROM method_test.person p
         INNER JOIN (VALUES ('writer', B'000', B'110'), ('reader', B'000', B'100'), ('denied', B'010', B'110')) r(code, deny, allow) ON r.code = p.code;
END $$;

-- "OK" or the code of the refusal. pGateway: as a request of /api/v2.
CREATE FUNCTION method_test.run(pPerson text, pAction text, pGateway boolean DEFAULT false) RETURNS text
AS $$
DECLARE
  vSession text;
  uObject  uuid;
  uMethod  uuid;
BEGIN
  SELECT session INTO vSession FROM method_test.person WHERE code = pPerson;
  SELECT id, CASE pAction WHEN 'open' THEN open ELSE enable END INTO uObject, uMethod FROM method_test.thing;
  PERFORM SessionIn(vSession, 'method test', '127.0.0.1');
  IF pGateway THEN
    INSERT INTO gateway.request (pid, xid, session, context, method, path)
    VALUES (pg_backend_pid(), txid_current(), vSession, '{}', 'POST', '/api/v2/method-test');
    ASSERT IsGatewayRequest(), 'not a request of /api/v2 - the case proves nothing';
  END IF;
  PERFORM ExecuteMethod(uObject, uMethod);
  RAISE EXCEPTION 'OK';
EXCEPTION
WHEN assert_failure THEN
  RAISE;
WHEN others THEN
  RETURN coalesce(substring(SQLERRM FROM '^ERR-[0-9]+-[0-9]+'), SQLERRM);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

GRANT USAGE ON SCHEMA method_test TO PUBLIC;
GRANT EXECUTE ON FUNCTION method_test.run(text, text, boolean) TO PUBLIC;

CREATE FUNCTION method_test.check(pRole text, pCases text[]) RETURNS void
AS $$
DECLARE
  c        text[];
  vResult  text;
  arFail   text[] := '{}';
BEGIN
  ASSERT session_user = pRole, format('connected as %s, not %s', session_user, pRole);
  FOREACH c SLICE 1 IN ARRAY pCases
  LOOP
    vResult := method_test.run(c[1], c[2], c[3]::boolean);
    IF vResult IS DISTINCT FROM c[4] THEN
      arFail := arFail || format('%s %s%s: %s, not %s', c[1], c[2], CASE WHEN c[3]::boolean THEN ' /api/v2' ELSE '' END, vResult, c[4]);
    END IF;
  END LOOP;
  ASSERT cardinality(arFail) = 0, format(E'%s, %s failed:\n%s', pRole, cardinality(arFail), array_to_string(arFail, E'\n'));
  RAISE NOTICE '%: % cases passed', pRole, array_length(pCases, 1);
END;
$$ LANGUAGE plpgsql;
GRANT EXECUTE ON FUNCTION method_test.check(text, text[]) TO PUBLIC;

SET SESSION AUTHORIZATION daemon;
SELECT method_test.check('daemon', ARRAY[
  ['writer',   'open',   'false', 'OK'],
  ['writer',   'enable', 'false', 'OK'],
  ['reader',   'open',   'false', 'OK'],
  ['reader',   'enable', 'false', 'ERR-400-001'],
  ['denied',   'open',   'false', 'OK'],
  ['denied',   'enable', 'false', 'ERR-400-001'],
  ['stranger', 'open',   'false', 'ERR-400-001'],
  ['stranger', 'enable', 'false', 'ERR-400-001'],
  ['admin',    'enable', 'false', 'OK'],
  ['writer',   'enable', 'true',  'OK'],
  ['stranger', 'enable', 'true',  'ERR-400-001']
]);

-- The connection of kernel is not asked, as by the triggers of db.object; that
-- of apibot is not asked either, but for a person's request.
SET SESSION AUTHORIZATION kernel;
SELECT method_test.check('kernel', ARRAY[
  ['stranger', 'enable', 'false', 'OK'],
  ['stranger', 'enable', 'true',  'OK']
]);
SET SESSION AUTHORIZATION apibot;
SELECT method_test.check('apibot', ARRAY[
  ['stranger', 'enable', 'false', 'OK'],
  ['stranger', 'enable', 'true',  'ERR-400-001']
]);

RESET SESSION AUTHORIZATION;
ROLLBACK;
