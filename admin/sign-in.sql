-- A NULL network holds only the account's failures without a client address.
CREATE TABLE IF NOT EXISTS db.signin_failure (
    userid        uuid NOT NULL REFERENCES db.user(id) ON DELETE CASCADE,
    network       cidr,
    failures      integer NOT NULL,
    locked_until  timestamptz,
    attempts      timestamptz[] NOT NULL
);

-- Neither a host nor an IPv6 /64 can be the default IPv4 route.
CREATE UNIQUE INDEX IF NOT EXISTS signin_failure_network
    ON db.signin_failure (userid, (coalesce(network, '0.0.0.0/0'::cidr)));
