-- Run as a superuser on a disposable, initialized database: with the platform
-- alone or with a configuration over it. Everything is rolled back.
--
-- What a read-only account may change: the objects it has created itself, and
-- none that it was given, whatever db.aou allows. Everybody here holds every
-- right on both objects and on the method, and owns both; they differ by the
-- flag and by who created the object. The calls are made under the session role
-- daemon, unless the case names another.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL plpgsql.check_asserts = on;
SET SESSION AUTHORIZATION kernel;

CREATE SCHEMA readonly_test;
CREATE TABLE readonly_test.person (code text PRIMARY KEY, id uuid, session text);
CREATE TABLE readonly_test.thing (person text, code text, id uuid, PRIMARY KEY (person, code));
CREATE TABLE readonly_test.method (enable uuid);

INSERT INTO readonly_test.person (code, id)
SELECT code, CreateUser('readonly_test_' || code, gen_random_uuid()::text, 'Read-only test ' || code,
                        '1555000030' || n, 'readonly_test_' || code || '@example.com', null, false, true)
  FROM unnest(ARRAY['visitor', 'plain', 'chief', 'admin', 'maker']) WITH ORDINALITY u(code, n);
INSERT INTO readonly_test.person (code, id) VALUES ('apibot', GetUser('apibot'));

\o /dev/null
SELECT AddMemberToGroup(id, GetGroup('administrator')) FROM readonly_test.person WHERE code IN ('chief', 'admin', 'maker');
UPDATE readonly_test.person SET session = GetSession(id, CreateSystemOAuth2(), 'readonly test', '127.0.0.1', true, false);
SELECT SessionIn(session, 'readonly test', '127.0.0.1') FROM readonly_test.person WHERE code = 'maker';
\o

-- A class of its own; `given` is created by `maker`, `own` by the
-- person, and both belong to the person.
DO $$
DECLARE
  r        record;
  uClass   uuid;
  uType    uuid;
  uMethod  uuid;
BEGIN
  uClass  := AddClass(null, AddEntity('readonly_test', 'Read-only test'), 'readonly_test', 'Read-only test', false);
  uMethod := AddMethod(null, uClass, null, GetAction('enable'));
  uType   := AddType(uClass, 'thing.readonly_test', 'Thing');
  INSERT INTO readonly_test.method VALUES (uMethod);

  DELETE FROM db.amu WHERE method = uMethod;
  INSERT INTO db.amu (method, userid, deny, allow) SELECT uMethod, id, B'000', B'111' FROM readonly_test.person;

  INSERT INTO readonly_test.thing SELECT code, 'given', gen_random_uuid() FROM readonly_test.person WHERE code <> 'maker';
  INSERT INTO db.object (id, type) SELECT id, uType FROM readonly_test.thing WHERE code = 'given';

  FOR r IN SELECT * FROM readonly_test.person
  LOOP
    PERFORM SessionIn(r.session, 'readonly test', '127.0.0.1');
    INSERT INTO readonly_test.thing VALUES (r.code, 'own', gen_random_uuid());
    INSERT INTO db.object (id, type) SELECT id, uType FROM readonly_test.thing WHERE person = r.code AND code = 'own';
  END LOOP;

  UPDATE db.object o SET owner = p.id
    FROM readonly_test.thing t INNER JOIN readonly_test.person p ON p.code = t.person WHERE o.id = t.id;
  DELETE FROM db.aou WHERE object IN (SELECT id FROM readonly_test.thing);
  INSERT INTO db.aou (object, userid, deny, allow)
  SELECT t.id, p.id, B'000', B'111' FROM readonly_test.thing t INNER JOIN readonly_test.person p ON p.code = t.person;

  UPDATE db.user SET readonly = true WHERE id IN (SELECT id FROM readonly_test.person WHERE code IN ('visitor', 'chief'));

  ASSERT (SELECT bool_and(readonly) FROM db.user WHERE id IN (SELECT id FROM readonly_test.person WHERE code IN ('visitor', 'chief', 'apibot'))),
    'an account of the test is not read-only';
  ASSERT (SELECT bool_and((o.suid = p.id) = (t.code = 'own') AND o.owner = p.id)
            FROM readonly_test.thing t INNER JOIN readonly_test.person p ON p.code = t.person INNER JOIN db.object o ON o.id = t.id),
    'the creators of the objects are not as the test needs them';
END $$;

-- "OK" or the code of the refusal. pGateway: as a request of /api/v2.
CREATE FUNCTION readonly_test.run(pPerson text, pThing text, pWhat text, pGateway boolean) RETURNS text
AS $$
DECLARE
  vSession text;
  uObject  uuid;
BEGIN
  SELECT session INTO vSession FROM readonly_test.person WHERE code = pPerson;
  SELECT id INTO uObject FROM readonly_test.thing WHERE person = pPerson AND code = pThing;
  PERFORM SessionIn(vSession, 'readonly test', '127.0.0.1');
  IF pGateway THEN
    INSERT INTO gateway.request (pid, xid, session, context, method, path)
    VALUES (pg_backend_pid(), txid_current(), vSession, '{}', 'POST', '/api/v2/readonly-test');
    ASSERT IsGatewayRequest(), 'not a request of /api/v2 - the case proves nothing';
  END IF;
  CASE pWhat
  WHEN 'method' THEN
    PERFORM ExecuteMethod(uObject, (SELECT enable FROM readonly_test.method));
  WHEN 'update' THEN
    UPDATE db.object SET pdate = pdate WHERE id = uObject;
  WHEN 'delete' THEN
    DELETE FROM db.object WHERE id = uObject;
  ELSE -- a mask
    IF NOT CheckObjectAccess(uObject, pWhat::bit(3)) THEN
      PERFORM AccessDenied();
    END IF;
  END CASE;
  RAISE EXCEPTION 'OK';
EXCEPTION
WHEN assert_failure THEN
  RAISE;
WHEN others THEN
  RETURN coalesce(substring(SQLERRM FROM '^ERR-[0-9]+-[0-9]+'), SQLERRM);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

-- The session of the service account apibot, acting as the visitor or not, and
-- its question about the visitor by name. "t"/"f".
CREATE FUNCTION readonly_test.service(pActs boolean) RETURNS text
AS $$
DECLARE
  uVisitor uuid := (SELECT id FROM readonly_test.person WHERE code = 'visitor');
BEGIN
  PERFORM SessionIn((SELECT session FROM readonly_test.person WHERE code = 'apibot'), 'readonly test', '127.0.0.1');
  IF pActs THEN
    PERFORM SetCurrentUserId(uVisitor);
  END IF;
  ASSERT session_userid() = GetUser('apibot') AND (current_userid() = uVisitor) = pActs, 'not the session the case needs';
  RETURN left(CheckObjectAccess((SELECT id FROM readonly_test.thing WHERE person = 'visitor' AND code = 'given'), B'010', uVisitor)::text, 1);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

-- Each case: person, object, what, /api/v2, whether it is refused.
CREATE FUNCTION readonly_test.check(pRole text, pTitle text, pCases text[]) RETURNS void
AS $$
DECLARE
  c        text[];
  vResult  text;
  arFail   text[] := '{}';
BEGIN
  ASSERT session_user = pRole, format('connected as %s, not %s', session_user, pRole);
  FOREACH c SLICE 1 IN ARRAY pCases
  LOOP
    vResult := readonly_test.run(c[1], c[2], c[3], c[4]::boolean);
    IF vResult IS DISTINCT FROM (CASE c[5] WHEN 'yes' THEN 'ERR-400-001' ELSE 'OK' END) THEN
      arFail := arFail || format('%s %s %s%s: %s, refused: %s', c[1], c[2], c[3], CASE WHEN c[4]::boolean THEN ' /api/v2' ELSE '' END, vResult, c[5]);
    END IF;
  END LOOP;
  ASSERT cardinality(arFail) = 0, format(E'%s, %s, %s failed:\n%s', pRole, pTitle, cardinality(arFail), array_to_string(arFail, E'\n'));
  RAISE NOTICE '%, %: % cases passed', pRole, pTitle, array_length(pCases, 1);
END;
$$ LANGUAGE plpgsql;

GRANT USAGE ON SCHEMA readonly_test TO PUBLIC;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA readonly_test TO PUBLIC;

SET SESSION AUTHORIZATION daemon;
SELECT readonly_test.check('daemon', 'the rule', ARRAY[
  ['visitor', 'given', '100',    'false', 'no'],
  ['visitor', 'given', '010',    'false', 'yes'],
  ['visitor', 'given', '001',    'false', 'yes'],
  ['visitor', 'given', '110',    'false', 'yes'],
  ['visitor', 'given', 'method', 'false', 'yes'],
  ['visitor', 'given', 'update', 'false', 'yes'],
  ['visitor', 'given', 'delete', 'false', 'yes'],
  ['visitor', 'given', 'method', 'true',  'yes'],
  ['visitor', 'own',   '111',    'false', 'no'],
  ['visitor', 'own',   'method', 'false', 'no'],
  ['visitor', 'own',   'update', 'false', 'no'],
  ['visitor', 'own',   'delete', 'false', 'no'],
  ['visitor', 'own',   'method', 'true',  'no'],
  ['plain',   'given', '111',    'false', 'no'],
  ['plain',   'given', 'method', 'false', 'no'],
  ['plain',   'given', 'update', 'false', 'no'],
  ['plain',   'given', 'delete', 'false', 'no'],
  ['chief',   'given', '010',    'false', 'yes'],
  ['chief',   'given', 'update', 'false', 'yes'],
  ['chief',   'given', 'delete', 'false', 'yes'],
  ['chief',   'own',   'delete', 'false', 'no'],
  ['admin',   'given', 'update', 'false', 'no'],
  ['apibot',  'given', '111',    'false', 'no'],
  ['apibot',  'given', 'update', 'false', 'no']
]);

DO $$
BEGIN
  ASSERT readonly_test.service(true) = 't', 'a service acting as the visitor is refused';
  ASSERT readonly_test.service(false) = 'f', 'a service is answered about itself, not about the visitor it names';
  RAISE NOTICE 'daemon, a service session: 2 cases passed';
END $$;

SET SESSION AUTHORIZATION apibot;
SELECT readonly_test.check('apibot', 'the rule', ARRAY[
  ['visitor', 'given', 'update', 'false', 'yes'],
  ['apibot',  'given', 'update', 'false', 'no'],
  ['apibot',  'given', 'delete', 'false', 'no']
]);

SET SESSION AUTHORIZATION kernel;
SELECT readonly_test.check('kernel', 'the rule', ARRAY[
  ['visitor', 'given', 'update', 'false', 'no'],
  ['visitor', 'given', 'delete', 'false', 'no']
]);

-- What a configuration may say: a service of its own, not on a request of
-- /api/v2, and an object the rights decide on, which grants no right by itself.
CREATE OR REPLACE FUNCTION kernel.IsServiceCaller(pUserId uuid DEFAULT current_userid()) RETURNS boolean
AS $$ BEGIN RETURN true; END; $$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = kernel, pg_temp;
SET SESSION AUTHORIZATION daemon;
SELECT readonly_test.check('daemon', 'a service', ARRAY[
  ['visitor', 'given', 'update', 'false', 'no'],
  ['visitor', 'given', 'update', 'true',  'yes']
]);

SET SESSION AUTHORIZATION kernel;
CREATE OR REPLACE FUNCTION kernel.IsServiceCaller(pUserId uuid DEFAULT current_userid()) RETURNS boolean
AS $$ BEGIN RETURN false; END; $$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = kernel, pg_temp;
CREATE OR REPLACE FUNCTION kernel.IsReadOnlyExempt(pObject uuid, pUserId uuid DEFAULT current_userid()) RETURNS boolean
AS $$ BEGIN RETURN true; END; $$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = kernel, pg_temp;
UPDATE db.aou SET allow = B'100' WHERE object = (SELECT id FROM readonly_test.thing WHERE person = 'chief' AND code = 'given');
SET SESSION AUTHORIZATION daemon;
SELECT readonly_test.check('daemon', 'an exempt object', ARRAY[
  ['visitor', 'given', 'update', 'false', 'no'],
  ['visitor', 'given', 'delete', 'false', 'no'],
  ['chief',   'given', '010',    'false', 'yes']
]);

RESET SESSION AUTHORIZATION;
ROLLBACK;
