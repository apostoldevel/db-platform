-- Run as kernel on an initialized database with pgTAP.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL search_path = kernel, public, pg_temp;
SELECT plan(6);

SELECT gen_random_uuid()::text AS prefix, id AS owner FROM db.user LIMIT 1 \gset
INSERT INTO db.file (owner, type, level, path, name)
VALUES (:'owner', '-', 0, '/', :'prefix' || '.txt')
RETURNING id AS root_file \gset
INSERT INTO db.file (owner, type, level, path, name)
VALUES (:'owner', 'd', 0, '/', :'prefix')
RETURNING id AS folder \gset
INSERT INTO db.file (root, parent, owner, type, level, path, name)
VALUES (:'folder', :'folder', :'owner', '-', 1, '/' || :'prefix' || '/', 'child.txt')
RETURNING id AS child \gset

SELECT is(FindFile('/' || :'prefix' || '.txt'), :'root_file'::uuid, 'root file');
SELECT is(FindFile('/' || :'prefix' || '/child.txt'), :'child'::uuid, 'nested file');
SELECT is(FindFile('/missing-' || :'prefix' || '/' || :'prefix' || '.txt'),
          NULL::uuid, 'missing first directory stops lookup');
SELECT is(FindFile('/' || :'prefix' || '/missing/' || :'prefix' || '.txt'),
          NULL::uuid, 'missing intermediate directory stops lookup');

INSERT INTO db.api_log (path, runtime) VALUES ('/example', interval '65 seconds')
RETURNING id AS log_id \gset
SELECT is((SELECT runtime FROM apiLog WHERE id = :log_id), 65::numeric, 'total seconds');
UPDATE db.api_log SET runtime = interval '1 hour 2.1236 seconds' WHERE id = :log_id;
SELECT is((SELECT runtime FROM apiLog WHERE id = :log_id), 3602.124::numeric,
          'total seconds rounded to milliseconds');

SELECT * FROM finish();
ROLLBACK;
