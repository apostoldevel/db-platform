--------------------------------------------------------------------------------
-- P00000052 -------------------------------------------------------------------
--------------------------------------------------------------------------------
-- A store for the Idempotency-Key of /api/v2 POST requests that every instance
-- of a module shares: gateway.idempotency, one row per (user, scope, key) with
-- the digest of the request body and the answer. api.idempotency_begin claims
-- the key and api.idempotency_complete stores the answer, both in the
-- transaction of the action the key guards, so a request that repeats the key
-- on another instance, or after a restart, reads the stored answer instead of
-- running the action again; a concurrent one waits on the unique index.
--
-- The two functions are opened to daemon.call (session level). They come from
-- gateway/api.sql, loaded here and not left to update.psql: migrate.sh runs the
-- patches of both layers before update.psql, and a registration needs the
-- function to exist. The index is named, so that a repeat of the patch finds it.
--
-- N-1: expand; old binary: unaffected. Nothing existing reads the new table or
-- calls the new functions.
--
-- Kernel phase, no \connect, no session, repeatable.
--------------------------------------------------------------------------------

\set ON_ERROR_STOP on

BEGIN;

-- DROP TRIGGER below takes ACCESS EXCLUSIVE on the table: do not queue behind an open claim
SET LOCAL lock_timeout = '10s';

CREATE TABLE IF NOT EXISTS gateway.idempotency (
    userid      uuid NOT NULL,
    scope       text NOT NULL,
    key         text NOT NULL,
    hash        text NOT NULL,
    status      integer,
    header      jsonb,
    body        text,
    created     timestamptz NOT NULL DEFAULT clock_timestamp(),
    expires     timestamptz NOT NULL,
    PRIMARY KEY (userid, scope, key)
);

COMMENT ON TABLE gateway.idempotency IS 'The answers of POST requests kept under their Idempotency-Key, shared by every instance of a /api/v2 module. A row is claimed (api.idempotency_begin) and completed (api.idempotency_complete) in the transaction of the action it guards: a rolled-back action takes its claim with it, a concurrent request with the same key waits on the unique index and then reads the committed answer. Written only through those two functions.';

COMMENT ON COLUMN gateway.idempotency.userid  IS 'The caller (current_userid()) — a key is never shared between users.';
COMMENT ON COLUMN gateway.idempotency.scope   IS 'What the key is scoped to — the module sends the request path.';
COMMENT ON COLUMN gateway.idempotency.key     IS 'The Idempotency-Key header value.';
COMMENT ON COLUMN gateway.idempotency.hash    IS 'Digest of the request body the key was first used with; another body under the same key is a conflict.';
COMMENT ON COLUMN gateway.idempotency.status  IS 'HTTP status of the stored answer. NULL only inside the transaction that claimed the key: a commit with NULL is refused.';
COMMENT ON COLUMN gateway.idempotency.header  IS 'Headers of the stored answer, as one object.';
COMMENT ON COLUMN gateway.idempotency.body    IS 'Body of the stored answer.';
COMMENT ON COLUMN gateway.idempotency.created IS 'When the key was claimed.';
COMMENT ON COLUMN gateway.idempotency.expires IS 'After this moment the key is free again: the next claim replaces the row, and api.idempotency_begin removes expired rows.';

CREATE INDEX IF NOT EXISTS idempotency_expires_idx ON gateway.idempotency (expires);

CREATE OR REPLACE FUNCTION gateway.ft_idempotency_completed (
) RETURNS       trigger
AS $$
BEGIN
  -- run at commit, so the row is read as it ends the transaction, not as it was inserted
  IF EXISTS (SELECT 1 FROM gateway.idempotency WHERE userid = NEW.userid AND scope = NEW.scope AND key = NEW.key AND status IS NULL) THEN
    RAISE EXCEPTION 'Idempotency key claimed and not completed: call api.idempotency_complete before the commit';
  END IF;

  RETURN NULL;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = gateway, pg_temp;

DROP TRIGGER IF EXISTS t_idempotency_completed ON gateway.idempotency;

CREATE CONSTRAINT TRIGGER t_idempotency_completed
  AFTER INSERT OR UPDATE ON gateway.idempotency
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW WHEN (NEW.status IS NULL)
  EXECUTE FUNCTION gateway.ft_idempotency_completed();

\echo [P] call 'gateway/api.sql'
\ir '../../gateway/api.sql'

SELECT RegisterGatewayFunction('idempotency_begin(text,text,text,integer,integer)', 'session');
SELECT RegisterGatewayFunction('idempotency_complete(text,text,integer,jsonb,text)', 'session');

COMMIT;
