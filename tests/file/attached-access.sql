-- Run as a superuser on a disposable, initialized database with the pgTAP
-- extension. Everything is rolled back.
--
-- Who reads and writes a file attached to an object: whoever may read or
-- update the object and is in its area. The same answer is expected of
-- /file/get, /file/list, /file/count and the decoded rights, and of the two
-- statements of the rule, CheckFileAccess and FileAccess. The calls are made
-- under the session role daemon: the kernel role passes every file check.
\set ON_ERROR_STOP on
BEGIN;

SET SESSION AUTHORIZATION kernel;

CREATE SCHEMA file_test;

CREATE TABLE file_test.person (code text PRIMARY KEY, id uuid, session text);
CREATE TABLE file_test.place (code text PRIMARY KEY, id uuid);
CREATE TABLE file_test.thing (code text PRIMARY KEY, id uuid);
CREATE TABLE file_test.paper (code text PRIMARY KEY, id uuid);

-- Three areas side by side and one below the first.

INSERT INTO file_test.place (code, id)
SELECT code, CreateArea(gen_random_uuid(), GetArea('all'), GetAreaType('main'), GetAreaScope(GetArea('all')), 'file_test_' || code, 'File test ' || code)
  FROM unnest(ARRAY['one', 'two', 'three']) code;

INSERT INTO file_test.place (code, id)
SELECT 'below', CreateArea(gen_random_uuid(), id, GetAreaType('main'), GetAreaScope(id), 'file_test_below', 'File test below')
  FROM file_test.place WHERE code = 'one';

-- "owner" belongs to two areas; the others are named after what they have.

INSERT INTO file_test.person (code, id)
SELECT code, CreateUser('file_test_' || code, gen_random_uuid()::text, 'File test ' || code, null, null, null, false, true)
  FROM unnest(ARRAY['owner', 'former', 'reader', 'writer', 'by_group', 'denied', 'no_right', 'low', 'two_right', 'two_none', 'outsider', 'admin']) code;

INSERT INTO file_test.person (code, id) VALUES ('team', CreateGroup('file_test_team', 'File test team', null));

SELECT AddMemberToGroup(id, GetGroup('administrator')) FROM file_test.person WHERE code = 'admin';
SELECT AddMemberToGroup(id, (SELECT id FROM file_test.person WHERE code = 'team')) FROM file_test.person WHERE code IN ('by_group', 'denied');

-- A user is created in the guest area, which makes no group and holds the session.
DELETE FROM db.member_area
 WHERE member IN (SELECT id FROM file_test.person WHERE code NOT IN ('admin', 'team')) AND area <> GetArea('guest');

SELECT AddMemberToArea(p.id, a.id)
  FROM (VALUES ('owner', 'one'), ('owner', 'two'), ('former', 'one'), ('reader', 'one'), ('writer', 'one'), ('by_group', 'one'), ('denied', 'one'),
               ('no_right', 'one'), ('low', 'below'), ('two_right', 'two'), ('two_none', 'two'), ('outsider', 'three')) m(person, place)
       INNER JOIN file_test.person p ON p.code = m.person
       INNER JOIN file_test.place  a ON a.code = m.place;

UPDATE file_test.person SET session = GetSession(id, CreateSystemOAuth2(), 'file test', '127.0.0.1', true, false) WHERE code <> 'team';

SELECT SessionIn(session, 'file test', '127.0.0.1') FROM file_test.person WHERE code = 'admin';

-- Documents "doc" and "second" in the first area, "deep" in the one below it,
-- "foreign", which is of "outsider", in the third; "plain" is not a document.

CREATE FUNCTION file_test.make(pThing text, pOwner text, pPlace text DEFAULT null) RETURNS void
AS $$
DECLARE
  uId    uuid := gen_random_uuid();
  uType  uuid;
BEGIN
  SELECT t.id INTO uType
    FROM db.type t INNER JOIN db.class_tree c ON c.id = t.class
   WHERE NOT c.abstract AND (c.entity = GetEntity('document')) IS NOT DISTINCT FROM (pPlace IS NOT NULL)
   ORDER BY c.level DESC, t.id LIMIT 1;

  IF uType IS NULL THEN -- a class derived from document has an entity of its own
    SELECT t.id INTO uType
      FROM db.type t INNER JOIN db.class_tree c ON c.id = t.class
     WHERE NOT c.abstract ORDER BY c.level DESC, t.id LIMIT 1;
  END IF;

  INSERT INTO db.object (id, type) VALUES (uId, uType);
  UPDATE db.object SET owner = (SELECT id FROM file_test.person WHERE code = pOwner) WHERE id = uId;

  IF pPlace IS NOT NULL THEN
    INSERT INTO db.document (id, object, entity, class, type, priority, area, scope)
    SELECT o.id, o.id, o.entity, o.class, o.type, (SELECT id FROM db.priority LIMIT 1), a.id, o.scope
      FROM db.object o, file_test.place a WHERE o.id = uId AND a.code = pPlace;
  END IF;

  DELETE FROM db.aou WHERE object = uId;
  INSERT INTO file_test.thing VALUES (pThing, uId);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

SELECT file_test.make('doc', 'owner', 'one'), file_test.make('second', 'owner', 'one'), file_test.make('deep', 'owner', 'below'),
       file_test.make('foreign', 'outsider', 'three'), file_test.make('plain', 'owner');

-- The rights: "two_right" and "outsider" hold them without being in the area,
-- "no_right" and "two_none" have none, "denied" is refused what the team has.

CREATE FUNCTION file_test.allow(pThing text, pPerson text, pDeny bit, pAllow bit) RETURNS void
AS $$
  INSERT INTO db.aou (object, userid, deny, allow)
  SELECT t.id, p.id, pDeny, pAllow FROM file_test.thing t, file_test.person p WHERE t.code = pThing AND p.code = pPerson;
$$ LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

SELECT file_test.allow(t.code, r.person, r.deny, r.allow)
  FROM file_test.thing t,
       (VALUES ('reader', B'000', B'100'), ('writer', B'000', B'111'), ('team', B'000', B'110'), ('denied', B'100', B'000'),
               ('low', B'000', B'110'), ('two_right', B'000', B'111'), ('outsider', B'000', B'111')) r(person, deny, allow)
 WHERE t.code <> 'second';

SELECT file_test.allow('doc', 'owner', B'000', B'111');
SELECT file_test.allow('second', 'reader', B'000', B'110'), file_test.allow('second', 'no_right', B'000', B'100');

-- The files.

CREATE FUNCTION file_test.file(pPaper text, pOwner text, pMask bit, VARIADIC pThings text[] DEFAULT '{}') RETURNS void
AS $$
DECLARE
  uRoot  uuid;
  uId    uuid;
BEGIN
  uRoot := coalesce(FindFile('/file-test'), NewFile(null, null, null, 'file-test', 'd', (SELECT id FROM file_test.person WHERE code = 'admin')));
  uId := NewFile(null, uRoot, uRoot, pPaper || '.txt', '-', (SELECT id FROM file_test.person WHERE code = pOwner), pMask, null, 4, now(), 'text'::bytea);
  INSERT INTO db.object_file (object, file) SELECT id, uId FROM file_test.thing WHERE code = ANY (pThings);
  INSERT INTO file_test.paper VALUES (pPaper, uId);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

SELECT file_test.file('doc', 'owner', B'111110000', 'doc'),
       file_test.file('deep', 'owner', B'111110000', 'deep'),
       file_test.file('plain', 'owner', B'111110000', 'plain'),
       file_test.file('loose', 'owner', B'111110000'),
       file_test.file('taken', 'owner', B'111110000', 'foreign'),
       file_test.file('both', 'owner', B'111110000', 'doc', 'second'),
       file_test.file('open', 'owner', B'111110100', 'doc'),
       file_test.file('sealed', 'owner', B'111100000', 'doc'),
       file_test.file('stranger', 'former', B'111110000', 'doc');

-- A file of "former" in the folder of the object, which is of "owner" now.

DO $$
DECLARE
  uDoc     uuid := (SELECT id FROM file_test.thing WHERE code = 'doc');
  uFormer  uuid := (SELECT id FROM file_test.person WHERE code = 'former');
  uClass   uuid;
  uFolder  uuid;
  uId      uuid;
BEGIN
  uClass := FindFile('/' || GetClassCode(GetObjectClass(uDoc)));
  IF uClass IS NULL THEN
    uClass := NewFile(null, null, null, GetClassCode(GetObjectClass(uDoc)), 'd', (SELECT id FROM file_test.person WHERE code = 'admin'));
  END IF;
  uFolder := NewFile(null, uClass, uClass, uDoc::text, 'd', uFormer);
  uId := NewFile(null, uClass, uFolder, 'folder.txt', '-', uFormer, B'111110000', null, 4, now(), 'text'::bytea);
  INSERT INTO db.object_file (object, file) VALUES (uDoc, uId);
  INSERT INTO file_test.paper VALUES ('folder', uId);
END $$;

-- What a person gets by each road: the decoded rights, then a word when the
-- roads disagree with them.
CREATE FUNCTION file_test.rights(pPerson text, pPaper text) RETURNS text
AS $$
DECLARE
  uId     uuid := (SELECT id FROM file_test.paper WHERE code = pPaper);
  uUser   uuid := (SELECT id FROM file_test.person WHERE code = pPerson);
  jId     jsonb := jsonb_build_object('id', uId);
  d       record;
  nGet    int;
  nList   int;
  nCount  int;
  vResult text;
BEGIN
  PERFORM SessionIn((SELECT session FROM file_test.person WHERE code = pPerson), 'file test', '127.0.0.1');

  SELECT * INTO d FROM api.decode_file_access(uId);
  SELECT count(*) INTO nGet FROM api.get_file(uId);
  SELECT count(*) INTO nList FROM api.list_file(null, jId);
  SELECT * INTO nCount FROM api.count_file(null, jId);

  vResult := concat(CASE WHEN d.r THEN 'r' ELSE '-' END, CASE WHEN d.w THEN 'w' ELSE '-' END);

  IF ARRAY[nGet, nList, nCount] <> array_fill(d.r::int, ARRAY[3]) THEN
    vResult := concat(vResult, format(' get %s list %s count %s', nGet, nList, nCount));
  END IF;
  IF CheckFileAccess(uId, B'100', uUser) IS DISTINCT FROM d.r OR CheckFileAccess(uId, B'010', uUser) IS DISTINCT FROM d.w THEN
    vResult := concat(vResult, ' check differs');
  END IF;

  RETURN vResult;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

CREATE FUNCTION file_test.row(pPaper text) RETURNS text
AS $$
  SELECT string_agg(file_test.rights(p, pPaper), ' ' ORDER BY n)
    FROM unnest(ARRAY['owner', 'reader', 'writer', 'by_group', 'denied', 'no_right', 'low', 'two_right', 'two_none', 'outsider', 'former']) WITH ORDINALITY t(p, n);
$$ LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

-- Files on which CheckFileAccess and FileAccess disagree, over every file.
CREATE FUNCTION file_test.differ(pPerson text) RETURNS bigint
AS $$
BEGIN
  PERFORM SessionIn((SELECT session FROM file_test.person WHERE code = pPerson), 'file test', '127.0.0.1');
  RETURN (SELECT count(*) FROM db.file f WHERE CheckFileAccess(f.id, B'100') <> EXISTS (SELECT FROM FileAccess a WHERE a.object = f.id));
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

GRANT USAGE ON SCHEMA file_test TO daemon;
GRANT SELECT ON ALL TABLES IN SCHEMA file_test TO daemon;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA file_test TO daemon;

RESET SESSION AUTHORIZATION;
SELECT format('GRANT TEMPORARY ON DATABASE %I TO daemon', current_database()) \gexec
SELECT format('SET LOCAL search_path = file_test, %I, pg_temp', n.nspname)
  FROM pg_extension e INNER JOIN pg_namespace n ON n.oid = e.extnamespace WHERE e.extname = 'pgtap' \gexec
SET SESSION AUTHORIZATION daemon;

SELECT * FROM no_plan();

SELECT is((SELECT count(*)::int FROM person WHERE session IS NOT NULL), 12, 'every person has a session');

--                                 owner reader writer by_group denied no_right low two_right two_none outsider former
SELECT is(file_test.row('doc'),    'rw r- rw rw -- -- -- -- -- -- --', 'a document: the right to it and its area, both');
SELECT is(file_test.row('deep'),   'rw r- rw rw -- -- rw -- -- -- --', 'its area may lie below the one of the user');
SELECT is(file_test.row('plain'),  'rw r- rw rw -- -- -- rw -- -- --', 'an object without an area: the right to it and an area of the owner');
SELECT is(file_test.row('loose'),  'rw rw rw rw rw rw -- rw rw -- rw', 'a file attached to nothing goes by the areas of its owner');
SELECT is(file_test.row('taken'),  'rw rw rw rw rw rw -- rw rw -- rw', 'an object of another user neither opens the file attached to it nor closes it');
SELECT is(file_test.row('both'),   'rw rw rw rw -- r- -- -- -- -- --', 'two objects: the rights to either count');
SELECT is(file_test.row('open'),   'rw r- rw rw r- r- r- r- r- r- r-', 'the last bits of the mask are for everyone');
SELECT is(file_test.row('sealed'), 'rw r- r- r- -- -- -- -- -- -- --', 'the right to the object adds nothing to the mask');
SELECT is(file_test.row('stranger'), 'rw rw rw rw rw rw -- -- -- -- rw', 'a file of another user attached to the object goes by the areas of its owner');
SELECT is(file_test.row('folder'), 'rw r- rw rw -- -- -- -- -- -- rw', 'a file in the folder of the object is, whoever owns it');

SELECT is((SELECT string_agg(DISTINCT rights('admin', code), ',') FROM paper), 'rw', 'an administrator reads and writes every file');

SELECT is(differ(code), 0::bigint, 'the list and the check agree: ' || code) FROM person WHERE code <> 'team' ORDER BY code;

SELECT * FROM finish();
ROLLBACK;
