# notification

> Platform module #21 | Loaded by `create.psql` line 21

Event audit trail and notification dispatch. Records every state transition (method execution) on objects, with specialized PostgreSQL NOTIFY routing for inbox/outbox messages and report execution. Provides access-controlled notification queries and object method history views.

## Dependencies

| Depends on | Depended by |
|------------|-------------|
| `kernel`, `workflow` (entity, class, action, method, state), `entity/object` (aou access control) | `observer` (pub/sub triggering), client applications (real-time updates), C++ MessageServer |

## Schemas Used

| Schema | Usage |
|--------|-------|
| `db` | 1 table (notification) + 1 trigger |
| `kernel` | 2 views, 4 functions |
| `api` | 2 views, 8 functions |
| `rest` | `rest.notification` dispatcher (5 routes) |

## Tables — 1

| Table | Description | Key Columns |
|-------|-------------|-------------|
| `db.notification` | Event audit entries | `id uuid PK`, `entity uuid FK`, `class uuid FK`, `action uuid FK`, `method uuid FK`, `state_old uuid FK`, `state_new uuid FK`, `object uuid FK`, `userid uuid FK`, `datetime timestamptz` |

All FK columns have `ON DELETE CASCADE`.

## Triggers — 1

| Trigger | Table | Timing | Purpose |
|---------|-------|--------|---------|
| `t_notification_after_insert` | `db.notification` | AFTER INSERT | Routes to pg_notify channels based on entity/class/action; a row marked by `MuteNotification` with no change of state is not sent on `notify` |

**Routing rules:**
- Always: `pg_notify('notify', row_to_json(NEW))`
- `entity=message, class=inbox, action=create` → `pg_notify('inbox', object::text)`
- `entity=message, class=outbox, action IN (submit,repeat)` → `pg_notify('outbox', object::text)`
- `entity=report_ready, action=execute` → `pg_notify('report', JSON {session, id})`

## Views — 2 kernel + 2 api

| View | Description |
|------|-------------|
| `Notification` | Full notification with entity/class/action/method names, old/new state details |
| `ObjectMethodHistory` | Detailed audit trail with user profile (name, phone, email, picture), method/action/state labels; the contacts (username, phone, email, verification flags, picture) are NULL unless the reader is an administrator or the user of the row (1.2.40) |
| `api.notification` | Passthrough from `Notification` |
| `api.object_method_history` | Passthrough from `ObjectMethodHistory` |

## Functions (kernel schema) — 10

| Function | Returns | Purpose |
|----------|---------|---------|
| `CreateNotification(pEntity, pClass, pAction, pMethod, pStateOld, pStateNew, pObject, pUserId, pDateTime)` | `uuid` | Direct insert |
| `EditNotification(pId, ...)` | `void` | Coalesce-based update |
| `DeleteNotification(pId)` | `void` | Delete a notification by id |
| `AddNotification(pClass, pAction, pMethod, pStateOld, pStateNew, pObject, pUserId, pDateTime)` | `void` | Convenience: auto-looks up entity from class |
| `MuteNotification(pObject, pMethod)` | `void` | Called by an event handler whose run is no news: the notification of this run is stored but not sent on `notify`, unless the state changed; the mark lives to the end of the transaction and is taken once |
| `Notification(pDateFrom, pUserId)` | `SETOF Notification` | The rows since a moment whose live event the user would be given: the objects are picked by the aou mask `B'100'` with group membership expansion (without a row — by the mask of the object), then `CheckNotificationAccess` is asked once of each (1.2.76) |
| `CheckNotificationAccess(pObject, pUserId)` | `boolean` | One answer for the live event of the publisher `notify` (`FilterListener`) and for every read of the journal: `CheckObjectAccess` for read, then an administrator, the bot, a personal grant or `CheckNotificationArea`; a configuration may redefine it (1.2.76) |
| `NotificationObjects(pSearch, pFilter)` | `uuid[]` | The objects a caller names in the filter or in the search (1.2.76) |
| `NotificationReadBound(pSearch, pFilter)` | `jsonb` | The caller's filter bound to the named objects `CheckNotificationAccess` lets through; NULL — none (1.2.76) |
| `CheckNotificationArea(pObject, pUserId)` | `boolean` | Whether the area lets the events of an object through to a user, asked by `CheckNotificationAccess`: `CheckObjectArea` of the session; a configuration may redefine it (1.2.74) |

As of 1.2.76, `api.list_notification` and `api.count_notification` call `NotificationReadBound` independently of `ObjectReadBound`.
A configuration that denies access in `ObjectReadBound` must repeat that check in `NotificationReadBound` to apply the same restriction to notifications.

## Functions (api schema) — 8

| Function | Returns | Purpose |
|----------|---------|---------|
| `api.notification(pDateFrom, pUserId)` | `SETOF api.notification` | Wrapper for `Notification()` |
| `api.get_notification(pId)` | `SETOF api.notification` | Get by ID; a caller who is not an administrator — only a row of an object whose events he is given (`CheckNotificationAccess`, 1.2.76) |
| `api.count_notification(pSearch, pFilter)` | `SETOF bigint` | Count notifications with search/filter; a caller who is not an administrator — the objects he names and is given the events of (`NotificationReadBound`, 1.2.76) |
| `api.list_notification(pSearch, pFilter, pLimit, pOffSet, pOrderBy)` | `SETOF api.notification` | List with search/filter/pagination; bound as the count (1.2.76) |
| `api.my_notification` (view) / `api.my_notification(pDateFrom)` / `api.get_my_notification(pId)` / `api.count_my_notification(…)` / `api.list_my_notification(…)` | `SETOF api.my_notification` | The current user's notifications: all for an administrator, otherwise those `CheckNotificationAccess` lets through (1.2.76). No user argument — for `/api/v2` (1.2.31) |
| `api.get_object_method_history(pId)` | `SETOF api.object_method_history` | Get history for object; a caller who is not an administrator — objects he may read (1.2.40) |
| `api.count_object_method_history(pSearch, pFilter)` | `SETOF bigint` | Count method history with search/filter; a caller who is not an administrator — objects he may read (1.2.40) |
| `api.list_object_method_history(pSearch, pFilter, pLimit, pOffSet, pOrderBy)` | `SETOF api.object_method_history` | List history; a caller who is not an administrator — objects he may read (1.2.40) |

## REST Routes — 5

Dispatcher: `rest.notification(pPath text, pPayload jsonb)`.

| Path | Purpose |
|------|---------|
| `/notification` | Get notifications from timestamp point (`{point: unix_ts}`) |
| `/notification/get` | Get single by ID with field projection |
| `/notification/count` | Count with search/filter |
| `/notification/list` | List with search/filter/pagination + optional groupby |
| `/notification/changed/objects` | Get changed entity objects in date range (calls `api.get_{entitycode}()`) |

## File Manifest

| File | In create | In update | Purpose |
|------|:---------:|:---------:|---------|
| `table.sql` | yes | no | 1 table + 1 trigger |
| `view.sql` | yes | yes | Notification, ObjectMethodHistory views |
| `routine.sql` | yes | yes | 4 kernel functions |
| `api.sql` | yes | yes | 2 api views + 8 api functions |
| `rest.sql` | yes | yes | `rest.notification` dispatcher (5 routes) |
| `create.psql` | - | - | Includes all |
| `update.psql` | - | - | Excludes table.sql |
