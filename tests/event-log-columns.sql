-- Run as kernel on a disposable, initialized database.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL search_path = kernel, public, pg_temp;
SET LOCAL plpgsql.check_asserts = on;

DO $$
DECLARE
  client text := oauth2_system_client_id();
  own_code text;
  foreign_code text := repeat('f', 40);
  seen integer;
BEGIN
  ASSERT SignIn(CreateSystemOAuth2(), client,
                (SELECT secret FROM oauth2.audience WHERE code = client)) IS NOT NULL;
  own_code := current_session();
  ASSERT own_code IS NOT NULL;

  INSERT INTO db.log(type, code, username, session, scope, event, text)
  VALUES ('M', 1, 'probe_user', foreign_code, 'probe', 'x', 'foreign row');
  INSERT INTO db.log(type, code, scope, event, text) VALUES ('M', 2, 'probe', 'own', 'own row');

  -- The entries exist and carry a code in the table itself (the test must be able to fail).
  ASSERT (SELECT count(*) FROM db.log WHERE session IN (foreign_code, own_code)) >= 2;

  -- No view or function over the log returns a code.
  ASSERT (SELECT count(*) FROM EventLog WHERE session IS NOT NULL) = 0, 'EventLog';
  ASSERT (SELECT count(*) FROM api.event_log WHERE session IS NOT NULL) = 0, 'api.event_log';
  ASSERT (SELECT count(*) FROM api.user_log WHERE session IS NOT NULL) = 0, 'api.user_log';
  ASSERT (SELECT count(*) FROM api.list_event_log(NULL, '{"username":"probe_user"}'::jsonb) WHERE session IS NOT NULL) = 0, 'list_event_log';
  ASSERT (SELECT count(*) FROM api.event_log('probe_user') WHERE session IS NOT NULL) = 0, 'event_log()';
  ASSERT (SELECT count(*) FROM api.list_user_log(NULL, NULL, 50) WHERE session IS NOT NULL) = 0, 'list_user_log';
  ASSERT (SELECT count(*) FROM api.get_event_log((SELECT max(id) FROM db.log WHERE session = own_code)) WHERE session IS NOT NULL) = 0, 'get_event_log';

  -- Filtering by the session column returns no rows.
  ASSERT (SELECT count(*) FROM api.list_event_log(NULL, jsonb_build_object('session', foreign_code))) = 0, 'filter by code';

  -- The REST dispatchers (administrator and own log) and the observer publisher.
  SELECT count(*) INTO seen FROM rest.admin('/admin/event/log/list', '{"filter":{"username":"probe_user"}}'::jsonb) r
   WHERE r::jsonb ->> 'session' IS NOT NULL;
  ASSERT seen = 0, 'rest admin list';
  SELECT count(*) INTO seen FROM rest.admin('/admin/event/log/list', '{"filter":{"username":"probe_user"}}'::jsonb) r
   WHERE r::jsonb ->> 'username' = 'probe_user';
  ASSERT seen = 1, 'rest admin list must still return the row';
  SELECT count(*) INTO seen FROM EventLog e, row_to_json(e) j
   WHERE j ->> 'session' IS NOT NULL;
  ASSERT seen = 0, 'row_to_json';
END;
$$;

ROLLBACK;
