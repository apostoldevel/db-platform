--------------------------------------------------------------------------------
-- P00000046 -------------------------------------------------------------------
--------------------------------------------------------------------------------
-- N-1: expand; old binary: keeps working for every request it can make today
-- (see below). A client that already sends PKCE through an old front, which
-- drops code_challenge, gets invalid_grant for its code_verifier until the front
-- is updated: a verifier for a code issued without a challenge is refused.
--
-- Proof Key for Code Exchange (RFC 7636, method S256) and public clients.
--
-- db.oauth2.code_challenge holds the S256 challenge sent with the authorization
-- request. It lives on the same row as redirect_uri, which the authorization code
-- already points at, and daemon.token compares the code_verifier with it.
--
-- oauth2.audience.public_client marks a client that cannot keep a secret (an
-- application installed on a user's device). Off for every existing client.
--
-- daemon.authorization_code gets a trailing parameter, code_challenge. A
-- different argument count makes an overload rather than a replacement, and two
-- functions both callable with ten arguments would make every such call
-- ambiguous. The ten-argument function is dropped and the eleven-argument one
-- created in one transaction, so a caller never finds neither: the new parameter
-- defaults to NULL, and a caller that still passes ten arguments is served by
-- the new function unchanged. Install the matching token exchange in the
-- same transaction, using definitions for this schema version. The current
-- daemon routines load after the pending patches.
-- After this patch, \df daemon.authorization_code shows one row.
--
-- Kernel phase, no \connect, no session, repeatable.
--------------------------------------------------------------------------------

\set ON_ERROR_STOP on

-- db.oauth2 gets a row at every sign-in and oauth2.audience is read at every
-- token request. Adding a column is a catalogue change, but it still takes an
-- ACCESS EXCLUSIVE lock, which waits behind any open transaction on the table and
-- holds every later query on it while it waits. Hence short attempts: 300 ms for
-- the lock at most, then half a second of rest, up to 40 times (about 30 s); after
-- that the patch fails and is run again.

DO $$
DECLARE
  nTry          integer := 0;
BEGIN
  LOOP
    nTry := nTry + 1;

    BEGIN
      SET LOCAL lock_timeout = '300ms';

      ALTER TABLE db.oauth2 ADD COLUMN IF NOT EXISTS code_challenge text;
      ALTER TABLE oauth2.audience ADD COLUMN IF NOT EXISTS public_client boolean NOT NULL DEFAULT false;

      COMMENT ON COLUMN db.oauth2.code_challenge IS 'PKCE code challenge (RFC 7636, method S256): BASE64URL(SHA-256(code_verifier)). NULL when the authorization request carried none.';
      COMMENT ON COLUMN oauth2.audience.public_client IS 'Public client (RFC 6749 §2.1): not authenticated by its secret. Such a client exchanges an authorization code only with PKCE and refreshes tokens; every other grant is refused to it.';

      EXIT;
    EXCEPTION
    WHEN lock_not_available THEN
      IF nTry >= 40 THEN
        RAISE;
      END IF;
    END;

    PERFORM pg_sleep(0.5);
  END LOOP;
END
$$;

-- Run with ON_ERROR_STOP (migrate.sh does): without it a failed statement in
-- the included file turns the COMMIT below into a silent ROLLBACK.

BEGIN;

SET LOCAL lock_timeout = '10s';

DROP FUNCTION IF EXISTS daemon.authorization_code(varchar, text, text, text, text, text, text, inet, boolean, integer);

\ir 'pkce-v1.2.46.psql'

COMMIT;
