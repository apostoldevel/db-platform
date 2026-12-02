--------------------------------------------------------------------------------
-- P00000051 -------------------------------------------------------------------
--------------------------------------------------------------------------------
-- RegisterGatewayFunction takes a fourth parameter, pEndsSession: a function
-- registered with it may end the session of the request itself (a user
-- closing their own account), and daemon.call accepts such a call when that
-- session is gone afterwards and no other session or user is in place. The
-- flag is data: a boolean value per function under the registry key
-- CURRENT_CONFIG\CONFIG\Gateway\EndsSession. No table changes.
--
-- The three-parameter form stays as it was (it now registers without the
-- flag): a configuration that looks it up by to_regprocedure or calls it
-- with two or three arguments is unaffected. The four-parameter form is a new
-- function with no defaults, so no call becomes ambiguous.
--
-- gateway/routine.sql is loaded here, not left to update.psql: migrate.sh
-- runs the patches of both layers before update.psql, and a configuration
-- patch may already call the new form. daemon.call (daemon/daemon.sql) is
-- re-created by update.psql; until then the flag is simply not read and the
-- call is refused as before.
--
-- N-1: expand; old binary: the same calls of RegisterGatewayFunction, one
--   registry value it never reads; daemon.call refuses exactly what it
--   refused before, unless the function was registered with the flag.
--
-- Kernel phase, no \connect, no session, repeatable.
--------------------------------------------------------------------------------

\set ON_ERROR_STOP on

BEGIN;

\echo [P] call 'gateway/routine.sql'
\ir '../../gateway/routine.sql'

COMMIT;
