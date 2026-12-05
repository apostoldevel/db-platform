# gateway

> Platform module #28 | Loaded by `create.psql` line 28 (last — depends on `admin`, `exception`, `api`)

The database half of the **GatewayAPI** module — the `/api/v2` gateway of track A. Keeps the
registry of module instances the gateway workers route to, journals their state transitions,
tells every worker about a transition with `pg_notify('gateway', …)`, and carries the three
`api.*` wrappers a module behind a connection pool calls instead of the C++ worker's
`api.authorize` / `api.run`. The schema lives in the platform next to the public C++ module.

**No OAuth2 identity of its own:** the modules authenticate the control socket with a
`client_credentials` token of the project's existing `service-<domain>` audience. A separate
`gateway-<domain>` audience existed in an early design and was dropped.

## Dependencies

| Depends on | Depended by |
|------------|-------------|
| `admin` (`Authorize`), `exception` (`ParseMessage`), `api` (`db.api_log`, `AddApiLog`) | the GatewayAPI C++ worker (writes `gateway.node`), the Go `/api/v2` modules (`api.authorize_local` → work → `api.log_request`) |

## Schemas Used

| Schema | Usage |
|--------|-------|
| `gateway` | Own schema. 5 tables, 1 view, 2 trigger functions. USAGE: `kernel`, `administrator`, `daemon`, `apibot` |
| `api` | 3 wrapper functions, EXECUTE `apibot`; 2 idempotency functions, reached through `daemon.call` only (no EXECUTE for PUBLIC since 1.2.53) |

## Tables

| Table | Description | Key Columns |
|-------|-------------|-------------|
| `gateway.node` | One row per registered `/api/v2` module instance; written only by the GatewayAPI worker holding the instance's control socket, only on a state transition (`seen` moves once per heartbeat interval). Rows are never deleted by the database | `module text`, `instance text` (PK together), `address text` (data plane host:port), `prefixes text[]`, `state text` CHECK ready/draining/suspect/offline/overloaded, `capacity int`, `worker int` (pid), `registered`, `seen`, `updated timestamptz`, `node text` (P00000032: identity of the holding gateway process across pods — a pid repeats between them; NULL on a row inserted by a binary that does not write it) |
| `gateway.log` | Journal of transitions, one row per INSERT / state UPDATE / DELETE on `gateway.node`, written by the trigger | `id bigserial PK`, `datetime`, `module`, `instance`, `state_from`, `state_to`, `worker`, `reason text` (from the session GUC `gateway.reason`), `node text` (P00000032: the row's `node` at the transition — the holder, like `worker`) |
| `gateway.request` (1.2.31, UNLOGGED) | One `/api/v2` request opened by `daemon.begin` and not yet closed by `daemon.end`: the verified identity `daemon.call` restores the context from. Only `kernel` reads or writes it; a rolled-back transaction takes its row with it | `pid int`, `xid bigint` (PK together: `pg_backend_pid()`, `txid_current()`), `session`, `context jsonb`, `method`, `path`, `agent`, `host inet`, `request_id uuid`, `started`, `log bigint` (`db.api_log`) |
| `gateway.function` (1.2.31) | Allow list of `daemon.call` — closed by default | `signature text PK` (`name(type, …)` without the schema), `name`, `level` CHECK session / administrator |
| `gateway.idempotency` (1.2.52) | The answers of `/api/v2` POST requests under their `Idempotency-Key`, shared by every instance of a module. A row is claimed and completed in the transaction of the action it guards; written only by `api.idempotency_begin` / `api.idempotency_complete`; no grant to any role but `kernel`. A claim committed without an answer is refused by the constraint trigger `t_idempotency_completed` | `userid, scope, key` (PK; `userid` = the owner, `GatewayIdempotencyOwner()`: `current_userid()`, for a shared account — `db.user.readonly` — a name derived from the user and the session), `hash` (digest of the request body), `status`, `header jsonb`, `body`, `created`, `expires` (index) |

Grants: `daemon`, `apibot` — `SELECT, INSERT, UPDATE, DELETE` on `node`, `SELECT, INSERT` on `log`,
USAGE on `log_id_seq`; `administrator` — `SELECT` on both. Table-level, so they cover columns added later
(`node`, P00000032) — no column grants anywhere.

## Views

| View | Source | Grants |
|------|--------|--------|
| `gateway.route` | `gateway.node` × `unnest(prefixes)` → one row per (prefix, module) with `instances_ready` / `instances_total`; only `ready` is in rotation, zero ready with total > 0 is the 503 case | `daemon`, `apibot`, `administrator` |

## Functions

### Trigger

| Function | Returns | Purpose |
|----------|---------|---------|
| `gateway.ft_node_notify()` | `trigger` | AFTER INSERT/UPDATE/DELETE on `gateway.node`: journals into `gateway.log` and `pg_notify('gateway', json)`. Skips an UPDATE that does not change `state` (heartbeat), so a fleet cannot turn the channel into a metronome. DELETE is journaled as → `offline`. Payload: `op, module, instance, state, state_from, address, prefixes, worker` and, since P00000032, `node, updated` — of the row after the statement (of the deleted row on DELETE); `node` is `null` from a binary that does not write it. Journals `node` the same way. `reason` is read from `current_setting('gateway.reason', true)` — the worker sets it with `set_config(…, true)` before the statement |
| `gateway.ft_idempotency_completed()` | `trigger` | Deferred constraint trigger on `gateway.idempotency` (1.2.52): at commit, refuses a claim of the key that has no answer (`status IS NULL`) — an action that forgot `api.idempotency_complete` does not commit a half-claimed key |

### Route guards, the allow list of `daemon.call` and helpers (1.2.31, `routine.sql`)

The entry points are `daemon.begin` / `daemon.call` / `daemon.end` (see `daemon/INDEX.md`).

| Function | Returns | Purpose |
|----------|---------|---------|
| `GuardSession(pPath, pPayload, pMethod)` | `boolean` | Route guard: an open session that is **not** a member of `system` (a system session reads what an administrator reads in several places — files, registry; a route `system` needs gets a guard of its own) |
| `GuardAdministrator(…)` | `boolean` | Route guard: `IsAdmin()` — the `/api/v2` twin of the check at the top of `rest.admin` / `rest.workflow` / `rest.registry` |
| `GatewayIdempotencyOwner()` | `uuid` | Helper, not a guard. Whose key space an Idempotency-Key lives in (1.2.53): the caller; for a shared account (`db.user.readonly`) a value derived from the user and the session code, so that unrelated callers of one account never share a key. NULL without a session |
| `GuardServiceSession(…)` | `boolean` | Route guard: a user of group `system` whose session is not a public client's (1.2.55) |
| `GuardRead(…)` | `boolean` | Route guard for a platform reference: `GET` → `GuardSession`, anything else → `GuardAdministrator` |
| `RegisterRouteGuard(pPrefix, pGuard, pMethods[], pVersion = 'v2')` | `void` | Declares the guard of `/api/<version>/<prefix>` for exactly the methods given. The prefix is plain segments (`a-z0-9_-`): a guard decides for its **whole subtree** — `QueryPath` stops at the first segment it does not know, so `vessels/{id}/x` is judged by the guard of `vessels`. Re-runnable and declarative: one endpoint per (path, method), a repeat replaces its definition, a method left out loses its route. An empty array removes every route of the prefix, the endpoints left unused and every node of the prefix left with neither routes nor children, up to the version node (the guard is then not checked); a `NULL` argument and any version but `v<n>` other than `v1` are refused. `RegisterRoute` is not re-runnable (a repeat adds a second row for the pair) |
| `RegisterGatewayFunction(pSignature, pLevel = 'session', pSystemContext = false)` | `void` | Opens `api.<fn>` to `daemon.call`. Refuses: outside schema `api`; by name — session openers, `run`/`sql`, the journal wrappers, `send_mail/sms/push*`, recovery and registration by code, `replication_apply*`; by body — any function calling `SubstituteUser`, `SignIn`, `Login`, `SessionIn`, `SetCurrentUserId`, `SetSessionUserId`, …, and `EnterSystemContext`/`LeaveSystemContext` unless `pSystemContext` is true — then the body must call both, Enter with its defaults and Leave with the handle it returned; the flag on a body that calls neither is refused (since 1.2.50; nothing stored, `daemon.call` still refuses a call that ends under another session or user); a second form of a name with the same key set |
| `RegisterGatewayFunction(pSignature, pLevel, pSystemContext, pEndsSession)` | `void` | The same, all four given (since 1.2.51): `pEndsSession` — a call may end the session of the request itself (a user closing their own account); `daemon.call` accepts it only when that session is gone after the call and no other session or user is in place. Kept in the registry (`CURRENT_CONFIG`, key `CONFIG\Gateway\EndsSession`, one boolean per signature); the latest registration decides — the three-parameter form clears it; registry data, so an administrator can write it |
| `GatewayFunctionEndsSession(pSignature)` | `boolean` | Whether the function was registered with `pEndsSession` (1.2.51) |
| `UnregisterGatewayFunction(pSignature)` | `void` | Closes it again (and drops its `pEndsSession` flag) |
| `GatewayFunctionArgs(oid)` / `GatewayFunctionKeys(oid)` | `SETOF record` / `text[]` | IN parameters of a function: position, name, key (name without the leading `p`), type |
| `GatewayContext()` / `SetGatewayContext(jsonb)` | `jsonb` / `void` | The nine `current.*` context GUCs as an object; put back at the **transaction** level only (session level cleared) |
| `IsGatewayRequest()` | `boolean` | Whether this transaction serves an `/api/v2` request: a `gateway.request` row for (`pg_backend_pid()`, `txid_current_if_assigned()`), written only by `kernel` in `daemon.begin`. `ExecuteMethod` asks for the right on the method under `apibot` when it is true (1.2.34) |
| `ResetGatewayVars()` | `void` | Clears every GUC the platform takes identity or intent from — the nine `current.*`, `current.key`, `object.id`, `context.*` — at both levels. First line of `daemon.begin` (a value set before the request is never taken as verified), and before the context is put back in `call`/`end` |
| `InitGatewayRoutes()` / `InitGatewayFunctions()` / `InitGateway()` | `void` | The platform's own `/api/v2` routes (45 prefixes of the go-platform modules) and allow list (levels as the Go code needs them). Re-runnable. Called at install by `init.sql` (`create.psql`) and once, for a base installed before the change, by `patch/v1.2/P00000031.sql`; `update.psql` does not call it, so a changed row ships with a patch (`P00000043`, `P00000047`, `P00000055`, `P00000056`). A configuration registers its own prefixes and functions the same way |

### `api.*` wrappers for the pool role (`apibot`)

| Function | Returns | Purpose |
|----------|---------|---------|
| `api.authorize_local(pSession, pAgent, pHost)` | `record (authorized, userid, message)` | `Authorize` for a pooled connection: after authorising, moves every `current.*` context GUC from the session level to the transaction level, so after COMMIT/ROLLBACK the backend carries no identity. Same shape as `api.authorize`. Until `SessionIn` carries a `pLocal` parameter this is the guarantee |
| `api.log_request(pMethod, pPath, pPayload, pStatus, pRuntime, pRequestId, pError)` | `bigint` | One `/api/v2` request into `db.api_log` the way `api.run` journals `/api/v1`: `AddApiLog` (a configuration may override it with its redaction list) + `runtime`; method, status, `X-Request-Id` and — since 1.2.24 (P00000024) — the catalogue code of a refusal (`pError`) travel in `json` under `_request` — `db.api_log` has no columns for them. Needs no session: a refusal is written after `ROLLBACK TO SAVEPOINT` or in a fresh transaction |
| `api.parse_message(pMessage)` | `record (code, message, error)` | `ParseMessage` reached through `api.*` — `apibot` has no USAGE on schema `kernel`, a direct grant would be dead. Feeds problem+json |
| `api.idempotency_begin(pScope, pKey, pHash, pTtl, pWait)` | `record (state, status, header, body)` | `/api/v2` (registered for `daemon.call`, level session, 1.2.52): claims the Idempotency-Key of the caller in the transaction of the action. `state`: `new` — run the action and call `api.idempotency_complete`; `replay` — the stored `status`/`header`/`body`, do not run it; `mismatch` — the key was used with another `pHash`; `busy` — an open claim held longer than `pWait` ms (default 5000), or by this very transaction. A concurrent claim waits on the unique index. `pTtl` seconds (default 86400). Expired rows are replaced and a few are removed per call. A committed answer is read without a row lock. The keys of a shared account are per session: a retry under another session of such an account is a new request. Bounds: `pWait` 60 s, `pTtl` 30 days, scope / key / hash 1024 / 255 / 128 characters. Needs READ COMMITTED: under REPEATABLE READ a claim committed after the snapshot fails with SQLSTATE 40001. A route whose function ends the session (`pEndsSession`) cannot complete after the action — do not guard it with a key |
| `api.idempotency_complete(pScope, pKey, pStatus, pHeader, pBody)` | `void` | Stores the answer under the key claimed in this transaction (registered for `daemon.call`, level session, 1.2.52). Refused for a key not claimed in this transaction, one already completed, a status outside 100…599, or an answer over 16 KiB of header / 1 MiB of body (the refusal rolls the action back with the claim: a route guarded by a key must keep its answer within these bounds) |

## Files

| File | create | update | Content |
|------|:------:|:------:|---------|
| `schema.sql` | yes | — | schema, USAGE grants, comment |
| `table.sql` | yes | — | `node`, `log`, indexes, trigger function + trigger, table grants |
| `view.sql` | yes | yes | `gateway.route` |
| `routine.sql` (1.2.31) | yes | yes | route guards, the registrars, the context helpers, `InitGateway*` |
| `api.sql` | yes | yes | the three `api.*` wrappers |
| `init.sql` | yes | — | `SELECT InitGateway();` — the routes and the allow list, once per install |

`create.psql` ends with `init.sql` (`InitGateway()`) — gateway is the last module, so every function of
schema `api` exists by then. `update.psql` registers nothing: routes and allow list are written
at install and by a patch (`P00000031` for the bases installed earlier), not on every update. A changed
row of `InitGatewayRoutes`/`InitGatewayFunctions` reaches an existing base only through a patch of its own (`P00000043`).

## Patches

| Patch | Content |
|-------|---------|
| `patch/v1.2/P00000020.sql` | Self-contained, idempotent snapshot of schema + tables + trigger + view + grants. On a base that already has the schema from a configuration's own patch it adds the `administrator` grants and the comments; on any other base it creates the schema |
| `patch/v1.2/P00000026.sql` | 1.2.31: `gateway.request`, `gateway.function`, `PATCH` in `db.route.method`, `db.protected_group`, error group 403. Routes and the allow list were then written by `InitGateway()` at the end of `update.psql`; since `P00000031` at install and by that patch |
| `patch/v1.2/P00000031.sql` | The registration moves from update to install — loads `routine.sql` and calls `InitGateway()` once, so a base installed earlier gets the new `/api/v2` prefixes and allow-list functions. Re-runnable (the registrars are upserts) |
| `patch/v1.2/P00000032.sql` | `node text` in `gateway.node` and `gateway.log` (`ADD COLUMN IF NOT EXISTS`, under `lock_timeout`), comments, and `ft_node_notify` — a snapshot of the body in `table.sql` (journal `node`; payload `node`, `updated`). `worker` keeps its type. Re-runnable |
| `patch/v1.2/P00000043.sql` | `/api/v2/locales` takes `GuardRead` (was `GuardAdministrator`) and `api.list_locale` the level `session` — only where the route and the level still hold the earlier platform declaration; restates the comment of `gateway.function`. One `DO` block, re-runnable |
| `patch/v1.2/P00000052.sql` | 1.2.52: `gateway.idempotency` with its index and constraint trigger (`IF NOT EXISTS`, repeatable), loads `api.sql` for `api.idempotency_begin` / `api.idempotency_complete` and registers both for `daemon.call` at level session. No change to existing objects |
| `patch/v1.2/P00000053.sql` | 1.2.53: the Idempotency-Key store closed and bounded — creates `GatewayIdempotencyOwner`, replaces `api.idempotency_begin` / `api.idempotency_complete` (answer bound, owner per session for a shared account) from its own text (no file of the tree is loaded), `REVOKE … FROM PUBLIC` on both, restates the column comment and the registrations. Repeatable; no change to columns, indexes or the trigger |
| `patch/v1.2/P00000056.sql` | 1.2.56: the reports of `/api/v2` — `api.list_report_tree`, `list_report`, `build_report_form`, `build_report`, `get_report_ready`, `list_report_ready`, `count_report_ready` at level `session` (each decides access itself, as on `/api/v1`: `CheckReportBuildAccess` for a build, the caller's AOU for a read) and the prefix `reports` (`GuardSession`, `GET`/`POST`); registers only what is missing, no DDL, repeatable |

## Traps

- **`update.psql` never re-runs `table.sql`** — a change to the tables or the trigger needs a
  patch; the patch is a snapshot on purpose (`migrate.sh` may run it from a scratch directory
  where a relative `\ir` does not resolve).
- **The trigger body lives twice** — `table.sql` (fresh install) and the latest patch that carries it
  (P00000032). A change to it is a new patch with the new body, and `diff` of the two function sections
  must be empty. A configuration that carried the schema before the platform did may also carry
  the P00000020 body in a patch of its own; such a patch must create it only while `gateway.node`
  has no `node` column — so on any base the platform body stands, also where migrate applies the
  configuration's patch after P00000032 (a base whose `db.patch_log` lacks that patch, for example
  a source-clone install migrated without `--baseline`). A configuration patch without that condition, applied
  after P00000032, loses `node` from the payload and the journal until P00000032 is re-run.
- **A worker is `node`, not `worker`.** A pid repeats across pods and containers on one database;
  `worker` stays for the binaries that do not write `node` (the rows they insert carry `node = NULL`; a row they re-register keeps the previous holder's `node`).
- **A heartbeat must touch only `seen`** (or `address`, `capacity`): any UPDATE that changes
  `state` journals and notifies.
- **Never trust `current.*` on the daemon road.** The `daemon` connection can `set_config` any of
  them; `daemon.call` puts the context back from `gateway.request` before every call. A new
  function that reads identity from elsewhere (a GUC of its own) is outside that guarantee.
- **A route guard is not tied to the functions.** Every function of level `session` is reachable
  under any route whose guard lets the session in; a finer guard of a configuration protects the
  route, not the functions. What a non-administrator must not reach is `administrator` in the list.
- **`InitGatewayFunctions` only adds and updates levels.** A function taken out of the list stays open on a
  database that had it: closing one takes an explicit `UnregisterGatewayFunction` (in a patch — `update.psql` no longer registers anything).
- **`InitGatewayRoutes` only adds and re-declares prefixes.** A prefix taken out of the list keeps its routes and
  its guard on a database that had it: retiring one takes `RegisterRouteGuard(<prefix>, <guard>, ARRAY[]::text[])` in a patch.
- **The allow list is by signature, the call by name.** Two forms of a name with the same key set
  cannot both be open; open one and give the other a name of its own (`set_session_area_by_code`).
- **No `secret.gateway` anywhere.** The control socket takes `service-<domain>` tokens; a 401 there
  means the module was given the wrong client id or secret (`OAUTH2_SECRET_SERVICE`), not a
  missing audience.
