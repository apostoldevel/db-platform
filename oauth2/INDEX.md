# oauth2

> Platform module #2 | Loaded by `create.psql` line 2

OAuth2 infrastructure for client/audience management. Stores providers, applications, issuers, algorithms, and audiences (OAuth2 clients). Provides the foundation for authentication tokens -- actual token handling is done by the `admin` module's session system.

## Dependencies

| Depends on | Depended by |
|------------|-------------|
| `kernel` | `admin` (uses audiences for login/session creation) |

## Schemas Used

| Schema | Usage |
|--------|-------|
| `oauth2` | All tables (provider, application, issuer, algorithm, audience) |
| `kernel` | Views and functions |

## Tables

| Table | Description | Key Columns |
|-------|-------------|-------------|
| `oauth2.provider` | OAuth2 providers (internal/external) | `id serial PK`, `type char` (I/E), `code text UNIQUE(type,code)` |
| `oauth2.application` | Application types | `id serial PK`, `type char` (S=Service/W=Web/N=Native), `code text` |
| `oauth2.issuer` | Token issuers | `id serial PK`, `provider int FK`, `code text UNIQUE(provider,code)` |
| `oauth2.algorithm` | Hashing algorithms | `id serial PK`, `code text` (HS256, etc.), `name text` (pgcrypto name) |
| `oauth2.audience` | OAuth2 clients | `id serial PK`, `provider int FK`, `application int FK`, `algorithm int`, `code text`, `secret text`, `hash text`, `authorization_challenge boolean` (1.2.48: may use `daemon.authorization_challenge`), `public_client boolean` (1.2.46: not authenticated by its secret — see `daemon.token`; not the same notion as `IsPublicClientSession`, which reads the application type) |
| `oauth2.provider_claim` | Claim mapping for an external provider (no row = OpenID Connect names) | `provider int PK FK`, `claims jsonb`, `email_trusted boolean`, `updated timestamptz` |

## Views

### kernel schema

| View | Source | Grants |
|------|--------|--------|
| `Provider` | `oauth2.provider` | `administrator` |
| `Application` | `oauth2.application` | `administrator` |
| `Issuer` | `oauth2.issuer` | `administrator` |
| `Algorithm` | `oauth2.algorithm` | `administrator` |
| `Audience` | `oauth2.audience` | `administrator` |

## Functions

### kernel schema -- CRUD

| Function | Returns | Purpose |
|----------|---------|---------|
| `AddProvider(pType, pCode, pName)` | `integer` | Create provider (admin only) |
| `GetProvider(pCode)` | `integer` | Lookup ID by code |
| `GetProviderCode(pId)` | `text` | Lookup code by ID |
| `GetProviderType(pId)` | `char` | Get provider type |
| `AddApplication(pType, pCode, pName)` | `integer` | Create application (admin only) |
| `GetApplication(pCode)` | `integer` | Lookup ID by code |
| `GetApplicationCode(pId)` | `text` | Lookup code by ID |
| `AddIssuer(pProvider, pCode, pName)` | `integer` | Create issuer (admin only) |
| `GetIssuer(pCode)` | `integer` | Lookup ID by code |
| `GetIssuerCode(pId)` | `text` | Lookup code by ID |
| `AddAlgorithm(pCode, pName)` | `integer` | Create algorithm (admin only) |
| `GetAlgorithm(pCode)` | `integer` | Lookup ID by code |
| `GetAlgorithmCode(pId)` | `text` | Lookup code by ID |
| `GetAlgorithmName(pId)` | `text` | Get pgcrypto name |
| `CreateAudience(pProvider, pApplication, pAlgorithm, pCode, pSecret, pName)` | `integer` | Create audience (hashes secret with md5 salt) |
| `GetAudience(pCode)` | `integer` | Lookup ID by code |
| `GetInternalAudience(pCode)` | `integer` | Lookup ID by code, internal providers only — `oauth2.audience` is unique by (provider, code) |
| `SetAudiencePublicClient(pCode, pPublic DEFAULT true)` | `boolean` | Set or clear `public_client` of an internal provider's client; administrator or kernel; true when found (1.2.46) |
| `SetAudienceAuthorizationChallenge(pCode, pEnabled DEFAULT true)` | `boolean` | Set or clear `authorization_challenge` of an internal provider's client; administrator or kernel; true when found (1.2.48) |
| `GetAudienceCode(pId)` | `text` | Lookup code by ID |

All Add/Create functions require `administrator` role or `kernel` session_user.

## File Manifest

| File | In create | In update | Purpose |
|------|:---------:|:---------:|---------|
| `table.sql` | yes | no | 5 tables with indexes and comments |
| `view.sql` | yes | yes | 5 kernel-schema views |
| `routine.sql` | yes | yes | 17 CRUD functions |
| `create.psql` | - | - | Includes: table, view, routine |
| `update.psql` | - | - | Includes: view, routine |
