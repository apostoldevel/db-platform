--------------------------------------------------------------------------------
-- P00000055 -------------------------------------------------------------------
--------------------------------------------------------------------------------
-- /api/v2: what an operator's panel needs of the caller's own session.
--
-- Functions of schema api (new; the existing ones keep signature and level):
--   * my_member_area(), my_member_interface() — the caller's areas and
--     interfaces; the user is the session's, no identifier is taken.
--     member_area(uuid) / member_interface(uuid) stay administrator's;
--   * change_my_password(text, text) — the caller's own password, after the old
--     one is verified; change_password(uuid, …) stays administrator's;
--   * decode_my_object_access(uuid) — the caller's own rights to an object;
--     decode_object_access(uuid, uuid) stays administrator's;
--   * list_event_type(…), count_event_type(…) — administrator;
--   * confirm_email_code(uuid) — confirms an email address by the code of the
--     letter, for a service session only (route guard GuardServiceSession,
--     checked again in the function); an email code only, a phone code is
--     never confirmed without a sign-in; the client action runs in the system
--     context (EnterSystemContext / LeaveSystemContext), no user substitution.
--   * class(uuid) — registered at level session (the catalogue of classes).
-- GuardServiceSession: a user of group system whose session is not a public
-- client's.
-- Routes: POST me/actions/change-password (GuardSession) and POST
-- verification/codes/confirm (GuardServiceSession), each declared only when its
-- path has no route yet; GET me/... is under the guard of me.
--
-- admin/profile.sql is loaded (it holds only functions of this family, so no
-- body a configuration overrides is replaced). The functions of the other
-- modules are restated below, as P00000053 does: migrate.sh runs the patches
-- before update.psql, and a whole module file would also replace the functions
-- of it that a configuration redefines.
--
-- N-1: new functions and routes only; no signature, result type or level of an
-- existing function changes. The previous binary never calls them.
--
-- Kernel phase, no \connect, no session, repeatable.
--------------------------------------------------------------------------------

\set ON_ERROR_STOP on

\echo [P] call 'admin/profile.sql'
\ir '../../admin/profile.sql'

BEGIN;

SET LOCAL lock_timeout = '10s';

--------------------------------------------------------------------------------
-- GuardServiceSession ---------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Route guard: a service session only — a session of a user of group
 *        system that is not the session of a public client. The group alone is
 *        not enough: it holds the user of every OAuth 2.0 client, the public
 *        ones included, whose secret ships in the application. For a route a
 *        server-side caller uses on behalf of nobody (the confirmation page of
 *        a letter).
 * @param {text} pPath - Path after /api/v2
 * @param {jsonb} pPayload - Request body
 * @param {text} pMethod - HTTP method
 * @return {boolean}
 * @since 1.2.55
 */
CREATE OR REPLACE FUNCTION GuardServiceSession (
  pPath         text,
  pPayload      jsonb,
  pMethod       text
) RETURNS       boolean
AS $$
BEGIN
  RETURN current_session() IS NOT NULL AND coalesce(IsSystem(), false) AND NOT coalesce(IsPublicClientSession(), true);
END;
$$ LANGUAGE plpgsql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- api.confirm_email_code ------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Confirm an email address by the code of the letter, for a server-side
 *        caller with no user session of its own (the page a letter links to).
 *        Only an email code: it is a UUID, so the parameter is one and a value
 *        of any other shape is refused by the cast; a phone code is confirmed
 *        under the person's own session, never here. Only a service
 *        session: a session of a public client or of a person is refused.
 *
 *        The profile flag is set as in ConfirmVerificationCode. The client
 *        action "confirm" needs rights the service session lacks, so it runs
 *        in the system context (EnterSystemContext / LeaveSystemContext, which
 *        put the caller's session back), not by a substitution of the user:
 *        the form can be registered for the gateway.
 * @param {uuid} pCode - Code from the letter
 * @param {bool} result - (OUT) TRUE on successful confirmation
 * @param {text} message - (OUT) Human-readable result message
 * @return {record} - {result, message}
 * @throws AccessDenied - the session is not a service session
 * @see ConfirmVerificationCode, api.confirm_verification_code
 * @since 1.2.55
 */
CREATE OR REPLACE FUNCTION api.confirm_email_code (
  pCode         uuid,
  OUT result    bool,
  OUT message   text
) RETURNS       record
AS $$
DECLARE
  uUserId       uuid;
  jContext      jsonb;
BEGIN
  IF current_session() IS NULL OR NOT coalesce(IsSystem(), false) OR IsPublicClientSession() THEN
    PERFORM AccessDenied();
  END IF;

  uUserId := ConfirmVerificationCode('M', pCode::text);

  result := uUserId IS NOT NULL;
  message := GetErrorMessage();

  IF result THEN
    jContext := EnterSystemContext();
    BEGIN
      PERFORM DoConfirmEmail(uUserId);
    EXCEPTION WHEN others THEN
      PERFORM LeaveSystemContext(jContext);
      RAISE;
    END;
    PERFORM LeaveSystemContext(jContext);
  END IF;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- api.count_event_type --------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Count event types with optional search and filter (for the /api/v2 road,
 *        where a module reads through functions, not views).
 * @param {jsonb} pSearch - Search conditions
 * @param {jsonb} pFilter - Exact-match filter object
 * @return {SETOF bigint} - Record count
 * @since 1.2.55
 */
CREATE OR REPLACE FUNCTION api.count_event_type (
  pSearch    jsonb DEFAULT null,
  pFilter    jsonb DEFAULT null
) RETURNS    SETOF bigint
AS $$
BEGIN
  RETURN QUERY EXECUTE api.sql('api', 'event_type', pSearch, pFilter, 0, null, '{}'::jsonb, '["count(id)"]'::jsonb);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- api.list_event_type ---------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief List event types with optional filters (for the /api/v2 road, where a
 *        module reads through functions, not views).
 * @param {jsonb} pSearch - Search conditions
 * @param {jsonb} pFilter - Filter: '{"<field>": "<value>"}'
 * @param {integer} pLimit - Maximum number of rows to return
 * @param {integer} pOffSet - Number of rows to skip
 * @param {jsonb} pOrderBy - Sort by the fields specified in the array
 * @return {SETOF api.event_type}
 * @since 1.2.55
 */
CREATE OR REPLACE FUNCTION api.list_event_type (
  pSearch   jsonb DEFAULT null,
  pFilter   jsonb DEFAULT null,
  pLimit    integer DEFAULT null,
  pOffSet   integer DEFAULT null,
  pOrderBy  jsonb DEFAULT null
) RETURNS   SETOF api.event_type
AS $$
BEGIN
  RETURN QUERY EXECUTE api.sql('api', 'event_type', pSearch, pFilter, pLimit, pOffSet, pOrderBy);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

COMMIT;

DO $$
DECLARE
  r             record;
  uPath         uuid;
BEGIN
  FOR r IN
    SELECT f.signature, f.level
      FROM (VALUES
        ('change_my_password(text,text)', 'session'),
        ('class(uuid)', 'session'),
        ('count_event_type(jsonb,jsonb)', 'administrator'),
        ('decode_my_object_access(uuid)', 'session'),
        ('list_event_type(jsonb,jsonb,integer,integer,jsonb)', 'administrator'),
        ('my_member_area()', 'session'),
        ('my_member_interface()', 'session')
      ) AS f(signature, level)
  LOOP
    IF EXISTS (SELECT FROM gateway.function WHERE signature = r.signature) THEN
      RAISE NOTICE 'P00000055: api.% left as it is (already registered)', r.signature;
    ELSE
      PERFORM RegisterGatewayFunction(r.signature, r.level);
      RAISE NOTICE 'P00000055: api.% opened at level %', r.signature, r.level;
    END IF;
  END LOOP;

  IF EXISTS (SELECT FROM gateway.function WHERE signature = 'confirm_email_code(uuid)') THEN
    RAISE NOTICE 'P00000055: api.confirm_email_code(uuid) left as it is (already registered)';
  ELSE
    PERFORM RegisterGatewayFunction('confirm_email_code(uuid)', 'session', true);
    RAISE NOTICE 'P00000055: api.confirm_email_code(uuid) opened at level session, system context';
  END IF;

  uPath := FindPath('/api/v2/me/actions/change-password');

  IF uPath IS NULL OR NOT EXISTS (SELECT FROM db.route WHERE path = uPath) THEN
    PERFORM RegisterRouteGuard('me/actions/change-password', 'GuardSession', ARRAY['POST']);
    RAISE NOTICE 'P00000055: /api/v2/me/actions/change-password POST takes GuardSession';
  ELSE
    RAISE NOTICE 'P00000055: /api/v2/me/actions/change-password left as it is (already declared)';
  END IF;

  -- The node of the confirmation route sits under 'verification/codes': a path
  -- resolves to its deepest node and a node without routes grants nothing, so
  -- the routes of the codes themselves are declared on their own node first.
  uPath := FindPath('/api/v2/verification/codes');

  IF uPath IS NULL OR NOT EXISTS (SELECT FROM db.route WHERE path = uPath) THEN
    PERFORM RegisterRouteGuard('verification/codes', 'GuardAdministrator', ARRAY['GET', 'POST']);
    RAISE NOTICE 'P00000055: /api/v2/verification/codes GET, POST take GuardAdministrator';
  ELSE
    RAISE NOTICE 'P00000055: /api/v2/verification/codes left as it is (already declared)';
  END IF;

  uPath := FindPath('/api/v2/verification/codes/confirm');

  IF uPath IS NULL OR NOT EXISTS (SELECT FROM db.route WHERE path = uPath) THEN
    PERFORM RegisterRouteGuard('verification/codes/confirm', 'GuardServiceSession', ARRAY['POST']);
    RAISE NOTICE 'P00000055: /api/v2/verification/codes/confirm POST takes GuardServiceSession';
  ELSE
    RAISE NOTICE 'P00000055: /api/v2/verification/codes/confirm left as it is (already declared)';
  END IF;
END;
$$;
