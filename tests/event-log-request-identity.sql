-- Run as kernel on a disposable initialized database.
--
-- The error rows a daemon entry writes to db.log are signed with the identity of
-- the request that raised them: none when the request was refused before it
-- entered a session, its own session when it failed after. Never the identity a
-- previous request left on the connection, and the refusal text is not in that
-- request's language. After an error the connection carries no identity.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL plpgsql.check_asserts = on;

DO $$
DECLARE
  warm_session  text;
  own_session   text;
  bogus         text := repeat('f', 40);
  other_locale  uuid;
  cold_text     text;
  mark          bigint;
  answer        text;
  row_user      text;
  row_session   text;
  row_text      text;
  probe         text;
BEGIN
  warm_session := GetSession(GetUser('admin'), CreateSystemOAuth2(), 'event log test', '127.0.0.1', true, false);
  own_session := GetSession(GetUser('apibot'), CreateSystemOAuth2(), 'event log test', '127.0.0.1', true, false);
  ASSERT warm_session IS NOT NULL AND own_session IS NOT NULL;

  -- the refusal text on a connection that carries nobody
  PERFORM SetCurrentSession(null);
  PERFORM SetCurrentUserId(null);
  answer := (SELECT f::text FROM daemon.observer('notify', bogus, 'c', '{}'::jsonb, 'event log test', '127.0.0.1') f LIMIT 1);
  cold_text := answer::jsonb #>> '{error,message}';
  ASSERT cold_text IS NOT NULL, 'Expected a refusal';

  -- the warm request speaks another language than a connection without a session
  SELECT id INTO other_locale FROM db.locale WHERE id IS DISTINCT FROM current_locale() ORDER BY code = 'en' DESC, code LIMIT 1;
  ASSERT other_locale IS NOT NULL, 'Expected a second locale';
  UPDATE db.session SET locale = other_locale WHERE code = warm_session;

  FOREACH probe IN ARRAY ARRAY['observer', 'fetch', 'session_fetch', 'signed_fetch', 'unauthorized_fetch', 'validation', 'authorize'] LOOP
    -- a request of another user served by the same connection just before
    PERFORM daemon.observer('notify', warm_session, 'c', '{}'::jsonb, 'event log test', '127.0.0.1');
    ASSERT GetCurrentSession() = warm_session, format('%s: the warm request did not enter its session', probe);

    SELECT max(id) INTO mark FROM db.log;

    answer := CASE probe
      WHEN 'observer' THEN (SELECT f::text FROM daemon.observer('notify', bogus, 'c', '{}'::jsonb, 'event log test', '127.0.0.1') f LIMIT 1)
      WHEN 'fetch' THEN (SELECT f::text FROM daemon.fetch('not-a-token', 'POST', '/whoami', null, 'event log test', '127.0.0.1') f LIMIT 1)
      WHEN 'session_fetch' THEN (SELECT f::text FROM daemon.session_fetch(bogus, 'x', 'POST', '/whoami', null, 'event log test', '127.0.0.1') f LIMIT 1)
      WHEN 'signed_fetch' THEN (SELECT f::text FROM daemon.signed_fetch('POST', '/whoami', null, own_session, null, 'x', 'event log test', '127.0.0.1') f LIMIT 1)
      WHEN 'unauthorized_fetch' THEN (SELECT f::text FROM daemon.unauthorized_fetch('POST', '', null, 'event log test', '127.0.0.1') f LIMIT 1)
      WHEN 'validation' THEN daemon.validation('not-a-token')::text
      WHEN 'authorize' THEN daemon.authorize(own_session, 'event log test', '127.0.0.1')::text
    END;
    ASSERT answer::jsonb ? 'error', format('%s: expected an error, got %s', probe, answer);

    SELECT username, session, text INTO row_user, row_session, row_text
      FROM db.log WHERE id > mark AND type = 'E' ORDER BY id DESC LIMIT 1;
    ASSERT FOUND, format('%s: no error row', probe);

    IF probe = 'authorize' THEN
      -- failed after it entered its session (the session has no access token)
      ASSERT row_user = 'apibot' AND row_session = own_session,
             format('%s: the row must be signed by the request, got %s / %s', probe, row_user, row_session);
    ELSE
      ASSERT row_user = session_user AND row_session IS NULL,
             format('%s: the row must be signed by nobody, got %s / %s', probe, row_user, row_session);
    END IF;

    IF probe IN ('observer', 'session_fetch') THEN
      ASSERT row_text = cold_text, format('%s: the text is in the previous request''s language: %s', probe, row_text);
    END IF;

    ASSERT GetCurrentSession() IS NULL AND GetCurrentUserId() IS NULL,
           format('%s: the connection keeps an identity after the error', probe);
  END LOOP;

  -- the warm road is still open: the connection takes the user again, then serves it warm
  SELECT max(id) INTO mark FROM db.log;
  PERFORM daemon.observer('notify', warm_session, 'c', '{}'::jsonb, 'event log test', '127.0.0.1');
  PERFORM daemon.observer('notify', warm_session, 'c', '{}'::jsonb, 'event log test', '127.0.0.1');
  ASSERT GetCurrentSession() = warm_session AND current_username() = 'admin', 'The session was not entered again';
  ASSERT NOT EXISTS (SELECT FROM db.log WHERE id > mark AND type = 'E'), 'An entered session wrote an error';
END;
$$;
ROLLBACK;
