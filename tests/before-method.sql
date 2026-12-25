-- Run as a superuser on a disposable, initialized database: with the platform
-- alone or with a configuration over it. Everything is rolled back.
--
-- DoBeforeMethod runs before the action takes any lock of the object: neither
-- the row of db.method_stack nor a row of db.oma is written yet. It runs for
-- every caller, apibot included, and not for a refused one. The check of the
-- right reads the cache db.oma and never writes it; api.get_object_methods does.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL plpgsql.check_asserts = on;
SET SESSION AUTHORIZATION kernel;

CREATE SCHEMA before_test;
CREATE TABLE before_test.scene (code text PRIMARY KEY, id uuid, session text);
CREATE TABLE before_test.call (n serial, object uuid, method uuid, stack bigint, cached bigint, context uuid);

INSERT INTO before_test.scene (code, id)
VALUES ('writer', CreateUser('before_test_writer', gen_random_uuid()::text, 'Before test', '15550000401', 'before_test@example.com', null, false, true));

\o /dev/null
UPDATE before_test.scene SET session = GetSession(id, CreateSystemOAuth2(), 'before test', '127.0.0.1', true, false);
SELECT SessionIn(session, 'before test', '127.0.0.1') FROM before_test.scene WHERE code = 'writer';
\o

DO $$
DECLARE
  uEntity  uuid;
  uClass   uuid;
  uObject  uuid := gen_random_uuid();
  uWriter  uuid := (SELECT id FROM before_test.scene WHERE code = 'writer');
BEGIN
  uEntity := AddEntity('before_test', 'Before test');
  uClass  := AddClass(null, uEntity, 'before_test', 'Before test', false);
  PERFORM AddDefaultMethods(uClass);
  PERFORM AddEvent(uClass, GetEventType('event'), GetAction('disable'), 'Change state', 'ChangeObjectState();');

  INSERT INTO db.object (id, type) VALUES (uObject, AddType(uClass, 'thing.before_test', 'Thing'));
  PERFORM AddObjectState(uObject, GetState(uClass, 'enabled'));

  INSERT INTO before_test.scene (code, id) VALUES ('thing', uObject), ('disable', GetMethod(uClass, GetAction('disable'), GetState(uClass, 'enabled')));

  DELETE FROM db.amu WHERE method IN (SELECT id FROM db.method WHERE class = uClass);
  INSERT INTO db.amu (method, userid, deny, allow) SELECT id, uWriter, B'000', B'111' FROM db.method WHERE class = uClass;
  DELETE FROM db.aou WHERE object = uObject;
  INSERT INTO db.aou (object, userid, deny, allow) VALUES (uObject, uWriter, B'000', B'111');
END $$;

CREATE OR REPLACE FUNCTION DoBeforeMethod (
  pObject       uuid,
  pMethod       uuid
) RETURNS       void
AS $$
BEGIN
  INSERT INTO before_test.call (object, method, stack, cached, context)
  VALUES (pObject, pMethod, (SELECT count(*) FROM db.method_stack WHERE object = pObject), (SELECT count(*) FROM db.oma WHERE object = pObject), context_object());
  -- The hook may set a context of its own.
  PERFORM InitContext(pObject, GetObjectClass(pObject), pMethod, null);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

-- One call, rolled back: what the hook saw, the state after it, the cache left.
CREATE FUNCTION before_test.run(pMask bit DEFAULT null) RETURNS text
AS $$
DECLARE
  uObject  uuid := (SELECT id FROM before_test.scene WHERE code = 'thing');
  uMethod  uuid := (SELECT id FROM before_test.scene WHERE code = 'disable');
  vError   text;
  vResult  text;
BEGIN
  PERFORM SessionIn(session, 'before test', '127.0.0.1') FROM before_test.scene WHERE code = 'writer';

  IF pMask IS NOT NULL THEN
    INSERT INTO db.oma (object, method, userid, mask) VALUES (uObject, uMethod, current_userid(), pMask);
  END IF;

  BEGIN
    PERFORM ExecuteMethod(uObject, uMethod);
  EXCEPTION WHEN others THEN
    vError := coalesce(substring(SQLERRM FROM '^ERR-[0-9]+-[0-9]+'), SQLERRM);
  END;

  SELECT format('calls=%s stack=%s cached=%s state=%s left=%s context=%s error=%s', count(*), coalesce(sum(c.stack), 0), coalesce(sum(c.cached), 0),
                GetObjectStateCode(uObject), (SELECT count(*) FROM db.oma WHERE object = uObject), coalesce(context_object()::text, '-'), coalesce(vError, '-'))
    INTO vResult FROM before_test.call c WHERE c.object = uObject AND c.method = uMethod AND c.context IS DISTINCT FROM uObject;

  RAISE EXCEPTION 'result %', vResult;
EXCEPTION
WHEN raise_exception THEN
  RETURN substring(SQLERRM FROM '^result (.*)$');
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

GRANT USAGE ON SCHEMA before_test TO PUBLIC;
GRANT EXECUTE ON FUNCTION before_test.run(bit) TO PUBLIC;

CREATE FUNCTION before_test.check(pRole text, pMask bit, pExpected text) RETURNS void
AS $$
DECLARE
  vResult  text := before_test.run(pMask);
BEGIN
  ASSERT session_user = pRole, format('connected as %s, not %s', session_user, pRole);
  ASSERT vResult IS NOT DISTINCT FROM pExpected, format(E'%s, cached %s:\n  got      %s\n  expected %s', pRole, coalesce(pMask::text, 'nothing'), vResult, pExpected);
  RAISE NOTICE '%, cached %: passed', pRole, coalesce(pMask::text, 'nothing');
END;
$$ LANGUAGE plpgsql;
GRANT EXECUTE ON FUNCTION before_test.check(text, bit, text) TO PUBLIC;

SET SESSION AUTHORIZATION daemon;
SELECT before_test.check('daemon', null,   'calls=1 stack=0 cached=0 state=disabled left=0 context=- error=-');
SELECT before_test.check('daemon', B'111', 'calls=1 stack=0 cached=1 state=disabled left=1 context=- error=-');
SELECT before_test.check('daemon', B'000', 'calls=0 stack=0 cached=0 state=enabled left=1 context=- error=ERR-400-003');
SET SESSION AUTHORIZATION kernel;
SELECT before_test.check('kernel', null,   'calls=1 stack=0 cached=0 state=disabled left=0 context=- error=-');
SET SESSION AUTHORIZATION apibot;
SELECT before_test.check('apibot', null,   'calls=1 stack=0 cached=0 state=disabled left=0 context=- error=-');

SET SESSION AUTHORIZATION kernel;
DO $$
DECLARE
  uObject  uuid := (SELECT id FROM before_test.scene WHERE code = 'thing');
BEGIN
  PERFORM SessionIn(session, 'before test', '127.0.0.1') FROM before_test.scene WHERE code = 'writer';
  PERFORM api.get_object_methods(uObject);
  ASSERT EXISTS (SELECT FROM db.oma WHERE object = uObject AND mask = B'111'), 'api.get_object_methods stored no row';
  RAISE NOTICE 'before-method: passed';
END $$;

ROLLBACK;
