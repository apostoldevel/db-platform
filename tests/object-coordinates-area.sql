-- Run as a superuser on a disposable, initialized database with the pgTAP
-- extension. Everything is rolled back.
--
-- Who reads the coordinates of an object: whoever may read the object and has
-- it in the area of the session, the same as its data. Every road answers
-- alike: the route /object/geolocation, the two functions that return JSON,
-- the function by code, the list, the count and the function by date. Who
-- writes them: whoever may update the object and has it in the area of the
-- session, by the routes
-- /object/geolocation and /object/geolocation/set and by the three functions.
-- The calls are made under the session role daemon, the role of the API.
\set ON_ERROR_STOP on
BEGIN;

SET SESSION AUTHORIZATION kernel;

CREATE SCHEMA geo_test;

CREATE TABLE geo_test.person (code text PRIMARY KEY, id uuid, session text);
CREATE TABLE geo_test.place (code text PRIMARY KEY, id uuid);
CREATE TABLE geo_test.thing (code text PRIMARY KEY, id uuid);

-- Two areas side by side and one below the first.

INSERT INTO geo_test.place (code, id)
SELECT code, CreateArea(gen_random_uuid(), GetArea('all'), GetAreaType('subsidiary'), GetAreaScope(GetArea('all')), 'geo_test_' || code, 'Geo test ' || code)
  FROM unnest(ARRAY['one', 'two']) code;

INSERT INTO geo_test.place (code, id)
SELECT 'below', CreateArea(gen_random_uuid(), id, GetAreaType('subsidiary'), GetAreaScope(id), 'geo_test_below', 'Geo test below')
  FROM geo_test.place WHERE code = 'one';

-- "reader" belongs to every area and holds the right to read, "no_right" the
-- same without the right; "writer" may update as well.

INSERT INTO geo_test.person (code, id)
SELECT code, CreateUser('geo_test_' || code, gen_random_uuid()::text, 'Geo test ' || code, null, null, null, false, true)
  FROM unnest(ARRAY['reader', 'writer', 'no_right', 'admin']) code;

SELECT AddMemberToGroup(id, GetGroup('administrator')) FROM geo_test.person WHERE code = 'admin';
SELECT AddMemberToArea(p.id, a.id) FROM geo_test.person p CROSS JOIN geo_test.place a;

UPDATE geo_test.person SET session = GetSession(id, CreateSystemOAuth2(), 'geo test', '127.0.0.1', true, false);

SELECT SessionIn(session, 'geo test', '127.0.0.1') FROM geo_test.person WHERE code = 'admin';

-- Document "doc" in the first area, "deep" in the one below it; "plain" is not
-- a document and has no area.

CREATE FUNCTION geo_test.make(pThing text, pPlace text DEFAULT null) RETURNS void
AS $$
DECLARE
  uId    uuid := gen_random_uuid();
  uType  uuid;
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
      FROM db.object o, geo_test.place a WHERE o.id = uId AND a.code = pPlace;
  END IF;

  DELETE FROM db.aou WHERE object = uId;
  INSERT INTO db.aou (object, userid, deny, allow)
  SELECT uId, id, B'000', CASE code WHEN 'reader' THEN B'100' ELSE B'110' END FROM geo_test.person WHERE code IN ('reader', 'writer', 'admin');

  PERFORM NewObjectCoordinates(uId, 'default', 10.5, 20.5);
  PERFORM SetObjectData(uId, 'text', 'note', pThing);
  INSERT INTO geo_test.thing VALUES (pThing, uId);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

SELECT geo_test.make('doc', 'one'), geo_test.make('deep', 'below'), geo_test.make('plain');

-- One road: "shown", "empty" or the code of the refusal.
CREATE FUNCTION geo_test.road(pQuery text, pId uuid) RETURNS text
AS $$
DECLARE
  vResult  text;
BEGIN
  EXECUTE pQuery INTO vResult USING pId;
  RETURN CASE WHEN vResult LIKE '%' || pId::text || '%' THEN 'shown' ELSE 'empty' END;
EXCEPTION WHEN others THEN
  RETURN coalesce(substring(SQLERRM FROM '^ERR-[0-9]+-[0-9]+'), SQLERRM);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

-- What a person whose session is in an area gets by every road:
-- route, route with an array, json, jsonb, by code, list, count, by date, and the data.
CREATE FUNCTION geo_test.roads(pPerson text, pPlace text, pThing text) RETURNS text
AS $$
DECLARE
  uId    uuid := (SELECT id FROM geo_test.thing WHERE code = pThing);
  uArea  uuid := (SELECT id FROM geo_test.place WHERE code = pPlace);
BEGIN
  PERFORM SetSessionArea(uArea, session) FROM geo_test.person WHERE code = pPerson;
  PERFORM SessionIn(session, 'geo test', '127.0.0.1') FROM geo_test.person WHERE code = pPerson;

  IF current_area() IS DISTINCT FROM uArea THEN
    RETURN 'the session is in another area';
  END IF;

  RETURN concat_ws(' ',
    geo_test.road('SELECT string_agg(r::text, '','') FROM rest.object(''/object/geolocation'', jsonb_build_object(''id'', $1)) r', uId),
    geo_test.road('SELECT string_agg(r::text, '','') FROM rest.object(''/object/geolocation'', jsonb_build_array(jsonb_build_object(''id'', $1))) r', uId),
    geo_test.road('SELECT api.get_object_coordinates_json($1)', uId),
    geo_test.road('SELECT api.get_object_coordinates_jsonb($1)', uId),
    geo_test.road('SELECT string_agg(r::text, '','') FROM api.get_object_coordinates($1, ''default'', now()) r', uId),
    geo_test.road('SELECT string_agg(r::text, '','') FROM api.list_object_coordinates(null, jsonb_build_object(''object'', $1)) r', uId),
    geo_test.road('SELECT $1 FROM api.count_object_coordinates(null, jsonb_build_object(''object'', $1)) n WHERE n > 0', uId),
    geo_test.road('SELECT string_agg(r::text, '','') FROM api.object_coordinates(now()) r WHERE r.object = $1', uId),
    geo_test.road('SELECT api.get_object_data_json($1)', uId));
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

-- One road of a write: "written", "unchanged" or the code of the refusal. The
-- write itself is taken back.
CREATE FUNCTION geo_test.write_road(pQuery text, pId uuid) RETURNS text
AS $$
DECLARE
  bWritten  boolean;
BEGIN
  EXECUTE 'SELECT count(*) FROM ' || pQuery USING pId, '[{"code": "default", "latitude": 33.5, "longitude": 44.5}]'::jsonb;
  SELECT EXISTS (SELECT FROM db.object_coordinates WHERE object = pId AND latitude = 33.5) INTO bWritten;
  RAISE EXCEPTION '%', CASE WHEN bWritten THEN 'written' ELSE 'unchanged' END;
EXCEPTION WHEN others THEN
  RETURN coalesce(substring(SQLERRM FROM '^ERR-[0-9]+-[0-9]+'), SQLERRM);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

-- Both routes, one of them with an array, json, jsonb and the function by code:
-- one answer when all of them agree.
CREATE FUNCTION geo_test.writes(pPerson text, pPlace text, pThing text) RETURNS text
AS $$
DECLARE
  uId    uuid := (SELECT id FROM geo_test.thing WHERE code = pThing);
  uArea  uuid := (SELECT id FROM geo_test.place WHERE code = pPlace);
BEGIN
  PERFORM SetSessionArea(uArea, session) FROM geo_test.person WHERE code = pPerson;
  PERFORM SessionIn(session, 'geo test', '127.0.0.1') FROM geo_test.person WHERE code = pPerson;

  IF current_area() IS DISTINCT FROM uArea THEN
    RETURN 'the session is in another area';
  END IF;

  RETURN (SELECT string_agg(DISTINCT geo_test.write_road(q, uId), ' ') FROM unnest(ARRAY[
    'rest.object(''/object/geolocation'', jsonb_build_object(''id'', $1, ''coordinates'', $2))',
    'rest.object(''/object/geolocation/set'', jsonb_build_object(''id'', $1, ''coordinates'', $2))',
    'rest.object(''/object/geolocation/set'', jsonb_build_array(jsonb_build_object(''id'', $1, ''coordinates'', $2)))',
    'api.set_object_coordinates_json($1, $2::json)',
    'api.set_object_coordinates_jsonb($1, $2)',
    'api.set_object_coordinates($1, ''default'', ($2->0->>''latitude'')::numeric, ($2->0->>''longitude'')::numeric)']) q);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

-- Two consecutive periods for the same object and code.
SELECT NewObjectCoordinates(id, 'history', 11, 20, pDateFrom => now() - interval '1 day')
  FROM geo_test.thing WHERE code = 'doc';
SELECT NewObjectCoordinates(id, 'history', 12, 20, pDateFrom => now())
  FROM geo_test.thing WHERE code = 'doc';

CREATE FUNCTION geo_test.latitudes(pDate timestamptz) RETURNS numeric[]
AS $$
BEGIN
  PERFORM SetSessionArea((SELECT id FROM geo_test.place WHERE code = 'one'), session)
    FROM geo_test.person WHERE code = 'reader';
  PERFORM SessionIn(session, 'geo test', '127.0.0.1') FROM geo_test.person WHERE code = 'reader';

  RETURN ARRAY(SELECT latitude FROM api.object_coordinates(pDate)
                WHERE object = (SELECT id FROM geo_test.thing WHERE code = 'doc') AND code = 'history');
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

GRANT USAGE ON SCHEMA geo_test TO daemon;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA geo_test TO daemon;

RESET SESSION AUTHORIZATION;
SELECT format('GRANT TEMPORARY ON DATABASE %I TO daemon', current_database()) \gexec
SELECT format('SET LOCAL search_path = geo_test, %I, pg_temp', n.nspname)
  FROM pg_extension e INNER JOIN pg_namespace n ON n.oid = e.extnamespace WHERE e.extname = 'pgtap' \gexec
SET SESSION AUTHORIZATION daemon;

SELECT * FROM no_plan();

-- The function by code, the list, the count and the function by date leave out a
-- document of another area; the others refuse it.
SELECT is(roads('reader', 'one', 'doc'), 'shown shown shown shown shown shown shown shown shown',
          'the right and the area: shown');
SELECT is(roads('reader', 'one', 'deep'), 'shown shown shown shown shown shown shown shown shown',
          'the area may lie below the one of the session');
SELECT is(roads('reader', 'two', 'doc'), 'ERR-400-001 ERR-400-001 ERR-400-001 ERR-400-001 empty empty empty empty ERR-400-001',
          'the same user, the session in another area: not shown');
SELECT is(roads('reader', 'below', 'doc'), 'ERR-400-001 ERR-400-001 ERR-400-001 ERR-400-001 empty empty empty empty ERR-400-001',
          'the area above the one of the session is another area');
SELECT is(roads('reader', 'two', 'plain'), 'shown shown shown shown shown shown shown shown shown',
          'an object without an area goes by the right alone');
SELECT is(roads('no_right', 'one', 'doc'), 'ERR-400-001 ERR-400-001 ERR-400-001 ERR-400-001 ERR-400-001 empty empty empty ERR-400-001',
          'the area without the right: refused');
SELECT is(roads('no_right', 'one', 'plain'), 'ERR-400-001 ERR-400-001 ERR-400-001 ERR-400-001 ERR-400-001 empty empty empty ERR-400-001',
          'no right to an object without an area: refused');
SELECT is(roads('admin', 'one', 'doc'), 'shown shown shown shown shown shown shown shown shown',
          'an administrator in the area: shown');
SELECT is(roads('admin', 'two', 'doc'), 'ERR-400-001 ERR-400-001 ERR-400-001 ERR-400-001 empty empty empty empty ERR-400-001',
          'an administrator, the session in another area: not shown');

SELECT is(writes('writer', 'one', 'doc'), 'written', 'the right to update and the area: written');
SELECT is(writes('writer', 'one', 'deep'), 'written', 'written from the area above');
SELECT is(writes('writer', 'two', 'doc'), 'ERR-400-001', 'the same user, the session in another area: not written');
SELECT is(writes('writer', 'below', 'doc'), 'ERR-400-001', 'the session below the area of the document: not written');
SELECT is(writes('writer', 'two', 'plain'), 'written', 'an object without an area is written by the right alone');
SELECT is(writes('reader', 'one', 'doc'), 'ERR-400-001', 'the right to read does not write');
SELECT is(writes('no_right', 'one', 'plain'), 'ERR-400-001', 'no right to an object without an area: not written');
SELECT is(writes('admin', 'one', 'doc'), 'written', 'an administrator in the area: written');
SELECT is(writes('admin', 'two', 'doc'), 'ERR-400-001', 'an administrator, the session in another area: not written');

SELECT is(latitudes(now() - interval '1 second'), ARRAY[11::numeric], 'only the earlier coordinates before the change');
SELECT is(latitudes(now()), ARRAY[12::numeric], 'only the new coordinates at the change');

SELECT * FROM finish();
ROLLBACK;
