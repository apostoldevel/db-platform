-- Run as kernel on an initialized database with the pgTAP extension.
BEGIN;
SELECT plan(18);

-- Detach incoming foreign keys for this transaction so truncation exercises
-- the file trigger without truncating tables that reference files.
SELECT format('ALTER TABLE %s DROP CONSTRAINT %I', conrelid::regclass, conname)
  FROM pg_constraint
 WHERE contype = 'f' AND confrelid = 'db.file'::regclass
   AND conrelid <> confrelid AND conparentid = 0
\gexec

SELECT lives_ok('TRUNCATE db.file', 'unsealed files can be truncated');
INSERT INTO db.file (id, parent, owner, type, level, path, name, data)
SELECT gen_random_uuid(), NULL, id, 'd', 0, '/', 'seal-test', NULL
FROM db.user LIMIT 1;
INSERT INTO db.file (root, parent, owner, type, level, path, name, data)
SELECT d.id, d.id, d.owner, '-', 1, '/seal-test/', n, 'original'::bytea
  FROM db.file d CROSS JOIN (VALUES ('first'), ('second')) names(n);

SELECT ok(NOT SealFile(gen_random_uuid()), 'unknown identifier returns false');
UPDATE db.file SET data = 'changed' WHERE name = 'first';
SELECT is((SELECT data FROM db.file WHERE name = 'first'), 'changed'::bytea, 'ordinary content is editable');
SELECT ok(SealFile(id), 'existing file is sealed') FROM db.file WHERE name = 'second';
SELECT ok(SealFile(id), 'sealing is idempotent') FROM db.file WHERE name = 'second';
SELECT lives_ok($q$UPDATE db.file SET url = '/file/alternate' WHERE name = 'second'$q$, 'URL can change');
SELECT is((SELECT url FROM db.file WHERE name = 'second'), '/file/alternate', 'new URL is stored');

SELECT throws_like(format('UPDATE db.file SET %s WHERE name = %L', assignment, 'second'),
                   'ERR-400-094:%', assignment)
  FROM (VALUES ('data = NULL'), ('name = ''renamed'''), ('path = ''/other/'''),
               ('sealed = false'), ('mask = B''000000000'''),
               ('url = NULL, size = 99')) changes(assignment);

SELECT throws_like($q$SELECT DeleteFile(id) FROM db.file WHERE name = 'second'$q$,
                   'ERR-400-094:%', 'sealed file deletion');
SELECT throws_like($q$SELECT DeleteFiles(id) FROM db.file WHERE name = 'seal-test'$q$,
                   'ERR-400-094:%', 'recursive deletion');
SELECT is((SELECT count(*) FROM db.file), 3::bigint, 'the entire directory survives');
SELECT throws_like('TRUNCATE db.file', 'ERR-400-094:%', 'table truncation');
SELECT ok(DeleteFile(id), 'ordinary file deletion') FROM db.file WHERE name = 'first';
SELECT * FROM finish();
ROLLBACK;
