-- Run as a superuser on a disposable, initialized database. Everything is
-- rolled back.
--
-- Which notifications a user is given by the journal (api.notification since a
-- moment, api.get_notification, api.list_notification with its count,
-- api.my_notification) and by the events of the publisher "notify"
-- (daemon.observer): the same by every road (CheckNotificationAccess), those of the objects he may read, bound by the area of the
-- session as the objects themselves are. An object that is not a document has no
-- area; an object read is granted on to the user personally is given in any
-- area; an administrator and the bot are not bound by the area. A denial of read
-- is stronger than a personal grant. An event carries the row api.notification
-- gives, by every type of a listener that carries a notification.
-- A configuration may redefine CheckNotificationArea: the events and the journal
-- then go by its answer for the object and the user, after the right to read.
-- An object without a row of the access list for the user goes by its mask.
-- The calls are made under the session role daemon, the role of the API.
\set ON_ERROR_STOP on
\pset pager off
BEGIN;

SET SESSION AUTHORIZATION kernel;

DO $$
BEGIN
  ASSERT false;
  RAISE EXCEPTION 'plpgsql.check_asserts is off: the test would prove nothing';
EXCEPTION WHEN assert_failure THEN
  NULL;
END $$;

CREATE SCHEMA note_test;

CREATE TABLE note_test.person (code text PRIMARY KEY, id uuid, session text);
CREATE TABLE note_test.place (code text PRIMARY KEY, id uuid);
CREATE TABLE note_test.thing (code text PRIMARY KEY, id uuid, note uuid);
CREATE TABLE note_test.expected (person text, place text, things text);

-- Two areas side by side and one below the first.

INSERT INTO note_test.place (code, id)
SELECT code, CreateArea(gen_random_uuid(), GetArea('all'), GetAreaType('subsidiary'), GetAreaScope(GetArea('all')), 'note_test_' || code, 'Note test ' || code)
  FROM unnest(ARRAY['one', 'two']) code;

INSERT INTO note_test.place (code, id)
SELECT 'below', CreateArea(gen_random_uuid(), id, GetAreaType('subsidiary'), GetAreaScope(id), 'note_test_below', 'Note test below')
  FROM note_test.place WHERE code = 'one';

-- "member", the administrator and the bot read by a group, "holder" by a grant of
-- his own, "denied" has that grant and a denial, "no_right" has nothing.

INSERT INTO note_test.person (code, id)
SELECT code, CreateUser('note_test_' || code, gen_random_uuid()::text, 'Note test ' || code, null, null, null, false, true)
  FROM unnest(ARRAY['member', 'holder', 'denied', 'no_right', 'admin']) code;

INSERT INTO note_test.person (code, id) VALUES ('bot', GetUser('apibot'));

SELECT AddMemberToGroup(id, GetGroup('administrator')) FROM note_test.person WHERE code = 'admin';
SELECT CreateGroup('note_test_group', 'Note test group', null);
SELECT AddMemberToGroup(id, GetGroup('note_test_group')) FROM note_test.person WHERE code IN ('member', 'admin', 'bot');
SELECT AddMemberToArea(p.id, a.id) FROM note_test.person p CROSS JOIN note_test.place a;

UPDATE note_test.person SET session = GetSession(id, CreateSystemOAuth2(), 'note test', '127.0.0.1', true, false);

SELECT SessionIn(session, 'note test', '127.0.0.1') FROM note_test.person WHERE code = 'admin';

SELECT CreateListener('notify', p.session, t, '{}'::jsonb, jsonb_build_object('type', t))
  FROM note_test.person p CROSS JOIN unnest(ARRAY['notify', 'mixed']) t;

-- A document in each area; "plain" is not a document and has no area.

CREATE FUNCTION note_test.make(pThing text, pPlace text DEFAULT null) RETURNS void
AS $$
DECLARE
  uId    uuid := gen_random_uuid();
  uType  uuid;
  uNote  uuid;
BEGIN
  -- An entity of its own keeps a class derived from document out of "plain".
  SELECT t.id INTO uType
    FROM db.type t INNER JOIN db.class_tree c ON c.id = t.class
   WHERE NOT c.abstract AND c.entity = GetEntity(CASE WHEN pPlace IS NULL THEN 'agent' ELSE 'job' END)
   ORDER BY c.level DESC, t.id LIMIT 1;

  INSERT INTO db.object (id, type) VALUES (uId, uType);
  UPDATE db.object o SET state = s.id, state_type = s.type FROM (SELECT id, type FROM db.state ORDER BY id LIMIT 1) s WHERE o.id = uId;

  IF pPlace IS NOT NULL THEN
    INSERT INTO db.document (id, object, entity, class, type, priority, area, scope)
    SELECT o.id, o.id, o.entity, o.class, o.type, (SELECT id FROM db.priority LIMIT 1), a.id, o.scope
      FROM db.object o, note_test.place a WHERE o.id = uId AND a.code = pPlace;
  END IF;

  DELETE FROM db.aou WHERE object = uId;
  INSERT INTO db.aou (object, userid, deny, allow)
  SELECT uId, GetGroup('note_test_group'), B'000', B'100'
   UNION ALL
  SELECT uId, id, CASE code WHEN 'denied' THEN B'100' ELSE B'000' END, B'100' FROM note_test.person WHERE code IN ('holder', 'denied');

  SELECT CreateNotification(o.entity, o.class, m.action, m.id, o.state, o.state, o.id) INTO uNote
    FROM db.object o, (SELECT id, action FROM db.method ORDER BY id LIMIT 1) m WHERE o.id = uId;

  INSERT INTO note_test.thing VALUES (pThing, uId, uNote);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

SELECT note_test.make('one', 'one'), note_test.make('below', 'below'), note_test.make('two', 'two'), note_test.make('plain');

INSERT INTO note_test.expected VALUES
  ('member',   'one',   'below one plain'),
  ('member',   'below', 'below plain'),
  ('member',   'two',   'plain two'),
  ('holder',   'one',   'below one plain two'),
  ('holder',   'two',   'below one plain two'),
  ('denied',   'one',   ''),
  ('no_right', 'one',   ''),
  ('bot',      'two',   'below one plain two'),
  ('admin',    'two',   'below one plain two');

-- The things a person whose session is in an area is given, by one road.
CREATE FUNCTION note_test.road(pRoad text, pPerson text, pPlace text) RETURNS text
AS $$
DECLARE
  p        record;
  t        record;
  e        jsonb;
  w        jsonb;
  vResult  text[] := '{}';
BEGIN
  SELECT * INTO p FROM note_test.person WHERE code = pPerson;
  UPDATE db.session SET area = (SELECT id FROM note_test.place WHERE code = pPlace) WHERE code = p.session;
  PERFORM SessionIn(p.session, 'note test', '127.0.0.1');

  IF current_userid() IS DISTINCT FROM p.id OR current_area() IS DISTINCT FROM (SELECT id FROM note_test.place WHERE code = pPlace) THEN
    RETURN 'the session is of another user or in another area';
  END IF;

  IF pRoad = 'since' THEN
    RETURN (SELECT coalesce(string_agg(x.code, ' ' ORDER BY x.code), '') FROM api.notification(now() - interval '1 minute') n INNER JOIN note_test.thing x ON x.note = n.id);
  END IF;

  IF pRoad = 'get' THEN
    RETURN (SELECT coalesce(string_agg(x.code, ' ' ORDER BY x.code), '') FROM note_test.thing x, LATERAL api.get_notification(x.note) n);
  END IF;

  IF pRoad = 'list' THEN
    w := (SELECT jsonb_build_object('object', jsonb_agg(id)) FROM note_test.thing);
    RETURN (SELECT coalesce(string_agg(x.code, ' ' ORDER BY x.code), '') || CASE WHEN count(*) <> (SELECT c FROM api.count_notification(null, w) c) THEN ', the count differs' ELSE '' END
              FROM api.list_notification(null, w) n INNER JOIN note_test.thing x ON x.note = n.id);
  END IF;

  IF pRoad = 'search' THEN
    w := (SELECT jsonb_build_array(jsonb_build_object('field', 'object', 'compare', 'IN', 'valarr', jsonb_agg(id))) FROM note_test.thing);
    RETURN (SELECT coalesce(string_agg(x.code, ' ' ORDER BY x.code), '') FROM api.list_notification(w) n INNER JOIN note_test.thing x ON x.note = n.id);
  END IF;

  IF pRoad = 'mine' THEN
    RETURN (SELECT coalesce(string_agg(x.code, ' ' ORDER BY x.code), '') FROM api.my_notification(now() - interval '1 minute') n INNER JOIN note_test.thing x ON x.note = n.id);
  END IF;

  FOR t IN SELECT x.code, x.note, to_jsonb(n) AS data FROM note_test.thing x INNER JOIN db.notification n ON n.id = x.note ORDER BY x.code
  LOOP
    FOR e IN SELECT o::jsonb FROM daemon.observer('notify', p.session, pRoad, t.data, 'note test', '127.0.0.1') o
    LOOP
      IF pRoad = 'mixed' THEN
        e := e->'notify';
      END IF;
      SELECT to_jsonb(v) INTO w FROM api.notification v WHERE v.id = t.note;
      vResult := vResult || CASE WHEN e = w THEN t.code ELSE format('%s: %s', t.code, e) END;
    END LOOP;
  END LOOP;

  RETURN array_to_string(vResult, ' ');
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

GRANT USAGE ON SCHEMA note_test TO daemon;
GRANT SELECT ON note_test.expected TO daemon;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA note_test TO daemon;

RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION daemon;

DO $$
DECLARE
  r         record;
  arBroken  text[];
BEGIN
  ASSERT session_user = 'daemon', format('the probe must run as daemon, not %s', session_user);

  FOR r IN SELECT x.*, road, note_test.road(road, person, place) AS given FROM note_test.expected x CROSS JOIN unnest(ARRAY['since', 'get', 'list', 'search', 'mine', 'notify', 'mixed']) road
  LOOP
    IF r.given IS DISTINCT FROM r.things THEN
      arBroken := arBroken || format('%s, session in "%s", %s: given "%s", expected "%s"', r.person, r.place, r.road, r.given, r.things);
    END IF;
  END LOOP;

  IF arBroken IS NOT NULL THEN
    RAISE EXCEPTION E'% broken:\n%', cardinality(arBroken), array_to_string(arBroken, E'\n');
  END IF;

  RAISE NOTICE 'notification-area: ok';
END $$;

-- The same calls with the function redefined: "two" is let through to "member".

RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION kernel;

CREATE OR REPLACE FUNCTION kernel.CheckNotificationArea (
  pObject       uuid,
  pUserId       uuid DEFAULT kernel.current_userid()
) RETURNS       boolean
AS $$
  SELECT CheckObjectArea(pObject) OR EXISTS (
    SELECT FROM note_test.thing t, note_test.person p
     WHERE t.id = pObject AND t.code = 'two' AND p.id = pUserId AND p.code IN ('member', 'denied', 'no_right')
  );
$$ LANGUAGE sql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION daemon;

DO $$
DECLARE
  r         record;
  arBroken  text[];
BEGIN
  FOR r IN SELECT x.*, note_test.road(x.road, x.person, x.place) AS given
             FROM (VALUES ('member',   'one',   'since',  'below one plain two'),
                          ('member',   'one',   'get',    'below one plain two'),
                          ('member',   'one',   'list',   'below one plain two'),
                          ('member',   'one',   'mine',   'below one plain two'),
                          ('denied',   'one',   'since',  ''),
                          ('no_right', 'one',   'since',  ''),
                          ('member',   'one',   'notify', 'below one plain two'),
                          ('member',   'one',   'mixed',  'below one plain two'),
                          ('member',   'below', 'notify', 'below plain two'),
                          ('denied',   'one',   'notify', ''),
                          ('no_right', 'one',   'notify', '')) x (person, place, road, things)
  LOOP
    IF r.given IS DISTINCT FROM r.things THEN
      arBroken := arBroken || format('%s, session in "%s", %s: given "%s", expected "%s"', r.person, r.place, r.road, r.given, r.things);
    END IF;
  END LOOP;

  IF arBroken IS NOT NULL THEN
    RAISE EXCEPTION E'redefined: % broken:\n%', cardinality(arBroken), array_to_string(arBroken, E'\n');
  END IF;

  RAISE NOTICE 'notification-area, redefined: ok';
END $$;

-- The mask of an object lets read whoever has no row of the access list on it;
-- the area is asked all the same.
RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION kernel;

UPDATE db.aom SET mask = B'111100100' WHERE object IN (SELECT id FROM note_test.thing WHERE code IN ('one', 'plain'));

RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION daemon;

DO $$
DECLARE
  vRoad text;
BEGIN
  FOREACH vRoad IN ARRAY ARRAY['since', 'get', 'list', 'mine', 'notify'] LOOP
    ASSERT note_test.road(vRoad, 'no_right', 'one') = 'one plain', format('%s by the mask: "%s"', vRoad, note_test.road(vRoad, 'no_right', 'one'));
    ASSERT note_test.road(vRoad, 'no_right', 'two') = 'plain', format('%s by the mask, another area: "%s"', vRoad, note_test.road(vRoad, 'no_right', 'two'));
    ASSERT note_test.road(vRoad, 'denied', 'one') = '', format('%s, a denial and the mask', vRoad);
  END LOOP;
  RAISE NOTICE 'notification-area, by the mask: ok';
END $$;

-- Give the API row a field absent from the kernel row. The road compares
-- the entire event payload with the API row, including this field.
RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION kernel;

CREATE OR REPLACE VIEW api.notification AS
  SELECT n.*, true AS from_api FROM kernel.Notification n;

RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION daemon;

DO $$
BEGIN
  ASSERT note_test.road('notify', 'member', 'one') = 'below one plain two', 'notify must return the extended API row';
  ASSERT note_test.road('mixed', 'member', 'one') = 'below one plain two', 'mixed must include the extended API row';
  RAISE NOTICE 'notification-area, extended API view: ok';
END $$;

ROLLBACK;
