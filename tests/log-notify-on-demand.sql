-- Run as a superuser on a disposable initialized database with no log listeners.
-- dblink uses local peer authentication to open separate writer and receiver
-- connections. The observer connection runs with session authorization daemon.
\set ON_ERROR_STOP on
CREATE EXTENSION IF NOT EXISTS dblink;
SELECT dblink_connect('log_writer', 'dbname=' || current_database());
SELECT dblink_connect('log_receiver', 'dbname=' || current_database());
SELECT dblink_connect('log_observer', 'dbname=' || current_database());
SELECT dblink_exec('log_writer', 'SET SESSION AUTHORIZATION kernel');
SELECT dblink_exec('log_observer', 'SET SESSION AUTHORIZATION daemon');
SELECT dblink_exec('log_receiver', 'LISTEN log');

CREATE FUNCTION pg_temp.check_log(pUsername text, pExpected boolean)
RETURNS jsonb AS $$
DECLARE
  nId bigint;
  nCount integer;
  vPayload jsonb;
BEGIN
  SELECT id INTO nId FROM dblink('log_writer', format(
    'INSERT INTO db.log (username, code, event, text) VALUES (%L, 9100, ''test'', ''log subscription probe'') RETURNING id',
    pUsername)) AS x(id bigint);
  PERFORM * FROM dblink('log_receiver', 'SELECT 1') AS x(n integer);
  SELECT count(*), (array_agg(extra::jsonb))[1] INTO nCount, vPayload
    FROM dblink_get_notify('log_receiver') WHERE notify_name = 'log' AND (extra::jsonb->>'id')::bigint = nId;
  IF nCount <> (CASE WHEN pExpected THEN 1 ELSE 0 END) THEN
    RAISE EXCEPTION 'log notification for %: expected %, got %', pUsername, pExpected, nCount;
  END IF;
  RETURN coalesce(vPayload, jsonb_build_object('id', nId, 'username', pUsername, 'code', 9100, 'type', 'M'));
END;
$$ LANGUAGE plpgsql;

CREATE FUNCTION pg_temp.check_observer(pSession text, pData jsonb, pExpected boolean)
RETURNS void AS $$
DECLARE
  nCount integer;
  nErrors integer;
BEGIN
  SELECT count(*) FILTER (WHERE data->>'id' = pData->>'id'),
         count(*) FILTER (WHERE data->'error' IS NOT NULL)
    INTO nCount, nErrors FROM dblink('log_observer', format(
    'SELECT * FROM daemon.observer(''log'', %L, ''main'', %L::jsonb, ''log probe'', ''127.0.0.1'')',
    pSession, pData)) AS x(data json);
  IF nErrors <> 0 THEN
    RAISE EXCEPTION 'observer returned an error';
  END IF;
  IF nCount <> (CASE WHEN pExpected THEN 1 ELSE 0 END) THEN
    RAISE EXCEPTION 'observer expected %, got % for log row %', pExpected, nCount, pData->>'id';
  END IF;
END;
$$ LANGUAGE plpgsql;

SELECT pg_temp.check_log('log_probe_other', false);

SET SESSION AUTHORIZATION kernel;
SELECT CreateUser('log_probe_user_' || gen_random_uuid(), gen_random_uuid()::text, 'Log probe user', null, null, null, false, true) AS user_id,
       CreateUser('log_probe_admin_' || gen_random_uuid(), gen_random_uuid()::text, 'Log probe admin', null, null, null, false, true) AS admin_id \gset
SELECT AddMemberToGroup(:'user_id'::uuid, GetGroup('user')),
       AddMemberToGroup(:'admin_id'::uuid, GetGroup('administrator'));
SELECT GetSession(:'user_id'::uuid, CreateSystemOAuth2(), 'log probe', '127.0.0.1', true, false) AS user_session,
       GetSession(:'admin_id'::uuid, CreateSystemOAuth2(), 'log probe', '127.0.0.1', true, false) AS admin_session,
       (SELECT username FROM db.user WHERE id = :'user_id'::uuid) AS user_name,
       (SELECT username FROM db.user WHERE id = :'admin_id'::uuid) AS admin_name \gset
SELECT CreateListener('log', :'user_session', 'main', '{}', '{"type":"notify"}');
UPDATE db.listener SET renewed = NULL WHERE session = :'user_session';
RESET SESSION AUTHORIZATION;
SELECT pg_temp.check_log(:'user_name', true) AS own \gset
SELECT pg_temp.check_observer(:'user_session', :'own', true);
SELECT pg_temp.check_log('log_probe_other', false) AS other \gset
SELECT pg_temp.check_observer(:'user_session', :'other', false);

SET SESSION AUTHORIZATION kernel;
SELECT CreateListener('log', :'admin_session', 'main', '{}', '{"type":"notify"}');
RESET SESSION AUTHORIZATION;
SELECT pg_temp.check_log('log_probe_other', true) AS other \gset
SELECT pg_temp.check_observer(:'admin_session', :'other', true);
SELECT pg_temp.check_observer(:'user_session', :'other', false);

SET SESSION AUTHORIZATION kernel;
UPDATE db.listener SET renewed = clock_timestamp() - interval '3 minutes 1 second' WHERE session = :'admin_session';
RESET SESSION AUTHORIZATION;
SELECT pg_temp.check_log('log_probe_other', false) AS other \gset
SELECT pg_temp.check_observer(:'admin_session', :'other', false);
SELECT pg_temp.check_log(:'admin_name', true) AS own \gset
SELECT pg_temp.check_observer(:'admin_session', :'own', true);

SET SESSION AUTHORIZATION kernel;
SELECT CreateListener('log', :'admin_session', 'main', '{}', '{"type":"notify"}');
RESET SESSION AUTHORIZATION;
SELECT pg_temp.check_log('log_probe_other', true) AS other \gset
SELECT pg_temp.check_observer(:'admin_session', :'other', true);
SET SESSION AUTHORIZATION kernel;
UPDATE db.listener SET renewed = clock_timestamp() - interval '4 minutes' WHERE session = :'admin_session';
SELECT EditListener('log', :'admin_session', 'main', '{"codes":[1]}', '{"type":"notify"}');
RESET SESSION AUTHORIZATION;
SELECT pg_temp.check_log('log_probe_other', true) AS other \gset
SELECT pg_temp.check_observer(:'admin_session', :'other', false);
SET SESSION AUTHORIZATION kernel;
SELECT EditListener('log', :'admin_session', 'main', '{}', '{"type":"notify"}');
SELECT DeleteMemberFromGroup(GetGroup('administrator'), :'admin_id'::uuid);
RESET SESSION AUTHORIZATION;
SELECT pg_temp.check_log('log_probe_other', false) AS other \gset
SELECT pg_temp.check_observer(:'admin_session', :'other', false);

SET SESSION AUTHORIZATION kernel;
SELECT DeleteListener('log', :'user_session', 'main');
DELETE FROM db.session WHERE code = :'admin_session';
RESET SESSION AUTHORIZATION;
SELECT pg_temp.check_log(:'user_name', false);
SELECT pg_temp.check_log(:'admin_name', false);
SELECT dblink_disconnect('log_writer'), dblink_disconnect('log_receiver'), dblink_disconnect('log_observer');
