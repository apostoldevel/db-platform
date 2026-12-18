--------------------------------------------------------------------------------
-- OAUTH 2.0 -------------------------------------------------------------------
--------------------------------------------------------------------------------

--------------------------------------------------------------------------------
-- oauth2.provider -------------------------------------------------------------
--------------------------------------------------------------------------------

CREATE TABLE oauth2.provider (
    id          serial PRIMARY KEY,
    type        char NOT NULL,
    code        text NOT NULL,
    name        text,
    CHECK (type IN ('I', 'E'))
);

COMMENT ON TABLE oauth2.provider IS 'OAuth 2.0 provider. Represents an internal or external identity provider used for authentication.';

COMMENT ON COLUMN oauth2.provider.id IS 'Primary key, auto-generated.';
COMMENT ON COLUMN oauth2.provider.type IS 'Provider kind: "I" — internal (platform itself); "E" — external (Google, Yandex, etc.).';
COMMENT ON COLUMN oauth2.provider.code IS 'Unique machine-readable identifier within the same type (e.g. "google", "yandex").';
COMMENT ON COLUMN oauth2.provider.name IS 'Human-readable display name.';

CREATE UNIQUE INDEX ON oauth2.provider (type, code);

CREATE INDEX ON oauth2.provider (type);
CREATE INDEX ON oauth2.provider (code);
CREATE INDEX ON oauth2.provider (code text_pattern_ops);

--------------------------------------------------------------------------------
-- oauth2.application ----------------------------------------------------------
--------------------------------------------------------------------------------

CREATE TABLE oauth2.application (
    id          serial PRIMARY KEY,
    type        char NOT NULL,
    code        text NOT NULL,
    name        text,
    CHECK (type IN ('S', 'W', 'N'))
);

COMMENT ON TABLE oauth2.application IS 'Registered client application. Each application represents an OAuth 2.0 client that may request tokens.';

COMMENT ON COLUMN oauth2.application.id IS 'Primary key, auto-generated.';
COMMENT ON COLUMN oauth2.application.type IS 'Application kind: "S" — service (machine-to-machine); "W" — web (browser-based); "N" — native (mobile/desktop).';
COMMENT ON COLUMN oauth2.application.code IS 'Unique machine-readable identifier within the same type.';
COMMENT ON COLUMN oauth2.application.name IS 'Human-readable display name.';

CREATE UNIQUE INDEX ON oauth2.application (type, code);

CREATE INDEX ON oauth2.application (type);
CREATE INDEX ON oauth2.application (code);
CREATE INDEX ON oauth2.application (code text_pattern_ops);

--------------------------------------------------------------------------------
-- oauth2.issuer ---------------------------------------------------------------
--------------------------------------------------------------------------------

CREATE TABLE oauth2.issuer (
    id          serial PRIMARY KEY,
    provider    integer NOT NULL REFERENCES oauth2.provider,
    code        text NOT NULL,
    name        text
);

COMMENT ON TABLE oauth2.issuer IS 'JWT token issuer. Identifies who signs and issues tokens, scoped to a specific provider.';

COMMENT ON COLUMN oauth2.issuer.id IS 'Primary key, auto-generated.';
COMMENT ON COLUMN oauth2.issuer.provider IS 'Reference to the owning OAuth 2.0 provider.';
COMMENT ON COLUMN oauth2.issuer.code IS 'Unique issuer identifier within the provider (typically a URL, e.g. "https://accounts.google.com").';
COMMENT ON COLUMN oauth2.issuer.name IS 'Human-readable display name.';

CREATE UNIQUE INDEX ON oauth2.issuer (provider, code);

CREATE INDEX ON oauth2.issuer (provider);
CREATE INDEX ON oauth2.issuer (code);
CREATE INDEX ON oauth2.issuer (code text_pattern_ops);

--------------------------------------------------------------------------------
-- oauth2.algorithm ------------------------------------------------------------
--------------------------------------------------------------------------------

CREATE TABLE oauth2.algorithm (
    id          serial PRIMARY KEY,
    code        text NOT NULL,
    name        text
);

COMMENT ON TABLE oauth2.algorithm IS 'Hashing/signing algorithm. Used to specify how audience secrets are hashed and tokens are signed.';

COMMENT ON COLUMN oauth2.algorithm.id IS 'Primary key, auto-generated.';
COMMENT ON COLUMN oauth2.algorithm.code IS 'Short algorithm code (e.g. "HS256", "RS256").';
COMMENT ON COLUMN oauth2.algorithm.name IS 'Algorithm name as recognized by pgcrypto (e.g. "md5", "bf").';

CREATE INDEX ON oauth2.algorithm (code);

--------------------------------------------------------------------------------
-- oauth2.audience -------------------------------------------------------------
--------------------------------------------------------------------------------

CREATE TABLE oauth2.audience (
    id          serial PRIMARY KEY,
    provider    integer NOT NULL REFERENCES oauth2.provider,
    application integer NOT NULL REFERENCES oauth2.application,
    algorithm   integer NOT NULL,
    code        text NOT NULL,
    secret      text NOT NULL,
    hash        text NOT NULL,
    name        text,
    public_client boolean NOT NULL DEFAULT false,
    authorization_challenge boolean NOT NULL DEFAULT false,
    challenge_registration  boolean NOT NULL DEFAULT false
);

COMMENT ON TABLE oauth2.audience IS 'JWT audience (OAuth 2.0 client credentials). Binds a provider and application together with a client_id/client_secret pair.';

COMMENT ON COLUMN oauth2.audience.id IS 'Primary key, auto-generated.';
COMMENT ON COLUMN oauth2.audience.provider IS 'Reference to the OAuth 2.0 provider that authenticates this audience.';
COMMENT ON COLUMN oauth2.audience.application IS 'Reference to the client application this audience belongs to.';
COMMENT ON COLUMN oauth2.audience.algorithm IS 'Hashing algorithm used to produce the secret hash.';
COMMENT ON COLUMN oauth2.audience.code IS 'Client identifier (client_id), unique within the provider.';
COMMENT ON COLUMN oauth2.audience.secret IS 'Client secret in plain text (used for token signing/verification).';
COMMENT ON COLUMN oauth2.audience.hash IS 'Bcrypt/md5-crypt hash of the secret for credential verification.';
COMMENT ON COLUMN oauth2.audience.name IS 'Human-readable display name.';
COMMENT ON COLUMN oauth2.audience.public_client IS 'Public client (RFC 6749 §2.1): not authenticated by its secret. Such a client exchanges an authorization code only with PKCE and refreshes tokens; every other grant is refused to it.';
COMMENT ON COLUMN oauth2.audience.authorization_challenge IS 'The client may sign a user in with a one-time code sent by SMS (daemon.authorization_challenge). Off by default.';
COMMENT ON COLUMN oauth2.audience.challenge_registration IS 'Allows registration by SMS when authorization challenges and the registration hooks are enabled. Off by default.';

CREATE UNIQUE INDEX ON oauth2.audience (provider, code);

CREATE INDEX ON oauth2.audience (provider);
CREATE INDEX ON oauth2.audience (code);
CREATE INDEX ON oauth2.audience (code text_pattern_ops);

--------------------------------------------------------------------------------
-- oauth2.provider_claim -------------------------------------------------------
--------------------------------------------------------------------------------

CREATE TABLE oauth2.provider_claim (
    provider      integer PRIMARY KEY REFERENCES oauth2.provider(id) ON DELETE CASCADE,
    claims        jsonb NOT NULL,
    email_trusted boolean NOT NULL DEFAULT false,
    updated       timestamptz NOT NULL DEFAULT Now()
);

COMMENT ON TABLE oauth2.provider_claim IS 'Claim mapping for an external identity provider. A provider with no row here is read by the OpenID Connect claim names, which is correct for every provider that follows the specification.';

COMMENT ON COLUMN oauth2.provider_claim.provider IS 'External provider this rule belongs to.';
COMMENT ON COLUMN oauth2.provider_claim.claims IS 'Mapping {"<account field>": "<claim name in the token>"}, e.g. {"email": "default_email", "given_name": "first_name"}. Only the fields whose names differ from the OpenID Connect ones need an entry. The phone number is read only when one of the keys "phone", "phone_trusted", "phone_required" is present. The entry "phone" may be a JSON array, the path to a nested claim (e.g. ["default_phone", "number"]). Two boolean keys set the phone policy: "phone_trusted" -- a number counts as confirmed when the token carries no phone_number_verified claim; "phone_required" -- a login whose token carries no confirmed number is refused.';
COMMENT ON COLUMN oauth2.provider_claim.email_trusted IS 'Whether an address from this provider counts as verified when the token carries no email_verified claim of its own. Yandex, for one, never sends that claim; without this flag its users can never be linked to an existing account by address. Turn it on only for a provider that verifies the address itself — it is what allows a token to reach an account that already exists.';
COMMENT ON COLUMN oauth2.provider_claim.updated IS 'When the rule was last changed.';
