-- Run as kernel on a disposable initialized database; the script switches to
-- the daemon role for the probe (\connect), so daemon must be able to connect.
--
-- An observer event (daemon.observer) runs with the session and the access
-- mode of its own session's user, whatever mode the pool connection held
-- before. An administrator's /su changes the user of the administrator's
-- session in place; then, on the same connection:
--
--   A. an event of the substituted user's own session answers as on a
--      connection that carries nobody, and runs under that session;
--   B. an event of the administrator's session, which now belongs to the
--      substituted user, answers as a cold event of that user;
--   C. two events of an administrator's session in a row (the second one
--      warm) both run with the administrator's mode.
--
-- Each listener is a hook on /api/v1/file/count, so the answer shows which
-- access mode the event ran with. The probe runs as daemon, the role the
-- transport calls the entry with: under kernel the access views do not filter,
-- by the session user's name.
\set ON_ERROR_STOP on

-- leftovers of an interrupted run
DELETE FROM db.listener WHERE session IN (SELECT code FROM db.session WHERE agent = 'su probe');
WITH s AS (DELETE FROM db.session WHERE agent = 'su probe' RETURNING oauth2)
DELETE FROM db.oauth2 WHERE id IN (SELECT oauth2 FROM s);
DELETE FROM db.aou WHERE userid IN (SELECT id FROM db.user WHERE type = 'U' AND username IN ('su_probe_admin', 'su_probe_user'));
DELETE FROM db.acl WHERE userid IN (SELECT id FROM db.user WHERE type = 'U' AND username IN ('su_probe_admin', 'su_probe_user'));
SELECT DeleteUser(id) FROM db.user WHERE type = 'U' AND username IN ('su_probe_admin', 'su_probe_user');

-- setup, committed: the daemon connection must see the users and the sessions
SELECT gen_random_uuid()::text AS probe_password \gset

SELECT CreateUser('su_probe_admin', :'probe_password', 'su probe administrator', null, null, null, false, true) AS admin_id,
       CreateUser('su_probe_user', :'probe_password', 'su probe user', null, null, null, false, true) AS user_id
\gset

SELECT AddMemberToGroup(:'admin_id'::uuid, GetGroup('administrator')),
       AddMemberToGroup(:'user_id'::uuid, GetGroup('user')),
       -- the substitute user bit: allow only, nothing denied
       chmod(B'0000000000000000000010000000000000', :'admin_id'::uuid);

-- an object both read, for the event to pass the listeners' filter
SELECT o.id AS event_object
  FROM db.object o
 WHERE CheckObjectAccess(o.id, B'100', :'admin_id'::uuid)
 ORDER BY o.id
 LIMIT 1
\gset

SELECT chmodo(:'event_object'::uuid, B'000100', :'user_id'::uuid);

SELECT GetSession(:'admin_id'::uuid, CreateSystemOAuth2(), 'su probe', '127.0.0.1', true, false) AS admin_session_a,
       GetSession(:'admin_id'::uuid, CreateSystemOAuth2(), 'su probe', '127.0.0.1', true, false) AS admin_session_b,
       GetSession(:'admin_id'::uuid, CreateSystemOAuth2(), 'su probe', '127.0.0.1', true, false) AS admin_session_c,
       GetSession(:'user_id'::uuid, CreateSystemOAuth2(), 'su probe', '127.0.0.1', true, false) AS user_session,
       (SELECT count(*) FROM db.file) AS files
\gset

SELECT CreateListener('notify', s, 'count', '{}'::jsonb, '{"type": "hook", "hook": {"method": "POST", "path": "/api/v1/file/count"}}'::jsonb)
  FROM unnest(ARRAY[:'admin_session_a', :'admin_session_c', :'user_session']) s;

SELECT CreateListener('notify', s, 'su', '{}'::jsonb,
                      jsonb_build_object('type', 'hook', 'hook', jsonb_build_object('method', 'POST', 'path', '/api/v1/su',
                                         'payload', jsonb_build_object('username', 'su_probe_user', 'password', :'probe_password'))))
  FROM unnest(ARRAY[:'admin_session_a', :'admin_session_b']) s;

\connect - daemon

BEGIN;
\set ON_ERROR_STOP off
SELECT set_config('test.admin_session_a', :'admin_session_a', true),
       set_config('test.admin_session_b', :'admin_session_b', true),
       set_config('test.admin_session_c', :'admin_session_c', true),
       set_config('test.user_session', :'user_session', true),
       set_config('test.event', jsonb_build_object('object', :'event_object')::text, true),
       set_config('test.files', :'files', true) \gset

DO $$
DECLARE
  admin_a   text := current_setting('test.admin_session_a');
  admin_b   text := current_setting('test.admin_session_b');
  admin_c   text := current_setting('test.admin_session_c');
  user_s    text := current_setting('test.user_session');
  event     jsonb := current_setting('test.event')::jsonb;
  files     bigint := current_setting('test.files')::bigint;
  user_id   text;
  cold      text;
  warm      text;
  su        text;
BEGIN
  ASSERT session_user = 'daemon', format('the probe must run as daemon, not %s', session_user);

  -- the user's answer on a connection that carries nobody
  PERFORM set_config(v, '', false) FROM unnest(ARRAY['current.session', 'current.user', 'current.client_id', 'current.access']) v;
  cold := (SELECT string_agg(f::text, E'\n') FROM daemon.observer('notify', user_s, 'count', event, 'su probe', '127.0.0.1') f);
  user_id := current_setting('current.user', true);

  -- files the user does not see: without them the probe proves nothing
  ASSERT files > (cold::jsonb->>'count')::bigint,
         format('setup: the user sees every file (%s of %s), the probe would prove nothing', cold, files);

  -- A. the administrator substitutes the user in session b; then an event of
  --    the user's own session on the same connection
  PERFORM set_config(v, '', false) FROM unnest(ARRAY['current.session', 'current.user', 'current.client_id', 'current.access']) v;
  su := (SELECT string_agg(f::text, E'\n') FROM daemon.observer('notify', admin_b, 'su', event, 'su probe', '127.0.0.1') f);
  ASSERT su::jsonb->>'success' = 'true', format('fixture: /su did not succeed: %s', su);
  ASSERT current_setting('current.session', true) = admin_b AND current_setting('current.user', true) = user_id
         AND current_setting('current.access', true) = 'false',
         format('A: fixture: after /su the connection carries %s / %s / access %s, not the administrator''s session, the user and the checks off',
                current_setting('current.session', true), current_setting('current.user', true), current_setting('current.access', true));

  warm := (SELECT string_agg(f::text, E'\n') FROM daemon.observer('notify', user_s, 'count', event, 'su probe', '127.0.0.1') f);

  ASSERT warm IS NOT DISTINCT FROM cold,
         format('A: the user''s event after an administrator''s /su differs from a cold one: %s / %s', warm, cold);
  ASSERT current_setting('current.access', true) = 'true',
         'A: the access checks stay off for the user''s event';
  ASSERT current_setting('current.session', true) = user_s,
         'A: the user''s event ran under the administrator''s session';

  -- B. the administrator substitutes the user in session a; then an event of
  --    session a itself, which now belongs to the user
  PERFORM set_config(v, '', false) FROM unnest(ARRAY['current.session', 'current.user', 'current.client_id', 'current.access']) v;
  su := (SELECT string_agg(f::text, E'\n') FROM daemon.observer('notify', admin_a, 'su', event, 'su probe', '127.0.0.1') f);
  ASSERT su::jsonb->>'success' = 'true', format('fixture: /su did not succeed: %s', su);
  ASSERT current_setting('current.session', true) = admin_a AND current_setting('current.user', true) = user_id
         AND current_setting('current.access', true) = 'false',
         'B: fixture: after /su the connection does not carry the administrator''s session, the user and the checks off';

  warm := (SELECT string_agg(f::text, E'\n') FROM daemon.observer('notify', admin_a, 'count', event, 'su probe', '127.0.0.1') f);

  ASSERT warm IS NOT DISTINCT FROM cold,
         format('B: an event of the substituted session differs from a cold one of its user: %s / %s', warm, cold);
  ASSERT current_setting('current.access', true) = 'true',
         'B: the access checks stay off for the substituted session''s event';

  -- the same session cold: the measure B compares with holds
  PERFORM set_config(v, '', false) FROM unnest(ARRAY['current.session', 'current.user', 'current.client_id', 'current.access']) v;
  warm := (SELECT string_agg(f::text, E'\n') FROM daemon.observer('notify', admin_a, 'count', event, 'su probe', '127.0.0.1') f);
  ASSERT warm IS NOT DISTINCT FROM cold,
         format('B: fixture: a cold event of the substituted session differs from its user''s: %s / %s', warm, cold);

  -- C. an administrator's session, cold and then warm: every file, checks off
  PERFORM set_config(v, '', false) FROM unnest(ARRAY['current.session', 'current.user', 'current.client_id', 'current.access']) v;
  FOREACH su IN ARRAY ARRAY['cold', 'warm'] LOOP
    warm := (SELECT string_agg(f::text, E'\n') FROM daemon.observer('notify', admin_c, 'count', event, 'su probe', '127.0.0.1') f);
    ASSERT (warm::jsonb->>'count')::bigint = files AND current_setting('current.access', true) = 'false'
           AND current_setting('current.session', true) = admin_c,
           format('C: a %s event of an administrator''s session: %s of %s files, access %s, session %s', su, warm, files,
                  current_setting('current.access', true), current_setting('current.session', true));
  END LOOP;
END $$;
\set probe_error :ERROR
\set ON_ERROR_STOP on

ROLLBACK;

-- cleanup runs whatever the probe said
\connect - kernel

DELETE FROM db.listener WHERE session IN (:'admin_session_a', :'admin_session_b', :'admin_session_c', :'user_session');
WITH s AS (DELETE FROM db.session WHERE code IN (:'admin_session_a', :'admin_session_b', :'admin_session_c', :'user_session') RETURNING oauth2)
DELETE FROM db.oauth2 WHERE id IN (SELECT oauth2 FROM s);
SELECT chmodo(:'event_object'::uuid, B'000000', :'user_id'::uuid);
SELECT chmod(B'0000000000000000000000000000000000', :'admin_id'::uuid);
SELECT DeleteUser(:'admin_id'::uuid), DeleteUser(:'user_id'::uuid);

\if :probe_error
DO $$ BEGIN RAISE EXCEPTION 'the probe failed: see the error above'; END $$;
\endif
