--------------------------------------------------------------------------------
-- P00000050 -------------------------------------------------------------------
--------------------------------------------------------------------------------
-- RegisterGatewayFunction takes a third parameter, pSystemContext boolean
-- DEFAULT false: with it the body of a function may enter and leave the system
-- context (the pair EnterSystemContext / LeaveSystemContext), and must do both.
--
-- The two-parameter form is dropped first: CREATE OR REPLACE with the new
-- parameter list would add an overload, and every call with two arguments
-- would then be ambiguous. gateway/routine.sql is loaded here, not left to
-- update.psql: migrate.sh runs the patches of both layers before update.psql,
-- and a configuration patch may already call the new form. The file holds
-- the gateway routines only; no configuration redefines one of them.
--
-- The guard of POST /api/v2/me/signout (daemon.signout) is declared here as
-- well: InitGatewayRoutes declares it on a fresh install only.
--
-- N-1: expand; old binary: the same two-argument calls of
--   RegisterGatewayFunction (the new parameter has a default), one more
--   /api/v2 route it never requests, a daemon function it never calls.
--
-- Kernel phase, no \connect, no session, repeatable.
--------------------------------------------------------------------------------

\set ON_ERROR_STOP on

BEGIN;

DROP FUNCTION IF EXISTS kernel.RegisterGatewayFunction(text, text);

\echo [P] call 'gateway/routine.sql'
\ir '../../gateway/routine.sql'

SELECT RegisterRouteGuard('me/signout', 'GuardSession', ARRAY['POST']);

COMMIT;
