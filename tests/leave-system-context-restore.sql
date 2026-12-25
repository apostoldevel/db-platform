-- Run as a superuser on a disposable, initialized database. Everything is
-- rolled back.
--
-- LeaveSystemContext() returns the connection to the session that was active
-- before EnterSystemContext(). It never raises: when that session cannot be
-- re-entered, the connection has no session and one entry E 5003 says why,
-- without the code of the session.
--
--   A. the session is valid: it is active again, no entry;
--   B. its row is gone: no session, one entry with the reason;
--   C. its row does not pass verification: the same;
--   D. entering it raises: the same, one entry;
--   E. there was no session before: no entry.
\set ON_ERROR_STOP on
BEGIN;

SET SESSION AUTHORIZATION kernel;

CREATE FUNCTION pg_temp.open_session() RETURNS text
AS $$
  SELECT GetSession(GetUser('admin'), CreateSystemOAuth2(), 'leave probe', '127.0.0.1', true, false);
$$ LANGUAGE sql;

DO $$
DECLARE
  last_id     bigint;
  entries     integer;
  entry       text;
  previous    text;
  context     jsonb;
  scene       text;
BEGIN
  BEGIN
    ASSERT false;
    RAISE EXCEPTION 'plpgsql.check_asserts is off: this test would prove nothing';
  EXCEPTION WHEN assert_failure THEN
    NULL;
  END;

  FOREACH scene IN ARRAY ARRAY['A', 'B', 'C', 'D', 'E'] LOOP
    PERFORM SetCurrentSession(null);
    PERFORM SetCurrentUserId(null);
    previous := null;

    IF scene <> 'E' THEN
      previous := pg_temp.open_session();
      ASSERT SessionIn(previous) IS NOT NULL, scene || ': the session is entered first';
      ASSERT current_session() = previous, scene || ': the session is active first';
    END IF;

    context := EnterSystemContext();
    ASSERT context ->> 'restore' IS NOT DISTINCT FROM previous, scene || ': the handle carries the session';

    CASE scene
    WHEN 'B' THEN
      DELETE FROM db.session WHERE code = previous;
    WHEN 'C' THEN
      -- the trigger of the table refuses such a change
      ALTER TABLE db.session DISABLE TRIGGER USER;
      UPDATE db.session SET pwkey = public.crypt('x', public.gen_salt('bf')) WHERE code = previous;
      ALTER TABLE db.session ENABLE TRIGGER USER;
      ASSERT NOT ValidSession(previous), 'C: the session does not pass verification';
    WHEN 'D' THEN
      -- a locked user is refused by SessionIn with an exception
      UPDATE db.user SET status = set_bit(status, 1, 1) WHERE id = GetUser('admin');
    ELSE
      NULL;
    END CASE;

    SELECT coalesce(max(id), 0) INTO last_id FROM db.log;

    PERFORM LeaveSystemContext(context);

    SELECT count(*), max(text) INTO entries, entry
      FROM db.log WHERE id > last_id AND type = 'E' AND code = 5003 AND event = 'session';

    ASSERT NOT EXISTS (SELECT 1 FROM db.session WHERE code = context ->> 'session'), scene || ': the system session is closed';

    IF scene IN ('A', 'E') THEN
      ASSERT current_session() IS NOT DISTINCT FROM previous, scene || ': the previous session is active again';
      ASSERT entries = 0, format('%s: no entry is expected, got %s: %s', scene, entries, entry);
    ELSE
      ASSERT current_session() IS NULL, scene || ': the connection has no session';
      ASSERT entries = 1, format('%s: one entry E 5003 is expected, got %s', scene, entries);
      ASSERT entry LIKE 'LeaveSystemContext: could not re-enter the session: _%', scene || ': the entry gives a reason: ' || entry;
      ASSERT strpos(entry, previous) = 0, scene || ': the entry does not carry the code of the session';
    END IF;

    RAISE NOTICE '% ok %', scene, coalesce(entry, '');
  END LOOP;
END;
$$;

ROLLBACK;
