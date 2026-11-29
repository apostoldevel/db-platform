--------------------------------------------------------------------------------
-- P00000047 -------------------------------------------------------------------
--------------------------------------------------------------------------------
-- /api/v2: the caller's notices and the caller's own profile.
--
-- Opened to daemon.call at level session:
--   * count_notice(jsonb,jsonb), list_notice(jsonb,jsonb,integer,integer,jsonb)
--     and mark_notice(uuid). api.notice shows only the caller's own notices
--     and MarkNotice marks only those; mark_notice(NULL) marks all of them
--     (through daemon.call: an explicit {"id": null}, the parameter has no
--     default);
--   * set_my_profile(text,text,text,text) — new, admin/profile.sql: the family,
--     given and patronymic name and the picture of the session's own user,
--     with no user identifier. set_user_profile(uuid, …) keeps its level
--     (administrator).
-- The route guard of /api/v2/notices: GuardSession for GET and POST.
--
-- A fresh base takes all of this from InitGateway (gateway/init.sql). An
-- existing base keeps the allow list and the routes it was installed with
-- (update.psql has not re-run InitGateway since P00000031), so the rows are
-- added here. InitGateway itself is not re-run: it would also reset the levels
-- and guards a configuration has declared since, as P00000043 explains. Each
-- row is added only when absent:
--   * a function already in gateway.function keeps the level it has;
--   * /api/v2/notices is declared only when the path has no route yet.
--     A base whose configuration has already declared the path keeps its
--     declaration as it is, even with GET alone: RegisterRouteGuard is
--     declarative and would drop the methods it is not given. Such a
--     configuration adds POST itself when it wants mark_notice on it.
-- Each row says by a NOTICE whether it was added or left.
--
-- admin/profile.sql is loaded first: migrate.sh runs patches before update.psql,
-- and RegisterGatewayFunction refuses a function that does not exist. The file
-- holds that one function only, so loading it replaces no body a configuration
-- overrides (admin/api.sql holds several).
--
-- Kernel phase, no \connect, no session, repeatable.
--------------------------------------------------------------------------------

\set ON_ERROR_STOP on

\echo [P] call 'admin/profile.sql'
\ir '../../admin/profile.sql'

DO $$
DECLARE
  r             record;
  uPath         uuid;
BEGIN
  FOR r IN
    SELECT f.signature
      FROM (VALUES
        ('count_notice(jsonb,jsonb)'),
        ('list_notice(jsonb,jsonb,integer,integer,jsonb)'),
        ('mark_notice(uuid)'),
        ('set_my_profile(text,text,text,text)')
      ) AS f(signature)
  LOOP
    IF EXISTS (SELECT FROM gateway.function WHERE signature = r.signature) THEN
      RAISE NOTICE 'P00000047: api.% left as it is (already registered)', r.signature;
    ELSE
      PERFORM RegisterGatewayFunction(r.signature, 'session');
      RAISE NOTICE 'P00000047: api.% opened at level session', r.signature;
    END IF;
  END LOOP;

  uPath := FindPath('/api/v2/notices');

  IF uPath IS NULL OR NOT EXISTS (SELECT FROM db.route WHERE path = uPath) THEN
    PERFORM RegisterRouteGuard('notices', 'GuardSession', ARRAY['GET', 'POST']);
    RAISE NOTICE 'P00000047: /api/v2/notices GET, POST take GuardSession';
  ELSE
    RAISE NOTICE 'P00000047: /api/v2/notices left as it is (already declared)';
  END IF;
END;
$$;
