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

-- Check display text for legacy platform events.
DO $$
DECLARE
  old_code constant text := repeat('e', 40);
BEGIN
  -- Build legacy event fixtures through the platform log writer.
  PERFORM WriteToEventLog('W', 6001, 'admin', 'phone_mismatch',
          'Different phone number registration attempt from the same session. Phone: "1". Session "' || old_code || '" closed.');
  PERFORM WriteToEventLog('W', 6002, 'admin', 'phone_abuse',
          'Registration limit exceeded for phone "1" from the same session. Session "' || old_code || '" closed.');
  PERFORM WriteToEventLog('W', 5001, 'session', 'LeaveSystemContext: could not substitute back into session "' || old_code || '": boom');
  PERFORM WriteToEventLog('E', 5002, 'session', 'LeaveSystemContext: session "' || old_code || '" could not be closed: boom');
  PERFORM WriteToEventLog('E', 5003, 'session', 'LeaveSystemContext: could not re-enter session "' || old_code || '": boom');
  ASSERT (SELECT count(*) FROM db.log WHERE text LIKE '%' || old_code || '%') = 5, 'old entries are stored as they were';
  ASSERT (SELECT count(*) FROM db.log WHERE code IN (5001, 5002, 5003) AND event = 'session' AND scope IS NULL
             AND text LIKE '%' || old_code || '%') = 3, 'the entries 5001-5003 carry the name in the event column and no scope';
  ASSERT (SELECT count(*) FROM EventLog WHERE code IN (5001, 5002, 5003) AND text LIKE '%boom') = 3, 'the rest of the text is kept (5001-5003)';
  ASSERT (SELECT count(*) FROM EventLog WHERE text LIKE '%' || old_code || '%') = 0, 'EventLog text';
  ASSERT (SELECT count(*) FROM api.event_log WHERE text LIKE '%' || old_code || '%') = 0, 'api.event_log text';
  ASSERT (SELECT count(*) FROM api.list_event_log(NULL, '{"event":"phone_abuse"}'::jsonb) WHERE text LIKE '%' || old_code || '%') = 0, 'list_event_log text';
  ASSERT (SELECT count(*) FROM EventLog WHERE event IN ('phone_mismatch', 'phone_abuse') AND text LIKE '%Phone: "1".%' ) = 1,
         'the rest of the text is kept';

  -- Other records are shown as they are: the same words under another code, scope or event, and a quoted word that is not a code.
  INSERT INTO db.log(type, code, scope, event, text) VALUES
    ('M', 6001, 'other', 'phone_mismatch', 'Session "' || old_code || '" quoted by someone else'),
    ('M', 6001, 'admin', 'other_event', 'Session "' || old_code || '" quoted by someone else'),
    ('M', 5001, 'other', 'session', 'LeaveSystemContext: session "' || old_code || '"'),
    ('M', 5001, NULL, 'session', 'Another text: session "' || old_code || '"'),
    ('M', 6003, 'admin', 'phone_mismatch', 'Session "' || old_code || '" quoted by someone else'),
    ('M', 5004, NULL, 'session', 'LeaveSystemContext: session "' || old_code || '"'),
    ('M', 6001, 'admin', 'phone_mismatch', 'Session "short" is not a code');
  ASSERT (SELECT count(*) FROM EventLog WHERE text LIKE '%' || old_code || '%') = 6, 'a record that is not the platform''s own is left untouched';
  ASSERT EXISTS (SELECT FROM EventLog WHERE text = 'Session "short" is not a code'), 'a quoted word that is not a code is left untouched';
END;
$$;

ROLLBACK;
