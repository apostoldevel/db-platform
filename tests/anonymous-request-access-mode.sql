-- Run as kernel on a disposable initialized database; the script switches to
-- the daemon role for the probe (\connect), so daemon must be able to connect.
--
-- An anonymous request (daemon.unauthorized_fetch) runs with the access checks
-- on, whatever the previous request served by the same pool connection left
-- there (an administrator's session turns them off for that session). Its
-- answer equals the answer on a connection that carries nobody, and the
-- connection keeps the checks on after it, also after a route error.
--
-- The probe runs as daemon, the role the transport calls the entry with: under
-- kernel the access views do not filter, by the session user's name.
\set ON_ERROR_STOP on

-- setup, committed: the daemon connection must see the session
SELECT GetSession(GetUser('admin'), CreateSystemOAuth2(), 'access mode test', '127.0.0.1', true, false) AS admin_session,
       (SELECT count(*) FROM db.file) AS files
\gset

\connect - daemon

BEGIN;
\set ON_ERROR_STOP off
SELECT set_config('test.admin_session', :'admin_session', true) AS set_session, set_config('test.files', :'files', true) AS set_files \gset

DO $$
DECLARE
  admin_session text := current_setting('test.admin_session');
  files         bigint := current_setting('test.files')::bigint;
  probe         text;
  cold          text;
  warm          text;
BEGIN
  ASSERT session_user = 'daemon', format('the probe must run as daemon, not %s', session_user);

  FOREACH probe IN ARRAY ARRAY['/api/v1/file/count', '/api/v1/file/list'] LOOP
    -- a connection that carries nobody
    PERFORM set_config(v, '', false) FROM unnest(ARRAY['current.session', 'current.user', 'current.client_id', 'current.access']) v;
    cold := (SELECT string_agg(f::text, E'\n') FROM daemon.unauthorized_fetch('POST', probe, null, 'access mode test', '127.0.0.1') f);

    -- files a request of nobody does not see: without them the probe proves nothing
    IF probe = '/api/v1/file/count' THEN
      ASSERT files > (cold::jsonb->>'count')::bigint,
             format('setup: nobody sees every file (%s of %s), the probe would prove nothing', cold, files);
    END IF;

    -- an administrator's request served by the same connection just before
    PERFORM daemon.observer('notify', admin_session, 'c', '{}'::jsonb, 'access mode test', '127.0.0.1');
    ASSERT current_setting('current.session', true) = admin_session AND current_setting('current.access', true) = 'false',
           format('%s: fixture: the administrator''s observer request did not enter its session with the access checks off', probe);

    warm := (SELECT string_agg(f::text, E'\n') FROM daemon.unauthorized_fetch('POST', probe, null, 'access mode test', '127.0.0.1') f);

    ASSERT warm IS NOT DISTINCT FROM cold,
           format('%s: the anonymous answer after an administrator differs from a cold one: %s / %s', probe, left(warm, 200), left(cold, 200));
    ASSERT current_setting('current.access', true) = 'true',
           format('%s: the access checks stay off after the anonymous request', probe);
  END LOOP;

  -- a route error, caught by api.run itself, leaves the access checks on
  PERFORM daemon.observer('notify', admin_session, 'c', '{}'::jsonb, 'access mode test', '127.0.0.1');
  ASSERT current_setting('current.access', true) = 'false', 'fixture: the administrator''s observer request left the access checks on';
  warm := (SELECT string_agg(f::text, E'\n') FROM daemon.unauthorized_fetch('POST', '/api/v1/no/such/route', null, 'access mode test', '127.0.0.1') f);
  ASSERT warm::jsonb ? 'error', format('expected a route error, got %s', warm);
  ASSERT current_setting('current.access', true) = 'true', 'the access checks stay off after a route error of an anonymous request';
  ASSERT nullif(current_setting('current.session', true), '') IS NULL AND nullif(current_setting('current.user', true), '') IS NULL,
         'the connection must carry no identity after the anonymous request';
END $$;
\set probe_error :ERROR
\set ON_ERROR_STOP on

ROLLBACK;

-- cleanup runs whatever the probe said
\connect - kernel

DELETE FROM db.session WHERE code = :'admin_session';

\if :probe_error
DO $$ BEGIN RAISE EXCEPTION 'the probe failed: see the error above'; END $$;
\endif
