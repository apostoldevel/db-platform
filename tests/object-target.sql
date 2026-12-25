-- Run as a superuser on a disposable, initialized database with the pgTAP
-- extension. Everything is rolled back.
--
-- The target of a write is asked for its own right: an object is given a
-- parent, or a link to another object, only when the caller reads that object
-- and has it in the area of the session. One that does not exist is refused
-- the same way. The parent an object already has is sent back freely.
--
-- A message is written -- created or edited -- only by those who may send one.
-- What the database sends itself for an ordinary user is not asked.
-- The calls are made under the session role daemon, the role of the API.
\set ON_ERROR_STOP on
BEGIN;

SET SESSION AUTHORIZATION kernel;

CREATE SCHEMA target_test;

CREATE TABLE target_test.person (code text PRIMARY KEY, id uuid, session text);
CREATE TABLE target_test.place (code text PRIMARY KEY, id uuid);
CREATE TABLE target_test.thing (code text PRIMARY KEY, id uuid);

INSERT INTO target_test.place (code, id)
SELECT code, CreateArea(gen_random_uuid(), GetArea('all'), GetAreaType('subsidiary'), GetAreaScope(GetArea('all')), 'target_test_' || code, 'Target test ' || code)
  FROM unnest(ARRAY['one', 'two']) code;

INSERT INTO target_test.person (code, id)
SELECT code, CreateUser('target_test_' || code, gen_random_uuid()::text, 'Target test ' || code, null, null, null, false, true)
  FROM unnest(ARRAY['writer', 'sender', 'admin']) code;

SELECT AddMemberToGroup(id, GetGroup('administrator')) FROM target_test.person WHERE code = 'admin';
SELECT AddMemberToGroup(id, GetGroup('user')) FROM target_test.person WHERE code <> 'admin';
SELECT AddMemberToGroup(id, GetGroup('message')) FROM target_test.person WHERE code = 'sender';
SELECT AddMemberToArea(p.id, a.id) FROM target_test.person p CROSS JOIN target_test.place a;

UPDATE target_test.person SET session = GetSession(id, CreateSystemOAuth2(), 'target test', '127.0.0.1', true, false);

SELECT SessionIn(session, 'target test', '127.0.0.1') FROM target_test.person WHERE code = 'admin';

-- "doc" is written; the others are targets: "near" in the same area, "far" in
-- the other one, "closed" in the same area without the right to read, "plain"
-- is not a document and has no area, "none" does not exist.
CREATE FUNCTION target_test.make(pThing text, pPlace text, pAllow bit) RETURNS void
AS $$
DECLARE
  uId    uuid := gen_random_uuid();
  uType  uuid;
BEGIN
  SELECT t.id INTO uType
    FROM db.type t INNER JOIN db.class_tree c ON c.id = t.class
   WHERE NOT c.abstract AND c.entity = GetEntity(CASE WHEN pPlace IS NULL THEN 'agent' ELSE 'job' END)
   ORDER BY c.level DESC, t.id LIMIT 1;

  INSERT INTO db.object (id, type) VALUES (uId, uType);
  UPDATE db.object o SET state = s.id, state_type = s.type FROM (SELECT id, type FROM db.state ORDER BY id LIMIT 1) s WHERE o.id = uId;

  IF pPlace IS NOT NULL THEN
    INSERT INTO db.document (id, object, entity, class, type, priority, area, scope)
    SELECT o.id, o.id, o.entity, o.class, o.type, (SELECT id FROM db.priority LIMIT 1), a.id, o.scope
      FROM db.object o, target_test.place a WHERE o.id = uId AND a.code = pPlace;
  END IF;

  DELETE FROM db.aou WHERE object = uId;
  INSERT INTO db.aou (object, userid, deny, allow) SELECT uId, id, B'000', pAllow FROM target_test.person WHERE code = 'writer';
  INSERT INTO target_test.thing VALUES (pThing, uId);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

SELECT target_test.make('doc', 'one', B'110'), target_test.make('near', 'one', B'100'), target_test.make('far', 'two', B'100'),
       target_test.make('closed', 'one', B'000'), target_test.make('plain', null, B'100');
INSERT INTO target_test.thing VALUES ('none', gen_random_uuid());

CREATE FUNCTION target_test.enter(pPerson text) RETURNS void
AS $$
BEGIN
  PERFORM SetSessionArea((SELECT id FROM target_test.place WHERE code = 'one'), session) FROM target_test.person WHERE code = pPerson;
  PERFORM SessionIn(session, 'target test', '127.0.0.1') FROM target_test.person WHERE code = pPerson;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

-- "written", "unchanged" or the code of the refusal; the write is taken back.
CREATE FUNCTION target_test.parent(pTarget text, pBefore text DEFAULT null) RETURNS text
AS $$
DECLARE
  uDoc     uuid := (SELECT id FROM target_test.thing WHERE code = 'doc');
  uTarget  uuid := (SELECT id FROM target_test.thing WHERE code = pTarget);
BEGIN
  UPDATE db.object SET parent = (SELECT id FROM target_test.thing WHERE code = pBefore) WHERE id = uDoc;
  PERFORM EditObject(uDoc, coalesce(uTarget, null_uuid()));
  RAISE EXCEPTION '%', CASE WHEN (SELECT parent IS NOT DISTINCT FROM uTarget FROM db.object WHERE id = uDoc) THEN 'written' ELSE 'unchanged' END;
EXCEPTION WHEN others THEN
  RETURN coalesce(substring(SQLERRM FROM '^ERR-[0-9]+-[0-9]+'), SQLERRM);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

CREATE FUNCTION target_test.link(pTarget text) RETURNS text
AS $$
DECLARE
  uDoc     uuid := (SELECT id FROM target_test.thing WHERE code = 'doc');
  uTarget  uuid := (SELECT id FROM target_test.thing WHERE code = pTarget);
BEGIN
  PERFORM api.set_object_link(uDoc, uTarget, 'target');
  RAISE EXCEPTION '%', CASE WHEN EXISTS (SELECT FROM db.object_link WHERE object = uDoc AND linked = uTarget) THEN 'written' ELSE 'unchanged' END;
EXCEPTION WHEN others THEN
  RETURN coalesce(substring(SQLERRM FROM '^ERR-[0-9]+-[0-9]+'), SQLERRM);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

-- A message by one road: "written" or the code of the refusal.
CREATE FUNCTION target_test.message(pRoad text) RETURNS text
AS $$
DECLARE
  uId  uuid;
  n    bigint := (SELECT count(*) FROM db.message);
BEGIN
  CASE pRoad
  WHEN 'create' THEN
    PERFORM api.set_message(null, null, GetType('message.outbox'), GetAgent('smtp.agent'), 'target-test', 'test', 'to@example.com', 's', 'c');
  WHEN 'outbox' THEN
    PERFORM api.add_outbox(null, GetAgent('smtp.agent'), 'target-test', 'test', 'to@example.com', 's', 'c');
  WHEN 'send' THEN
    PERFORM api.send_message(null, GetAgent('smtp.agent'), 'test', 'to@example.com', 's', 'c');
  WHEN 'edit' THEN
    uId := CreateMessage(null, GetType('message.outbox'), GetAgent('smtp.agent'), 'target-test', 'test', 'to@example.com', 's', 'c');
    PERFORM api.set_message(uId, pAddress => 'other@example.com');
  WHEN 'database' THEN
    PERFORM SendMail(null, 'test', 'to@example.com', 's', 'c');
  END CASE;
  RAISE EXCEPTION '%', CASE WHEN (SELECT count(*) FROM db.message) = n + 1 THEN 'written' ELSE 'unchanged' END;
EXCEPTION WHEN others THEN
  RETURN coalesce(substring(SQLERRM FROM '^ERR-[0-9]+-[0-9]+'), SQLERRM);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

GRANT USAGE ON SCHEMA target_test TO PUBLIC;

RESET SESSION AUTHORIZATION;
CREATE EXTENSION IF NOT EXISTS pgtap WITH SCHEMA public;
SET search_path = public, target_test;
SELECT plan(22);
SET SESSION AUTHORIZATION daemon;
SET search_path = public, target_test;

SELECT target_test.enter('writer');
SELECT is(target_test.parent('near'), 'written', 'a parent the caller sees');
SELECT is(target_test.parent('plain'), 'written', 'a parent without an area is asked for the right alone');
SELECT is(target_test.parent('far'), 'ERR-400-001', 'a parent of another area');
SELECT is(target_test.parent('closed'), 'ERR-400-001', 'a parent without the right to read');
SELECT is(target_test.parent('none'), 'ERR-400-001', 'a parent that does not exist is refused the same way');
SELECT is(target_test.parent('far', 'far'), 'written', 'the parent it has, sent back');
SELECT is(target_test.parent(null, 'near'), 'written', 'no parent');
SELECT is(target_test.link('near'), 'written', 'a link to an object the caller sees');
SELECT is(target_test.link('far'), 'ERR-400-001', 'a link into another area');
SELECT is(target_test.link('closed'), 'ERR-400-001', 'a link without the right to read');
SELECT is(target_test.link('none'), 'ERR-400-001', 'a link to nothing is refused the same way');

SELECT is(target_test.message('create'), 'ERR-400-001', 'an ordinary user does not create a message');
SELECT is(target_test.message('outbox'), 'ERR-400-001', 'nor an outgoing one');
SELECT is(target_test.message('edit'), 'ERR-400-001', 'nor edits their own');
SELECT is(target_test.message('send'), 'ERR-400-001', 'nor sends one');
SELECT is(target_test.message('database'), 'written', 'the database sends for them');

SELECT target_test.enter('sender');
SELECT is(target_test.message('create'), 'written', 'a member of the group message creates one');
SELECT is(target_test.message('outbox'), 'written', 'and an outgoing one');
SELECT is(target_test.message('edit'), 'written', 'and edits');
SELECT is(target_test.message('send'), 'written', 'and sends');

RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION kernel;
SELECT target_test.enter('writer');
SELECT is(target_test.parent('far'), 'written', 'the kernel connection is not asked');
SELECT is(target_test.link('far'), 'written', 'nor for a link');

SELECT * FROM finish();
ROLLBACK;
