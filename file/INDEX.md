# file

> Platform module #17 | Loaded by `create.psql` line 17

Hierarchical file system abstraction layer. Supports documents, directories, symbolic links, and external storage buckets (S3). Implements UNIX-like permissions (9-bit rwx mask), URL generation, and callbacks for async file operations (upload to S3).

## Dependencies

| Depends on | Depended by |
|------------|-------------|
| `kernel`, `admin` (users/owners), `http` (for S3 upload via `http.fetch`), `registry` (S3 config) | `entity/object` (object_file attachments), configuration entities |

## Schemas Used

| Schema | Usage |
|--------|-------|
| `db` | 2 tables + 8 triggers |
| `kernel` | 4 views (+ `FileAccess`, defined in `entity/object/document`), ~18 functions |
| `api` | 2 views, 7 functions |
| `rest` | `rest.file` dispatcher (5 routes) |

## Tables — 2

| Table | Description | Key Columns |
|-------|-------------|-------------|
| `db.file` | File/directory/link/storage entries | `id uuid PK`, `root uuid FK(self)`, `parent uuid FK(self)`, `link uuid FK(self)`, `owner uuid FK(user)`, `type char(1)`, `mask bit(9)`, `level int`, `path text`, `name text`, `size int`, `date timestamptz`, `data bytea`, `mime text`, `text text`, `hash text`, `url text`, `done text`, `fail text`, `sealed boolean` |
| `db.file_seal_state` | Records the first seal for snapshot-safe truncation checks | `singleton boolean PK`, `sealed boolean` |

**Type codes:** `-` = file, `d` = directory, `l` = symbolic link, `s` = storage (S3 bucket config).

**Mask bits (9-bit):** `rwx` for owner/group/other (UNIX-style); "group" is the branch of the area tree the owner belongs to; for an object's own file (`IsObjectOwnFile`) it is, since 1.2.72, whoever holds the `select` bit on the object in `db.aou` and is at or above its area, with no more than the rights to the object. `db.aou` is read directly, not through `CheckObjectAccess`, which a configuration may redefine (see `GetFileMask`). Membership in a lobby area makes no group: `root`, `system`, `guest` by type (owner's side), plus the areas a project declares in the registry `CONFIG\File` `LobbyArea` (area codes, comma-separated; both sides of the walk) — a brand area every end user is a direct member of. The platform never writes this key; absent or empty — the rule is as before it (since 1.2.34). Default: `B'111110000'` (owner: rwx, group: rw-, other: ---) — since 1.2.22 (P00000022); before that `B'111110100'`, and nothing read the mask. Since 1.2.24 the `r` bit gates `api.get_file`, `api.list_file` / `api.count_file` and the `api.file` views; the `w` bit gates `api.set_file` / `api.delete_file` on an existing file and, on a directory under the `public` root, who may publish there (`CheckFilePublish`).

**Unique constraints:** `(root, parent, name)`, `(path, name)`.

**Callbacks:** `done` and `fail` columns store qualified function names (`schema.function`) called after async operations.

## Triggers — 8

| Trigger | Table | Timing | Purpose |
|---------|-------|--------|---------|
| `t_file_guard_seal` | `db.file` | BEFORE UPDATE/DELETE | Preserve sealed rows except for URL changes |
| `t_file_mark_sealed` | `db.file` | AFTER INSERT/UPDATE OF sealed | Record the first file seal |
| `t_file_guard_truncate` | `db.file` | BEFORE TRUNCATE | Require a table without sealed files |
| `t_file_insert` | `db.file` | BEFORE INSERT | Auto-set owner, root, normalize path/name, compute URL |
| `t_file_type` | `db.file` | BEFORE UPDATE | Recalculate URL when type changes |
| `t_file_path` | `db.file` | BEFORE UPDATE | Normalize and recalculate URL on path change |
| `t_file_name` | `db.file` | BEFORE UPDATE | Normalize name and recalculate URL on name change |
| `t_file_notify` | `db.file` | AFTER INSERT/UPDATE/DELETE | `pg_notify('file', JSON)` with `{session, operation, id, type, name, path, hash}` |

## Views — 4 (+1 in the entity module)

| View | Description |
|------|-------------|
| `File` | Files with owner username/label, type label |
| `FileData` | Same as File but with `data` base64-encoded |
| `FileTree` | Recursive CTE hierarchy with `sortlist` array and `Index` string |
| `FileObject` | `FileTree` under the name shape `api.sql()` pairs: `api.sql('kernel', 'FileObject', …)` attaches `FileAccess` at run time (skipped for the administrator) — the list side of the read barrier (since 1.2.24) |
| `FileAccess` | The set of files the session may read (`object` = file id), set-based; the same verdict as `CheckFileAccess(id, B'100')` in one query. An object's own files go by the object, as in `GetFileMask` (since 1.2.72). Lives in `entity/object/document/view.sql`: reads `db.object_file` / `db.document`, created after this module |

## Functions (kernel schema) — ~15

### Path Utilities

| Function | Returns | Purpose |
|----------|---------|---------|
| `NormalizeFileName(pName, pLink)` | `text` | Validate name (no `/`), optionally URL-encode |
| `NormalizeFilePath(pPath, pLink)` | `text` | Validate path (no `.`/`..`), normalize |
| `CollectFilePath(pId)` | `text` | Build full path by traversing parents to root |
| `NewFilePath(pPath, pRoot, pOwner)` | `uuid` | Create directory hierarchy for path, return leaf ID |

### CRUD

| Function | Returns | Purpose |
|----------|---------|---------|
| `NewFile(pId, pRoot, pParent, pName, pType, pOwner, pMask, ...)` | `uuid` | Low-level insert; the root stored is that of the parent directory (since 1.2.61); `CheckFilePublish` gate — `AccessDenied` under the `public` root (since 1.2.24) |
| `AddFile(pRoot, pParent, pName, pType, pOwner, pMask, ...)` | `uuid` | Validate callbacks, call NewFile |
| `EditFile(pId, pRoot, pParent, pName, pOwner, pMask, ...)` | `boolean` | Partial update with COALESCE; same gate at the destination (a move into `/public` or new bytes there) |
| `SetFile(pId, pType, pMask, pOwner, ...)` | `uuid` | Upsert: AddFile if NULL, else EditFile |
| `SealFile(pId uuid)` | `boolean` | Permanently seal an existing row. Returns false for an unknown identifier. Runs with the caller’s table privileges. |
| `DeleteFile(pId)` | `boolean` | Single file deletion |
| `DeleteFiles(pId)` | `void` | Recursive cascade delete (children first) |

### Access

| Function | Returns | Purpose |
|----------|---------|---------|
| `GetFileLobbyArea()` | `uuid[]` | Areas declared in `CONFIG\File` `LobbyArea` (codes matched in every scope, unknown codes ignored); empty array, never NULL (since 1.2.34) |
| `IsFileGroupMember(pArea, pMember, pLobby)` | `boolean` | `IsMemberArea` for the file group: the walk up passes through the areas in `pLobby` but membership in them does not count; empty `pLobby` — `IsMemberArea`'s answer (since 1.2.34) |
| `IsFileOwnerMember(pOwner, pUserId, pLobby)` | `boolean` | Is the user at or above an area of the file's owner; root, system, guest and the areas in `pLobby` are no areas of the owner (since 1.2.72) |
| `IsObjectOwnFile(pObject, pFile)` | `boolean` | Is an attached file the object's own: same owner, or it lies in the object's folder; reads tables of the entity module at run time (since 1.2.72) |
| `GetFileMask(pId, pUserId)` | `bit(3)` | Mask segment for the user: owner / group / other; mirror of `GetObjectMask`. Group of a file that is no object's own, attached or not: `IsFileOwnerMember`. Group of an object's own file (since 1.2.72): for at least one such object the user holds the `select` bit in `db.aou` and is at or above the area of the document — of the file's owner, when the object is no document; the segment is cut to the rights to those objects |
| `DecodeFileAccess(pId, pUserId)` | `record (r, w, x)` | Effective access as booleans, bypasses included — the verdict without the bytes |
| `CheckFileAccess(pId, pMask, pUserId)` | `boolean` | Permission check; bypass for `kernel`, administrators and the bot `apibot` (`IsAdminOrBot`, since 1.2.39), read under the `public` root; mirror of `CheckObjectAccess` |
| `CheckObjectFolder(pPath, pObject)` | `boolean` | May the session write into the object folder a path lies in — `/<class>/<object>/`, the folder itself and everything below it: whoever may write the object, the object being attached to (`pObject`), the kernel, administrators and the bot `apibot`; masks and owners of the directories do not count. NULL when the path lies in no object folder (since 1.2.61) |
| `CheckFilePath(pPath, pName, pObject)` | `boolean` | May the session place an entry in a directory: in an object folder `CheckObjectFolder` decides alone; elsewhere the deepest existing directory of the path — a top-level one is open (a new directory in it too), as is a tree that does not exist yet; any other needs the `w` bit (`CheckFileAccess`, bypasses included) (since 1.2.61) |
| `CheckFileMove(pId, pPath, pName, pObject)` | `boolean` | May the session give an entry another directory or name: `CheckFilePath` for the new place, `CheckObjectFolder` for the old one, and both for the object folders a directory carries along; TRUE when nothing changes (since 1.2.61) |
| `CheckFilePublish(pRoot, pParent, pName)` | `boolean` | May the session write an entry under the `public` root: the `w` bit of the directory it lands in (`CheckFileAccess`, bypasses included) — delegation goes by directories; creating or changing the root — bypasses only. Anything outside `/public` passes (since 1.2.24) |

### Query

| Function | Returns | Purpose |
|----------|---------|---------|
| `GetFile(pParent, pName)` | `uuid` | Get file ID by parent + name |
| `GetFile(pName, pPath)` | `uuid` | Get file ID by path + name |
| `FindFile(pName)` | `uuid` | Recursive path string traversal |
| `QueryFile(pFile)` | `uuid` | Find deepest existing node in path |

### S3 Integration

| Function | Returns | Purpose |
|----------|---------|---------|
| `PutFileToS3(pId, pRegion, pDone, pFail, pType, pMessage)` | `uuid` | Upload file to AWS S3 with HMAC-SHA256 signature, public-read ACL for `public` root |

S3 config read from registry: `CONFIG\S3` keys: `Region`, `Endpoint`, `AccessKey`, `SecretKey`.

For a disk upload, set the PGFile completion callback to `api.confirm_file_prepared`.
The helper supplies the file id, output path, size, SHA-256 and MIME type. For
absolute output paths set `CONFIG\File` value `PGFileRoot` to the absolute
storage directory used by PGFile and PGFetch. The callback also accepts the
actual path relative to that root. PGFetch calls `http.get_s3_attachment(id)`
as the helper role to read the open job's path, destination, headers and digest.
A successful helper response records the file id, object URL and signing region.
GET uses that record after checking read access, including after the queue is pruned.
Storage entries without a confirmed object mapping return NULL.

## Functions (api schema) — 10

| Function | Returns | Purpose |
|----------|---------|---------|
| `api.set_file(pId, pType, pMask, ..., pPath, ...)` | `SETOF api.file` | Create/update file, handles path→root mapping, decodes base64 data; an existing file needs the `w` bit (`AccessDenied` otherwise, since 1.2.24) and permission to write its object folder (`CheckObjectFolder`); a new file, or one that changes its directory or name, needs the right to the new place (`CheckFileMove`, since 1.2.61); `pOwner` naming anyone but the session's user (new file) or the file's current owner (existing file) needs the kernel, an administrator or the bot `apibot` (`IsAdminOrBot`, since 1.2.39) (`AccessDenied` otherwise, since 1.2.36); `ReadOnlyError` for a read-only account that is not apibot (since 1.2.44; a read-only administrator too since 1.2.50, `CanPassReadOnly`) |
| `api.get_file(pId)` | `SETOF api.file_data` | Get file with base64-encoded content; empty set when not readable by the current session (`CheckFileAccess`) |
| `api.confirm_file_prepared(pId, pActualPath, pSize, pHash, pMime)` | `void` | Record PGFile's completed local write for a link file |
| `api.file_s3_done(pRequest)` | `void` | PGFetch completion callback for `PutFileToS3`. Store the endpoint and mark the matching uploaded file as S3 storage after a confirmed PUT. |
| `api.get_file_s3_url(pId, pExpires DEFAULT 300)` | `text` | Sign a GET for a readable storage file, with a lifetime of 1 through 604800 seconds |
| `api.get_file_id(pName, pPath)` | `uuid` | Resolve file ID by name + path |
| `api.decode_file_access(pId, pUserId)` | `record (r, w, x)` | Effective access verdict; contract for FileServer's disk-cache path (since 1.2.22) |
| `api.delete_file(pId)` | `boolean` | Delete file; `false` when there is none, `AccessDenied` without the `w` bit (since 1.2.24) or permission to write its object folder (`CheckObjectFolder`); `ReadOnlyError` for a read-only account that is not apibot (since 1.2.44; a read-only administrator too since 1.2.50, `CanPassReadOnly`) |
| `api.count_file(pSearch, pFilter)` | `SETOF bigint` | Count with search/filter — of the files the session may read: `api.sql('kernel', 'FileObject', …)` + `FileAccess` (since 1.2.24; before, the whole tree) |
| `api.list_file(pSearch, pFilter, pLimit, pOffSet, pOrderBy)` | `SETOF api.file` | List with search/filter/pagination — same barrier as `api.count_file` |

## REST Routes — 5

Dispatcher: `rest.file(pPath text, pPayload jsonb)`.

| Path | Purpose |
|------|---------|
| `/file/set` | Create/update file (array/single). Since 1.2.36 `root`, `parent`, `done` and `fail` are taken here only from an administrator or the bot `apibot` (`IsAdminOrBot`, since 1.2.39); from anyone else a non-null value is refused with `ERR-400-061` (`IncorrectJsonKey`, the keys the caller may send listed), a JSON null is no value — place a file by `path`. `api.set_file` called inside the database is not limited |
| `/file/get` | Fetch file(s) by ID or path+name with field projection |
| `/file/list` | List files (default orderby: `sortlist` for tree order) |
| `/file/count` | Count matching files |
| `/file/delete` | Delete file(s) by ID or path+name (resolved through `api.get_file_id`, as `/file/get`; a name is required — a missing one would default to `index.html`) |

## File Manifest

| File | In create | In update | Purpose |
|------|:---------:|:---------:|---------|
| `table.sql` | yes | no | 1 table + 5 triggers |
| `view.sql` | yes | yes | File, FileData, FileTree, FileObject views |
| `routine.sql` | yes | yes | ~15 kernel functions |
| `api.sql` | yes | yes | 2 api views + 6 api functions |
| `rest.sql` | yes | yes | `rest.file` dispatcher (5 routes) |
| `init.sql` | yes | no | Route registration |
| `create.psql` | - | - | Includes all |
| `update.psql` | - | - | Excludes table.sql, init.sql |
