# report

> Platform module #24 | Loaded by `create.psql` line 24

Report definition and generation framework. Provides a four-part report structure: **tree** (section hierarchy), **form** (user input), **routine** (generation code), and **ready** (output document). Reports bind to workflow classes and inherit the standard entity lifecycle (create → enable ↔ disable → delete). Includes HTML generation utilities for printable A4 output.

## Dependencies

| Depends on | Depended by |
|------------|-------------|
| `kernel`, `workflow` (entity/class/state/method), `entity/object` (reference, document for report_ready), `admin` (user/scope) | `reports` module (pre-built report definitions), configuration entities |

## Schemas Used

| Schema | Usage |
|--------|-------|
| `db` | 5 tables (report, report_tree, report_form, report_routine, report_ready) + triggers |
| `report` | Custom schema for report functions |
| `kernel` | 3 views, ~12 functions |
| `api` | 1 view, ~10 functions |
| `rest` | `rest.report` dispatcher (8 routes) |

## Tables — 5

| Table | Description | Key Columns |
|-------|-------------|-------------|
| `db.report` | Report definitions | `id uuid PK`, `reference uuid FK`, `tree uuid FK`, `form uuid FK`, `binding uuid FK(class_tree)`, `info jsonb` |
| `db.report_tree` | Section hierarchy | `id uuid PK`, `reference uuid FK`, `root uuid FK(self)`, `node uuid FK(self)`, `level int`, `sequence int` |
| `db.report_form` | Input form definitions | `id uuid PK`, `reference uuid FK`, `definition text` (function name for form generation) |
| `db.report_routine` | Generation routines | `id uuid PK`, `reference uuid FK`, `report uuid FK`, `definition text`, `sequence int`; UNIQUE(`report`, `definition`) |
| `db.report_ready` | Generated outputs | `id uuid PK`, `document uuid FK`, `report uuid FK`, `form jsonb` |

Each table has a BEFORE INSERT trigger that sets `id = reference` (or `id = document` for report_ready) if NULL.

## Report Structure

```
Report
  ├── Tree (section hierarchy)
  ├── Form (user input definition → rfc_* function)
  ├── Routine(s) (generation code → rpc_* functions, ordered by sequence)
  └── Ready (output document, inherits from Document class)
```

**Binding:** A report binds to a workflow `class_tree` entry. `api.report_object(pClass)` recursively searches the class and its ancestors for bound reports.

## Views — 3

| View | Description |
|------|-------------|
| `Report` | Full metadata: tree/form/binding code+name, report code/name/description, scope info |
| `AccessReport` | Object IDs accessible via aou mask `B'100'` |
| `ObjectReport` | Full object+report join with entity/class/type/state/owner/scope metadata |

## Functions (kernel/report schema) — ~12

### CRUD

| Function | Returns | Purpose |
|----------|---------|---------|
| `CreateReport(pParent, pType, pTree, pForm, pBinding, pCode, pName, pDescription, pInfo)` | `uuid` | Create report reference + db.report row |
| `EditReport(pId, ...)` | `void` | Update report |
| `GetReport(pCode)` | `uuid` | Lookup by code |

### Initialization Helpers

| Function | Returns | Purpose |
|----------|---------|---------|
| `InitReport(pParent, pType, pTree, pCode, pName, pDescription)` | `uuid` | Create form + report + routine in one call |
| `InitObjectReport(pParent, pTree, pForm, pBinding, pCode, pName, pDescription)` | `uuid` | Convenience for object-bound reports |
| `BuildReport(pReport, pType, pForm)` | `uuid` | Create ReportReady output document |
| `ReportReadyAbandon(pId, pKey, pPayload, pReason)` | `void` | `on_abandon` of the notify channel `report` (`ready/routine.sql`): `progress` → label "outcome unknown" ("not started" for `unsent:`) + `fail`, `canceled` → `abort`, anything else or a report with another open row untouched; system context; not open to `PUBLIC` |
| `ReleaseReportReady(pSwitch, pLimit)` | `integer` | `on_release` of the notify channel `report` (`ready/routine.sql`): a `progress` / `canceled` report with no open row of the queue and older than the `lease` of the channel goes through `ReportReadyAbandon` (`progress` → "outcome unknown" + `fail`, `canceled` → `abort`); it is never put in the queue (the session of the asker is not in SQL). With `pSwitch` (the switch of the channel to `single`) a younger one **refuses the switch** with their number and the age of the oldest. No system context of its own (the callback opens one per report); a report whose row was **confirmed** since it entered its state (an outside service builds it, a callback completes it later) is left alone; not open to `PUBLIC` |

### Build Access

Who builds a report, asks for its form, or executes its run (`api.build_report`, `api.build_report_form`,
`api.execute_report_ready`). Writing definitions (`report`, `report_form`, `report_routine`) is not decided here:
`api.add_*` / `api.update_*` / `api.set_*` stay with the administrator.

| Function | Returns | Purpose |
|----------|---------|---------|
| `ReportBuildByAccess()` | `boolean` | Registry switch `CURRENT_CONFIG` \ `CONFIG\Report` \ `BuildByAccess`; absent = false: only the administrator builds |
| `AdminOnlyReportDefinitions()` | `text[]` | Platform report functions built by the administrator alone, whatever the switch: `rfc_user_list`, `rpc_user_list`, `rfc_session_list`, `rpc_session_list`, `rpc_object_info` |
| `CheckReportBuildAccess(pReport, pForm)` | `boolean` | A kernel connection and an administrator: true. Anyone else: the switch is on, the select bit of AOU on the report and its form, and neither the form nor a routine of the report is admin-only |

`api.execute_report_ready` asks the same check of a caller other than an administrator and `apibot`, plus the select
and update bits and the area of the run itself. A new platform report function of administrative data goes into
`AdminOnlyReportDefinitions()`.

### Data Retrieval (for form dropdowns)

| Function | Returns | Purpose |
|----------|---------|---------|
| `GetForReportDocumentJson(pEntity, pClasses, pLimit)` | `json` | Documents as `[{value, label}]` |
| `GetForReportReferenceJson(pEntity, pClasses, pLimit)` | `json` | References as `[{value, label}]` |
| `GetForReportTypeJson(pEntity, pLimit)` | `json` | Types as `[{value, label}]` |
| `GetForReportStateJson(pClass, pLimit)` | `json` | States as `[{value, label}]` |

### HTML Utilities

| Function | Returns | Purpose |
|----------|---------|---------|
| `ReportStyleHTML()` | `text` | CSS for @media print, A4 page layout |
| `ReportHeadHTML(pTitle)` | `text` | `<head>` with charset, title, styles |
| `ReportEscapeHTML(pValue)` | `text` | Value escaped for HTML (`& < > " '`); empty for NULL |
| `ReportErrorHTML(pCode, pMessage, pContext, pLocale)` | `text` | Error page HTML |

## Events — 9

All log to event log (code 1000):

| Event | Handler | Purpose |
|-------|---------|---------|
| create | `EventReportCreate` | Report created |
| open | `EventReportOpen` | Report opened |
| edit | `EventReportEdit` | Report edited |
| save | `EventReportSave` | Report saved |
| enable | `EventReportEnable` | Report enabled |
| disable | `EventReportDisable` | Report disabled |
| delete | `EventReportDelete` | Report deleted |
| restore | `EventReportRestore` | Report restored |
| drop | `EventReportDrop` | Cascade delete: report_ready, report_routine, disabled objects |

## Functions (api schema) — ~19

| Function | Returns | Purpose |
|----------|---------|---------|
| `api.report_object(pClass)` | `SETOF api.report` | Reports bound to class or ancestors (recursive) |
| `api.add_report(...)` | `uuid` | Create (type defaults to `'report.report'`) |
| `api.update_report(...)` | `void` | Update |
| `api.get_report(pId)` | `SETOF api.report` | Get by ID |
| `api.count_report(pSearch, pFilter)` | `SETOF bigint` | Count reports with search/filter |
| `api.list_report(pSearch, pFilter, pLimit, pOffSet, pOrderBy)` | `SETOF api.report` | List with search/filter |
| `api.count_report_object(pClass, pSearch, pFilter)` | `SETOF bigint` | Count reports bound to class with search/filter |
| `api.list_report_object(pClass, pSearch, pFilter, pLimit, pOffSet, pOrderBy)` | `SETOF api.report` | List reports bound to class |
| `api.get_report_form_files(pReport)` | `SETOF api.object_file` | Get files attached to report form |
| `api.delete_report(pId)` | `void` | Soft delete via state |
| `api.add_report_tree(...)` | `uuid` | Create tree node |
| `api.count_report_tree(pSearch, pFilter)` | `SETOF bigint` | Count tree nodes with search/filter |
| `api.add_report_form(...)` | `uuid` | Create form |
| `api.count_report_form(pSearch, pFilter)` | `SETOF bigint` | Count forms with search/filter |
| `api.add_report_routine(...)` | `uuid` | Create routine |
| `api.count_report_routine(pSearch, pFilter)` | `SETOF bigint` | Count routines with search/filter |
| `api.count_report_ready(pSearch, pFilter)` | `SETOF bigint` | Count ready reports with search/filter |

## REST Routes — 10

Dispatcher: `rest.report(pPath text, pPayload jsonb)`.

| Path | Purpose |
|------|---------|
| `/report/type` | Report types |
| `/report/method` | Methods for report object |
| `/report/count` | Count with search/filter |
| `/report/set` | Insert or update |
| `/report/get` | Get single with field projection |
| `/report/list` | List with search/filter/pagination |
| `/report/build` | Build report output (ReportReady) |
| `/report/object/count` | Count reports bound to object class |
| `/report/object/list` | List reports bound to object class |
| `/report/delete` | Soft delete |

## File Manifest

| File | In create | In update | Purpose |
|------|:---------:|:---------:|---------|
| `schema.sql` | yes | no | `CREATE SCHEMA report` |
| `tree/create.psql` | yes | - | Report tree sub-entity |
| `form/create.psql` | yes | - | Report form sub-entity |
| `table.sql` | yes | no | db.report table + trigger |
| `view.sql` | yes | yes | Report, AccessReport, ObjectReport views |
| `exception.sql` | yes | yes | Error/exception functions |
| `routine.sql` | yes | yes | Core functions |
| `api.sql` | yes | yes | api view + functions |
| `rest.sql` | yes | yes | `rest.report` dispatcher (8 routes) |
| `event.sql` | yes | yes | 9 event handlers |
| `init.sql` | yes | no | Entity/class registration, events |
| `routine/create.psql` | yes | - | Report routine sub-entity |
| `ready/create.psql` | yes | - | Report ready (output) sub-entity |
| `create.psql` | - | - | Includes all |
| `update.psql` | - | - | Excludes table.sql, init.sql, schema.sql |
