--------------------------------------------------------------------------------
-- P00000053 -------------------------------------------------------------------
--------------------------------------------------------------------------------
-- The Idempotency-Key store of P00000052, closed and bounded:
--   * api.idempotency_begin and api.idempotency_complete are executable by
--     nobody but their owner (REVOKE FROM PUBLIC); they are reached through
--     daemon.call, which runs as the owner;
--   * api.idempotency_complete refuses an answer over 16 KiB of header or 1 MiB
--     of body;
--   * the owner of a key is GatewayIdempotencyOwner(): the caller, and for a
--     shared account (db.user.readonly) a value derived from the caller and its
--     session, so unrelated callers of one account do not share a key space.
--
-- The function texts are in this file and not loaded from gateway/api.sql or
-- gateway/routine.sql: migrate.sh runs the patches of both layers before
-- update.psql, and a patch that loads a whole module file would also replace
-- the functions of it that a configuration redefines. The column comment is
-- restated; no column, index or trigger changes.
--
-- N-1: the signatures and result types are unchanged. A shared-account caller
-- that repeats a key under another session finds no answer and runs the
-- request again; a caller of an ordinary account is unaffected. Expand-only
-- for the old binary, which never calls these functions.
--
-- Kernel phase, no \connect, no session, repeatable.
--------------------------------------------------------------------------------

\set ON_ERROR_STOP on

BEGIN;

SET LOCAL lock_timeout = '10s';

COMMENT ON COLUMN gateway.idempotency.userid IS 'The owner of the key (GatewayIdempotencyOwner): the caller, or for a shared account (db.user.readonly) a name derived from the caller and its session — a key is never shared between users, nor between the sessions of a shared account.';

-- the three functions below are the ones of gateway/routine.sql and gateway/api.sql
-- as of this version, kept here so that the patch needs no file of the tree

--------------------------------------------------------------------------------
-- GatewayIdempotencyOwner -----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Whose key space an Idempotency-Key lives in (gateway.idempotency.userid).
 *        An ordinary account owns its keys: a retry after a new sign-in finds
 *        the answer. A shared account (db.user.readonly — guest, the service
 *        accounts of the OAuth 2.0 clients) is one user for many unrelated
 *        callers, so its keys are kept per session: the owner is a name derived
 *        from the user and the session code, which no real user id equals in
 *        practice, and another caller of the same account never reads the
 *        answer of this one.
 * @return {uuid} - the owner; NULL when there is no session user
 * @since 1.2.53
 */
CREATE OR REPLACE FUNCTION GatewayIdempotencyOwner (
) RETURNS       uuid
AS $$
DECLARE
  uUser         uuid;
  vSession      text;
BEGIN
  uUser := current_userid();

  IF uUser IS NULL THEN
    RETURN NULL;
  END IF;

  IF coalesce((SELECT u.readonly FROM db.user u WHERE u.id = uUser), false) THEN
    vSession := current_session();

    IF vSession IS NULL THEN
      RETURN NULL;
    END IF;

    RETURN md5(uUser::text || ':' || vSession)::uuid;
  END IF;

  RETURN uUser;
END;
$$ LANGUAGE plpgsql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- api.idempotency_begin -------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Claims an Idempotency-Key for the request of the caller, in the
 *        transaction of the action the key guards. Open to daemon.call.
 *
 *        The row (caller, scope, key) is inserted on the unique index. A request
 *        that finds the key claimed by a transaction still open waits there up
 *        to pWait milliseconds; when that one commits it reads the answer it
 *        stored, when it rolls back the claim is the caller's. The answer is
 *        one row:
 *          new      the key is the caller's: run the action, then call
 *                   api.idempotency_complete in the same transaction (a commit
 *                   without it is refused);
 *          replay   the key was answered: status, header and body are the
 *                   stored answer — the action must not run;
 *          mismatch the key was used with another body (another pHash);
 *          busy     the claim is held by an open transaction for longer than
 *                   pWait, or by this transaction itself — answer 409.
 *        Expired rows are replaced by a new claim and a few of them are removed
 *        on every call.
 *
 *        A route whose function ends the session (pEndsSession) cannot call
 *        api.idempotency_complete after the action — daemon.call refuses once
 *        the session is gone — so it must not be guarded by a key.
 *
 *        pWait is bounded to 60 s, pTtl to 30 days; scope, key and hash to
 *        1024, 255 and 128 characters.
 *
 *        The keys of an ordinary account are the account's; those of a shared
 *        account (db.user.readonly: guest, OAuth 2.0 client accounts) are kept
 *        per session — see GatewayIdempotencyOwner.
 *
 *        Under REPEATABLE READ a request that meets a claim committed after its
 *        snapshot fails with SQLSTATE 40001 instead of reading the answer: run
 *        the transaction at READ COMMITTED.
 *
 * @param {text} pScope - what the key is scoped to (the request path)
 * @param {text} pKey - the Idempotency-Key header value
 * @param {text} pHash - digest of the request body
 * @param {integer} pTtl - seconds the answer is kept
 * @param {integer} pWait - milliseconds to wait for an open claim
 * @return {record} state, status, header, body
 * @since 1.2.52
 */
CREATE OR REPLACE FUNCTION api.idempotency_begin (
  pScope        text,
  pKey          text,
  pHash         text,
  pTtl          integer DEFAULT 86400,
  pWait         integer DEFAULT 5000
) RETURNS TABLE (
  state         text,
  status        integer,
  header        jsonb,
  body          text
)
AS $$
DECLARE
  uOwner        uuid;
  r             gateway.idempotency%rowtype;
  vTimeout      text;
  dNow          timestamptz;
  bClaimed      boolean;
  bFound        boolean := false;
  nTry          integer := 0;
BEGIN
  uOwner := GatewayIdempotencyOwner();

  IF uOwner IS NULL THEN
    RAISE EXCEPTION 'api.idempotency_begin: no session';
  END IF;

  IF coalesce(pScope, '') = '' OR coalesce(pKey, '') = '' OR coalesce(pHash, '') = '' THEN
    RAISE EXCEPTION 'api.idempotency_begin: scope, key and hash are required';
  END IF;

  IF length(pScope) > 1024 OR length(pKey) > 255 OR length(pHash) > 128 THEN
    RAISE EXCEPTION 'api.idempotency_begin: scope, key or hash is too long';
  END IF;

  -- one value for the whole call: a volatile clock_timestamp() in the predicate would keep the index on expires out of the plan
  dNow := clock_timestamp();

  DELETE FROM gateway.idempotency d
   WHERE (d.userid, d.scope, d.key) IN (
         SELECT i.userid, i.scope, i.key FROM gateway.idempotency i
          WHERE i.expires < dNow
          LIMIT 8 FOR UPDATE SKIP LOCKED);

  -- a committed live answer is read without a row lock: only completed rows are visible here
  -- (a commit with status NULL is refused), so this is a replay or a mismatch
  SELECT * INTO r FROM gateway.idempotency i
   WHERE i.userid = uOwner AND i.scope = pScope AND i.key = pKey AND i.expires > dNow AND i.status IS NOT NULL;

  IF FOUND THEN
    IF r.hash <> pHash THEN
      state := 'mismatch';
    ELSE
      state := 'replay';
      status := r.status;
      header := r.header;
      body := r.body;
    END IF;

    RETURN NEXT;
    RETURN;
  END IF;

  vTimeout := current_setting('lock_timeout');
  -- bounded: a value that does not fit lock_timeout would fail the call instead of answering busy
  PERFORM set_config('lock_timeout', least(greatest(coalesce(pWait, 5000), 1), 60000)::text || 'ms', true);

  LOOP
    nTry := nTry + 1;

    BEGIN
      INSERT INTO gateway.idempotency AS i (userid, scope, key, hash, expires)
      VALUES (uOwner, pScope, pKey, pHash, dNow + make_interval(secs => least(greatest(coalesce(pTtl, 86400), 1), 2592000)))
      ON CONFLICT (userid, scope, key) DO UPDATE
         SET hash = EXCLUDED.hash, status = NULL, header = NULL, body = NULL, created = EXCLUDED.created, expires = EXCLUDED.expires
       WHERE i.expires <= clock_timestamp()
      RETURNING true INTO bClaimed;
    EXCEPTION WHEN lock_not_available THEN
      PERFORM set_config('lock_timeout', vTimeout, true);
      state := 'busy';
      RETURN NEXT;
      RETURN;
    END;

    IF bClaimed THEN
      EXIT;
    END IF;

    SELECT * INTO r FROM gateway.idempotency i WHERE i.userid = uOwner AND i.scope = pScope AND i.key = pKey;
    bFound := FOUND;

    -- the row was removed between the conflict and the read: claim again
    EXIT WHEN bFound OR nTry >= 3;
  END LOOP;

  PERFORM set_config('lock_timeout', vTimeout, true);

  IF bClaimed THEN
    state := 'new';
  ELSIF NOT bFound THEN
    state := 'busy';
  ELSIF r.hash <> pHash THEN
    state := 'mismatch';
  ELSIF r.status IS NULL THEN
    state := 'busy';
  ELSE
    state := 'replay';
    status := r.status;
    header := r.header;
    body := r.body;
  END IF;

  RETURN NEXT;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

-- reached only through daemon.call (owned by kernel): no other role calls it directly
REVOKE ALL ON FUNCTION api.idempotency_begin(text, text, text, integer, integer) FROM PUBLIC;

--------------------------------------------------------------------------------
-- api.idempotency_complete ----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Stores the answer under the key claimed by api.idempotency_begin in
 *        this transaction. Open to daemon.call. Refuses a key the caller has
 *        not claimed, or has already completed, in this transaction, and an
 *        answer larger than 16 KiB of header or 1 MiB of body.
 * @param {text} pScope - as given to api.idempotency_begin
 * @param {text} pKey - as given to api.idempotency_begin
 * @param {integer} pStatus - HTTP status of the answer
 * @param {jsonb} pHeader - headers of the answer
 * @param {text} pBody - body of the answer
 * @return {void}
 * @since 1.2.52
 */
CREATE OR REPLACE FUNCTION api.idempotency_complete (
  pScope        text,
  pKey          text,
  pStatus       integer,
  pHeader       jsonb DEFAULT null,
  pBody         text DEFAULT null
) RETURNS       void
AS $$
BEGIN
  IF pStatus IS NULL OR pStatus NOT BETWEEN 100 AND 599 THEN
    RAISE EXCEPTION 'api.idempotency_complete: status must be an HTTP status';
  END IF;

  IF octet_length(pHeader::text) > 16384 OR octet_length(pBody) > 1048576 THEN
    RAISE EXCEPTION 'api.idempotency_complete: the answer is too large to keep (header 16 KiB, body 1 MiB)';
  END IF;

  UPDATE gateway.idempotency i
     SET status = pStatus, header = pHeader, body = pBody
   WHERE i.userid = GatewayIdempotencyOwner() AND i.scope = pScope AND i.key = pKey AND i.status IS NULL;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'api.idempotency_complete: the key is not claimed in this transaction';
  END IF;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

-- reached only through daemon.call (owned by kernel): no other role calls it directly
REVOKE ALL ON FUNCTION api.idempotency_complete(text, text, integer, jsonb, text) FROM PUBLIC;

SELECT RegisterGatewayFunction('idempotency_begin(text,text,text,integer,integer)', 'session');
SELECT RegisterGatewayFunction('idempotency_complete(text,text,integer,jsonb,text)', 'session');

COMMIT;
