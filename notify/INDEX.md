# notify

> Platform module #29 | Loaded by `create.psql` line 12 (after `api`, before the first trigger that calls `notify.send`)

The delivery policy of every `pg_notify` channel. `pg_notify` is a broadcast: every instance listening on a channel does the same work once. This module turns the channels that carry **work** (an outbound HTTP call, a mail, a report, a job, a command to a station) into rows handed to exactly one live subscriber, taken under a token and confirmed with the same token in the same transaction as the result; a late confirmation under an old token is refused together with the result it carries. What a channel does is decided by `notify.channel`, not by the producer: the producer calls `notify.send` in place of `pg_notify` and does not know the mode. Nothing here is a result store — a row of `notify.queue` is the trace of the **delivery**.

Every channel is `legacy` after an install or the patch: `notify.send` of a `legacy` channel is exactly `pg_notify(channel, data)`, so a binary that knows nothing of the module and one that does can share a database (N−1). A channel is switched to `single` per installation, by the operator, when every instance listening on it is new.

## Dependencies

| Depends on | Depended by |
|------------|-------------|
| `kernel`, `registry` and `api` (route registration in `init.sql`) | every module with a trigger or a routine that notifies: `http`, `log`, `file`, `gateway`, `mq`, `notice`, `notification`, `replication`, `entity`/`message`, and the configuration |

## Schemas Used

| Schema | Usage |
|--------|-------|
| `notify` | Own schema (AUTHORIZATION kernel). 3 tables, 1 sequence, 24 functions; the views `Notify*` are in the default (`kernel`) namespace, `api.notify_*` in `api`. `USAGE` for `administrator`, `daemon`, `apibot`; a configuration grants it to its own service roles. Functions: **no `PUBLIC` execute**; the interface is granted to `daemon` and `apibot` only, the internals to nobody |

There is **no application group** `notify` on purpose: no function asks about a group; who may call is the `USAGE` on the schema, and the `/notify/...` routes are the administrator's.

## Tables

| Table | Description | Key Columns |
|-------|-------------|-------------|
| `notify.channel` | Policy per channel | `code text PK`, `mode` (`broadcast`/`single`/`legacy`), `affinity` (`any`/`key`/`route`), `target_fn`, `grace`, `lease`, `expire`, `max_attempts`, `resend_enabled`, `on_abandon`, `on_release`, `on_expire`, `dedupe`, `retain_done`, `retain_closed`, `alive`, `sweep_every`, `classified` |
| `notify.queue` | A row per unit of work of a `single` channel | `id bigint PK`, `channel`, `payload`, `key`, `target` (addressee), `state` (0 waiting, 1 taken, 2 confirmed, 3 closed), `owner`, `token`, `lease_until`, `seen`, `woken` (the last wake-up sent for the row after its first), `attempts`, `error`, `priority` (order inside a key, default 0) |
| `notify.subscriber` | Live listeners | `id integer PK` (names the personal channel `<channel>:<id>`), `node`, `application`, `role`, `channel`, `state` (`active`/`draining`), `backend_pid`, `seen` |

`notify.token` is the sequence of take tokens. Trigger `t_channel_check` (`BEFORE INSERT OR UPDATE OF target_fn, on_abandon, on_release`) refuses a `target_fn` that is not a function `(text) RETURNS integer`, an `on_abandon` that is not `(bigint, text, text, text)` and an `on_release` that is not `(boolean, integer) RETURNS integer` — a misspelt name would otherwise read as "no holder" for every row of the channel, silently. A function must exist **before** the channel row that names it. Trigger `t_channel_switch` (`AFTER UPDATE OF mode`, `WHEN` the mode becomes `single`) calls `notify.release(code, true, NULL)` in the transaction of the switch, whoever made it (REST, `api.set_notify_channel`, a hand-made `UPDATE`); an exception of the function refuses the switch and the mode stays.

## Views

| View | Source | Grants |
|------|--------|--------|
| `NotifyChannel`, `NotifySubscriber` | the tables | `administrator` |
| `NotifyQueue` | `notify.queue` **without `payload`** (a payload may carry a driver's data or a command) | `administrator` |
| `api.notify_channel`, `api.notify_subscriber`, `api.notify_queue` | the views above | `administrator`, `apibot` |

## Functions

All `SECURITY DEFINER`, `search_path = kernel, pg_temp`; they are **not** in `kernel` on purpose (the token check must not sit where a project redefines platform functions). Time is `clock_timestamp()`.

### The interface (frozen)

| Function | Returns | Purpose |
|----------|---------|---------|
| `notify.send(pChannel, pPayload, pKey, pExpire, pMaxAttempts, pPriority)` | `bigint` | The replacement of `pg_notify` at every producer. `pPriority` (NULL = 0) orders the rows of one key of an ordered channel: a waiting row of a higher priority is handed out before those of a lower one, written earlier or not; a taken row is never overtaken. Raises nothing of its own — a negative `pMaxAttempts` is read as 0 (the queue's CHECK would refuse it; `http.request.max_attempts` has none) (what `pg_notify` refuses — an empty or over-long channel, a payload over 8000 bytes — it refuses as before). `legacy`/`broadcast`/unknown channel: `pg_notify`, returns NULL (an unknown channel is recorded `classified = false`). `single`: a row, an addressee, a wake-up; the existing row for a duplicate of a `dedupe` channel |
| `notify.subscribe(pNode, pChannel, pApplication, pRole, pPid)` | `integer` | Register a listener; the number names its personal channel |
| `notify.heartbeat(pId, pPid)` | `text` | `active`/`draining`, or NULL when the number was purged: subscribe again |
| `notify.drain(pId)` / `notify.unsubscribe(pId)` | `void` | Stop being chosen / leave (a number rows still refer to stays `draining` until the sweep) |
| `notify.take(pId, pSubscriber)` | `(payload, key, token, attempts)` | Use autocommit. A keyed take on an ordered channel waits for its row (including a sweep), then reads the clock. Other takes skip locked rows. An already expired row can close without locking the key. For an unexpired row with an ordered key, a waiting predecessor (higher priority, then lower id) allows immediate refusal. Otherwise take locks the key until transaction end and checks again for any taken row or waiting predecessor. It refreshes the clock after the key wait for expiry, grace and lease calculations. A concurrent settlement may have chosen its next wake before this row arrived. |
| `notify.ack(pId, pToken)` / `notify.nack(pId, pToken, pError)` | `void` | Confirm / refuse under the current token; SQLSTATE `NT409` when it is not current. Finish the transaction that writes the result with this call. Both operations lock an ordered key until commit. Transactions that lock several keys through any combination of `take`, `ack` and `nack` must acquire them in the same order to avoid deadlocks. A retry wakes the current head, which may be a higher priority row. A refusal whose reason starts with `unsent:` on the **first** delivery sends the row back whatever `max_attempts` and `resend_enabled` say (it never left: handing it out again is no repeat); the second delivery is judged by the usual rule |
| `notify.hold(pId, pToken)` | `void` | The lock on the row the sender holds, nothing else changes. First statement of the batch that writes the result, ahead of the action on the object; `ack` stays last (the transport appends it). `notify.close` locks the row and its `on_abandon` then the object; a sender that locks the object and asks for the row last deadlocks with the sweep (the message can stay `sending` for good). The sweep skips a held row (`FOR UPDATE SKIP LOCKED`), also while a report is built under it. NT409 when the token is not current — before anything is written |
| `notify.sweep(pSubscriber, pLimit)` | `integer` | The look-over a subscriber makes on a timer and after a reconnect: `sweep_channel` of its channel |
| `notify.sweep_channel(pChannel, pLimit)` | `integer` | The look-over itself, also for a channel nobody listens on (on an ordered channel — `key`, `route` — the first waiting row of every key, not the oldest rows of the channel; closes the expired / unrouted / orphaned and calls `on_abandon`; once a minute, with the cleaning, calls `notify.release` for a `single` channel — a failure of the hook is a `WARNING`, the sweep goes on) |
| `notify.release(pChannel, pSwitch, pLimit)` | `integer` | Calls the function the channel names in `on_release` (the owning module's look at the objects that stand in the delivery and hold no open row of the queue); a channel with none: 0. `pSwitch = true` is the trigger of the switch (the function may refuse it), `false` the sweep. Closed to `PUBLIC` |
| `api.sweep_notify_channel(pCode, pLimit)` | `integer` | The same, for a job |
| `notify.retarget(pChannel, pKey)` | `integer` | Recompute the addressee of the waiting rows of a key and wake the new one (a configuration calls it when `target_fn(key)` changed) |
| `notify.channel_policy(pChannel)` | `(mode, classified, affinity, alive, sweep_every, lease)` | What a subscriber needs of its channel's policy; the worker pool has no right on the table |

For an ordered key, `wake_next` selects the first waiting row even when locked. It updates `target` and `woken` only if it can lock the row immediately. Otherwise it wakes the current choice and any different stored target, which may still have priority during grace. An insert racing expiry in `close` can still need the next sweep.

Ordinary wake-ups go to **one named subscriber** and the sweep does not say a waiting row again for **3/4 of `sweep_every`, whoever sweeps** (`notify.queue.woken`; the subscriber's own timer is spread ±25 %): a row whose addressee is alive and silent past the `grace` is offered to the **next live subscriber in the ring** of their numbers, one at a time, so every live one is reached in turn (not "the least loaded of the others": that would be the same one or two every tick and a loaded but responsive subscriber would never see the row); alone — the addressee is told again. There is no "wake everybody": an overloaded executor is answered with one wake-up per waiting row per tick, not subscribers × subscribers × rows. Wake-up format: **only** the personal channel `"<channel>:<number>"`, payload = the row id. The common channel `"<channel>"` is never written by the module — it carries the producers' data (`legacy`, `broadcast`). Reasons of a closed row: `unsent:` (never handed out), `unrouted:` (no holder), `orphaned:` (outcome unknown), `nack:`; `on_abandon(id, key, payload, reason)`; for a never-sent row only when the channel says `on_expire`. **The mode decides `send` alone**: `take`, `ack`, `nack`, the sweep bring existing rows to their end whatever the mode is now, so a channel returned to `legacy` under load drains.

### Internal

`ft_channel_check`, `ft_channel_switch` (the trigger functions), `wake` (one subscriber; NULL wakes nobody), `is_alive`, `route_holder` (the raw answer of `target_fn`), `route_target` (the holder if it is alive), `pick_target`, `pick_next` (the next live subscriber after one in the ring of their numbers: whom the sweep offers a row to when its addressee stays silent), `can_repeat`, `key_busy` (is the row held back by the order of its key: a taken row, or a waiting one of a higher priority, or of the same and a lower id), `wake_next`, `close`, `scrub`. A route holder silent longer than the channel's `alive` is "no holder".

`notify.scrub(pChannel, pPayload)` is called by `ack` and `close` when a row ends (state 2 / 3) and returns the payload to keep: the channels `report` and `file` lose the key `session` of the top level (the requester's session code, a credential the executor needs only while the row is open; the row is kept for `retain_done` / `retain_closed`, up to 90 days), a payload of those channels that is not JSON becomes NULL, every other channel is unchanged. `take` hands the executor the whole payload as before; `on_abandon` gets the cleaned one. The policy is in this one function: a configuration with another channel that carries a credential overrides it. The legacy `NOTIFY` of the channel still carries the code (the triggers of `db.notification` and `db.file` are unchanged: N−1).

### REST (administrator)

`/notify/channel/list|get|set`, `/notify/subscriber/list|count`, `/notify/queue/list|count`. `target_fn`, `on_abandon` and `on_release` are not settable over REST (they run with the module's rights): they are written by the module's own scripts.

## Channels of the platform

`init.sql` registers 20 channels, all `legacy` (the description says what each is meant to become): `http`, `outbox`, `report`, `job`, `file`, `replication`, `mq` (work — candidates for `single`); `log`, `geo`, `notify`, `inbox`, `notice`, `message`, `gateway`, `gateway_cmd` (broadcast to WebSocket servers / workers); `mq_cmd`, `mq_stalled`, `mq_dead`, `mq_refused`, `mq_floor` (to be inventoried). A configuration registers its own in its `notify/init.sql` and patch.

`expire` of the channel `http` is 10 minutes (the default for a request that gave none, counted from the first look of a subscriber; a request's own `expire` wins; `init.sql`, patch `P00000041`): a request no sender took in that time is closed "not sent", its producer is not called. It is in force only while the channel is `single`, and the 10 minutes run only for a row a subscriber has looked at — a channel with no live sender is looked over by a job of the configuration (`api.sweep_notify_channel('http')`).

`on_abandon` of the platform channels: `http` — `http.abandon` (`http/notify.sql`); `job` — `JobAbandon`; `outbox` — `OutboxAbandon` (`entity/object/document/message/outbox/routine.sql`): a `sending` message fails as "outcome unknown" ("not sent" when the sender refused the row with `unsent:`), a `prepared` one is sent again on a new row, at most 5 rows per stay in `prepared` (then it fails as "not sent"); a message with another open row is left alone; `report` — `ReportReadyAbandon` (`report/ready/routine.sql`): `progress` fails as "outcome unknown" ("not started" for `unsent:`), `canceled` is aborted; a report with another open row is left alone. The label is a fixed word, never the reason (the configuration reads labels); the reason goes to the event log. Neither callback is open to `PUBLIC`. The two registered by the owning module's `init.sql` (guarded by `to_regclass('notify.channel')`) and by patch `P00000039`. Each works in the system context, because the sweep comes from a pool with no session.

`on_release` of the platform channels: `outbox` — `ReleaseOutbox` (`entity/object/document/message/outbox/routine.sql`), `report` — `ReleaseReportReady` (`report/ready/routine.sql`); the other channels have none. The function takes `(pSwitch boolean, pLimit integer)` and looks at the objects that stand in the delivery and hold **no open row**: the old path had them when the channel was switched from `legacy`, or their callback failed and the row stayed closed. `outbox`: a `prepared` message older than the `grace` of the channel goes to the queue through `OutboxAbandon` (the bound on repeats holds), a `sending` one older than the `lease` fails as "outcome unknown". `report`: a `progress` / `canceled` report older than the `lease` is closed through `ReportReadyAbandon` (it is **not** put in the queue: its row carries the session of whoever asked, which SQL cannot restore); at the switch, one that is younger **refuses it** with their number and the age of the oldest. The sweep calls it once a minute for a `single` channel; the trigger of the switch calls it with `pSwitch = true`.

## Delivery to existing bases

`patch/v1.2/P00000035.sql` creates the module (skipped when the schema is already there) and replaces the 12 trigger functions of `table.sql` that `update.psql` never re-runs (self-contained snapshot of their bodies). `patch/v1.2/P00000040.sql` adds the column `on_release`, replaces `ft_channel_check`, creates `t_channel_switch`, `ft_channel_switch`, `notify.release`, `ReleaseOutbox`, `ReleaseReportReady` (text of the modules, byte for byte) and names the two functions on the rows `outbox` and `report` (a value an operator set is kept); re-runnable. `patch/v1.2/P00000064.sql` adds `notify.queue.priority` and replaces `notify.send` with its six-argument form (the five-argument one is dropped in the same transaction; a call with five arguments or fewer resolves as before). Rule for a new producer: `notify.send('<literal channel>', ...)` and a row in `notify.channel`; a direct `pg_notify` outside this module breaks the convention.

## Tests

Tests: the platform ships no test suite of its own; the module is meant to be checked by mutants — each check in a rolled-back transaction, each mutant red on exactly the checks it breaks — covering the module (checks and mutants), a live `LISTEN` with the exact list of wake-ups by source (nothing on the common channel), the conventions on the sources and on a base reached by the patch path, the callbacks `OutboxAbandon` / `ReportReadyAbandon`, the bound of rounds of a `prepared` message, the switch and the safety net, and the patches `P00000039`, `P00000040`.
