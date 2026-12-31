# entity/object

> Platform module #19 (part of entity system) | Loaded by `entity/object/create.psql`

**The foundational object module.** Every business entity in the platform (documents, references, messages, jobs) is ultimately an `object`. Provides: 14 core tables (object, text, access control, state history, groups, links, references, files, data, coordinates), ~130 kernel functions, 52 REST routes, full-text search (EN/RU), and three-layer access control (AOM/AOU/OMA).

## Dependencies

| Depends on | Depended by |
|------------|-------------|
| `kernel`, `workflow` (entity/class/type/state/method/action/event), `admin` (users/groups/scope) | `reference/`, `document/` (all concrete entities inherit from object) |

## Schemas Used

| Schema | Usage |
|--------|-------|
| `db` | 14 tables + ~8 triggers |
| `kernel` | 13 views, ~130 functions (routine.sql + security.sql) |
| `api` | 10 views, 60 functions (incl. 7 count functions) |
| `rest` | `rest.object` dispatcher (53 routes) |

## Loading Order (create.psql)

```
table.sql → security.sql → view.sql → routine.sql → api.sql → rest.sql → event.sql → init.sql
  → reference/create.psql
  → document/create.psql
  → search.sql
```

## Tables — 14

### Core

| Table | Description | Key Columns |
|-------|-------------|-------------|
| `db.object` | Central object table | `id uuid PK`, `parent uuid FK(self)`, `scope uuid FK`, `entity uuid FK`, `class uuid FK`, `type uuid FK`, `state_type uuid FK`, `state uuid FK`, `suid uuid FK`, `owner uuid FK`, `oper uuid FK`, `pdate`, `ldate`, `udate` |
| `db.object_text` | Localized label/text per locale | PK(`object`, `locale`), `label`, `text`, `searchable_en tsvector`, `searchable_ru tsvector` (GIN indexed) |

### Access Control (AOU — third layer, complements ACU/AMU from workflow)

| Table | Description | Key Columns |
|-------|-------------|-------------|
| `db.aom` | Object access mask (UNIX-style) | `object uuid`, 9-bit mask: `user/group/other × select/update/delete` |
| `db.aou` | Object-user access | PK(`object`, `userid`), `deny bit(3)`, `allow bit(3)`, `mask bit(3)` (computed = allow & ~deny) |
| `db.oma` | Object-method-user access | PK(`object`, `method`, `userid`), 3-bit mask: `{execute, visible, enable}`. A cache: a member's rows are dropped on every change of group membership (`ClearMethodAccessCache`, 1.2.44); emptied once by patch P00000045 |

### State & Execution

| Table | Description | Key Columns |
|-------|-------------|-------------|
| `db.object_state` | Temporal state history | `id uuid PK`, `object uuid FK`, `state uuid FK`, `validFromDate`, `validToDate` |
| `db.method_stack` | Method execution context | PK(`object`, `method`), `result jsonb` |

### Grouping & Relationships

| Table | Description | Key Columns |
|-------|-------------|-------------|
| `db.object_group` | Named object groups per owner | `id uuid PK`, `owner uuid FK`, `code text`, `name`, `description` |
| `db.object_group_member` | Group membership | PK(`gid`, `object`) |
| `db.object_link` | Object-to-object relationships | `id uuid PK`, `object uuid FK`, `linked uuid FK`, `key text`, `validFromDate`, `validToDate` |
| `db.object_reference` | External string references | `id uuid PK`, `object uuid FK`, `key text`, `reference text`, temporal validity |

### Attachments

| Table | Description | Key Columns |
|-------|-------------|-------------|
| `db.object_file` | File attachments | PK(`object`, `file`), `updated timestamptz` |
| `db.object_data` | Arbitrary data (text/json/xml/base64) | PK(`object`, `type`, `code`), `data text` |
| `db.object_coordinates` | Geolocation | `id uuid PK`, `object uuid FK`, `code text`, `latitude`, `longitude`, `accuracy`, `label`, `data jsonb`, temporal |

## Triggers — ~8

| Trigger | Table | Purpose |
|---------|-------|---------|
| `ft_object_before_insert` | `db.object` | Generate UUID, validate class/type, check the create bit `c` of the class ACU outside the kernel connection (1.2.39, patch P00000042), set ownership |
| `ft_object_after_insert` | `db.object` | Add AOM/AOU records, message-specific permissions |
| `ft_object_before_update` | `db.object` | Access checks, entity validation, the create bit `c` of the new class ACU on a class change outside the kernel connection (1.2.43, patch P00000044), state transitions |
| `ft_object_before_delete` | `db.object` | Access checks, cleanup AOM/AOU |
| `ft_object_state_change` | `db.object_state` | Validate temporal date ranges |
| `t_aou_before` | `db.aou` | Compute mask = allow & ~deny |

## Views — 13 kernel + 10 api

### Kernel Views

| View | Description |
|------|-------------|
| `Object` | Full object with entity/class/type/state/owner/scope metadata |
| `AccessObject` | Filtered by aou `SELECT` permission + current_scope; a document also by its area in `DocumentAreaTree` (set-based form in `document/view.sql`) |
| `AccessObjectId` | IDs only of accessible objects |
| `ObjectMembers` | AOU entries with user info (deny/allow/mask as integers) |
| `ObjectState` | Temporal state history with state labels |
| `ObjectGroup` | Groups for current_userid + current_scope |
| `ObjectGroupMember` | Objects in groups |
| `ObjectLink` | Active object relationships |
| `ObjectFile` | Files with owner/size/path/MIME info |
| `ObjectFileData` | Files with base64-encoded data |
| `ObjectData` | Arbitrary object data entries |
| `ObjectCoordinates` | Geolocation with full object context |
| `AOU` | Complete access audit view |

## Security (security.sql) — Object-Level Access Control

### AOU Functions

| Function | Returns | Purpose |
|----------|---------|---------|
| `aou(pUserId)` | `SETOF record` | All objects accessible to user/groups (bit_or aggregation) |
| `aou(pUserId, pObject)` | `SETOF record` | Specific object access |
| `access_entity(pUserId, pEntity)` | `SETOF record` | All accessible objects of entity type |
| `GetObjectAccessMask(pObject, pUserId)` | `bit` | Computed mask from aou |
| `CheckObjectAccess(pObject, pMask, pUserId)` | `boolean` | Test permission (falls back to aom) |
| `CheckObjectArea(pObject)` | `boolean` | The other half of visibility: true unless the object is a document outside the session's `DocumentAreaTree` (plpgsql — the document module loads later). Gates `api.object_file` / `api.object_data` and their `api.*` functions (since 1.2.24) |
| `CheckObjectTarget(pTarget, pCurrent)` | `void` | Refuses (`AccessDenied`) an object named as the target of a write — a new parent, the other end of a link — that the caller does not see (`CheckObjectAccess` B'100' and `CheckObjectArea`) or that does not exist; null, `null_uuid()` and the current one pass, the kernel connection is not asked. Called by `EditObject` and `api.set_object_link` (since 1.2.72) |
| `ObjectReadBound(pSearch, pFilter)` | `jsonb` | The filter that bounds a journal read for a caller who is not an administrator: the objects named in the filter or search (`object`, EQL/IN) that pass `CheckObjectAccess` and `CheckObjectArea`, set as `object` of the filter; NULL when none (the caller then returns no row — a configuration may redefine `api.sql`). Used by the `count`/`list` functions of `api.notification`, `api.object_method_history`, `api.object_state_history` (since 1.2.40) |
| `DecodeObjectAccess(pObject, pUserId)` | `record(s,u,d)` | Boolean select/update/delete |
| `chmodo(pObject, pMask, pUserId)` | `void` | Set AOU from 6-bit mask (admin only) |
| `AccessObjectUser(pEntity, pUserId, pScope)` | `TABLE(object)` | All accessible objects in scope |

### OMA Functions (Object-Method Access)

| Function | Returns | Purpose |
|----------|---------|---------|
| `GetObjectMethodAccessMask(pObject, pMethod, pUserId)` | `bit` | Method mask from oma |
| `CheckObjectMethodAccess(pObject, pMethod, pMask, pUserId)` | `boolean` | The cached mask (oma) when there is one, else counted from amu; writes nothing (1.2.72). `api.get_object_methods` fills the cache |
| `CheckMethodOfObject(pObject, pMethod)` | `boolean` | Whether the object can run the method now: a method of its class or of one above it, for its current state. A method without a state runs on an object that has one only when it moves nothing: no transition, and an action other than `create`, `enable`, `disable`, `delete`, `restore`, `drop`. A rule of the workflow, asked of an administrator too. Since 1.2.71 |
| `CheckMethodObjectAccess(pObject, pMethod, pUserId)` | `boolean` | The right on the object that running a method asks for: select for `open`, update for every other action. Not asked of an administrator, the bot `apibot` and the connections of `kernel` and `postgres`, nor, outside a request of `/api/v2`, of a service of the configuration (`IsServiceCaller`). Since 1.2.70 |
| `IsServiceCaller(pUserId)` | `boolean` | Whether the caller is a service of the configuration, which runs methods by the right on the method alone: false here, a configuration redefines it to name its service roles and accounts. Since 1.2.70 |
| `IsReadOnlyObject(pObject, pUserId)` | `boolean` | Whether the object is closed to changes by the user: the account is read-only (`db.user.readonly`) and somebody else created the object (`db.object.suid`). Asked by `CheckObjectAccess` for a mask with update or delete, before the rights. Not so for the accounts of the platform (`IsReservedUser`), the connections of `kernel` and `postgres`, a service of the configuration outside a request of `/api/v2`, a session of an account of the platform while it acts as the user, and an object `IsReadOnlyExempt` names. Since 1.2.78 |
| `IsReadOnlyExempt(pObject, pUserId)` | `boolean` | Whether the rights alone decide on an object a read-only account did not create: false here, a configuration redefines it to name such objects. Grants nothing. Since 1.2.78 |

## Functions (kernel schema) — ~130

### Object CRUD

`CreateObject`, `EditObject`, `SetObjectParent`, `SetObjectLabel`, `SetObjectOwner`.

### Object Property Getters

`GetObjectEntity`, `GetObjectParent`, `GetObjectLabel`, `GetObjectClass`, `GetObjectType`, `GetObjectTypeCode`, `GetObjectState`, `GetObjectStateCode`, `GetObjectStateType`, `GetObjectStateTypeCode`, `GetObjectOwner`, `GetObjectOper`.

### State Management

`AddObjectState`, `GetObjectState(pObject, pDate)` (historical), `GetNewState`, `ChangeObjectState`, `GetObjectMethod`.

### Method Execution Engine

| Function | Returns | Purpose |
|----------|---------|---------|
| `ExecuteAction(pClass, pAction)` | `void` | Recursive event handler chain |
| `ExecuteMethod(pObject, pMethod, pParams)` | `jsonb` | Full method dispatch with method_stack. Asks whether the object can run the method (`CheckMethodOfObject`, 1.2.71; refused with `ExecuteMethodError`), for the right on the method (`CheckObjectMethodAccess`) and on the object (`CheckMethodObjectAccess`, 1.2.70; refused with `AccessDenied`) on every road but `apibot` outside an `/api/v2` request (`IsGatewayRequest`, 1.2.34) |
| `DoBeforeMethod(pObject, pMethod)` | `void` | Hook of `ExecuteMethod`, empty in the platform: runs for every caller once the rights are checked and before the row of `method_stack` is written. A configuration replaces it to take the locks an action needs first. Since 1.2.72 |
| `ExecuteMethodForAllChild(pObject, pClass, pMethod, pAction, pParams)` | `jsonb` | Execute on all children |
| `ExecuteObjectAction(pObject, pAction, pParams)` | `jsonb` | Find method for action, execute |

### State Query (Boolean)

`IsCreated`, `IsEnabled`, `IsDisabled`, `IsDeleted`, `IsActive` (created OR enabled).

### Action Convenience (Do* Functions)

`DoAction`, `DoTryAction` (exception-safe), `DoSave`, `DoCreate`, `DoEnable`, `DoDisable`, `DoDelete`, `DoComplete`, `DoDone`, `DoFail`, `DoCancel`, `DoUpdate`, `DoRestore`, `DoDrop`.

### Object Groups

`CreateObjectGroup`, `EditObjectGroup`, `GetObjectGroup`, `ObjectGroup`, `AddObjectToGroup`, `DeleteObjectFromGroup`.

A group is personal: `api.update_object_group`, `api.add_object_to_group` and `api.delete_object_from_group` refuse (`AccessDenied`) a group the current user does not own, or one that does not exist; a removal with no group given (a code that names none) does nothing.

### Object Links / References

`SetObjectLink`, `GetObjectLink`, `SetObjectReference`, `GetObjectReference`, `GetReferenceObject`.

### File Operations

`NewObjectFile` (attaching an existing file — given as `pFile` or found at the path — needs read access to it: `CheckFileAccess`, `AccessDenied` otherwise, since 1.2.24; a new file goes to the object's folder or to a directory the session may write, `CheckFilePath`, since 1.2.61), `CheckObjectFileWrite(pObject, pFile)` (since 1.2.61: may a file be changed or deleted through the object — permission to write its object folder (`CheckObjectFolder`), and either the `w` bit of the file or an attachment that is the object's own, `IsObjectOwnFile` of `file`), `EditObjectFile` (`AccessDenied` when that says no and the call would change the file, or when `CheckFileMove` refuses the new name), `DeleteObjectFile` (always detaches; the file itself is deleted only when no object refers to it and that says yes), `ClearObjectFiles`, `SetObjectFile`, `GetObjectFiles`, `GetObjectFilesJson`, `GetObjectFilesJsonb`.

### Arbitrary Data

`NewObjectData`, `EditObjectData`, `DeleteObjectData`, `SetObjectData`, `SetObjectDataJSON`, `SetObjectDataXML`, `GetObjectData`, `GetObjectDataJSON`, `GetObjectDataXML`, `GetObjectDataJson`, `GetObjectDataJsonb`.

### Coordinates

`NewObjectCoordinates`, `DeleteObjectCoordinates`, `GetObjectCoordinates`, `GetObjectCoordinatesJson`, `GetObjectCoordinatesJsonb`, `ObjectCoordinates(pDateFrom)`.

The functions behind `/object/geolocation*` ask for the right to read the object and, for a document, its area: `api.get_object_coordinates_json` and `api.get_object_coordinates_jsonb` refuse a document of another area, `api.get_object_coordinates`, `api.list_object_coordinates`, `api.count_object_coordinates` and `api.object_coordinates(date)` leave it out. `api.set_object_coordinates`, and the JSON functions over it, ask for the right to update the object and the same area, and refuse otherwise.

## Full-Text Search (search.sql)

| Function | Returns | Purpose |
|----------|---------|---------|
| `api.search_en(pText)` | `SETOF api.object` | English FTS on `searchable_en` + reference code prefix |
| `api.search_ru(pText)` | `SETOF api.object` | Russian FTS on `searchable_ru` + reference code prefix |
| `api.search(pText, pEntities, pLocaleCode)` | `SETOF api.object` | Auto-delegates to _en/_ru by locale, filter by entity |

## Events — 9

| Event | Handler | Cleanup on Drop |
|-------|---------|-----------------|
| create | `EventObjectCreate` | — |
| open | `EventObjectOpen` | — |
| edit | `EventObjectEdit` | — |
| save | `EventObjectSave` | — |
| enable | `EventObjectEnable` | — |
| disable | `EventObjectDisable` | — |
| delete | `EventObjectDelete` | — |
| restore | `EventObjectRestore` | — |
| drop | `EventObjectDrop` | Cascades: comment, notice, object_link, object_file, object_data, object_state, method_stack, notification, log; nulls parent in children; deletes object |

## REST Routes — 52

Dispatcher: `rest.object(pPath text, pPayload jsonb)`.

There is no `/object/set` (nor `/document/set`, `/reference/set`) since 1.2.36: the generic setters wrote an entity through `Create<X>` / `Edit<X>` without the class action, so no method, event or lifecycle ran. `api.add_object` / `api.update_object` (and `api.set_object` through them) refuse every connection but `kernel`'s — administrators included; the same holds for the document and reference pairs. An entity is created and edited by its own `api.add_<entity>` / `api.update_<entity>`.

| Group | Routes | Operations |
|-------|--------|------------|
| Metadata | 7 | class, type, state, method, access, access/set, access/decode; `access` (`api.object_access`) gives a caller who is not an administrator the list only for an object he may edit — update bit and area — and an empty list otherwise (1.2.40) |
| CRUD | 4 | count, get, list, delete/force |
| State History | 3 | state/history/get, list, count |
| Method/Action | 5 | method/execute, action/execute, method/history/get, list, count |
| Groups | 7 | group/set, get, list, count, member, member/add, member/delete |
| Links | 6 | link, unlink, link/set, get, list, count |
| Files | 7 | file, file/set, get, list, count, delete, clear |
| Data | 4 | data, data/set, get, list |
| Addresses | 4 | address, address/set, get, list |
| Geolocation | 5 | geolocation, geolocation/set, get, list, count |

## Init (init.sql)

| Function | Purpose |
|----------|---------|
| `AddObjectEvents(pClass)` | Register 9 event handlers + `ChangeObjectState` for state-changing actions |
| `CreateClassObject(pParent, pEntity)` | Create abstract class `'object'`, register events, add default methods |
| `CreateEntityObject(pParent)` | Create entity `'object'`, class, register REST route `rest.object` |

## Key Design Patterns

1. **Temporal validity**: object_state, object_link, object_reference, object_coordinates all use `validFromDate/validToDate`
2. **Three-layer access**: AOM (default mask), AOU (user-specific override, deny/allow), OMA (method-level per user)
3. **Method stack**: Execution context stored in `method_stack`, result accumulation via JSONB merge. The row is written before the events run, holds a key share on the object and queues identical actions; locks that must come before it are taken in `DoBeforeMethod`
4. **Event cascade**: `ExecuteAction` walks parent classes via `'parent'` event type
5. **Batch REST**: All routes accept both single JSON objects and arrays

## File Manifest

| File | In create | In update | Purpose |
|------|:---------:|:---------:|---------|
| `table.sql` | yes | no | 14 tables + ~8 triggers |
| `security.sql` | yes | yes | AOU/OMA access control functions |
| `view.sql` | yes | yes | 13 kernel views |
| `routine.sql` | yes | yes | ~130 kernel functions |
| `api.sql` | yes | yes | 10 api views + 60 api functions |
| `rest.sql` | yes | yes | `rest.object` dispatcher (53 routes) |
| `event.sql` | yes | yes | 9 event handlers |
| `init.sql` | yes | no | Entity/class/event registration |
| `search.sql` | yes | yes | Full-text search (EN/RU) |
| `create.psql` | - | - | Includes all + reference/ + document/ + search |
| `update.psql` | - | - | Excludes table.sql, init.sql |
