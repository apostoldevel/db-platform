"""Run with psycopg 3.3+ as kernel on a disposable database (libpq environment).

Use the platform's stable code -> integer lookup as a route callback. Negative
fixture ids keep this independent of both the application and subscriber sequences.
"""
import secrets
import time
from concurrent.futures import ThreadPoolExecutor

import psycopg
from psycopg import sql


def check(first, overlap):
    channel = "route_" + secrets.token_hex(8)
    old = -secrets.randbelow(1_000_000_000) - 1
    new = old - 1
    with psycopg.connect(autocommit=True) as observer, psycopg.connect() as a, psycopg.connect() as b:
        query = observer.execute
        with observer.transaction():
            query("""INSERT INTO notify.channel(code, mode, affinity, target_fn)
                     VALUES (%s, 'single', 'route', 'kernel.getapplication')""", (channel,))
            for sub in (old, new):
                query("""INSERT INTO notify.subscriber(id, node, channel) OVERRIDING SYSTEM VALUE
                         VALUES (%s, %s, %s)""", (sub, str(sub), channel))
                query(sql.SQL("LISTEN {}").format(sql.Identifier(f"{channel}:{sub}")))
            query("INSERT INTO oauth2.application(id, type, code) VALUES (%s, 'S', %s)", (old, channel))

        def move():
            a.execute("UPDATE oauth2.application SET id = %s WHERE code = %s", (new, channel))
            a.execute("SELECT notify.retarget(%s, %s)", (channel, channel))

        def send():
            b.execute("SELECT notify.send(%s, 'payload', %s)", (channel, channel))

        try:
            for conn in (a, b):
                conn.execute("SET LOCAL statement_timeout = '8s'")
            leader, follower, start, finish = (a, b, move, send) if first == "move" else (b, a, send, move)
            start()
            waited = False
            if overlap:
                with ThreadPoolExecutor(1) as pool:
                    pending = pool.submit(finish)
                    deadline = time.monotonic() + 4
                    while not pending.done() and time.monotonic() < deadline:
                        if query("SELECT %s = ANY(pg_blocking_pids(%s))",
                                 (leader.info.backend_pid, follower.info.backend_pid)).fetchone()[0]:
                            waited = True
                            break
                        time.sleep(0.01)
                    leader.commit()
                    pending.result()
            else:
                leader.commit()
                finish()
            follower.commit()
            rows = query("SELECT id, target FROM notify.queue WHERE channel = %s AND state = 0",
                         (channel,)).fetchall()
            # A marker on the same connection bounds the notifications from both commits.
            marker = f"{channel}:{new}"
            query("SELECT pg_notify(%s, 'end')", (marker,))
            wakes = []
            for event in observer.notifies(timeout=2):
                if event.payload == "end":
                    break
                wakes.append((event.channel, event.payload))
            else:
                raise RuntimeError("missing notification marker")
            expected = [new] if first == "move" else [old, new]
            ok = (waited == overlap and len(rows) == 1 and rows[0][1] == new
                  and wakes == [(f"{channel}:{sub}", str(rows[0][0])) for sub in expected])
            print("ok" if ok else "FAIL", first, "overlap" if overlap else "sequential",
                  f"{waited=} {old=} {new=} {rows=} {wakes=}")
            return ok
        finally:
            a.rollback()
            b.rollback()
            with observer.transaction():
                query("DELETE FROM notify.queue WHERE channel = %s", (channel,))
                query("DELETE FROM notify.subscriber WHERE channel = %s", (channel,))
                query("DELETE FROM notify.channel WHERE code = %s", (channel,))
                query("DELETE FROM oauth2.application WHERE code = %s", (channel,))


if __name__ == "__main__":
    results = [check(first, overlap) for overlap in (False, True) for first in ("move", "send")]
    raise SystemExit(int(not all(results)))
