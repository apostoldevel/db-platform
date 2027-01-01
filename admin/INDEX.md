# admin

> Platform module #4 | Loaded by `create.psql` line 4

User management, authentication, authorization, sessions, and access control. The largest platform module by API surface: 225 kernel routines, 78 api functions, 13 api views, 64 REST routes. Manages the full lifecycle from login through session creation, token management, and ACL enforcement.

## Dependencies

| Depends on | Depended by |
|------------|-------------|
| `kernel`, `oauth2`, `locale` | `session`, `current`, `entity`, `workflow`, and all higher modules (provides user/group/area/session context) |

## Schemas Used

| Schema | Usage |
|--------|-------|
| `db` | 22 tables (scope, area, user, profile, session, token, acl, etc.) |
| `kernel` | 14 views, 225 routines |
| `api` | 13 views, 78 functions |
| `rest` | `rest.admin` dispatcher (64 routes) |

## Tables

| Table | Description | Key Columns |
|-------|-------------|-------------|
| `db.scope` | Database visibility scope | `id uuid PK`, `code text UNIQUE`, `name text` |
| `db.scope_alias` | Scope aliases | `scope uuid FK`, `code text`, PK(scope,code) |
| `db.area_type` | Area type classification | `id uuid PK`, `code text UNIQUE` (root/system/guest/all/default/main/subsidiary/mobile) |
| `db.area` | Document visibility areas (tree) | `id uuid PK`, `parent uuid FK(self)`, `type uuid FK`, `scope uuid FK`, `code text`, `level int`, `sequence int` |
| `db.interface` | UI workplaces | `id uuid PK`, `code text`, `name text` |
| `db.user` | Users and groups | `id uuid PK`, `type char` (G/U), `username text UNIQUE(type)`, `secret bytea`, `hash text`, `status bit(4)`, `email text`, `phone text` |
| `db.signin_failure` | Password failures by account and network | `userid`, `network cidr`, `failures`, `locked_until`, `attempts timestamptz[]` |
| `db.profile` | User profile per scope | PK(`userid`,`scope`), `family_name`, `given_name`, `patronymic_name`, `locale uuid FK`, `area uuid FK`, `interface uuid FK`, `state bit(3)`, `session_limit int`, `email_verified bool`, `phone_verified bool` |
| `db.member_group` | Group membership | PK(`userid`, `member`) |
| `db.member_area` | Area membership | PK(`area`, `member`) |
| `db.member_interface` | Interface membership | PK(`interface`, `member`) |
| `db.recovery_ticket` | Recovery and registration-code tickets | `ticket uuid PK`, `userId uuid`, `securityAnswer text`, `type char` (`R` recovery, `V` registration code), validity set by the issuer |
| `db.auth` | External auth records | PK(`userId`, `audience`), `code text` (external user ID) |
| `db.iptable` | IP whitelist/blacklist | `id serial PK`, `type char` (A=allow/D=deny), `userid uuid FK`, `addr inet`, `range int` |
| `db.oauth2` | OAuth2 authorization params | `id bigserial PK`, `audience int FK`, `scopes text[]`, `access_type text` (online/offline), `redirect_uri text`, `code_challenge text` (PKCE S256, 1.2.46) |
| `db.auth_challenge` | Sign-in by SMS code: one row per code request (1.2.48) | `id bigserial PK`, `session_hash text` UNIQUE, `audience int FK`, `phone_hash text`, `userid uuid FK`, `code_hash text`, `code_challenge text`, `scopes text[]`, `host inet`, `attempts int`, `created`, `expires`, `spent timestamptz` |
| `db.oauth2_consent` | User consent granted to an OAuth2 client | `id bigserial PK`, `userid uuid FK`, `audience int FK`, `scopes text[]`, `revoked timestamptz`, UNIQUE(`userid`,`audience`) |
| `db.token_header` | Token headers | `id bigserial PK`, `oauth2 bigint FK`, `session varchar(40)`, `salt text`, `agent text`, `host inet` |
| `db.token` | Tokens | `id bigserial PK`, `header bigint FK`, `type char` (C=code/A=access/R=refresh/I=id), `token text`, `hash varchar(40)`, validity range |
| `db.session` | Active sessions | `code varchar(40) PK`, `oauth2 bigint FK`, `token bigint FK`, `suid uuid FK`, `userid uuid FK`, `locale/area/interface/scope uuid FKs`, `pwkey text`, `secret text`, `salt text`, `agent text`, `host inet` |
| `db.acl` | Access control list | `userId uuid PK`, `deny bit varying`, `allow bit varying`, `mask bit varying` (14-bit: `sLlEIDUCpducoi`) |

## User Status Bits

| Bit Pattern | Status |
|-------------|--------|
| `B'0001'` | open (initial) |
| `B'0010'` | active |
| `B'0100'` | locked |
| `B'1000'` | expired |

## ACL Mask Bits (14-bit, MSB to LSB)

`s L l E I D U C p d u c o i` — substitute user, unlock, lock, exclude from group, include in group, delete group, update group, create group, set password, delete user, update user, create user, logout, login.

## Views

### kernel schema

| View | Source | Description |
|------|--------|-------------|
| `Scope` | `db.scope` | All scopes |
| `AreaType` | `db.area_type` | Area type catalogue |
| `Area` | `db.area` + type + scope | Areas with type/scope names |
| `AreaTree` | recursive CTE on `Area` | Hierarchical area tree |
| `Interface` | `db.interface` | All interfaces |
| `users` | `db.user` + profile + locale + area + interface + pg_roles | Full user details (type='U') |
| `groups` | `db.user` + pg_roles | Groups (type='G') |
| `MemberGroup` | `db.member_group` + user | Group membership with names |
| `MemberArea` | `db.member_area` + area + user | Area membership with names |
| `MemberInterface` | `db.member_interface` + interface + user | Interface membership with names |
| `IPTable` | `db.iptable` | IP restrictions |
| `Auth` | `db.auth` | External auth records |
| `Tokens` | `db.token_header` + `db.token` | Tokens with grant type labels |
| `Session` | `db.session` + area + users | Active sessions with user info |

### api schema

| View | Source |
|------|--------|
| `api.session` | `Session` view; `administrator` only (not granted to `apibot`) |
| `api.user` | `users` (current scope, evaluated once per query since 1.2.79) |
| `api.users` | `users` (all scopes) |
| `api.group` | `groups` |
| `api.area_type` | `AreaType` |
| `api.area` | `AreaTree` |
| `api.interface` | `Interface` |
| `api.member_group` | `MemberGroup` |
| `api.member_area` | `MemberArea` |
| `api.member_interface` | `MemberInterface` |
| `api.locale` | `Locale` |
| `api.event_log` | `EventLog` (from log module) |
| `api.log` | `ApiLog` (from api module) |

## Functions (kernel schema) — 225 in routine.sql

### Scope & Context (~12)

`CreateScope`, `EditScope`, `DeleteScope`, `GetScope`, `GetScopeName`, `ScopeToArray`, `current_scope`, `current_scope_code`, `GetOAuth2Scopes`, `current_scopes`, `current_application`, `current_application_code`, `current_provider`, `current_provider_code`, `current_provider_type`.

### Area Management (~20)

`CreateArea`, `EditArea`, `DeleteArea`, `GetArea`, `GetAreaRoot`, `GetAreaSystem`, `GetAreaGuest`, `GetAreaDefault`, `GetAreaCode`, `GetAreaName`, `GetAreaScope`, `GetAreaType/Code/Name`, `AreaTree`, `SetAreaSequence`, `SortArea`, `AddMemberToArea`, `DeleteAreaForMember`, `DeleteMemberFromArea`, `SetArea`, `IsMemberArea` (STABLE since 1.2.24), `SetDefaultArea`, `GetDefaultArea`.

### Interface Management (~14)

`CreateInterface`, `UpdateInterface`, `DeleteInterface`, `GetInterface`, `GetInterfaceName`, `AddMemberToInterface`, `DeleteInterfaceForMember`, `DeleteMemberFromInterface`, `SetInterface`, `IsMemberInterface`, `SetDefaultInterface`, `GetDefaultInterface`, `SetSessionInterface`, `GetSessionInterface`, `current_interface`.

### User & Group Management (~16)

`CreateUser`, `UpdateUser`, `DeleteUser`, `GetUser`, `GetUsername`, `GetUserFullName`, `CreateGroup`, `UpdateGroup`, `DeleteGroup`, `GetGroup`, `GetGroupUsername`, `GetGroupName`, `AddMemberToGroup`, `DeleteGroupForMember`, `DeleteMemberFromGroup` (all three pass `CheckGroupChange` since 1.2.31), `CheckGroupChange` (the target must be a group — a user in its place is refused; kernel and administrator pass; a protected group → `ERR-403-014`; for any caller but `apibot` (the sign-up flows), a group whose ACL grants a bit the caller lacks → `ERR-403-015`; only `db.acl` is compared — a group whose membership means more must be registered protected), `RegisterProtectedGroup(code)`, `IsProtectedGroup(uuid)` (table `db.protected_group`: administrator, system, message, replication, mq; a configuration adds its own), `UserLock`, `UserUnLock`.

### Profile (~4)

`CreateProfile`, `UpdateProfile`, `CheckUserProfile`, `IsPhoneVerified(uuid)` (1.2.43; true only when the user has a phone and the profile of the current scope marks it verified — a missing profile is not verified; used by `RecoveryPasswordByPhone` and `api.recovery_password`).

### Authentication & Login (~10)

`Login`, `SignIn`, `SignInFailed`, `CheckSignInLock`, `SignInNetwork`, `SignInWhitelisted`, `SignInUnblock`, `SignInRouteFailed`, `SignInHost`, `SignInMinutes`, `ApiRoute`, `Authenticate`, `Authorize`, `GetSession`, `CheckPassword` (2 overloads), `SetPassword`, `ChangePassword`, `CreateAuth`; `AuthenticateError` and `LoginError` with a reason carried in `DETAIL`.

### Session Management (~10)

`SetCurrentSession`, `GetCurrentSession`, `current_session`, `session_secret`, `SessionIn`, `SessionOut`, `SessionClose`, `ValidSession`, `CheckSession`, `CheckOffline`, `UpdateSessionStats`, `UpdateSessionUserStats`, `CheckSessionLimit`.

### Token & Cryptography (~20)

`CreateAccessToken`, `CreateIdToken`, `CreateToken`, `UpdateToken`, `GetToken`, `GetAccessToken`, `AddToken`, `NewTokenCode`, `NewToken`, `ExchangeToken`, `TokenValidation`, `RefreshToken`, `RefreshTokenReuseWindow`, `DoubleSHA256`, `GetHashCash`, `HashCash`, `SessionKey`, `GetTokenHash`, `GenSecretKey`, `GenTokenKey`, `GetSignature`, `GetSecretKey`, `StrPwKey`.

### OAuth2 Client (~11)

`CreateOAuth2`, `CreateSystemOAuth2`, `CreateTokenHeader`, `oauth2_system_client_id`, `SetOAuth2ClientId`, `GetOAuth2ClientId`, `oauth2_current_client_id`, `oauth2_current_code`, `CheckOAuth2Consent`, `SetOAuth2Consent`, `RevokeOAuth2Consent`.

### Recovery (~4)

`AddRecoveryTicket`, `NewRecoveryTicket`, `GetRecoveryTicket`, `CheckRecoveryTicket` (3-arg form takes the ticket type, a NULL type means `V`; the 2-arg form checks type `V` only and is deprecated).

### ACL & Roles (~10)

`acl`, `GetAccessControlListMask`, `CheckAccessControlList`, `chmod`, `SubstituteUser`, `IsUserRole`, `IsAdmin`, `IsAdminOrBot` (1.2.39), `CanPassReadOnly`, `IsReservedUser` (1.2.50), `is_admin`, `EnterSystemContext`, `LeaveSystemContext`, `IsSystemContextLogin` (1.2.57).

`IsPublicClientSession(pSession)` (1.2.39) — true for a session issued to a public application (`oauth2.application` type `W` web or `N` native) and for a session of any audience whose owner is the user of such a client; false, never `NULL`, for every other one. Two places use the predicate and must agree: `SubstituteUser` (a session of a public client goes only to `apibot` or back to its own owner) and the gates of `api.send_message` / `send_mail` / `send_sms` / `send_push` / `send_push_data` (see [document](../entity/object/document/INDEX.md): such a session sends only as a member of group `message`).

`IsOAuth2ClientUser(uuid)` (1.2.45) — true for the account an OAuth 2.0 client signs in as (its username is an `oauth2.audience.code`, compared without regard to case); false, never `NULL`, for every other one. For any caller but a kernel connection, `UpdateUser` refuses such an account whole and `UpdateProfile` refuses its name and picture (`ERR-400-052`, as for a read-only account), and `SetPassword` refuses it once it has a password (the first one is set by `CreateUser`). The platform administrator is refused too: the account mirrors its audience.

`CanPassReadOnly(pUserId = NULL)` (1.2.50) — whether the caller passes a `ReadOnlyError` refusal: a platform administrator (`IsAdmin`) that is not read-only itself, and the account named (if any) is not `IsReservedUser` — the built-in accounts (`system`, `administrator`, `guest`, `daemon`, `apibot`, `mailbot`) and the account of an OAuth 2.0 client (by the audience's code or name). `UpdateUser`, `UpdateProfile` (name, picture) and `SetPassword` refuse a read-only account to everyone else; a read-only administrator changes neither itself nor another read-only account. The OAuth 2.0 client branch stays refused to all.

`EnterSystemContext` / `LeaveSystemContext` are a pair: server-side code that must
act with more authority than its caller signs in as the system client, substitutes
a user, and hands everything back. Restoring is the caller's job and belongs in an
EXCEPTION block — `LeaveSystemContext` never raises, so it is safe in one. When the
previous session cannot be re-entered (it is gone, does not pass verification, or
entering it raises), the connection is left with no session and one entry `E 5003`
gives the reason (since 1.2.72 also when `SessionIn` refuses without raising). Roles
allowed through without the substitute-user bit come from `pTrustedRoles`,
defaulting to the platform's own `kernel`, `daemon`, `apibot`.

Since 1.2.57 the login and logout of a system context write no login marks on the
system client's `db.user` / `db.profile` rows (`IsSystemContextLogin`), so system
contexts do not wait for one another there. A caller that relied on that wait to
run one at a time has to lock what it reads.

`Login`, `api.su` and `api.change_password` call `CheckSignInLock(userid, host)` before checking a password.
`SignInFailed` counts each checked mismatch once. A successful login or password change clears only
its network (IPv4 address including mapped IPv4, IPv6 /64). Missing hosts count
only toward the account total. Open sessions and provider sign-in continue under
temporary locks. An administrator lock (status bit 1) still closes them.

Password changes count against the session owner, including changes for another
account. Each item of an administrator's array runs through `api.run` separately.
The gateway records a mismatch in `daemon.end` after the handler rollback.

Registry `CONFIG\Security\SignIn` defaults (1.2.80):

| Setting | Default | Meaning |
|---|---|---|
| NetworkFailures | 5 | Failures per step of 1, 5, 25, 120, 600 minutes |
| AccountFailures | 100 | Failures across networks |
| AccountWindowMinutes / AccountBlockMinutes | 60 / 60 | Rolling window and account lock duration |
| Failures / WindowMinutes / BlockMinutes | 20 / 10 / 15 | Address threshold across accounts, window and deny duration |

`Whitelist` exempts addresses from network and address limits. Read-only, demo
and reserved accounts use only the address rule. The profile reports outstanding
failures across networks and the lifetime total.

### Locale/Date Context (~10)

`SetOperDate`, `GetOperDate`, `oper_date`, `SetSessionLocale`, `GetSessionLocale`, `locale_code`, `current_locale`, `SetDefaultLocale`, `GetDefaultLocale`, `SetLocale`, `GetProjectLocale`.

A new profile takes the locale of the project (`GetProjectLocale`, the registry value `CONFIG\System\LocaleCode`)
unless the caller names one. `SetSessionLocale` changes the session only; `SetLocale` and `SetDefaultLocale` change
the user's default (1.2.58).

### User Context (~6)

`SetCurrentUserId`, `GetCurrentUserId`, `session_userid`, `current_userid`, `session_username`, `current_username`.

### IP Table (~3)

`GetIPTableStr`, `SetIPTableStr`, `CheckIPTable`.

### Logging (~4)

`SetLogMode`, `GetLogMode`, `SetDebugMode`, `GetDebugMode`.

## Functions (api schema) — 78 functions, 13 views

### Auth (5)

`api.login`, `api.signin`, `api.signout`, `api.authenticate`, `api.authorize`.

### Session (7)

`api.session(userid,username)`, `api.get_session`, `api.list_session`, `api.count_session`, `api.get_sessions`, `api.check_session`, `api.check_offline`.
The four that return or count rows of `api.session` (`api.session`, `api.get_session(code)`, `api.list_session`, `api.count_session`) are executable by `administrator` only.

### User (15)

`api.add_user`, `api.update_user`, `api.set_user`, `api.delete_user`, `api.get_user`, `api.list_user`, `api.count_user`, `api.change_password`, `api.recovery_password`, `api.check_recovery_ticket`, `api.reset_password`, `api.registration_code*` (3), `api.check_registration_code`, `api.update_profile`, `api.set_user_profile`, `api.set_my_profile` (`profile.sql`: own profile, no user id; `/api/v2` session level), `api.my_member_area`, `api.my_member_interface`, `api.change_my_password`, `api.decode_my_object_access` (`profile.sql`: the caller's own, no user id; 1.2.55), `api.su`, `api.user_lock`, `api.user_unlock`, `api.get_user_iptable`, `api.set_user_iptable`.

### Group (8)

`api.add_group`, `api.update_group`, `api.set_group`, `api.delete_group`, `api.get_group`, `api.list_group`, `api.count_group`.

### Members (16)

`api.user_member`, `api.member_user`, `api.member_group`, `api.group_member`, `api.group_member_add/delete`, `api.member_group_add/delete`, `api.area_member`, `api.member_area`, `api.area_member_add/delete`, `api.member_area_add/delete`, `api.interface_member`, `api.member_interface`, `api.interface_member_add/delete`, `api.member_interface_add/delete`, `api.get_groups_json`, `api.is_user_role`.

### Area (12)

`api.get_area_type`, `api.list_area_type` (1.2.31), `api.list_locale` (1.2.31), `api.is_administrator()` (1.2.31, whether the current user is an administrator — for a caller that must not read the group list), `api.add_area`, `api.update_area`, `api.set_area`, `api.delete_area`, `api.safely_delete_area`, `api.clear_area`, `api.get_area`, `api.get_area_id`, `api.list_area`, `api.count_area`.

### Interface (9)

`api.add_interface`, `api.update_interface`, `api.set_interface`, `api.delete_interface`, `api.get_interface`, `api.list_interface`, `api.count_interface`.

### ACL (3)

`api.chmodc` (class), `api.chmodm` (method), `api.chmodo` (object).

## Do-Functions (Configuration Hooks)

| Function | Purpose |
|----------|---------|
| `DoLogin(pUserId)` | Called after successful login (stub — override in configuration) |
| `DoLogout(pUserId)` | Called after logout |
| `DoCreateArea(pArea)` | Called after area creation |
| `DoUpdateArea(pArea)` | Called after area update |
| `DoDeleteArea(pArea)` | Called before area deletion |
| `DoCreateRole(pRole)` | Called after role/group creation |
| `DoUpdateRole(pRole)` | Called after role/group update |
| `DoDeleteRole(pRole)` | Called before role/group deletion |

## REST Routes — 64 total

Dispatcher: `rest.admin(pPath text, pPayload jsonb)`. Requires `administrator` role.

| Group | Count | Paths |
|-------|-------|-------|
| Session | 4 | `/admin/session`, `/count`, `/get`, `/list` |
| Event Log | 5 | `/admin/event/log`, `/set`, `/get`, `/count`, `/list` |
| API Log | 4 | `/admin/api/log`, `/get`, `/count`, `/list` |
| User | 10 | `/admin/user/count`, `/set`, `/get`, `/list`, `/delete`, `/profile/set`, `/member`, `/password`, `/lock`, `/unlock` |
| User IP | 2 | `/admin/user/iptable/get`, `/set` |
| Group | 8 | `/admin/group/count`, `/set`, `/get`, `/list`, `/delete`, `/member`, `/member/add`, `/member/delete` |
| Area | 11 | `/admin/area/type`, `/count`, `/set`, `/get`, `/list`, `/delete`, `/delete/safely`, `/clear`, `/member`, `/member/add`, `/member/delete` |
| Interface | 8 | `/admin/interface/count`, `/set`, `/get`, `/list`, `/delete`, `/member`, `/member/add`, `/member/delete` |
| Member | 12 | `/admin/member/user`, `/group`, `/group/add`, `/group/delete`, `/area`, `/area/add`, `/area/delete`, `/interface`, `/interface/add`, `/interface/delete` |

## Triggers

| Trigger | Table | Timing | Purpose |
|---------|-------|--------|---------|
| `t_area_before_insert` | `db.area` | BEFORE INSERT | Default id, scope, parent |
| `t_user_before_insert` | `db.user` | BEFORE INSERT | Generate id, secret, hash; trim phone; set readonly |
| `t_user_after_insert` | `db.user` | AFTER INSERT | Insert default ACL bits by username |
| `t_user_after_update` | `db.user` | AFTER UPDATE | Reset email/phone verified on change |
| `t_user_before_delete` | `db.user` | BEFORE DELETE | Cascade delete iptable + profile |
| `t_profile_before` | `db.profile` | BEFORE INSERT/UPDATE | Validate area/interface membership |
| `t_profile_login_state` | `db.profile` | BEFORE UPDATE | Compute login state from IP (local/trusted/external) |
| `t_recovery_ticket_before` | `db.recovery_ticket` | BEFORE INSERT/UPDATE | Generate ticket UUID, set validity |
| `t_token_header_before_delete` | `db.token_header` | BEFORE DELETE | Cascade delete tokens |
| `t_token_before` | `db.token` | BEFORE INSERT/UPDATE/DELETE | Hash token, set validity by type (C=10min, A/I=60min, R=60day) |
| `t_session_before` | `db.session` | BEFORE INSERT/UPDATE/DELETE | Generate code/secret/salt/pwkey (bcrypt via `gen_salt('bf')`); validate area/interface; rotate salt hourly |
| `t_session_after` | `db.session` | AFTER UPDATE/DELETE | Cascade delete token_header; update current user |
| `t_acl_before` | `db.acl` | BEFORE INSERT/UPDATE | Compute mask = allow & ~deny |

## Init / Seed Data

- **8 area types**: root, system, guest, all, default, main, subsidiary, mobile
- **1 scope**: current database name
- **5 areas**: root → system, guest, all → {dbname} (default)
- **4 interfaces**: all, administrator, user, guest
- **6 groups**: system, administrator, user, guest, message, replication
- **4 system users**: admin (in administrator group), daemon, apibot (in system group), mailbot

## File Manifest

| File | In create | In update | Purpose |
|------|:---------:|:---------:|---------|
| `table.sql` | yes | no | 21 tables and their triggers |
| `sign-in.sql` | yes | no | Network counters and rolling account history |
| `view.sql` | yes | yes | 14 kernel views |
| `do.sql` | yes | yes | 8 configuration hook stubs |
| `routine.sql` | yes | yes | 225 kernel routines |
| `api.sql` | yes | yes | 13 api views + 78 api functions |
| `profile.sql` | yes | yes | `api.set_my_profile` — the caller's own profile (1.2.47); `api.my_member_area`, `api.my_member_interface`, `api.change_my_password`, `api.decode_my_object_access` (1.2.55) |
| `rest.sql` | yes | yes | `rest.admin` dispatcher (64 routes) |
| `init.sql` | yes | no | Seed area types, scope, areas, interfaces, groups, system users |
| `create.psql` | - | - | Includes all 9 files |
| `update.psql` | - | - | Includes view, routine, api, profile, rest |

Registration ticket settings under `CONFIG\CurrentProject\Ticket` include the interval strings
`EmailLifetime` (30 minutes), `PhoneLifetime` (5 minutes), `PhoneResendInterval` (1 minute from issue),
and `RegistrationWindow` (no extension by default). The integer settings `Attempts` (5) and
`PhoneRequestLimit` (3) control code checks and the per-session request threshold for one phone number
respectively; `PhoneNumberLimit` (3) is how many different phone numbers one session may ask a code for.
A request over either session limit is answered `ERR-429-364` (HTTP 429); the session stays open.
The first successful registration check can extend the ticket for signup while preserving the original code-check deadline.
