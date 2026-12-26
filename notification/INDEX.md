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

## Functions (kernel schema) — 7

| Function | Returns | Purpose |
|----------|---------|---------|
| `CreateNotification(pEntity, pClass, pAction, pMethod, pStateOld, pStateNew, pObject, pUserId, pDateTime)` | `uuid` | Direct insert |
| `EditNotification(pId, ...)` | `void` | Coalesce-based update |
| `DeleteNotification(pId)` | `void` | Delete a notification by id |
| `AddNotification(pClass, pAction, pMethod, pStateOld, pStateNew, pObject, pUserId, pDateTime)` | `void` | Convenience: auto-looks up entity from class |
| `MuteNotification(pObject, pMethod)` | `void` | Called by an event handler whose run is no news: the notification of this run is stored but not sent on `notify`, unless the state changed; the mark lives to the end of the transaction and is taken once |
| `Notification(pDateFrom, pUserId)` | `SETOF Notification` | Access-controlled query: aou mask `B'100'` with group membership expansion, and the area of a document (the session's area tree); an object granted to the user personally is given in any area, an administrator and the bot are not bound by the area (1.2.74) |
| `CheckNotificationArea(pObject, pUserId)` | `boolean` | Whether the area lets the events of an object through to a user of the publisher `notify`: `CheckObjectArea` of the session; a configuration may redefine it (1.2.74) |

## Functions (api schema) — 8

| Function | Returns | Purpose |
|----------|---------|---------|
| `api.notification(pDateFrom, pUserId)` | `SETOF api.notification` | Wrapper for `Notification()` |
| `api.get_notification(pId)` | `SETOF api.notification` | Get by ID; a caller who is not an administrator — only a row of an object he may read (1.2.40) |
| `api.count_notification(pSearch, pFilter)` | `SETOF bigint` | Count notifications with search/filter; a caller who is not an administrator — the objects he names and may read (`ObjectReadBound`, 1.2.40) |
| `api.list_notification(pSearch, pFilter, pLimit, pOffSet, pOrderBy)` | `SETOF api.notification` | List with search/filter/pagination; a caller who is not an administrator — objects he may read (1.2.40) |
| `api.my_notification` (view) / `api.my_notification(pDateFrom)` / `api.get_my_notification(pId)` / `api.count_my_notification(…)` / `api.list_my_notification(…)` | `SETOF api.my_notification` | The current user's notifications: all for an administrator, otherwise those about objects `CheckObjectAccess` lets him read (a configuration's barrier applies). No user argument — for `/api/v2` (1.2.31) |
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
