-- Run as a superuser on a disposable, initialized database with the pgTAP
-- extension. Everything is rolled back.
--
-- Who changes a group of objects: its owner. The name, the members and the
-- group itself stay as they are for everybody else, and a group that does not
-- exist is answered the same way. The calls are made under the session role
-- daemon, the role of the API.
\set ON_ERROR_STOP on
BEGIN;

SET SESSION AUTHORIZATION kernel;

CREATE SCHEMA grp_test;

CREATE TABLE grp_test.person (code text PRIMARY KEY, id uuid, session text);
CREATE TABLE grp_test.thing (code text PRIMARY KEY, id uuid);

INSERT INTO grp_test.person (code, id)
SELECT code, CreateUser('grp_test_' || code, gen_random_uuid()::text, 'Group test ' || code, null, null, null, false, true)
  FROM unnest(ARRAY['owner', 'other', 'admin']) code;

SELECT AddMemberToGroup(id, GetGroup('administrator')) FROM grp_test.person WHERE code = 'admin';

UPDATE grp_test.person SET session = GetSession(id, CreateSystemOAuth2(), 'group test', '127.0.0.1', true, false);

SELECT SessionIn(session, 'group test', '127.0.0.1') FROM grp_test.person WHERE code = 'admin';

-- Two objects everybody here may read and one nobody but the owner may.
CREATE FUNCTION grp_test.make(pThing text, pReaders text[]) RETURNS void
AS $$
DECLARE
  uId    uuid := gen_random_uuid();
  uType  uuid;
BEGIN
  SELECT t.id INTO uType
    FROM db.type t INNER JOIN db.class_tree c ON c.id = t.class
   WHERE NOT c.abstract AND c.entity = GetEntity('agent')
   ORDER BY c.level DESC, t.id LIMIT 1;

  INSERT INTO db.object (id, type) VALUES (uId, uType);

  DELETE FROM db.aou WHERE object = uId;
  INSERT INTO db.aou (object, userid, deny, allow)
  SELECT uId, id, B'000', B'100' FROM grp_test.person WHERE code = ANY (pReaders);

  INSERT INTO grp_test.thing VALUES (pThing, uId);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

SELECT grp_test.make('one', ARRAY['owner', 'other', 'admin']),
       grp_test.make('two', ARRAY['owner', 'other', 'admin']),
       grp_test.make('closed', ARRAY['owner']);

-- A group of the owner with the members named, the code is the name.
CREATE FUNCTION grp_test.fresh(pMembers text[]) RETURNS void
AS $$
BEGIN
  DELETE FROM db.object_group WHERE owner IN (SELECT id FROM grp_test.person);
  INSERT INTO db.object_group (owner, code, name) SELECT id, 'group', 'group' FROM grp_test.person WHERE code = 'owner';
  INSERT INTO db.object_group_member (gid, object)
  SELECT g.id, t.id FROM db.object_group g, grp_test.thing t
   WHERE g.owner = (SELECT id FROM grp_test.person WHERE code = 'owner') AND t.code = ANY (pMembers);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

-- What is left of the group of the owner: its name and its members.
CREATE FUNCTION grp_test.left_of() RETURNS text
AS $$
  SELECT coalesce((SELECT concat_ws(' ', g.name, (SELECT string_agg(t.code, ',' ORDER BY t.code)
                                                    FROM db.object_group_member m INNER JOIN grp_test.thing t ON t.id = m.object
                                                   WHERE m.gid = g.id))
                     FROM db.object_group g INNER JOIN grp_test.person p ON p.id = g.owner AND p.code = 'owner'), 'no group');
$$ LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

-- One request: "done" or the code of the refusal, then what is left. In the
-- payload $group is the group of the owner, $none a group that does not exist.
CREATE FUNCTION grp_test.ask(pPerson text, pPath text, pPayload text) RETURNS text
AS $$
DECLARE
  vResult  text := 'done';
  r        record;
BEGIN
  PERFORM SessionIn(session, 'group test', '127.0.0.1') FROM grp_test.person WHERE code = pPerson;

  -- replace() with NULL would empty the payload when there is no group.
  FOR r IN SELECT g.id FROM db.object_group g INNER JOIN grp_test.person p ON p.id = g.owner WHERE p.code = 'owner' LOOP
    pPayload := replace(pPayload, '$group', r.id::text);
  END LOOP;
  pPayload := replace(pPayload, '$none', gen_random_uuid()::text);
  FOR r IN SELECT * FROM grp_test.thing LOOP
    pPayload := replace(pPayload, '$' || r.code, r.id::text);
  END LOOP;

  BEGIN
    PERFORM * FROM rest.object('/object/group/' || pPath, pPayload::jsonb);
  EXCEPTION WHEN others THEN
    vResult := coalesce(substring(SQLERRM FROM '^ERR-[0-9]+-[0-9]+'), SQLERRM);
  END;

  RETURN vResult || ': ' || grp_test.left_of();
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

GRANT USAGE ON SCHEMA grp_test TO daemon;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA grp_test TO daemon;

RESET SESSION AUTHORIZATION;
SELECT format('GRANT TEMPORARY ON DATABASE %I TO daemon', current_database()) \gexec
SELECT format('SET LOCAL search_path = grp_test, %I, pg_temp', n.nspname)
  FROM pg_extension e INNER JOIN pg_namespace n ON n.oid = e.extnamespace WHERE e.extname = 'pgtap' \gexec
SET SESSION AUTHORIZATION daemon;

SELECT * FROM no_plan();

-- The owner.
SELECT fresh(ARRAY['one']);
SELECT is(ask('owner', 'set', '{"id": "$group", "name": "renamed"}'), 'done: renamed one', 'the owner renames the group');
SELECT is(ask('owner', 'member/add', '{"id": "$group", "object": "$two"}'), 'done: renamed one,two', 'the owner adds by id');
SELECT is(ask('owner', 'member/delete', '{"id": "$group", "object": "$two"}'), 'done: renamed one', 'the owner removes by id');
SELECT is(ask('owner', 'member/add', '{"code": "group", "object": "$two"}'), 'done: renamed one,two', 'the owner adds by code');
SELECT is(ask('owner', 'member/delete', '{"code": "group", "object": "$two"}'), 'done: renamed one', 'the owner removes by code');
SELECT is(ask('owner', 'member/delete', '{"id": "$group", "object": "$one"}'), 'done: no group', 'the last member takes the group with it');
SELECT is(ask('owner', 'member/delete', '{"code": "group", "object": "$one"}'), 'done: no group', 'a code without a group: nothing to remove');
SELECT is(ask('owner', 'set', '{"code": "group", "name": "new"}'), 'done: new', 'a group without an id is created');

SELECT fresh(ARRAY['one']);
SELECT is(ask('owner', 'member/delete', '[{"code": "group", "object": "$one"}, {"code": "group", "object": "$two"}]'), 'done: no group',
          'a list by code goes on after the group is gone');

-- Anybody else, an administrator as well.
SELECT fresh(ARRAY['one']);
SELECT is(ask(p, 'set', '{"id": "$group", "name": "renamed"}'), 'ERR-400-001: group one', p || ' does not rename the group')
  FROM unnest(ARRAY['other', 'admin']) p;
SELECT is(ask(p, 'set', '[{"id": "$group", "name": "renamed"}]'), 'ERR-400-001: group one', p || ' does not rename it with a list')
  FROM unnest(ARRAY['other', 'admin']) p;
SELECT is(ask(p, 'member/add', '{"id": "$group", "object": "$two"}'), 'ERR-400-001: group one', p || ' does not add a member')
  FROM unnest(ARRAY['other', 'admin']) p;
SELECT is(ask(p, 'member/delete', '{"id": "$group", "object": "$one"}'), 'ERR-400-001: group one', p || ' does not remove a member')
  FROM unnest(ARRAY['other', 'admin']) p;

SELECT fresh(ARRAY[]::text[]);
SELECT is(ask(p, 'member/delete', '{"id": "$group", "object": "$one"}'), 'ERR-400-001: group', p || ' does not remove an empty group')
  FROM unnest(ARRAY['other', 'admin']) p;

-- A group that does not exist is answered as one of somebody else.
SELECT is(ask('other', 'set', '{"id": "$none", "name": "renamed"}'), 'ERR-400-001: group', 'no such group: not renamed');
SELECT is(ask('other', 'member/add', '{"id": "$none", "object": "$one"}'), 'ERR-400-001: group', 'no such group: nothing added');
SELECT is(ask('other', 'member/add', '{"code": "none", "object": "$one"}'), 'ERR-400-001: group', 'a code without a group: nothing added');
SELECT is(ask('other', 'member/delete', '{"id": "$none", "object": "$one"}'), 'ERR-400-001: group', 'no such group: nothing removed');

-- The object is still asked for.
SELECT is(ask('other', 'set', '{"code": "own", "name": "own"}'), 'done: group', 'another user has a group of his own');
SELECT is(ask('other', 'member/add', '{"code": "own", "object": "$one"}'), 'done: group', 'and adds what he may read');
SELECT is(ask('other', 'member/add', '{"code": "own", "object": "$closed"}'), 'ERR-400-001: group', 'but not what he may not');

SELECT * FROM finish();
ROLLBACK;
