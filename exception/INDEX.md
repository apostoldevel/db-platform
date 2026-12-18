# exception

> Platform module #7 | Loaded by `create.psql` line 7

Centralized exception handling with ~84 standardized error-raising functions. Each exception has a numeric group:code (e.g., 401:1 for LoginFailed, 400:5 for JsonIsEmpty), a UUID derived from the code, and locale-aware messages via error_catalog (en, ru, de, fr, it, es) with resource tree fallback. No tables or views — functions only.

## Dependencies

| Depends on | Depended by |
|------------|-------------|
| `kernel`, `resource` (legacy fallback), `error` (reads error_catalog for localized messages) | All modules that raise business-logic exceptions |

## Schemas Used

| Schema | Usage |
|--------|-------|
| `kernel` | All 84 exception functions |

## Tables

None.

## Views

None.

## Functions — ~84 total

### Core Infrastructure (4)

| Function | Returns | Purpose |
|----------|---------|---------|
| `ParseMessage(pMessage)` | `record(code int, message text, error text)` | Parse error string — supports both `ERR-GGG-CCC` (new) and `ERR-GGGCC` (legacy) formats, returns HTTP code + message + structured error code |
| `GetExceptionUUID(pErrGroup, pErrCode)` | `uuid` | Deterministic UUID from error group:code |
| `GetExceptionStr(pErrGroup, pErrCode, pMessage)` | `text` | Format exception string — reads error_catalog first (current locale, then en), falls back to resource tree |
| `CreateExceptionResource(pRoot, pErrGroup, pErrCode, pName, ...)` | `uuid` | Create multilingual resource for error |

### Authentication (5)

`LoginFailed`, `AuthenticateError`, `LoginError`, `TokenExpired`, `SignatureError`.

### Authorization & Access (6)

`AccessDenied` (with optional path), `AccessDeniedForUser`, `UserLockError`, `UserTempLockError`, `TokenError`, `TokenBelong`.

### User Management (6)

`UserNotFound` (uuid + text overloads), `DeleteUserError`, `UserNotMemberArea`, `UserNotMemberInterface`, `IdentityNotConfirmed`, `UserPasswordChange`.

### Roles & Permissions (4)

`UnknownRoleName`, `RoleExists`, `SystemRoleError`, `ExecuteMethodError`.

### Entity & Object (7)

`ObjectNotFound` (uuid + text overloads), `IncorrectEntity`, `IncorrectClassType`, `IncorrectDocumentType`, `ObjectIsNull`, `NotFound`, `ChangeObjectStateError`.

### Area & Domain (7)

`RootAreaError`, `AreaError`, `GuestAreaError`, `DefaultAreaDocumentError`, `ChangeAreaError`, `IncorrectAreaCode`, `AreaParentCycle` (since 1.2.32 — `EditArea` refuses a parent under the area, ERR-400-093).

### State & Workflow (6)

`ChangeClassError`, `StateByCodeNotFound`, `MethodActionNotFound`, `MethodNotFound`, `MethodByCodeNotFound`, `ActionAlreadyCompleted`.

### Validation & Input (11)

`InvalidCodes`, `IncorrectCode`, `IncorrectLocaleCode`, `IncorrectKeyInArray`, `IncorrectValueInArray`, `InvalidScope`, `InvalidPhoneNumber`, `IncorrectDateInterval`, `IncorrectJsonKey`, `IncorrectJsonType`, `ClearFieldError` (UpdateUser: '' for name, or for an email the account holds — NULL keeps, '' clears phone).

### Registry & Config (3)

`IncorrectRegistryKey`, `IncorrectRegistryDataType`, `ValueOutOfRange`.

### Data Operations (4)

`AlreadyExists`, `RecordExists`, `ChangesNotAllowed`, `ReadOnlyError`.

### Route & Interface (4)

`RouteIsEmpty`, `RouteNotFound`, `InterfaceError`, `ViewNotFound`.

### Method & Execution (4)

`MethodIsEmpty`, `PerformActionError`, `AbstractError`, `ExecutorIsEmpty`.

### Data Issues (5)

`JsonIsEmpty`, `JsonKeyNotFound`, `SomethingWentWrong`, `OperationNotPossible`, `EndPointNotSet`.

### OAuth2 (5)

`AudienceNotFound`, `IssuerNotFound`, `PhoneNotConfirmed`, `AccountConflict`, `InvalidVerificationCodeType`.

### Forbidden, group 403 (6, since 1.2.31)

`RouteNotGranted` (`ERR-403-010`), `GatewayRequestNotOpen` (`ERR-403-011`), `GatewayFunctionNotOpen` (`ERR-403-012`), `GatewayFunctionAdminOnly` (`ERR-403-013`), `ProtectedGroupError` (`ERR-403-014`), `GroupExceedsRightsError` (`ERR-403-015`).

### Misc (3)

`PasswordExpired`, `NonceExpired`, `LoginIpTableError`.

## Init / Seed Data

Exception messages are stored in `error_catalog` (see error module). `CreateExceptionResource` is preserved for backward compatibility but no longer called during init. Legacy resource tree entries remain for fallback.

## File Manifest

| File | In create | In update | Purpose |
|------|:---------:|:---------:|---------|
| `routine.sql` | yes | yes | All ~84 exception functions + seed resources |
| `create.psql` | - | - | Includes routine.sql |
| `update.psql` | - | - | Includes routine.sql |
