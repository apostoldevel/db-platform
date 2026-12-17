-- Run as a superuser on a disposable, initialized database with the pgTAP
-- extension. Everything is rolled back.
--
-- Who reads the comments of an object, who leaves, changes and deletes one,
-- and who sees the contacts of an author. The calls are made under the session
-- role daemon, through the API functions and through the REST dispatcher.
\set ON_ERROR_STOP on
BEGIN;

SET SESSION AUTHORIZATION kernel;

CREATE SCHEMA comment_test;

CREATE TABLE comment_test.person (code text PRIMARY KEY, id uuid, session text);
CREATE TABLE comment_test.thing (code text PRIMARY KEY, id uuid);

INSERT INTO comment_test.person (code, id)
SELECT code, CreateUser('comment_test_' || code, gen_random_uuid()::text, 'Comment test ' || code,
                        '1555000010' || n, 'comment_test_' || code || '@example.com', null, false, true)
  FROM unnest(ARRAY['owner', 'reader', 'stranger', 'admin', 'frozen', 'frozen_admin']) WITH ORDINALITY u(code, n);

INSERT INTO comment_test.person (code, id) SELECT 'apibot', id FROM db.user WHERE type = 'U' AND username = 'apibot';

SELECT AddMemberToGroup(id, GetGroup('administrator')) FROM comment_test.person WHERE code IN ('admin', 'frozen_admin');

UPDATE db.user SET readonly = true WHERE id IN (SELECT id FROM comment_test.person WHERE code IN ('frozen', 'frozen_admin', 'apibot'));
UPDATE comment_test.person SET session = GetSession(id, CreateSystemOAuth2(), 'comment test', '127.0.0.1', true, false);

CREATE FUNCTION comment_test.thing(pThing text) RETURNS uuid
AS $$ SELECT id FROM comment_test.thing WHERE code = pThing $$
LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

CREATE FUNCTION comment_test.person(pPerson text) RETURNS uuid
AS $$ SELECT id FROM comment_test.person WHERE code = pPerson $$
LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

-- A comment by its text.
CREATE FUNCTION comment_test.note(pText text) RETURNS uuid
AS $$ SELECT id FROM db.comment WHERE text = pText $$
LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

CREATE FUNCTION comment_test.note_row(pText text) RETURNS db.comment
AS $$ SELECT * FROM db.comment WHERE text = pText $$
LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

-- The one value of a query made by a person (by nobody: without a session), or
-- the code of the refusal.
CREATE FUNCTION comment_test.ask(pPerson text, pQuery text) RETURNS text
AS $$
DECLARE
  vResult  text;
BEGIN
  IF pPerson IS NULL THEN
    PERFORM SetCurrentSession(null), SetCurrentUserId(null);
  ELSE
    PERFORM SessionIn((SELECT session FROM comment_test.person WHERE code = pPerson), 'comment test', '127.0.0.1');
  END IF;
  EXECUTE pQuery INTO vResult;
  RETURN vResult;
EXCEPTION WHEN others THEN
  RETURN coalesce(substring(SQLERRM FROM '^ERR-[0-9]+-[0-9]+'), SQLERRM);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

-- "OK" or the code of the refusal.
CREATE FUNCTION comment_test.add(pPerson text, pThing text, pText text, pParent uuid DEFAULT null, pPriority int DEFAULT null) RETURNS text
AS $$
  SELECT comment_test.ask(pPerson, format('SELECT ''OK'' FROM api.add_comment(%L, %L, %L, %L) WHERE add_comment IS NOT NULL',
                                          pParent, comment_test.thing(pThing), pPriority, pText));
$$ LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

CREATE FUNCTION comment_test.change(pPerson text, pId uuid, pText text) RETURNS text
AS $$ SELECT comment_test.ask(pPerson, format('SELECT ''OK'' FROM api.update_comment(%L, null, %L)', pId, pText)) $$
LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

CREATE FUNCTION comment_test.drop(pPerson text, pId uuid) RETURNS text
AS $$ SELECT comment_test.ask(pPerson, format('SELECT CASE WHEN api.delete_comment(%L) THEN ''OK'' END', pId)) $$
LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

-- The texts of the rows a function returns to a person.
CREATE FUNCTION comment_test.texts(pPerson text, pCall text) RETURNS text
AS $$ SELECT comment_test.ask(pPerson, format('SELECT coalesce(string_agg(text, '', '' ORDER BY text), ''none'') FROM %s WHERE text LIKE ''note %%''', pCall)) $$
LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

-- A REST route: the answers as one JSON array, or the code of the refusal.
CREATE FUNCTION comment_test.rest(pPerson text, pPath text, pPayload jsonb DEFAULT null) RETURNS text
AS $$ SELECT comment_test.ask(pPerson, format('SELECT coalesce(jsonb_agg(r::jsonb), ''[]'') FROM rest.comment(%L, %L) r', pPath, pPayload)) $$
LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

-- The same for /comment/list, one column of the rows in their order.
CREATE FUNCTION comment_test.listed(pPerson text, pPayload jsonb, pField text DEFAULT 'text') RETURNS text
AS $$
  SELECT comment_test.ask(pPerson, format('SELECT coalesce(string_agg(coalesce(r.value->>%L, ''-''), '', '' ORDER BY r.ordinality), ''none'') FROM (SELECT r::jsonb AS value, ordinality FROM rest.comment(''/comment/list'', %L) WITH ORDINALITY r(r, ordinality)) r',
                                          pField, pPayload));
$$ LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

CREATE FUNCTION comment_test.counted(pPerson text, pPayload jsonb DEFAULT null) RETURNS text
AS $$ SELECT comment_test.ask(pPerson, format('SELECT r::jsonb->>''count'' FROM rest.comment(''/comment/count'', %L) r', pPayload)) $$
LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

-- The contacts of the author of a comment, as a person gets them.
CREATE FUNCTION comment_test.contacts(pPerson text, pId uuid) RETURNS text
AS $$
  SELECT comment_test.ask(pPerson, format('SELECT concat_ws('' '', coalesce(username, ''-''), coalesce(email, ''-''), coalesce(phone, ''-''), coalesce(email_verified::text, ''-''), coalesce(phone_verified::text, ''-''), coalesce(name, ''-'')) FROM api.get_comment(%L)', pId));
$$ LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

-- A query made for a person with the rights of the calling role itself: the one
-- value (the word null for none), or the text of the refusal.
CREATE FUNCTION comment_test.call(pPerson text, pQuery text) RETURNS text
AS $$
DECLARE
  vResult  text;
BEGIN
  PERFORM comment_test.ask(pPerson, 'SELECT 1');
  EXECUTE pQuery INTO vResult;
  RETURN coalesce(vResult, 'null');
EXCEPTION WHEN others THEN
  RETURN SQLERRM;
END;
$$ LANGUAGE plpgsql;

-- The texts of the rows a function returns to a person, called by the role itself.
CREATE FUNCTION comment_test.called(pPerson text, pCall text) RETURNS text
AS $$ SELECT comment_test.call(pPerson, format('SELECT coalesce(string_agg(text, '', '' ORDER BY text), ''none'') FROM %s WHERE text LIKE ''note %%''', pCall)) $$
LANGUAGE sql;

-- Give the right to read an object, and no other right to anybody else.
CREATE FUNCTION comment_test.readers(pThing text, pPersons text[]) RETURNS void
AS $$
  DELETE FROM db.aou WHERE object = comment_test.thing(pThing);
  INSERT INTO db.aou (object, userid, deny, allow)
  SELECT comment_test.thing(pThing), comment_test.person(code), B'000', B'100' FROM unnest(pPersons) code;
$$ LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

-- "first" and "second" may be read by "owner" and "reader", and "first" by the
-- read-only accounts too; "private" by "owner" alone; "away" is a document of
-- an area that no session here sees, with the read bit given to "reader".
SELECT SessionIn(session, 'comment test', '127.0.0.1') FROM comment_test.person WHERE code = 'admin';

WITH t AS (
  SELECT t.id FROM db.type t INNER JOIN db.class_tree c ON c.id = t.class INNER JOIN db.entity e ON e.id = c.entity
   WHERE NOT c.abstract AND e.code = 'job' LIMIT 1
), o AS (
  INSERT INTO db.object (id, type) SELECT gen_random_uuid(), t.id FROM t, generate_series(1, 4) RETURNING id
)
INSERT INTO comment_test.thing SELECT (ARRAY['first', 'second', 'private', 'away'])[row_number() OVER ()], id FROM o;

INSERT INTO db.document (object, entity, class, type, area)
SELECT o.id, o.entity, o.class, o.type, GetArea('system') FROM db.object o INNER JOIN comment_test.thing t ON t.id = o.id WHERE t.code = 'away';

SELECT comment_test.readers('first', ARRAY['owner', 'reader', 'frozen', 'apibot']), comment_test.readers('second', ARRAY['owner', 'reader']),
       comment_test.readers('private', ARRAY['owner']), comment_test.readers('away', ARRAY['reader']);

GRANT USAGE ON SCHEMA comment_test TO daemon, apibot;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA comment_test TO daemon, apibot;

RESET SESSION AUTHORIZATION;
SELECT format('GRANT TEMPORARY ON DATABASE %I TO daemon', current_database()) \gexec
SELECT format('SET LOCAL search_path = comment_test, %I, pg_temp', n.nspname)
  FROM pg_extension e INNER JOIN pg_namespace n ON n.oid = e.extnamespace WHERE e.extname = 'pgtap' \gexec
SET SESSION AUTHORIZATION daemon;

SELECT * FROM no_plan();

-- The fixture.

SELECT is(ask('reader', format('SELECT CheckObjectAccess(%L, B''100'')', thing('first'))), 'true', 'the reader may read the object');
SELECT is(ask('reader', format('SELECT CheckObjectAccess(%L, B''010'')', thing('first'))), 'false', 'and not write it');
SELECT is(ask('reader', format('SELECT CheckObjectAccess(%L, B''100'') AND NOT CheckObjectArea(%L)', thing('away'), thing('away'))), 'true', 'the document of another area: the read bit, not the area');

-- A new comment.

SELECT is(add('owner', 'first', 'note owner'), 'OK', 'a comment to an object one may read');
SELECT is(add('reader', 'first', 'note reader'), 'OK', 'the right to write it is not asked for');
SELECT is(add('admin', 'first', 'note admin'), 'OK', 'an administrator comments any object');
SELECT is(add('admin', 'private', 'note private'), 'OK', 'also one he holds no bit on');
SELECT is(add('admin', 'away', 'note away'), 'OK', 'and a document of another area');
SELECT is(add('stranger', 'first', 'note stranger'), 'ERR-400-001', 'no comment to an object one may not read');
SELECT is(add('reader', 'private', 'note stranger'), 'ERR-400-001', 'whatever else one may read');
SELECT is(add('reader', 'away', 'note stranger'), 'ERR-400-001', 'nor to a document of another area');
SELECT is(add('stranger', 'nothing', 'note stranger'), 'ERR-400-001', 'the same answer when no object is named');
SELECT is(ask('stranger', format('SELECT api.add_comment(null, %L, 0, ''note stranger'')', gen_random_uuid())), 'ERR-400-001', 'and when there is no such object');
SELECT is(ask('admin', format('SELECT api.add_comment(null, %L, 0, ''note stranger'')', gen_random_uuid())), 'ERR-400-001', 'for an administrator too');
SELECT is(note('note stranger'), null, 'nothing is written');
SELECT is((note_row('note reader')).owner, person('reader'), 'the author is the caller');

-- The same through REST.

SELECT is(rest('stranger', '/comment/set', jsonb_build_object('object', thing('first'), 'text', 'note stranger')), 'ERR-400-001', '/comment/set: no comment to an object one may not read');
SELECT is(rest('stranger', '/comment/set', jsonb_build_array(jsonb_build_object('object', thing('first'), 'text', 'note stranger'))), 'ERR-400-001', '/comment/set: nor in an array');
SELECT is(rest('reader', '/comment/set', jsonb_build_object('object', thing('second'), 'text', 'note second'))::jsonb->0->>'text', 'note second', '/comment/set: the new comment is returned');
SELECT is(rest('admin', '/comment/set', jsonb_build_object('object', thing('second'), 'text', 'note second admin'))::jsonb->0->>'text', 'note second admin', '/comment/set: to an administrator too');
SELECT is(note('note stranger'), null, 'nothing else is written');

-- The parent is a comment of the same object.

SELECT is(add('reader', 'first', 'note reply', note('note owner')), 'OK', 'a reply');
SELECT is((note_row('note reply')).parent, note('note owner'), 'is tied to its parent');
SELECT is(add('reader', 'first', 'note stranger', note('note second')), 'ERR-400-073', 'no reply to a comment of another object one may read');
SELECT is(add('reader', 'first', 'note stranger', note('note private')), 'ERR-400-073', 'nor of one that one may not');
SELECT is(add('reader', 'first', 'note stranger', gen_random_uuid()), 'ERR-400-073', 'nor to a comment that does not exist');
SELECT is(add('admin', 'first', 'note stranger', note('note second')), 'ERR-400-073', 'for an administrator too');
SELECT is(add('reader', 'private', 'note stranger', note('note private')), 'ERR-400-001', 'the right to the object comes first');
SELECT is(note('note stranger'), null, 'nothing is written');

-- Reading: one comment, the comments of an object, the list, the count.

SELECT is(texts('reader', format('api.get_comment(%L)', note('note owner'))), 'note owner', 'a comment to an object one may read');
SELECT is(texts('stranger', format('api.get_comment(%L)', note('note owner'))), 'none', 'not to one that one may not');
SELECT is(texts('reader', format('api.get_comment(%L)', note('note away'))), 'none', 'nor to a document of another area');
SELECT is(texts('admin', format('api.get_comment(%L)', note('note away'))), 'note away', 'an administrator reads any');
SELECT is(rest('reader', '/comment/get', jsonb_build_object('id', note('note owner'), 'fields', '["text"]'::jsonb))::jsonb, '[{"text": "note owner"}]', '/comment/get returns the comment');
SELECT is(rest('stranger', '/comment/get', jsonb_build_object('id', note('note owner'))), '[]', '/comment/get returns nothing');

SELECT is(texts('reader', format('api.comment(%L)', thing('first'))), 'note admin, note owner, note reader, note reply', 'the comments of an object');
SELECT is(texts('stranger', format('api.comment(%L)', thing('first'))), 'none', 'none of one that one may not read');
SELECT is(texts('reader', format('api.comment(%L)', thing('away'))), 'none', 'nor of a document of another area');
SELECT is(texts('admin', format('api.comment(%L)', thing('away'))), 'note away', 'an administrator reads them');

SELECT is(texts('reader', 'api.list_comment()'), 'none', 'the list: no object named, no row');
SELECT is(texts('reader', format('api.list_comment(null, %L)', jsonb_build_object('object', thing('second')))), 'note second, note second admin', 'the object in the filter');
SELECT is(texts('reader', format('api.list_comment(%L)', jsonb_build_array(jsonb_build_object('field', 'object', 'value', thing('second'))))), 'note second, note second admin', 'the object in the search');
SELECT is(texts('reader', format('api.list_comment(null, %L)', jsonb_build_object('object', jsonb_build_array(thing('second'), thing('private'), thing('away'))))), 'note second, note second admin', 'of several objects, those one may read');
SELECT is(texts('reader', format('api.list_comment(%L)', jsonb_build_array(jsonb_build_object('field', 'object', 'value', thing('second')), jsonb_build_object('condition', 'OR', 'field', 'text', 'compare', 'LKE', 'value', 'note%')))), 'note second, note second admin', 'an OR in the search adds no object');
SELECT is(texts('stranger', format('api.list_comment(null, %L)', jsonb_build_object('object', thing('second')))), 'none', 'an object one may not read: no row');
SELECT is(texts('admin', 'api.list_comment()'), 'note admin, note away, note owner, note private, note reader, note reply, note second, note second admin', 'an administrator lists them all');

SELECT is(counted('reader'), '0', '/comment/count: no object named');
SELECT is(counted('reader', jsonb_build_object('filter', jsonb_build_object('object', thing('second')))), '2', '/comment/count: an object one may read');
SELECT is(counted('stranger', jsonb_build_object('filter', jsonb_build_object('object', thing('second')))), '0', '/comment/count: one that one may not');
SELECT is(counted('reader', jsonb_build_object('filter', jsonb_build_object('object', jsonb_build_array(thing('second'), thing('private'), thing('away'))))), '2', '/comment/count: of several objects, those one may read');
SELECT ok(counted('admin')::int >= 8, '/comment/count: an administrator counts them all');
SELECT is(listed('reader', null), 'none', '/comment/list: no object named');
SELECT is(listed('stranger', jsonb_build_object('filter', jsonb_build_object('object', thing('second')))), 'none', '/comment/list: an object one may not read');
SELECT is(listed('reader', jsonb_build_object('filter', jsonb_build_object('object', thing('second')), 'orderby', '["text"]'::jsonb)), 'note second, note second admin', '/comment/list: one that one may');

-- The contacts of an author.

SELECT is(contacts('reader', note('note owner')), '- - - - - Comment test owner', 'the contacts of another author are not shown, the name is');
SELECT is(contacts('owner', note('note owner')), 'comment_test_owner comment_test_owner@example.com 15550000101 false false Comment test owner', 'one''s own are');
SELECT is(contacts('admin', note('note owner')), 'comment_test_owner comment_test_owner@example.com 15550000101 false false Comment test owner', 'to an administrator any');
SELECT is(listed('reader', jsonb_build_object('filter', jsonb_build_object('object', thing('first')), 'search', '[{"field": "text", "value": "note owner"}]'::jsonb), 'email'), '-', '/comment/list: not shown either');
SELECT is(texts('reader', format('api.comment(%L) c', thing('first')) || ' CROSS JOIN LATERAL (SELECT WHERE c.email IS NOT NULL) e'), 'note reader, note reply', 'the comments of an object: one''s own alone');
SELECT is(rest('reader', '/comment/set', jsonb_build_object('id', note('note reader'), 'text', 'note reader'))::jsonb->0->>'email', 'comment_test_reader@example.com', '/comment/set: one''s own are returned');

-- No search and no sort by them tells anything.

CREATE FUNCTION pg_temp.by(pField text, pCompare text, pValue text) RETURNS jsonb
AS $$ SELECT jsonb_build_object('filter', jsonb_build_object('object', comment_test.thing('first')), 'search', jsonb_build_array(jsonb_build_object('field', pField, 'compare', pCompare, 'value', pValue))) $$ LANGUAGE sql;

SELECT is(counted('reader', pg_temp.by('email', 'EQL', 'comment_test_owner@example.com')), '0', 'a search by the email of another author');
SELECT is(counted('reader', pg_temp.by('email', 'LKE', 'comment_test_o%')), '0', 'by a part of it');
SELECT is(counted('reader', pg_temp.by('email', 'GEQ', 'comment_test_owner@')), '2', 'a comparison with it: one''s own alone');
SELECT is(counted('reader', pg_temp.by('phone', 'EQL', '15550000101')), '0', 'by the phone');
SELECT is(counted('reader', pg_temp.by('username', 'EQL', 'comment_test_owner')), '0', 'by the username');
SELECT is(counted('reader', pg_temp.by('email_verified', 'EQL', 'false')), '2', 'by the email flag: one''s own alone');
SELECT is(counted('reader', pg_temp.by('phone_verified', 'EQL', 'false')), '2', 'by the phone flag: one''s own alone');
SELECT is(counted('owner', pg_temp.by('email', 'EQL', 'comment_test_owner@example.com')), '1', 'the author finds his own');
SELECT is(counted('admin', pg_temp.by('email', 'EQL', 'comment_test_owner@example.com')), '1', 'an administrator finds it');

-- "note admin" and "note owner" are other authors' rows of "first": to the
-- reader their email sorts equal, so the text decides; to an administrator not.
CREATE FUNCTION pg_temp.sorted(pPerson text, pField text) RETURNS text
AS $$ SELECT comment_test.listed(pPerson, jsonb_build_object('filter', jsonb_build_object('object', comment_test.thing('first')), 'search', '[{"field": "text", "valarr": ["note admin", "note owner"]}]'::jsonb, 'orderby', jsonb_build_array(pField, 'text'))) $$ LANGUAGE sql;

SELECT is(pg_temp.sorted('reader', f), 'note admin, note owner', 'a sort by the ' || f || ' of other authors') FROM unnest(ARRAY['email DESC', 'phone', 'username DESC']) f;
SELECT is(pg_temp.sorted('admin', f), 'note owner, note admin', 'an administrator sorts by the ' || f) FROM unnest(ARRAY['email DESC', 'phone', 'username DESC']) f;

-- Changing and deleting.

SELECT is(change('reader', note('note owner'), 'note changed'), 'ERR-400-001', 'a comment of another author is not changed');
SELECT is(drop('reader', note('note owner')), 'ERR-400-001', 'nor deleted');
SELECT is(change('reader', note('note reader'), 'note reader 2'), 'OK', 'one''s own is changed');
SELECT is(change('reader', gen_random_uuid(), 'note changed'), 'ERR-400-073', 'one that does not exist is not found');
SELECT is(drop('reader', gen_random_uuid()), 'ERR-400-073', 'nor on deletion');
SELECT is(rest('stranger', '/comment/set', jsonb_build_object('id', note('note owner'), 'text', 'note changed')), 'ERR-400-001', '/comment/set: no change');
SELECT is(rest('stranger', '/comment/delete', jsonb_build_object('id', note('note owner'))), 'ERR-400-001', '/comment/delete: no deletion');
SELECT is(change('admin', note('note reader 2'), 'note reader'), 'OK', 'an administrator changes any');
SELECT is((note_row('note reader')).owner, person('reader'), 'the author stays');

SELECT is(ask('reader', format('SELECT text FROM api.set_comment(%L, %L, %L, null, ''note reader'')', note('note reader'), note('note second'), thing('second'))), 'note reader', 'a change that names another parent and object');
SELECT is((note_row('note reader')).object, thing('first'), 'keeps the object');
SELECT is((note_row('note reader')).parent, null, 'and the parent');

-- The priority stays when it is not named.

SELECT is(ask('reader', format('SELECT priority FROM api.set_comment(null, null, %L, 7, ''note priority'')', thing('second'))), '7', 'a comment with a priority');
SELECT is(rest('reader', '/comment/set', jsonb_build_object('id', note('note priority'), 'text', 'note priority 2'))::jsonb->0->>'priority', '7', 'a change without one keeps it');
SELECT is(ask('reader', format('SELECT priority FROM api.set_comment(%L, pPriority => 0)', note('note priority 2'))), '0', 'and with one sets it');
SELECT is(ask('reader', format('SELECT priority FROM api.set_comment(null, null, %L, null, ''note zero'')', thing('second'))), '0', 'a new comment without one has 0');
SELECT is(drop('reader', note('note zero')), 'OK', 'one''s own comment is deleted');
SELECT is(drop('admin', note('note priority 2')), 'OK', 'an administrator deletes any');
SELECT is(note('note priority 2'), null, 'the comment is gone');

-- A read-only account reads, and writes nothing.

SELECT is(texts('frozen', format('api.get_comment(%L)', note('note owner'))), 'note owner', 'a read-only account reads a comment');
SELECT is(add('frozen', 'first', 'note frozen'), 'ERR-400-052', 'and leaves none');
SELECT is(rest('frozen', '/comment/set', jsonb_build_object('object', thing('first'), 'text', 'note frozen')), 'ERR-400-052', '/comment/set: none');
SELECT is(add('frozen_admin', 'first', 'note frozen'), 'ERR-400-052', 'nor does a read-only administrator');
SELECT is(note('note frozen'), null, 'nothing is written');

RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION kernel;
SELECT kernel.CreateComment(null, thing('first'), person('frozen'), 0, 'note frozen') IS NOT NULL AS made;
RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION daemon;

SELECT is(change('frozen', note('note frozen'), 'note changed'), 'ERR-400-052', 'it does not change its own');
SELECT is(drop('frozen', note('note frozen')), 'ERR-400-052', 'nor delete it');
SELECT is(change('frozen_admin', note('note frozen'), 'note changed'), 'ERR-400-052', 'a read-only administrator neither changes');
SELECT is(drop('frozen_admin', note('note frozen')), 'ERR-400-052', 'nor deletes');
SELECT is(drop('admin', note('note frozen')), 'OK', 'an administrator does');
SELECT is(add('apibot', 'first', 'note apibot'), 'OK', 'the bot writes, read-only as it is');
SELECT is(change('apibot', note('note apibot'), 'note apibot 2'), 'OK', 'changes');
SELECT is(drop('apibot', note('note apibot 2')), 'OK', 'and deletes');

-- The role apibot reads the comments through the functions, not the view. The
-- calls are made by that role; pgTAP belongs to daemon, so the answers are
-- compared after them.

SELECT thing('first') AS first, note('note owner') AS note \gset

RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION apibot;

SELECT call('reader', 'SELECT concat_ws('' '', session_user, current_user)') AS role,
       call('reader', 'SELECT count(*) FROM api.comment') AS view_reader,
       call('admin', 'SELECT count(*) FROM api.comment') AS view_admin,
       call('reader', 'SELECT count(id) FROM api.comment') AS view_column,
       called('reader', format('api.comment(%L)', :'first')) AS object_reader,
       called('stranger', format('api.comment(%L)', :'first')) AS object_stranger,
       called('reader', format('api.get_comment(%L)', :'note')) AS get_reader,
       called('stranger', format('api.get_comment(%L)', :'note')) AS get_stranger,
       called('reader', format('api.list_comment(null, %L)', jsonb_build_object('object', :'first'))) AS list_reader,
       called('stranger', format('api.list_comment(null, %L)', jsonb_build_object('object', :'first'))) AS list_stranger,
       call('reader', format('SELECT * FROM api.count_comment(null, %L)', jsonb_build_object('object', :'first'))) AS count_reader,
       call('stranger', format('SELECT * FROM api.count_comment(null, %L)', jsonb_build_object('object', :'first'))) AS count_stranger,
       call('reader', format('SELECT r::jsonb->>''text'' FROM rest.comment(''/comment/get'', %L) r', jsonb_build_object('id', :'note'))) AS rest_reader,
       call('reader', format('SELECT text FROM api.set_comment(null, null, %L, 0, ''note by role'')', :'first')) AS set_reader,
       call('reader', 'SELECT has_table_privilege(''administrator'', ''api.comment'', ''SELECT'')') AS administrator
\gset bot_

RESET SESSION AUTHORIZATION;
SET SESSION AUTHORIZATION daemon;

SELECT is(:'bot_role'::text, 'apibot apibot', 'the calls are made by the role apibot');
SELECT is(:'bot_view_reader'::text, 'permission denied for view comment', 'the view is closed to it');
SELECT is(:'bot_view_admin'::text, 'permission denied for view comment', 'in the session of an administrator too');
SELECT is(:'bot_view_column'::text, 'permission denied for view comment', 'one column of it as well');
SELECT is(:'bot_object_reader'::text, 'note admin, note owner, note reader, note reply', 'the comments of an object, to a reader of it');
SELECT is(:'bot_object_stranger'::text, 'none', 'and none to anyone else');
SELECT is(:'bot_get_reader'::text, 'note owner', 'one comment, to a reader of the object');
SELECT is(:'bot_get_stranger'::text, 'none', 'and none to anyone else');
SELECT is(:'bot_list_reader'::text, 'note admin, note owner, note reader, note reply', 'the list, to a reader of the object');
SELECT is(:'bot_list_stranger'::text, 'none', 'and none to anyone else');
SELECT is(:'bot_count_reader'::text, '4', 'the count, to a reader of the object');
SELECT is(:'bot_count_stranger'::text, '0', 'and nothing to anyone else');
SELECT is(:'bot_rest_reader'::text, 'note owner', '/comment/get');
SELECT is(:'bot_set_reader'::text, 'note by role', 'a new comment is returned');
SELECT is(drop('reader', note('note by role')), 'OK', 'and deleted by its author');
SELECT is(:'bot_administrator'::text, 'true', 'the role administrator reads the view');

-- An author who may no longer read the object.

SELECT is(add('reader', 'second', 'note left'), 'OK', 'a comment while the object may be read');
SELECT readers('second', ARRAY['owner']);
SELECT is(texts('reader', format('api.get_comment(%L)', note('note left'))), 'none', 'the right is gone: one''s own comment is not read');
SELECT is(texts('reader', format('api.comment(%L)', thing('second'))), 'none', 'nor with the object');
SELECT is(texts('reader', format('api.list_comment(null, %L)', jsonb_build_object('object', thing('second')))), 'none', 'nor in the list');
SELECT is(counted('reader', jsonb_build_object('filter', jsonb_build_object('object', thing('second')))), '0', 'nor counted');
SELECT is(change('reader', note('note left'), 'note changed'), 'ERR-400-001', 'nor changed');
SELECT is(drop('reader', note('note left')), 'ERR-400-001', 'nor deleted');
SELECT is(rest('reader', '/comment/delete', jsonb_build_object('id', note('note left'))), 'ERR-400-001', 'through REST neither');
SELECT is(texts('owner', format('api.get_comment(%L)', note('note left'))), 'note left', 'whoever may read the object reads it');
SELECT is(change('admin', note('note left'), 'note left 2'), 'OK', 'an administrator changes it');
SELECT is(drop('admin', note('note left 2')), 'OK', 'and deletes it');

-- Without a session.

SELECT is(ask(null, 'SELECT current_userid()'), null, 'no session, no user');
SELECT is(ask(null, format('SELECT api.delete_comment(%L)', note('note away'))), 'ERR-400-001', 'nothing is deleted');
SELECT is(ask(null, format('SELECT api.update_comment(%L, null, ''note changed'')', note('note away'))), 'ERR-400-001', 'nor changed');
SELECT is(ask(null, format('SELECT api.add_comment(null, %L, 0, ''note nobody'')', thing('first'))), 'ERR-400-001', 'nor added');
SELECT is(texts(null, format('api.list_comment(null, %L)', jsonb_build_object('object', thing('first')))), 'none', 'nor read');

SELECT * FROM finish();
ROLLBACK;
