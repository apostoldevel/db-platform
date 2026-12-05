--------------------------------------------------------------------------------
-- P00000056 -------------------------------------------------------------------
--------------------------------------------------------------------------------
-- /api/v2: the reports an operator's panel builds and reads.
--
-- Functions of schema api opened to daemon.call at level session (they exist
-- since 1.0.0 / 1.2.1; none changes):
--   * list_report_tree(…), list_report(…) — the tree and the reports the
--     caller reads (api.sql over ObjectReportTree / ObjectReport, the AOU of
--     the caller);
--   * build_report_form(uuid, json), build_report(uuid, jsonb) — refused unless
--     CheckReportBuildAccess allows the caller (the administrator; anyone else
--     only with CONFIG\Report\BuildByAccess on, the select bit on the report
--     and its form, and no administrative report definition);
--   * get_report_ready(uuid), list_report_ready(…), count_report_ready(…) —
--     the runs the caller reads (AccessReportReady / api.sql).
-- The access decision stays in the functions, as on /api/v1, where the route
-- asks for a session only.
-- Route: reports (GuardSession, GET and POST) — declared only when the path
-- has no route yet; the guard decides for the whole subtree.
--
-- N-1: registrations only; no function, signature, result type or level of a
-- registered function changes. The previous binary never calls them.
--
-- Kernel phase, no \connect, no session, repeatable.
--------------------------------------------------------------------------------

\set ON_ERROR_STOP on

DO $$
DECLARE
  r             record;
  uPath         uuid;
BEGIN
  FOR r IN
    SELECT f.signature, f.level
      FROM (VALUES
        ('build_report(uuid,jsonb)', 'session'),
        ('build_report_form(uuid,json)', 'session'),
        ('count_report_ready(jsonb,jsonb)', 'session'),
        ('get_report_ready(uuid)', 'session'),
        ('list_report(jsonb,jsonb,integer,integer,jsonb)', 'session'),
        ('list_report_ready(jsonb,jsonb,integer,integer,jsonb)', 'session'),
        ('list_report_tree(jsonb,jsonb,integer,integer,jsonb)', 'session')
      ) AS f(signature, level)
  LOOP
    IF EXISTS (SELECT FROM gateway.function WHERE signature = r.signature) THEN
      RAISE NOTICE 'P00000056: api.% left as it is (already registered)', r.signature;
    ELSE
      PERFORM RegisterGatewayFunction(r.signature, r.level);
      RAISE NOTICE 'P00000056: api.% opened at level %', r.signature, r.level;
    END IF;
  END LOOP;

  uPath := FindPath('/api/v2/reports');

  IF uPath IS NULL OR NOT EXISTS (SELECT FROM db.route WHERE path = uPath) THEN
    PERFORM RegisterRouteGuard('reports', 'GuardSession', ARRAY['GET', 'POST']);
    RAISE NOTICE 'P00000056: /api/v2/reports GET, POST take GuardSession';
  ELSE
    RAISE NOTICE 'P00000056: /api/v2/reports left as it is (already declared)';
  END IF;
END;
$$;
