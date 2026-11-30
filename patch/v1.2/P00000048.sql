--------------------------------------------------------------------------------
-- P00000048 -------------------------------------------------------------------
--------------------------------------------------------------------------------
-- N-1: expand; old binary: unaffected. Nothing existing reads the new table or
-- the new column.
--
-- Sign-in with a one-time code sent by SMS (daemon.authorization_challenge).
--
-- oauth2.audience.authorization_challenge marks a client allowed to use it, set
-- by SetAudienceAuthorizationChallenge. Off for every existing client.
--
-- db.auth_challenge holds one row per code request: hashes of the auth_session,
-- of the phone number and of the code, the PKCE challenge the authorization code
-- will be bound to, attempts and the expiry. The rows also count requests per
-- number and per client address.
--
-- daemon.authorization_challenge is new and daemon.token keeps its signature:
-- both come with update.psql, which migrate.sh runs after the patches.
--
-- Kernel phase, no \connect, no session, repeatable.
--------------------------------------------------------------------------------

-- oauth2.audience is read at every token request. Adding a column with a
-- constant default is a catalogue change, but it still takes an ACCESS EXCLUSIVE
-- lock, which waits behind any open transaction on the table and holds every
-- later query on it while it waits. Hence short attempts: 300 ms for the lock at
-- most, then half a second of rest, up to 40 times (about 30 s); after that the
-- patch fails and is run again.

DO $$
DECLARE
  nTry          integer := 0;
BEGIN
  LOOP
    nTry := nTry + 1;

    BEGIN
      SET LOCAL lock_timeout = '300ms';

      ALTER TABLE oauth2.audience ADD COLUMN IF NOT EXISTS authorization_challenge boolean NOT NULL DEFAULT false;

      COMMENT ON COLUMN oauth2.audience.authorization_challenge IS 'The client may sign a user in with a one-time code sent by SMS (daemon.authorization_challenge). Off by default.';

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

--------------------------------------------------------------------------------
-- db.auth_challenge -----------------------------------------------------------
--------------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS db.auth_challenge (
    id              bigserial PRIMARY KEY,
    session_hash    text NOT NULL,
    audience        integer NOT NULL REFERENCES oauth2.audience(id) ON DELETE CASCADE,
    phone_hash      text NOT NULL,
    userid          uuid REFERENCES db.user(id) ON DELETE CASCADE,
    code_hash       text,
    code_challenge  text NOT NULL,
    scopes          text[] NOT NULL,
    host            inet,
    attempts        integer NOT NULL DEFAULT 0,
    created         timestamptz NOT NULL DEFAULT Now(),
    expires         timestamptz NOT NULL,
    spent           timestamptz
);

COMMENT ON TABLE db.auth_challenge IS 'Sign-in by a one-time code sent by SMS (daemon.authorization_challenge): one row per code request. Rows also count code requests per phone number and per client address. Nothing secret is stored in the clear.';

COMMENT ON COLUMN db.auth_challenge.id IS 'Auto-increment identifier.';
COMMENT ON COLUMN db.auth_challenge.session_hash IS 'SHA-256 (hex) of the auth_session handed to the client.';
COMMENT ON COLUMN db.auth_challenge.audience IS 'OAuth 2.0 client (audience) that requested the code; only it may complete the sign-in.';
COMMENT ON COLUMN db.auth_challenge.phone_hash IS 'HMAC-SHA-256 (hex) of the normalised phone number, kept for every request whether or not the number belongs to a user.';
COMMENT ON COLUMN db.auth_challenge.userid IS 'User the code was sent to; NULL when no code was sent (the number is unknown or not verified).';
COMMENT ON COLUMN db.auth_challenge.code_hash IS 'HMAC-SHA-256 (hex) of the one-time code, salted with session_hash; NULL when no code was sent.';
COMMENT ON COLUMN db.auth_challenge.code_challenge IS 'PKCE code challenge (RFC 7636, method S256) the authorization code will be bound to.';
COMMENT ON COLUMN db.auth_challenge.scopes IS 'Requested scope codes the authorization code will carry.';
COMMENT ON COLUMN db.auth_challenge.host IS 'Client IP address of the code request.';
COMMENT ON COLUMN db.auth_challenge.attempts IS 'Wrong codes entered so far.';
COMMENT ON COLUMN db.auth_challenge.created IS 'When the code was requested.';
COMMENT ON COLUMN db.auth_challenge.expires IS 'When the code and the auth_session stop being accepted.';
COMMENT ON COLUMN db.auth_challenge.spent IS 'When a right code was entered; the auth_session is not accepted again.';

CREATE UNIQUE INDEX IF NOT EXISTS auth_challenge_session_hash_idx ON db.auth_challenge (session_hash);

CREATE INDEX IF NOT EXISTS auth_challenge_phone_hash_created_idx ON db.auth_challenge (phone_hash, created);
CREATE INDEX IF NOT EXISTS auth_challenge_host_created_idx ON db.auth_challenge (host, created);
CREATE INDEX IF NOT EXISTS auth_challenge_created_idx ON db.auth_challenge (created);
CREATE INDEX IF NOT EXISTS auth_challenge_audience_idx ON db.auth_challenge (audience);
CREATE INDEX IF NOT EXISTS auth_challenge_userid_idx ON db.auth_challenge (userid);
