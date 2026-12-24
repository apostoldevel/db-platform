-- Run as a superuser on a disposable, initialized database: with the platform
-- alone or with a configuration over it. Everything is rolled back.
--
-- An object runs a method of its class (or of a class above it) for its current
-- state. A method without a state runs on an object that has one only when it
-- moves nothing. The caller holds every right on every method and object here,
-- so a refusal is that of the rule. The calls are made under the session role
-- daemon, unless the case names another.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL plpgsql.check_asserts = on;
SET SESSION AUTHORIZATION kernel;

CREATE SCHEMA method_test;
CREATE TABLE method_test.person (code text PRIMARY KEY, id uuid, session text);
CREATE TABLE method_test.thing (code text PRIMARY KEY, id uuid);
CREATE TABLE method_test.method (code text PRIMARY KEY, id uuid);

INSERT INTO method_test.person (code, id)
SELECT code, CreateUser('method_test_' || code, gen_random_uuid()::text, 'Method test ' || code,
                        '1555000030' || n, 'method_test_' || code || '@example.com', null, false, true)
  FROM unnest(ARRAY['writer', 'admin']) WITH ORDINALITY u(code, n);

\o /dev/null
SELECT AddMemberToGroup(id, GetGroup('administrator')) FROM method_test.person WHERE code = 'admin';
UPDATE method_test.person SET session = GetSession(id, CreateSystemOAuth2(), 'method test', '127.0.0.1', true, false);

SELECT SessionIn(session, 'method test', '127.0.0.1') FROM method_test.person WHERE code = 'admin';
\o

-- Three classes with the default methods: the class of the object, the one
-- above it, and a foreign one. The events change the state and nothing else.
DO $$
DECLARE
  uEntity  uuid;
  uBase    uuid;
  uClass   uuid;
  uOther   uuid;
  uType    uuid;
  uObject  uuid;
  uMethod  uuid;
  r        record;
BEGIN
  uEntity := AddEntity('method_test', 'Method test');
  uBase   := AddClass(null, uEntity, 'method_test', 'Method test', false);
  uClass  := AddClass(uBase, uEntity, 'method_test_child', 'Method test child', false);
  uOther  := AddClass(null, uEntity, 'method_test_other', 'Method test other', false);

  PERFORM AddDefaultMethods(uBase);
  PERFORM AddDefaultMethods(uClass);
  PERFORM AddDefaultMethods(uOther);

  FOR r IN SELECT id FROM db.action WHERE code IN ('create', 'enable', 'disable', 'delete', 'restore')
  LOOP
    PERFORM AddEvent(uClass, GetEventType('event'), r.id, 'Change state', 'ChangeObjectState();');
  END LOOP;

  uType := AddType(uClass, 'thing.method_test', 'Thing');

  FOR r IN SELECT unnest(ARRAY['new', 'created', 'enabled', 'disabled', 'deleted']) AS code
  LOOP
    uObject := gen_random_uuid();
    INSERT INTO db.object (id, type) VALUES (uObject, uType);
    INSERT INTO method_test.thing VALUES (r.code, uObject);
    IF r.code <> 'new' THEN
      PERFORM AddObjectState(uObject, GetState(uClass, r.code));
    END IF;
  END LOOP;

  -- By name: '<state>:<action>', '-' for no state; 'base/' and 'other/' for the other classes.
  INSERT INTO method_test.method
  SELECT CASE m.class WHEN uBase THEN 'base/' WHEN uOther THEN 'other/' ELSE '' END || coalesce(s.code, '-') || ':' || a.code, m.id
    FROM db.method m INNER JOIN db.action a ON a.id = m.action
                      LEFT JOIN db.state  s ON s.id = m.state
   WHERE m.class IN (uBase, uClass, uOther);

  -- Two methods without a state of an action outside the life cycle: one moves the object, one does not.
  SELECT id INTO r FROM db.action WHERE code NOT IN ('create', 'open', 'edit', 'save', 'update', 'enable', 'disable', 'delete', 'restore', 'drop') ORDER BY code LIMIT 1;
  uMethod := AddMethod(null, uClass, null, r.id, 'method_test_still', 'Still');
  INSERT INTO method_test.method VALUES ('-:still', uMethod);
  SELECT id INTO r FROM db.action WHERE code NOT IN ('create', 'open', 'edit', 'save', 'update', 'enable', 'disable', 'delete', 'restore', 'drop') ORDER BY code DESC LIMIT 1;
  uMethod := AddMethod(null, uClass, null, r.id, 'method_test_moving', 'Moving');
  PERFORM AddTransition(null, uMethod, GetState(uClass, 'disabled'));
  INSERT INTO method_test.method VALUES ('-:moving', uMethod);

  DELETE FROM db.amu WHERE method IN (SELECT id FROM method_test.method);
  INSERT INTO db.amu (method, userid, deny, allow)
  SELECT m.id, p.id, B'000', B'111' FROM method_test.person p, method_test.method m;

  DELETE FROM db.aou WHERE object IN (SELECT id FROM method_test.thing);
  INSERT INTO db.aou (object, userid, deny, allow)
  SELECT t.id, p.id, B'000', B'111' FROM method_test.person p, method_test.thing t;
END $$;

-- The state after the call, or the code of the refusal.
CREATE FUNCTION method_test.run(pPerson text, pThing text, pMethod text, pGateway boolean DEFAULT false) RETURNS text
AS $$
DECLARE
  vSession text;
  uObject  uuid;
  uMethod  uuid;
BEGIN
  SELECT session INTO vSession FROM method_test.person WHERE code = pPerson;
  SELECT id INTO uObject FROM method_test.thing WHERE code = pThing;
  SELECT id INTO uMethod FROM method_test.method WHERE code = pMethod;
  ASSERT uObject IS NOT NULL AND uMethod IS NOT NULL, format('no such case: %s %s', pThing, pMethod);
  PERFORM SessionIn(vSession, 'method test', '127.0.0.1');
  IF pGateway THEN
    INSERT INTO gateway.request (pid, xid, session, context, method, path)
    VALUES (pg_backend_pid(), txid_current(), vSession, '{}', 'POST', '/api/v2/method-test');
    ASSERT IsGatewayRequest(), 'not a request of /api/v2 - the case proves nothing';
  END IF;
  PERFORM ExecuteMethod(uObject, uMethod);
  RAISE EXCEPTION '%', coalesce((SELECT s.code FROM db.object o INNER JOIN db.state s ON s.id = o.state WHERE o.id = uObject), 'none');
EXCEPTION
WHEN assert_failure THEN
  RAISE;
WHEN others THEN
  RETURN coalesce(substring(SQLERRM FROM '^ERR-[0-9]+-[0-9]+'), SQLERRM);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

GRANT USAGE ON SCHEMA method_test TO PUBLIC;
GRANT EXECUTE ON FUNCTION method_test.run(text, text, text, boolean) TO PUBLIC;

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
    vResult := method_test.run(c[1], c[2], c[3], c[4]::boolean);
    IF vResult IS DISTINCT FROM c[5] THEN
      arFail := arFail || format('%s %s %s%s: %s, not %s', c[1], c[2], c[3], CASE WHEN c[4]::boolean THEN ' /api/v2' ELSE '' END, vResult, c[5]);
    END IF;
  END LOOP;
  ASSERT cardinality(arFail) = 0, format(E'%s, %s of %s failed:\n%s', pRole, cardinality(arFail), array_length(pCases, 1), array_to_string(arFail, E'\n'));
  RAISE NOTICE '%: % cases passed', pRole, array_length(pCases, 1);
END;
$$ LANGUAGE plpgsql;
GRANT EXECUTE ON FUNCTION method_test.check(text, text[]) TO PUBLIC;

SET SESSION AUTHORIZATION daemon;
SELECT method_test.check('daemon', ARRAY[
  -- an object being created has no state
  ['writer', 'new',      '-:create',          'false', 'created'],
  ['writer', 'new',      '-:enable',          'false', 'enabled'],
  ['writer', 'new',      '-:edit',            'false', 'none'],
  ['writer', 'new',      'created:enable',    'false', 'ERR-400-003'],
  -- the methods of the current state
  ['writer', 'created',  'created:enable',    'false', 'enabled'],
  ['writer', 'enabled',  'enabled:disable',   'false', 'disabled'],
  ['writer', 'disabled', 'disabled:delete',   'false', 'deleted'],
  ['writer', 'deleted',  'deleted:restore',   'false', 'created'],
  -- without a state, nothing is moved
  ['writer', 'enabled',  '-:open',            'false', 'enabled'],
  ['writer', 'enabled',  '-:edit',            'false', 'enabled'],
  ['writer', 'enabled',  '-:save',            'false', 'enabled'],
  ['writer', 'enabled',  '-:update',          'false', 'enabled'],
  -- without a state, the life cycle
  ['writer', 'enabled',  '-:create',          'false', 'ERR-400-003'],
  ['writer', 'created',  '-:enable',          'false', 'ERR-400-003'],
  ['writer', 'enabled',  '-:disable',         'false', 'ERR-400-003'],
  ['writer', 'enabled',  '-:delete',          'false', 'ERR-400-003'],
  ['writer', 'deleted',  '-:restore',         'false', 'ERR-400-003'],
  ['writer', 'deleted',  '-:drop',            'false', 'ERR-400-003'],
  -- another state
  ['writer', 'enabled',  'created:enable',    'false', 'ERR-400-003'],
  ['writer', 'enabled',  'deleted:restore',   'false', 'ERR-400-003'],
  ['writer', 'created',  'disabled:delete',   'false', 'ERR-400-003'],
  -- another class: the one above is the object's too, a foreign one is not
  ['writer', 'enabled',  'base/-:open',       'false', 'enabled'],
  ['writer', 'enabled',  'other/-:open',      'false', 'ERR-400-003'],
  ['writer', 'enabled',  'other/enabled:disable', 'false', 'ERR-400-003'],
  ['writer', 'new',      'other/-:create',    'false', 'ERR-400-003'],
  -- an administrator, a request of /api/v2
  ['admin',  'enabled',  'enabled:disable',   'false', 'disabled'],
  ['admin',  'enabled',  '-:create',          'false', 'ERR-400-003'],
  ['admin',  'enabled',  'created:enable',    'false', 'ERR-400-003'],
  ['writer', 'enabled',  'enabled:disable',   'true',  'disabled'],
  ['writer', 'enabled',  '-:create',          'true',  'ERR-400-003'],
  ['writer', 'enabled',  '-:moving',          'false', 'ERR-400-003']
]);

SET SESSION AUTHORIZATION kernel;
SELECT method_test.check('kernel', ARRAY[
  ['writer', 'enabled',  'enabled:disable',   'false', 'disabled'],
  ['writer', 'enabled',  '-:create',          'false', 'ERR-400-003']
]);

-- The connection of apibot is not asked, but for a person's request.
SET SESSION AUTHORIZATION apibot;
SELECT method_test.check('apibot', ARRAY[
  ['writer', 'enabled',  'enabled:disable',   'false', 'disabled'],
  ['writer', 'enabled',  '-:create',          'false', 'created'],
  ['writer', 'enabled',  '-:create',          'true',  'ERR-400-003']
]);

-- An action of the configuration's own, without a transition: asked of the rule
-- itself, a configuration may be stricter in CheckObjectMethodAccess.
SET SESSION AUTHORIZATION kernel;
DO $$
BEGIN
  ASSERT (SELECT kernel.CheckMethodOfObject(t.id, m.id) FROM method_test.thing t, method_test.method m WHERE t.code = 'enabled' AND m.code = '-:still'),
    'a method without a state and a transition is refused';
  ASSERT NOT kernel.CheckMethodOfObject(gen_random_uuid(), (SELECT id FROM method_test.method WHERE code = '-:open')), 'no object';
  ASSERT NOT kernel.CheckMethodOfObject((SELECT id FROM method_test.thing WHERE code = 'enabled'), gen_random_uuid()), 'no method';
  RAISE NOTICE 'rule: 3 cases passed';
END $$;

-- The children of an object run an action by the state each is in when its turn
-- comes: the event of the first one has disabled the second already.
DO $$
DECLARE
  uParent  uuid := (SELECT id FROM method_test.thing WHERE code = 'created');
  uClass   uuid := (SELECT class FROM db.object WHERE id = uParent);
  uAction  uuid := GetAction('disable');
  arChild  uuid[];
BEGIN
  PERFORM SessionIn(session, 'method test', '127.0.0.1') FROM method_test.person WHERE code = 'writer';
  UPDATE db.object SET parent = uParent WHERE id IN (SELECT id FROM method_test.thing WHERE code IN ('new', 'enabled'));
  PERFORM AddObjectState(id, GetState(uClass, 'enabled')) FROM method_test.thing WHERE code = 'new';
  arChild := ARRAY(SELECT id FROM db.object WHERE parent = uParent AND class = uClass);
  ASSERT cardinality(arChild) = 2 AND (SELECT count(DISTINCT state) FROM db.object WHERE id = ANY (arChild)) = 1, 'not two enabled children';

  PERFORM AddEvent(uClass, GetEventType('event'), uAction, 'Change state of the others',
    format('AddObjectState(id, %L) FROM db.object WHERE parent = %L AND id <> context_object() AND state <> %L;',
           GetState(uClass, 'disabled'), uParent, GetState(uClass, 'disabled')));

  PERFORM ExecuteMethodForAllChild(uParent, uClass, null, uAction, null);
  ASSERT (SELECT count(*) FROM db.object WHERE id = ANY (arChild) AND state = GetState(uClass, 'disabled')) = 2, 'a child is not disabled';
  RAISE NOTICE 'children: 1 case passed';
END $$;

RESET SESSION AUTHORIZATION;
ROLLBACK;
