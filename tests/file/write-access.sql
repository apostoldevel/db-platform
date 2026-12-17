-- Run as a superuser on a disposable, initialized database with the pgTAP
-- extension. Everything is rolled back.
--
-- Who may place a file in a directory, and who may change or delete a file
-- through an object it is attached to. The calls are made under the session
-- role daemon: the kernel role passes every file check.
\set ON_ERROR_STOP on
BEGIN;

SET SESSION AUTHORIZATION kernel;

CREATE SCHEMA file_test;

CREATE TABLE file_test.person (code text PRIMARY KEY, id uuid, session text);
CREATE TABLE file_test.thing (code text PRIMARY KEY, id uuid);

INSERT INTO file_test.person (code, id)
SELECT code, CreateUser('file_test_' || code, gen_random_uuid()::text, 'File test ' || code, null, null, null, false, true)
  FROM unnest(ARRAY['owner', 'other', 'colleague', 'admin']) code;

SELECT AddMemberToGroup(id, GetGroup('administrator')) FROM file_test.person WHERE code = 'admin';

UPDATE file_test.person SET session = GetSession(id, CreateSystemOAuth2(), 'file test', '127.0.0.1', true, false);

-- Run a statement as a person: "OK", or the code of the refusal.
CREATE FUNCTION file_test.run(pPerson text, pQuery text) RETURNS text
AS $$
BEGIN
  PERFORM SessionIn((SELECT session FROM file_test.person WHERE code = pPerson), 'file test', '127.0.0.1');
  EXECUTE pQuery;
  RETURN 'OK';
EXCEPTION WHEN others THEN
  RETURN coalesce(substring(SQLERRM FROM '^ERR-[0-9]+-[0-9]+'), SQLERRM);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

-- /file/set
CREATE FUNCTION file_test.put(pPerson text, pPath text, pName text, pData text DEFAULT 'new', pId uuid DEFAULT null, pMask int DEFAULT null, pType text DEFAULT '-') RETURNS text
AS $$
  SELECT file_test.run(pPerson, format('SELECT api.set_file(%L, %L, %L, null, null, null, null, %L, %L, null, null, encode(%L, ''base64''))',
                                       pId, pType, pMask, pName, pPath, pData));
$$ LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

-- /object/file/set
CREATE FUNCTION file_test.attach(pPerson text, pThing text, pFile uuid, pName text, pPath text, pData text DEFAULT null, pSize int DEFAULT null) RETURNS text
AS $$
  SELECT file_test.run(pPerson, format('SELECT api.set_object_file(%L, %L, %L, %L, %L, null, encode(%L, ''base64''))',
                                       (SELECT id FROM file_test.thing WHERE code = pThing), pFile, pName, pPath, pSize, pData));
$$ LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

CREATE FUNCTION file_test.file(pFile text) RETURNS uuid
AS $$ SELECT FindFile(pFile) $$ LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

CREATE FUNCTION file_test.body(pFile text) RETURNS text
AS $$ SELECT convert_from(data, 'UTF8') FROM db.file WHERE id = FindFile(pFile) $$ LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

CREATE FUNCTION file_test.attached(pThing text, pFile uuid) RETURNS boolean
AS $$ SELECT EXISTS (SELECT FROM db.object_file o INNER JOIN file_test.thing t ON t.id = o.object WHERE t.code = pThing AND o.file = pFile) $$
LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

CREATE FUNCTION file_test.folder(pThing text) RETURNS text
AS $$ SELECT concat('/', GetClassCode(GetObjectClass(id)), '/', id, '/') FROM file_test.thing WHERE code = pThing $$
LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

CREATE FUNCTION file_test.root(pFile text) RETURNS text
AS $$ SELECT r.name FROM db.file f INNER JOIN db.file r ON r.id = f.root WHERE f.id = FindFile(pFile) $$
LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

CREATE FUNCTION file_test.hand_over(pThing text, pPerson text) RETURNS void
AS $$
  SELECT SessionIn(session, 'file test', '127.0.0.1') FROM file_test.person WHERE code = 'admin';
  UPDATE db.object SET owner = (SELECT id FROM file_test.person WHERE code = pPerson) WHERE id = (SELECT id FROM file_test.thing WHERE code = pThing);
$$ LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

-- The two halves of the folder of a thing.
CREATE FUNCTION file_test.class_dir(pThing text) RETURNS text
AS $$ SELECT concat('/', GetClassCode(GetObjectClass(id)), '/') FROM file_test.thing WHERE code = pThing $$
LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

CREATE FUNCTION file_test.thing_id(pThing text) RETURNS text
AS $$ SELECT id::text FROM file_test.thing WHERE code = pThing $$
LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

-- Give a directory to a person, as if that person had been the first to make it.
CREATE FUNCTION file_test.own(pFile text, pPerson text) RETURNS void
AS $$ UPDATE db.file SET owner = (SELECT id FROM file_test.person WHERE code = pPerson) WHERE id = FindFile(pFile) $$
LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

-- Give the only right to an object to a person.
CREATE FUNCTION file_test.grant_only(pThing text, pPerson text) RETURNS void
AS $$
  DELETE FROM db.aou WHERE object = (SELECT id FROM file_test.thing WHERE code = pThing);
  INSERT INTO db.aou (object, userid, deny, allow)
  SELECT t.id, p.id, B'000', B'111' FROM file_test.thing t, file_test.person p WHERE t.code = pThing AND p.code = pPerson;
$$ LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

-- Put a top-level directory out of the way, as if it had never been made.
CREATE FUNCTION file_test.aside(pDir text, pTo text) RETURNS void
AS $$
  UPDATE db.file SET path = pTo || path WHERE path LIKE pDir || '%';
  UPDATE db.file SET name = pTo WHERE parent IS NULL AND name = trim(BOTH '/' FROM pDir);
$$ LANGUAGE sql SECURITY DEFINER SET search_path = kernel, public, pg_temp;

-- Four bare objects: one of "other", which "colleague" may write too, two of
-- "owner", the second of which never gets a folder, and one that "other" makes
-- and hands over to "owner".
SELECT SessionIn(session, 'file test', '127.0.0.1') FROM file_test.person WHERE code = 'admin';

WITH t AS (
  SELECT t.id FROM db.type t INNER JOIN db.class_tree c ON c.id = t.class WHERE NOT c.abstract ORDER BY c.level DESC, t.id LIMIT 1
), o AS (
  INSERT INTO db.object (id, type) SELECT gen_random_uuid(), t.id FROM t, generate_series(1, 4) RETURNING id
)
INSERT INTO file_test.thing SELECT (ARRAY['others', 'owners', 'bare', 'handed'])[row_number() OVER ()], id FROM o;

SELECT file_test.hand_over('others', 'other'), file_test.hand_over('owners', 'owner'), file_test.hand_over('bare', 'owner'), file_test.hand_over('handed', 'other');

DELETE FROM db.aou WHERE object IN (SELECT id FROM file_test.thing);
SELECT chmodo(t.id, B'000111', p.id)
  FROM file_test.thing t INNER JOIN file_test.person p
    ON (t.code, p.code) IN (('others', 'other'), ('others', 'colleague'), ('others', 'admin'), ('owners', 'owner'), ('bare', 'owner'), ('handed', 'other'), ('handed', 'admin'));

GRANT USAGE ON SCHEMA file_test TO daemon;
GRANT SELECT ON ALL TABLES IN SCHEMA file_test TO daemon;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA file_test TO daemon;

RESET SESSION AUTHORIZATION;
SELECT format('GRANT TEMPORARY ON DATABASE %I TO daemon', current_database()) \gexec
SELECT format('SET LOCAL search_path = file_test, %I, pg_temp', n.nspname)
  FROM pg_extension e INNER JOIN pg_namespace n ON n.oid = e.extnamespace WHERE e.extname = 'pgtap' \gexec
SET SESSION AUTHORIZATION daemon;

SELECT * FROM no_plan();

-- A new file in a directory.

SELECT is(put('owner', '/file-test/private/', 'own.txt', 'original'), 'OK', 'a new tree is open');
SELECT is(put('owner', '/file-test/private/', 'shared.txt', 'original', null, B'111110100'::int), 'OK', 'the owner of a directory writes there');
SELECT is(put('other', '/file-test/', 'new.txt'), 'OK', 'a top-level directory is open');
SELECT is(put('other', '/file-test/mine/', 'new.txt'), 'OK', 'for a new directory in it too');
SELECT is(put('owner', '/file-test/mine/', 'new2.txt'), 'ERR-400-001', 'which then belongs to who made it');
SELECT is(put('other', '/file-test/private/', 'new.txt'), 'ERR-400-001', 'no new file in a directory of another user');
SELECT is(put('other', '/file-test/private/deep/er/', 'new.txt'), 'ERR-400-001', 'nor in a new directory below it');
SELECT is(file_test.file('/file-test/private/deep'), null, 'and no directory is left behind');
SELECT is(put('other', 'file-test/private', 'new.txt'), 'ERR-400-001', 'the spelling of the path does not matter');
SELECT is(put('admin', '/file-test/private/', 'admin.txt'), 'OK', 'an administrator writes anywhere');

-- A move, and a write in place.

SELECT is(put('other', '/file-test-mine/dir/', 'mine.txt'), 'OK', 'a directory of one''s own');
SELECT is(put('other', '/file-test/private/', 'mine.txt', 'new', file_test.file('/file-test-mine/dir/mine.txt')), 'ERR-400-001', 'no move into a directory of another user');
SELECT is(put('other', null, 'mine.txt', 'again', file_test.file('/file-test-mine/dir/mine.txt')), 'OK', 'a write by id stays in place');
SELECT is(file_test.body('/file-test-mine/dir/mine.txt'), 'again', 'with the new content');
SELECT is(put('other', '/file-test/', 'moved.txt', 'new', file_test.file('/file-test-mine/dir/mine.txt')), 'OK', 'a move to an open directory');
SELECT is(put('other', null, 'moved.txt', 'third', file_test.file('/file-test/moved.txt')), 'OK', 'a moved file is written by id');
SELECT is(file_test.body('/file-test/moved.txt'), 'third', 'and stays where it was moved to');

-- The "public" root.

SELECT is(put('admin', '/public/file-test/', 'public.txt', 'original'), 'OK', 'an administrator publishes');
SELECT is(put('other', '/public/file-test/', 'new.txt'), 'ERR-400-001', 'a user does not');
SELECT is(put('other', 'public/file-test', 'new.txt'), 'ERR-400-001', 'whatever the spelling of the path');
SELECT is(attach('other', 'others', null, 'new.txt', '/public/file-test/', 'new'), 'ERR-400-001', 'nor through an object');
SELECT is(attach('admin', 'others', null, 'root.txt', '/public/file-test/', 'new'), 'OK', 'an administrator does, through an object');
SELECT is(file_test.root('/public/file-test/root.txt'), 'public', 'the root is that of the directory');

-- The folder of an object goes by the right to the object alone. First, while
-- the directory of the class does not exist.

SELECT aside(class_dir('others'), 'file-test-before');
SELECT is(put('other', folder('bare'), 'photo.png'), 'ERR-400-001', 'no class directory: no file in the folder of an object of another user');
SELECT is(put('other', folder('bare') || 'sub/', 'photo.png'), 'ERR-400-001', 'nor below it');
SELECT is(put('other', class_dir('bare'), thing_id('bare'), null, null, null, 'd'), 'ERR-400-001', 'nor the folder itself');
SELECT is(attach('other', 'others', null, 'photo.png', folder('bare'), 'new'), 'ERR-400-001', 'nor through an object of one''s own');
SELECT is(put('other', '/file-test-tree/' || thing_id('bare') || '/', 'photo.png'), 'OK', 'a directory named as an object, in another tree');
SELECT is(put('other', null, trim(BOTH '/' FROM class_dir('bare')), null, file_test.file('/file-test-tree')), 'ERR-400-001', 'the tree does not become the directory of the class');
SELECT is(put('other', '//', trim(BOTH '/' FROM class_dir('bare')), null, file_test.file('/file-test-tree')), 'ERR-400-001', 'whatever the spelling of the path');
SELECT is(file_test.file(class_dir('bare')), null, 'and no directory is left behind');

SELECT is(put('colleague', folder('others'), 'plain.txt'), 'OK', 'no class directory: a file goes to the folder of an object one may write');
SELECT aside(class_dir('others'), 'file-test-colleague');
SELECT is(attach('other', 'others', null, 'first.png', '~/', 'one'), 'OK', 'and an attachment to the folder of its object');

-- The directory of the class was made by "other".

SELECT is(put('other', folder('bare'), 'photo.png'), 'ERR-400-001', 'own class directory: no file in the folder of an object of another user');
SELECT is(put('other', class_dir('bare'), thing_id('bare'), null, null, null, 'd'), 'ERR-400-001', 'nor the folder itself');
SELECT is(attach('owner', 'owners', null, 'first.png', '~/', 'one'), 'OK', 'the owner of an object makes its folder');
SELECT is(put('other', null, 'file-test-moved', null, file_test.file(class_dir('owners'))), 'ERR-400-001', 'the directory of the class is not renamed over the folders in it');
SELECT ok(file_test.file(folder('owners') || 'first.png') IS NOT NULL, 'they stay where they were');

-- It belongs to neither user.

SELECT own(class_dir('others'), 'admin');
SELECT is(put('other', folder('bare'), 'photo.png'), 'ERR-400-001', 'class directory of another user: no file in the folder');
SELECT is(put('other', class_dir('bare'), thing_id('bare'), null, null, null, 'd'), 'ERR-400-001', 'no directory named as the object');
SELECT is(put('other', class_dir('bare'), thing_id('bare')), 'ERR-400-001', 'no file named so');
SELECT is(attach('other', 'others', null, thing_id('bare'), class_dir('bare'), 'new'), 'ERR-400-001', 'nor an attachment');
SELECT is(put('other', class_dir('bare'), 'mine', null, null, null, 'd'), 'OK', 'a directory with a name of its own');
SELECT is(put('other', null, thing_id('bare'), null, file_test.file(class_dir('bare') || 'mine')), 'ERR-400-001', 'is not renamed to the object');
SELECT is(put('other', '//', thing_id('bare'), null, file_test.file(class_dir('bare') || 'mine')), 'ERR-400-001', 'whatever the spelling of the path');
SELECT is(put('other', class_dir('bare'), thing_id('bare'), null, file_test.file('/file-test-tree/' || thing_id('bare'))), 'ERR-400-001', 'nor is one moved there');
SELECT is(attach('other', 'others', null, 'mine.txt', class_dir('others'), 'new'), 'OK', 'an attachment with a name of its own');
SELECT is(attach('other', 'others', file_test.file(class_dir('others') || 'mine.txt'), thing_id('bare'), null), 'ERR-400-001', 'is not renamed to the object');
SELECT is(attach('other', 'others', file_test.file(class_dir('others') || 'mine.txt'), 'renamed.txt', null), 'OK', 'and takes another name');
SELECT is(file_test.file(folder('bare')), null, 'the object has no folder');
SELECT is(put('owner', class_dir('bare'), thing_id('bare'), null, null, null, 'd'), 'OK', 'its owner makes it');

-- The folder belongs to a user who has no right to the object, as after the
-- object was handed over.

SELECT is(put('owner', folder('owners') || 'sub/', 'deep.txt'), 'OK', 'a directory in the folder');
SELECT own(folder('owners'), 'other'), own(folder('owners') || 'sub', 'other');
SELECT is(put('other', folder('owners'), 'new.txt'), 'ERR-400-001', 'the owner of the folder alone puts no file in it');
SELECT is(put('other', folder('owners') || 'sub/', 'new.txt'), 'ERR-400-001', 'nor below it');
SELECT is(put('other', null, 'file-test-taken', null, file_test.file(folder('owners'))), 'ERR-400-001', 'nor renames it');
SELECT is(put('other', '/file-test/', 'taken', null, file_test.file(folder('owners'))), 'ERR-400-001', 'nor moves it');
SELECT own(folder('bare'), 'other');
SELECT is(put('other', null, 'file-test-taken', null, file_test.file(folder('bare'))), 'ERR-400-001', 'an empty one neither');
SELECT is(put('other', '/file-test/', 'taken', null, file_test.file(folder('owners') || 'sub')), 'ERR-400-001', 'nor takes a directory out of it');
SELECT is(put('owner', folder('owners'), 'new.txt'), 'OK', 'whoever may write the object puts a file there');
SELECT is(put('owner', folder('owners') || 'sub/', 'new.txt'), 'OK', 'and below');
SELECT is(attach('owner', 'owners', null, 'photo.png', '~/', 'one'), 'OK', 'and attaches one');
SELECT is(attach('owner', 'owners', file_test.file(folder('owners') || 'photo.png'), 'picture.png', null), 'OK', 'and renames it');
SELECT is(put('admin', folder('owners'), 'admin.txt'), 'OK', 'an administrator passes');

-- A new attachment.

SELECT is(put('admin', regexp_replace(file_test.folder('others'), '[^/]+/$', ''), 'class.txt'), 'OK', 'the directory of the class belongs to neither user');
SELECT is(attach('other', 'others', null, 'photo.png', '~/', 'one'), 'OK', 'a file in the folder of the object');
SELECT is(attach('other', 'others', null, 'photo.png', file_test.folder('others') || 'sub/', 'one'), 'OK', 'a file below the folder of the object');
SELECT is(attach('other', 'others', null, 'other.png', '/file-test-avatar', 'one'), 'OK', 'a file in a new top-level directory');
SELECT is(attach('owner', 'owners', null, 'owner.png', '/file-test-avatar', 'one'), 'OK', 'and of another user in the same one');
SELECT is(attach('other', 'others', null, 'new.txt', '/file-test/private/', 'new'), 'ERR-400-001', 'no file in a directory of another user');
SELECT is(attach('other', 'others', null, 'new.txt', file_test.folder('owners'), 'new'), 'ERR-400-001', 'nor in the folder of an object of another user');
SELECT is(put('colleague', file_test.folder('others'), 'plain.txt'), 'OK', 'a plain file goes to the folder of an object one may write');
SELECT is(put('other', file_test.folder('owners'), 'plain.txt'), 'ERR-400-001', 'and not to the folder of one that may not');

-- The attachments of the object itself.

SELECT is(attach('other', 'others', null, 'photo.png', '~/', 'two'), 'OK', 'the owner of the object replaces its file');
SELECT is(attach('colleague', 'others', null, 'photo.png', '~/', 'three'), 'OK', 'so does whoever may write the object');
SELECT is(file_test.body(file_test.folder('others') || 'photo.png'), 'three', 'the content is replaced');
SELECT is(attach('colleague', 'others', null, 'photo.png', file_test.folder('others') || 'sub/', null, -1), 'OK', 'and removes a file');
SELECT is(file_test.file(file_test.folder('others') || 'sub/photo.png'), null, 'the file goes with the attachment');
SELECT is(attach('colleague', 'others', null, 'other.png', '/file-test-avatar/', 'two'), 'OK', 'a file of the object''s owner outside the folder is the object''s own');

-- A file of another user: read it and attach it, no more.

SELECT is(attach('other', 'others', file_test.file('/file-test/private/own.txt'), null, null), 'ERR-400-001', 'a file that may not be read is not attached');
SELECT is(attach('other', 'others', file_test.file('/file-test/private/shared.txt'), null, null), 'OK', 'a readable file is attached');
SELECT is(attach('other', 'others', file_test.file('/file-test/private/shared.txt'), 'shared.txt', null), 'OK', 'attaching it again changes nothing');
SELECT is(attach('other', 'others', file_test.file('/file-test/private/shared.txt'), 'shared.txt', null, 'changed'), 'ERR-400-001', 'its content is not replaced');
SELECT is(attach('other', 'others', file_test.file('/file-test/private/shared.txt'), 'renamed.txt', null), 'ERR-400-001', 'nor its name');
SELECT is(file_test.body('/file-test/private/shared.txt'), 'original', 'the file is as it was');
SELECT is(attach('other', 'others', file_test.file('/file-test/private/shared.txt'), null, null, null, -1), 'OK', 'it is detached');
SELECT ok(NOT attached('others', file_test.file('/file-test/private/shared.txt')), 'the attachment is gone');
SELECT is(file_test.body('/file-test/private/shared.txt'), 'original', 'the file stays');

SELECT is(attach('other', 'others', file_test.file('/public/file-test/public.txt'), null, null), 'OK', 'a published file is attached');
SELECT is(run('other', format('SELECT api.delete_object_file(%L, %L, null)', (SELECT id FROM file_test.thing WHERE code = 'others'), file_test.file('/public/file-test/public.txt'))),
          'OK', 'and detached');
SELECT ok(NOT attached('others', file_test.file('/public/file-test/public.txt')), 'the attachment is gone');
SELECT is(file_test.body('/public/file-test/public.txt'), 'original', 'the published file stays');

-- The files a user left in the folder of an object that is another user's now:
-- still the owner of the files, with the write bit on them, but without the
-- right to the object.

SELECT is(attach('other', 'handed', null, 'a.txt', '~/', 'one'), 'OK', 'a file is attached to an object');
SELECT is(put('other', folder('handed'), 'free.txt', 'one'), 'OK', 'and another lies in its folder unattached');
SELECT is(put('other', folder('handed') || 'sub/', 'deep.txt', 'one'), 'OK', 'and one more below it');
SELECT is(put('other', folder('handed'), 'a.txt', 'two'), 'OK', 'as long as the object may be written, so may the files');
SELECT hand_over('handed', 'owner'), grant_only('handed', 'owner');

SELECT is(put('other', folder('handed'), 'a.txt', 'changed'), 'ERR-400-001', 'the object is handed over: its attachment is not replaced by path');
SELECT is(put('other', null, 'a.txt', 'changed', file_test.file(folder('handed') || 'a.txt')), 'ERR-400-001', 'nor by id');
SELECT is(put('other', folder('handed'), 'free.txt', 'changed'), 'ERR-400-001', 'nor is the unattached file');
SELECT is(put('other', folder('handed') || 'sub/', 'deep.txt', 'changed'), 'ERR-400-001', 'nor the one below');
SELECT is(attach('other', 'others', file_test.file(folder('handed') || 'a.txt'), null, null), 'OK', 'the file is attached to another object');
SELECT is(attach('other', 'others', file_test.file(folder('handed') || 'a.txt'), 'a.txt', null, 'changed'), 'ERR-400-001', 'and not replaced through it');
SELECT is(file_test.body(folder('handed') || 'a.txt'), 'two', 'the content stays');
SELECT is(attach('other', 'others', file_test.file(folder('handed') || 'free.txt'), null, null), 'OK', 'the unattached file too');
SELECT is(attach('other', 'others', file_test.file(folder('handed') || 'free.txt'), null, null, null, -1), 'OK', 'and detached');
SELECT is(file_test.body(folder('handed') || 'free.txt'), 'one', 'it is not deleted with the attachment');
SELECT is(run('other', format('SELECT api.delete_file(%L)', file_test.file(folder('handed') || 'a.txt'))), 'ERR-400-001', 'the attachment is not deleted');
SELECT is(run('other', format('SELECT api.delete_file(%L)', file_test.file(folder('handed') || 'free.txt'))), 'ERR-400-001', 'nor the unattached file');
SELECT is(run('other', format('SELECT api.delete_file(%L)', file_test.file(folder('handed') || 'sub/deep.txt'))), 'ERR-400-001', 'nor the one below');
SELECT ok(file_test.file(folder('handed') || 'free.txt') IS NOT NULL AND file_test.file(folder('handed') || 'sub/deep.txt') IS NOT NULL, 'both stay');

SELECT is(attach('other', 'others', file_test.file(folder('handed') || 'a.txt'), null, null, null, -1), 'OK', 'the other object lets the file go');
SELECT is(attach('owner', 'handed', null, 'a.txt', '~/', 'three'), 'OK', 'the new owner of the object replaces the attachment');
SELECT is(file_test.body(folder('handed') || 'a.txt'), 'three', 'with the new content');
SELECT is(attach('owner', 'handed', null, 'a.txt', '~/', null, -1), 'OK', 'and removes it');
SELECT is(file_test.file(folder('handed') || 'a.txt'), null, 'the file goes with the attachment');

-- An object that changed its owner keeps its files usable.

SELECT hand_over('others', 'colleague');
SELECT is(attach('colleague', 'others', null, 'photo.png', '~/', 'four'), 'OK', 'the new owner replaces a file in the folder of the object');
SELECT is(attach('colleague', 'others', null, 'photo.png', '~/', null, -1), 'OK', 'and removes it');
SELECT is(file_test.file(file_test.folder('others') || 'photo.png'), null, 'the file goes with the attachment');

-- The owner may update and delete an ordinary file in the object's folder.
SELECT is(put('owner', folder('owners'), 'ordinary.txt', 'one'), 'OK', 'the object owner creates a file');
SELECT is(put('owner', folder('owners'), 'ordinary.txt', 'two'), 'OK', 'the object owner updates the file');
SELECT is(file_test.body(folder('owners') || 'ordinary.txt'), 'two', 'the file contains the new content');
SELECT is(run('owner', format('SELECT api.delete_file(%L)', file_test.file(folder('owners') || 'ordinary.txt'))),
          'OK', 'the object owner deletes the file');
SELECT is(file_test.file(folder('owners') || 'ordinary.txt'), null, 'the file is deleted');

SELECT * FROM finish();
ROLLBACK;
