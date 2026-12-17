# comment

> Platform module #20 | Loaded by `create.psql` line 20

Hierarchical comment system for objects. Supports threaded replies via parent/child self-reference, authorization by the right to read the object and by ownership, priority ordering, and optional JSONB data attachments.

## Dependencies

| Depends on | Depended by |
|------------|-------------|
| `kernel`, `admin` (users, profiles), `entity/object` (commented objects) | Client applications (object discussions) |

## Schemas Used

| Schema | Usage |
|--------|-------|
| `db` | 1 table (comment) + 1 trigger |
| `kernel` | 1 view, 5 functions |
| `api` | 1 view (recursive CTE), 8 functions |
| `rest` | `rest.comment` dispatcher (5 routes) |

## Tables — 1

| Table | Description | Key Columns |
|-------|-------------|-------------|
| `db.comment` | Threaded comments on objects | `id uuid PK`, `parent uuid FK(self)`, `object uuid FK`, `owner uuid FK(user)`, `created timestamptz`, `updated timestamptz`, `priority int`, `text text`, `data jsonb` |

## Triggers — 1

| Trigger | Table | Timing | Purpose |
|---------|-------|--------|---------|
| `t_comment_before_update` | `db.comment` | BEFORE UPDATE | Auto-set `updated := Now()` |

## Views — 1 kernel + 1 api

| View | Description |
|------|-------------|
| `Comment` (kernel) | Recursive tree with full object/entity/class/type metadata + owner profile (username, name, email, phone, picture, verified flags) |
| `api.comment` | Recursive CTE tree with hierarchical `sortlist` and `Index` string, sorted by priority DESC. The author's contacts (`username`, `email`, `email_verified`, `phone`, `phone_verified`) are NULL except to an administrator and to the author himself. Granted to `administrator`; the role `apibot` reads through the `api.*` functions only |

## Functions (kernel schema) — 5

| Function | Returns | Purpose |
|----------|---------|---------|
| `CheckCommentAccess(pObject)` | `boolean` | Whether the caller may read the comments of an object and leave one: administrator, or `CheckObjectAccess(B'100')` and `CheckObjectArea`; false for an object that does not exist |
| `CheckCommentReadOnly()` | `void` | `ReadOnlyError` for a read-only account (as `api.set_file`) |
| `CreateComment(pParent, pObject, pOwner, pPriority, pText, pData)` | `uuid` | Create comment (no right asked) |
| `EditComment(pId, pPriority, pText, pData)` | `void` | Update (parent/object/owner immutable; no right asked) |
| `DeleteComment(pId)` | `boolean` | Delete comment (no right asked) |

## Functions (api schema) — 8

| Function | Returns | Purpose |
|----------|---------|---------|
| `api.comment(pObject)` | `SETOF api.comment` | All comments of an object the caller may read, ordered by priority/created |
| `api.add_comment(pParent, pObject, pPriority, pText, pData)` | `uuid` | Create on an object the caller may read (auto-sets `owner := current_userid()`); `pParent` is a comment of the same object |
| `api.update_comment(pId, pPriority, pText, pData)` | `void` | Update (owner while he may read the object, or admin) |
| `api.set_comment(pId, pParent, pObject, pPriority, pText, pData)` | `SETOF api.comment` | Upsert: add if NULL, update if exists (NULL keeps the current value) |
| `api.get_comment(pId)` | `SETOF api.comment` | Get, when the caller may read the object of the comment |
| `api.count_comment(pSearch, pFilter)` | `SETOF bigint` | Count with search/filter; a non-administrator names the objects (`ObjectReadBound`) |
| `api.list_comment(pSearch, pFilter, pLimit, pOffSet, pOrderBy)` | `SETOF api.comment` | List with search/filter/pagination; a non-administrator names the objects (`ObjectReadBound`) |
| `api.delete_comment(pId)` | `boolean` | Delete (owner while he may read the object, or admin) |

## REST Routes — 5

Dispatcher: `rest.comment(pPath text, pPayload jsonb)`.

| Path | Purpose |
|------|---------|
| `/comment/count` | Count with search/filter |
| `/comment/set` | Create or update comment |
| `/comment/delete` | Delete by ID (owner while he may read the object, or admin) |
| `/comment/get` | Get single with field projection |
| `/comment/list` | List with search/filter/pagination |

## File Manifest

| File | In create | In update | Purpose |
|------|:---------:|:---------:|---------|
| `table.sql` | yes | no | 1 table + 1 trigger |
| `view.sql` | yes | yes | Comment view (recursive tree) |
| `routine.sql` | yes | yes | 5 kernel functions |
| `api.sql` | yes | yes | 1 api view + 8 api functions |
| `rest.sql` | yes | yes | `rest.comment` dispatcher (5 routes) |
| `init.sql` | yes | no | Route registration |
| `create.psql` | - | - | Includes all |
| `update.psql` | - | - | Excludes table.sql, init.sql |
