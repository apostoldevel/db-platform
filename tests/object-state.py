"""Run with psycopg 3 as superuser on a disposable initialized database.

The concurrency check commits a new object and its history.
"""
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone
from time import monotonic, sleep

import psycopg


def connect():
    conn = psycopg.connect(autocommit=True, options="-c statement_timeout=15000")
    conn.execute("SET SESSION AUTHORIZATION kernel")
    conn.execute("SET search_path = kernel, pg_temp")
    conn.execute("""SELECT SessionIn(GetSession(GetUser('admin'),CreateSystemOAuth2(),'history','127.0.0.1',true,false),'history','127.0.0.1');""")
    return conn


def change(conn, state, date):
    return conn.execute("SELECT AddObjectState(%s, %s, %s)", (obj, state, date)).fetchone()[0]


def history(conn):
    return conn.execute("""
        SELECT id, state, validFromDate, validToDate FROM db.object_state
         WHERE object = %s ORDER BY validFromDate, validToDate
    """, (obj,)).fetchall()


start, middle, end = [datetime(2020, 1, day, tzinfo=timezone.utc) for day in (1, 2, 3)]
with connect() as a, connect() as b:
    first, second = [r[0] for r in a.execute("SELECT id FROM db.state ORDER BY id LIMIT 2")]
    maximum = a.execute("SELECT MaxDate()::timestamptz").fetchone()[0]
    obj = a.execute("""
        INSERT INTO db.object (id, type)
        SELECT gen_random_uuid(), t.id FROM db.type t JOIN db.class_tree c ON c.id = t.class
         WHERE NOT c.abstract AND c.entity = GetEntity('job') LIMIT 1 RETURNING id
    """).fetchone()[0]
    original = change(a, first, start)
    assert history(a) == [(original, first, start, maximum)]

    with a.transaction(force_rollback=True):
        later = change(a, second, end)
        split = change(a, second, middle)
        assert change(a, first, middle) == split
        assert history(a) == [(original, first, start, middle), (split, first, middle, end),
                              (later, second, end, maximum)]

    with a.transaction(force_rollback=True):
        a.execute("UPDATE db.object_state SET validToDate = %s WHERE id = %s", (middle, original))
        after = change(a, second, end)
        assert history(a) == [(original, first, start, middle), (after, second, end, maximum)]

    with a.transaction(force_rollback=True):
        a.execute("""INSERT INTO db.object_state (object, state, validFromDate, validToDate)
                     VALUES (%s, %s, %s, %s)""", (obj, second, middle, middle))
        change(a, second, end)
        assert history(a)[0] == (original, first, start, end)

    # The second writer starts with the old period visible and must wait
    # for the first. Its backdated split must end at the new boundary.
    with ThreadPoolExecutor(max_workers=1) as pool:
        with a.transaction():
            later = change(a, second, end)
            pending = pool.submit(change, b, second, middle)
            deadline = monotonic() + 5
            while not a.execute("SELECT pg_backend_pid() = ANY(pg_blocking_pids(%s))",
                                (b.info.backend_pid,)).fetchone()[0]:
                if pending.done() or monotonic() > deadline:
                    raise AssertionError("second writer did not wait for the first")
                sleep(0.01)
        split = pending.result()
    assert history(a) == [(original, first, start, middle), (split, second, middle, end),
                          (later, second, end, maximum)]
