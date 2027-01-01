# daemon

> Platform module #12 | Loaded by `create.psql` line 12

Server-side functions in the `daemon` schema for the C++ application layer. Handles JWT validation, OAuth2 token exchange (6 grant types), session open/close, signed request verification, and event observer dispatch. No tables or views — pure function library called by the C++ workers.

## Dependencies

| Depends on | Depended by |
|------------|-------------|
| `kernel`, `oauth2`, `admin` (sessions/tokens/auth), `api` (route lookup), `log` | C++ Workers: AuthServer, AppServer, MessageServer |

## Schemas Used

| Schema | Usage |
|--------|-------|
| `daemon` | All functions (~16) |

## Tables

None.

## Views

None.

## Functions

### Error Journal (1.2.59)

| Function | Returns | Purpose |
|----------|---------|---------|
| `WriteRequestError(pSession, pCode, pMessage, pContext)` | `void` | Called by every `daemon.*` error handler: writes the E and D rows under the session the request entered (or none), then leaves the connection without an identity and with access checks on |

### Token Validation

| Function | Returns | Purpose |
|----------|---------|---------|
| `daemon.validation(pToken)` | `json` | Validate JWT access token; returns error JSON on failure |
| `daemon.refresh_token(pToken, pRefresh)` | `json` | Validate and refresh JWT tokens |
| `daemon.identifier(pToken, pValue)` | `json` | Check identifier (username/email/phone); returns user profile + status |

### Session Management

| Function | Returns | Purpose |
|----------|---------|---------|
| `daemon.session_open(pToken, pAgent, pHost)` | `json` | Open session from JWT token |
| `daemon.session_close(pToken, pCloseAll, pMessage)` | `json` | Close session(s); pCloseAll closes all user sessions |
| `daemon.session_revoke(pToken, pTokenTypeHint)` | `json` | RFC 7009 revocation (1.2.32): an access, refresh or id token found live by its hash (a rotated refresh token inside `RefreshTokenReuseWindow` too) closes its session via `SessionClose` — no ACL check, the right to revoke is holding the token → `{"revoked": true}`; not found → `{"revoked": false}`, no error; a session `SessionClose` does not close → an error object, the token is not reported revoked; the hint is not used |
| `daemon.authorize(pSession, pAgent, pHost)` | `json` | Authorize session code → access token + expiry |
| `daemon.authorization_code(pSession, pClientId, pRedirectURI, pScope, pState, pAccessType, pAgent, pHost, pConsent, pMaxAge, pCodeChallenge)` | `json` | Issue an authorization code to a client for an already signed-in user (GET `/oauth2/authorize` with a live session). Internal providers only, only for clients whose application is of type `'W'`/`'N'` (a service client has no browser) — otherwise `unauthorized_client` — and only when the user's consent covers the requested scopes, otherwise `consent_required`. `pConsent := true` records the consent answered on the consent screen. `pCodeChallenge` (1.2.46, default `NULL`) — the PKCE S256 challenge (43 base64url characters, else `invalid_request`), stored in `db.oauth2.code_challenge`; a client flagged `public_client` is refused a code without one (`invalid_request`). The method is checked by the caller: only S256 exists |
| `daemon.authorization_challenge(pClientId, pPayload, pAgent, pHost)` | `json` | Sign-in with a one-time code sent by SMS (1.2.48), two steps told apart by `auth_session` in `pPayload`. Step 1 (`response_type=code`, `scope`, `code_challenge` + `code_challenge_method=S256`, `login_hint` = phone of 10–12 digits — all required, else `400 invalid_request`, an unknown scope `400 invalid_scope`; optional `hashcode` of 11 characters) → `403 insufficient_authorization` with `auth_session` and `expires_in` for any number; the code goes only to a phone verified in a profile of the requested scope. Step 2 (`auth_session`, `otp`) → `200 {"authorization_code"}`, bound to the client and the challenge, no `redirect_uri`, offline; wrong code `403 insufficient_authorization`; unknown/expired/spent/other client's/out of attempts `400 invalid_session`. Only a client flagged `oauth2.audience.authorization_challenge` (`W`/`N`), else `400 unauthorized_client`; unknown client `401 invalid_client`. Limits per phone hash (any number) and per address → `429 slow_down` + `retry_after`; registry `CONFIG\OAuth2\Challenge`: `Interval` 60, `PerHour` 5, `PerDay` 10, `HostPerHour` 20, `Attempts` 5, `Lifetime` 300, `Length` 6 (4–9; below 4 reads 4, above 9 reads 9; with `Length` < 6 `Attempts` is at most 3); missing or ≤ 0 reads the default. Hook `kernel.ChallengeFixedCode(pPhone text, pUserId uuid) RETURNS text` (1.2.65, optional, not shipped; the configuration defines it): for an existing user's number a non-empty answer is the code of step 1 — no SMS is sent, the limits, `Attempts` and `Lifetime` stay as above; `NULL`, an empty string, a wrong-length answer, an error or no hook — the usual random code (the fixed code is the same in every session: only for a number with no real account). Never asked for a registration. Answers `{"code", "body"[, "retry_after"]}`; an exception — the `{"error": …}` envelope. Rows in `db.auth_challenge`, hashes only |
| `daemon.login(pToken, pAgent, pHost, pScope)` | `json` | OAuth2 JWT Bearer login for an external provider; claim names come from `oauth2.provider_claim` (no rule = OpenID Connect names), auto-creates user/profile. Links to an existing account by e-mail only where the provider confirmed the address |

### OAuth2 Token Endpoint

`daemon.token(pClientId, pSecret, pPayload, pAgent, pHost)` → `json`

Core OAuth2 token endpoint supporting 7 grant types:

| Grant Type | Purpose |
|------------|---------|
| `authorization_code` | Exchange auth code for tokens |
| `refresh_token` | Refresh access token |
| `password` | Username/password authentication |
| `ticket` | Recovery ticket exchange |
| `client_credentials` | Service account authentication |
| `urn:ietf:params:oauth:grant-type:jwt-bearer` | JWT bearer assertion |
| `urn:ietf:params:oauth:grant-type:token-exchange` | Token exchange with subject token |

**Client authentication (1.2.46).** An empty `pSecret` is `400 invalid_request` for a client without `oauth2.audience.public_client`;
a wrong one — `401 unauthorized_client`. A client flagged public may omit the secret (one it sends is still checked) and is limited
to `authorization_code` and `refresh_token`; every other grant, JWT bearer included, is `400 unauthorized_client`.

**PKCE (RFC 7636, S256).** `authorization_code` reads `code_verifier` from `pPayload`. A code issued with a challenge needs a verifier
of 43–128 characters `[A-Za-z0-9._~-]` whose `BASE64URL(SHA-256)` equals it; a verifier for a code issued without a challenge, and
a code without a challenge redeemed by a public client, are refused too — all `400 invalid_grant`.

**`redirect_uri` (1.2.48).** Required only when the code carries one, and then identical (RFC 6749 §4.1.3); a code issued
without one (`daemon.authorization_challenge`; `password`/`ticket` without `redirect_uri`) needs none, and a value sent for it is not compared.

### API Fetch Methods

| Function | Returns | Purpose |
|----------|---------|---------|
| `daemon.unauthorized_fetch(pMethod, pPath, pPayload, pAgent, pHost)` | `SETOF json` | Unauthenticated API request: runs as nobody — the session, user, client and access mode left on the connection are cleared before dispatch |
| `daemon.authorized_fetch(pUsername, pPassword, pMethod, pPath, ...)` | `SETOF json` | API request with username/password |
| `daemon.session_fetch(pSession, pSecret, pMethod, pPath, ...)` | `SETOF json` | API request with session code + secret |
| `daemon.signed_fetch(pMethod, pPath, pJson, pSession, pNonce, pSignature, ...)` | `SETOF json` | HMAC-SHA256 signed request with nonce/time window validation |
| `daemon.fetch(pToken, pMethod, pPath, pPayload, ...)` | `SETOF json` | API request with JWT Bearer token |

### `/api/v2` road (1.2.31)

One request is one transaction: `begin` → `call` × n → `end`. The verified identity lives in
`gateway.request` (kernel only), not in the `current.*` GUCs the `daemon` connection can set.

| Function | Returns | Purpose |
|----------|---------|---------|
| `daemon.begin(pToken, pAgent, pHost, pMethod, pPath, pPayload, pRequestId)` | `record (authorized, userid, status, error, message)` | `ResetGatewayVars` → `TokenValidation` → `SessionIn` → context at the transaction level → the route guard (`QueryPath`/`GetEndpoint`; path must start `/api/v2/`, no dot segment, `%` or `//`; no route = refusal). A token the database does not accept is always 401. Drops request rows of transactions that committed without `end`. Never raises: a refusal is `authorized = false` with status and catalogue code (`ERR-403-010` for a route), already journalled — commit, no `end` |
| `daemon.call(pFunction, pArgs jsonb)` | `SETOF json` | One `api.<fn>` from the allow list (`gateway.function`), form chosen by keys (parameter names without `p`; absent key → default, JSON null → NULL; a value is cast to the parameter's type without a length — `bit`, `character` are not cut to one); context restored from `gateway.request` before and saved after; level administrator → `IsAdmin()`. Raises on a refusal (`ERR-403-011/012/013`; `ERR-403-011` also after `daemon.signout`, since 1.2.50) and on the function's error. A form registered with `pEndsSession` (1.2.51) may end the request's own session: accepted when that session no longer exists and neither another session nor another user is in place; the request's context is then cleared as by `daemon.signout` |
| `daemon.end(pStatus, pMessage)` | `record (log_id, status, error, message)` | Records a rejected old password after rollback, completes the journal line (status never rewritten; from `pMessage` only when `pStatus` is NULL), `UpdateSessionStats` below 400, drops the request row |
| `daemon.signout(pCloseAll = false)` | `boolean` | Signs out of the session of the open request (1.2.50): `SessionOut` on the session the token was verified for (closes it, revokes its tokens; `pCloseAll` — every session of the user); after it `daemon.call` refuses (`ERR-403-011`), `daemon.end` completes the journal line. Raises when no request is open or it is already signed out (`ERR-403-011`). The `/api/v2` road of `api.signout`, which `daemon.call` refuses |
| `daemon.error(pCode, pLocale)` | `SETOF json` | A catalogue entry without a session |
| `daemon.routes(pVersion = 'v2')` | `SETOF record (path, method)` | The routes of a version — what a module checks before announcing a prefix |

### Event System

| Function | Returns | Purpose |
|----------|---------|---------|
| `daemon.observer(pPublisher, pSession, pIdentity, pData, pAgent, pHost)` | `json` | Event listener dispatcher; validates session, calls EventListener. A warm connection is reused only when it carries this session and its user; the access mode is set for that user on every event |
| `daemon.init_listen()` | `void` | Initialize all listeners |

## File Manifest

| File | In create | In update | Purpose |
|------|:---------:|:---------:|---------|
| `daemon.sql` | yes | yes | All ~15 daemon functions |
| `create.psql` | - | - | Includes daemon.sql |
| `update.psql` | - | - | Includes daemon.sql |

For SMS registration the first successful code check opens the `CONFIG\OAuth2\Challenge` interval setting
`RegistrationWindow` (30 minutes by default). The response reports the remaining session lifetime.
Repeating the code check within the original code lifetime returns the same deadline.

Step 3 of SMS registration takes `registration.name` as a string of 1 to 100 characters after trimming, or as an
object with a non-empty `first` and an optional `last`; anything else is `400 invalid_request`. The hook
`kernel.ChallengeRegistration` receives the name as sent. A 4xx refusal of the hook (for example an e-mail address
that belongs to another account) is `400 invalid_request` with `error_code` and `error_description`; the work of the
hook is undone, the session stays verified and the step can be repeated without another code.
