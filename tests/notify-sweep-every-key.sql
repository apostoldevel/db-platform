-- Run as kernel on a disposable, initialized database.
-- notify.sweep_channel on an ordered channel (affinity key or route) looks at the first waiting
-- row of every key, not at the oldest rows of the channel: a row behind an earlier row of its own
-- key, or a row woken a moment ago with the right addressee, takes no place in the limit. The
-- expired and the unrouted are closed over every waiting row. The channel 'any' is not touched here.
--
--   K1  route: 500 keys x 5 rows addressed to a dead subscriber, the holder alive. Every first row
--       is readdressed and woken within ceil(500 / limit) sweeps; the rows behind them are not woken.
--   K2  route: 150 keys whose first rows were just woken at the right holder, then 10 keys whose
--       first rows name a dead subscriber: one sweep reaches the 10.
--   K3  an expired row that is not the first of its key is closed by the first sweep.
--   K4  route, no holder: the waiting rows of the key past the grace are closed 'unrouted', also
--       behind a taken first row; the rows of a key with a live holder stay.
--   K5  key: 200 keys x 2 rows addressed to a dead subscriber: the first rows get a live addressee
--       in ceil(200 / limit) sweeps; a key whose first row is taken has nothing woken.
--   K6  key: a first row with no addressee, inside the grace, gets a live one at the first sweep.
-- sweep_every is an hour: a row woken once is not woken again within the run, however slow the base.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL plpgsql.check_asserts = on;

CREATE TEMP TABLE tt_holder (key text PRIMARY KEY, sub integer);
GRANT ALL ON TABLE tt_holder TO PUBLIC;

CREATE FUNCTION kernel.tt_sweep_route(pKey text) RETURNS integer
LANGUAGE sql AS $$ SELECT sub FROM pg_temp.tt_holder WHERE key = pKey $$;

DO $$
DECLARE
  sDead   integer;
  sLive   integer;
  sDead2  integer;
  sLive2  integer;
  n       integer;
  t       integer;
BEGIN
  INSERT INTO notify.channel (code, mode, affinity, target_fn, grace, sweep_every) VALUES
    ('tt_sk_route', 'single', 'route', 'kernel.tt_sweep_route', interval '3 seconds', interval '1 hour'),
    ('tt_sk_key',   'single', 'key',   null,                    interval '3 seconds', interval '1 hour');

  sDead := notify.subscribe('node-dead', 'tt_sk_route');
  sLive := notify.subscribe('node-live', 'tt_sk_route');
  sDead2 := notify.subscribe('node-dead2', 'tt_sk_key');
  sLive2 := notify.subscribe('node-live2', 'tt_sk_key');
  UPDATE notify.subscriber SET seen = clock_timestamp() - interval '1 hour' WHERE id IN (sDead, sDead2);

  -- K1: keys written one after another, so the oldest 100 rows of the channel are 20 keys
  INSERT INTO pg_temp.tt_holder SELECT 'k' || k, sLive FROM generate_series(1, 500) k;
  INSERT INTO notify.queue (channel, key, payload, target, seen)
  SELECT 'tt_sk_route', 'k' || k, r::text, sDead, clock_timestamp() - interval '10 seconds'
    FROM generate_series(1, 500) k, generate_series(1, 5) r
   ORDER BY k, r;

  t := 0;
  LOOP
    SELECT count(*) INTO n
      FROM (SELECT DISTINCT ON (key) target, woken FROM notify.queue
             WHERE channel = 'tt_sk_route' AND key LIKE 'k%' ORDER BY key, id) h
     WHERE h.target IS DISTINCT FROM sLive OR h.woken IS NULL;
    EXIT WHEN n = 0 OR t >= 30;
    PERFORM notify.sweep_channel('tt_sk_route', 100);
    t := t + 1;
  END LOOP;

  RAISE NOTICE 'K1: % sweeps to wake every first row of 500 keys (limit 100), % first rows left', t, n;
  ASSERT n = 0, format('K1: %s first rows not woken after %s sweeps', n, t);
  ASSERT t = 5, format('K1: %s sweeps, expected 5', t);

  SELECT count(*) INTO n FROM notify.queue q
   WHERE q.channel = 'tt_sk_route' AND q.key LIKE 'k%' AND q.woken IS NOT NULL
     AND q.id <> (SELECT min(p.id) FROM notify.queue p WHERE p.channel = q.channel AND p.key = q.key);
  ASSERT n = 0, format('K1: %s rows behind a first row were woken', n);
  RAISE NOTICE 'K1 ok';

  DELETE FROM notify.queue WHERE channel = 'tt_sk_route';

  -- K2: 150 first rows just woken at the right holder, then 10 first rows at a dead one
  INSERT INTO pg_temp.tt_holder SELECT 'w' || k, sLive FROM generate_series(1, 160) k;
  INSERT INTO notify.queue (channel, key, payload, target, seen, woken)
  SELECT 'tt_sk_route', 'w' || k, '1', CASE WHEN k <= 150 THEN sLive ELSE sDead END,
         clock_timestamp() - interval '10 seconds', CASE WHEN k <= 150 THEN clock_timestamp() END
    FROM generate_series(1, 160) k
   ORDER BY k;

  PERFORM notify.sweep_channel('tt_sk_route', 100);

  SELECT count(*) INTO n FROM notify.queue
   WHERE channel = 'tt_sk_route' AND key IN (SELECT 'w' || k FROM generate_series(151, 160) k)
     AND target = sLive AND woken IS NOT NULL;
  ASSERT n = 10, format('K2: %s of 10 rows behind 150 freshly woken ones were reached', n);
  RAISE NOTICE 'K2 ok';

  DELETE FROM notify.queue WHERE channel = 'tt_sk_route';

  -- K3: the second row of a key is expired, the first is not
  INSERT INTO pg_temp.tt_holder VALUES ('e1', sLive);
  INSERT INTO notify.queue (channel, key, payload, target, seen, expire) VALUES
    ('tt_sk_route', 'e1', '1', sLive, clock_timestamp(), null),
    ('tt_sk_route', 'e1', '2', sLive, clock_timestamp() - interval '10 seconds', interval '1 second');

  PERFORM notify.sweep_channel('tt_sk_route', 100);

  SELECT count(*) INTO n FROM notify.queue
   WHERE channel = 'tt_sk_route' AND key = 'e1' AND payload = '2' AND state = 3 AND error = 'unsent: expired';
  ASSERT n = 1, 'K3: the expired second row of a key is not closed';
  SELECT count(*) INTO n FROM notify.queue WHERE channel = 'tt_sk_route' AND key = 'e1' AND payload = '1' AND state = 0;
  ASSERT n = 1, 'K3: the first row of the key is not waiting';
  RAISE NOTICE 'K3 ok';

  DELETE FROM notify.queue WHERE channel = 'tt_sk_route';

  -- K4: no holder for 'u1' (first row taken, two waiting past the grace); a live holder for 'u2'
  INSERT INTO pg_temp.tt_holder VALUES ('u2', sLive);
  INSERT INTO notify.queue (channel, key, payload, target, seen, state, owner, token, taken, lease_until, attempts) VALUES
    ('tt_sk_route', 'u1', '1', null, clock_timestamp() - interval '10 seconds', 1, sDead, 1, clock_timestamp(), clock_timestamp() + interval '1 minute', 1);
  INSERT INTO notify.queue (channel, key, payload, target, seen) VALUES
    ('tt_sk_route', 'u1', '2', sDead, clock_timestamp() - interval '10 seconds'),
    ('tt_sk_route', 'u1', '3', sDead, clock_timestamp() - interval '10 seconds'),
    ('tt_sk_route', 'u2', '1', sDead, clock_timestamp() - interval '10 seconds'),
    ('tt_sk_route', 'u2', '2', sDead, clock_timestamp() - interval '10 seconds');

  PERFORM notify.sweep_channel('tt_sk_route', 100);

  SELECT count(*) INTO n FROM notify.queue WHERE channel = 'tt_sk_route' AND key = 'u1' AND state = 3 AND error = 'unrouted: no holder';
  ASSERT n = 2, format('K4: %s of 2 waiting rows without a holder closed', n);
  SELECT count(*) INTO n FROM notify.queue WHERE channel = 'tt_sk_route' AND key = 'u1' AND state = 1;
  ASSERT n = 1, 'K4: the taken row is touched';
  SELECT count(*) INTO n FROM notify.queue WHERE channel = 'tt_sk_route' AND key = 'u2' AND state = 0;
  ASSERT n = 2, 'K4: rows with a live holder were closed';
  RAISE NOTICE 'K4 ok';

  -- K5: key affinity
  INSERT INTO notify.queue (channel, key, payload, target, seen)
  SELECT 'tt_sk_key', 'h' || k, r::text, sDead2, clock_timestamp() - interval '10 seconds'
    FROM generate_series(1, 200) k, generate_series(1, 2) r
   ORDER BY k, r;
  INSERT INTO notify.queue (channel, key, payload, target, seen, state, owner, token, taken, lease_until, attempts) VALUES
    ('tt_sk_key', 'busy', '1', sLive2, clock_timestamp(), 1, sLive2, 2, clock_timestamp(), clock_timestamp() + interval '1 minute', 1);
  INSERT INTO notify.queue (channel, key, payload, target, seen) VALUES
    ('tt_sk_key', 'busy', '2', sDead2, clock_timestamp() - interval '10 seconds');

  t := 0;
  LOOP
    SELECT count(*) INTO n
      FROM (SELECT DISTINCT ON (key) target, woken FROM notify.queue
             WHERE channel = 'tt_sk_key' AND key LIKE 'h%' ORDER BY key, id) h
     WHERE h.target IS DISTINCT FROM sLive2 OR h.woken IS NULL;
    EXIT WHEN n = 0 OR t >= 30;
    PERFORM notify.sweep_channel('tt_sk_key', 100);
    t := t + 1;
  END LOOP;

  RAISE NOTICE 'K5: % sweeps for 200 keys (limit 100), % first rows left', t, n;
  ASSERT n = 0 AND t = 2, format('K5: %s first rows left after %s sweeps, expected 0 after 2', n, t);
  SELECT count(*) INTO n FROM notify.queue WHERE channel = 'tt_sk_key' AND key = 'busy' AND payload = '2' AND woken IS NOT NULL;
  ASSERT n = 0, 'K5: a row behind a taken row was woken';
  RAISE NOTICE 'K5 ok';

  -- K6
  INSERT INTO notify.queue (channel, key, payload, target, seen) VALUES ('tt_sk_key', 'none', '1', null, clock_timestamp());
  PERFORM notify.sweep_channel('tt_sk_key', 100);
  SELECT count(*) INTO n FROM notify.queue WHERE channel = 'tt_sk_key' AND key = 'none' AND target = sLive2 AND woken IS NOT NULL;
  ASSERT n = 1, 'K6: a first row without an addressee inside the grace was not addressed';
  RAISE NOTICE 'K6 ok';

  -- A missing holder inside grace consumes no slot. A changed address precedes a repeat.
  DELETE FROM notify.queue WHERE channel IN ('tt_sk_route', 'tt_sk_key');
  INSERT INTO pg_temp.tt_holder VALUES ('repeat', sLive), ('moved', sLive);
  INSERT INTO notify.queue (channel, key, payload, target, seen) VALUES
    ('tt_sk_route', 'missing', '1', NULL, clock_timestamp()),
    ('tt_sk_route', 'repeat', '1', sLive, clock_timestamp() - interval '10 seconds'),
    ('tt_sk_route', 'moved', '1', sDead, clock_timestamp());
  PERFORM notify.sweep_channel('tt_sk_route', 1);
  ASSERT EXISTS (SELECT FROM notify.queue WHERE channel = 'tt_sk_route' AND key = 'moved'
                  AND target = sLive AND woken IS NOT NULL), 'changed route missed';

  -- All repeats are eligible. Address first, then NULL, oldest wake, and lowest id.
  INSERT INTO notify.queue (channel, key, payload, target, seen, woken)
  SELECT 'tt_sk_key', k::text, '1', CASE WHEN k <> 5 THEN sLive2 END,
         now() - interval '4 hours', now() - age
    FROM unnest(ARRAY[interval '2 hours', interval '3 hours', interval '3 hours', NULL, NULL])
         WITH ORDINALITY AS r(age, k) ORDER BY k;
  FOREACH n IN ARRAY ARRAY[5, 4, 2, 3, 1] LOOP
    PERFORM notify.sweep_channel('tt_sk_key', 1);
    ASSERT EXISTS (SELECT FROM notify.queue WHERE channel = 'tt_sk_key' AND key = n::text
                    AND target = sLive2 AND woken >= now()), format('missed key %s', n);
  END LOOP;
END
$$;

ROLLBACK;
