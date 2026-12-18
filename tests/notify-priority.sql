-- Run as kernel on a disposable, initialized database (everything is rolled back).
-- The priority of a row inside its key on an ordered channel (notify.send pPriority, notify.queue.priority):
--
--   P1  a row of priority 0 written after five rows of priority -1 is handed out as soon as the row in
--       flight is confirmed; the low rows go after it; a taken row is never passed.
--   P2  rows of one priority keep their order by id among themselves, whatever stands between them.
--   P3  the row woken after a confirmation (notify.wake_next), by notify.retarget and by the sweep is the one
--       notify.take hands out next: the highest priority, then the lowest id.
--   P4  a channel whose producers name no priority: the order by id, as before.
-- At every step exactly one waiting row of the key can be taken: every waiting row is offered to notify.take
-- and the one it hands out is compared with the expected one.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL plpgsql.check_asserts = on;

-- Offer every waiting row of the key to notify.take, oldest first; exactly one may be handed out (it is
-- confirmed at once) or none, when the key has a taken row. Returns the payload handed out, or NULL.
CREATE FUNCTION pg_temp.tt_next(pChannel text, pKey text, pSub integer, pAck boolean DEFAULT true) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE
  r       record;
  t       record;
  vGot    text;
  nId     bigint;
  nToken  bigint;
  nGot    integer := 0;
BEGIN
  -- the confirmation comes after every row was offered: a row confirmed at once would free the key
  -- for the next row of the same pass
  FOR r IN SELECT id FROM notify.queue WHERE channel = pChannel AND key = pKey AND state = 0 ORDER BY id LOOP
    SELECT * INTO t FROM notify.take(r.id, pSub);
    IF FOUND THEN
      nGot := nGot + 1;
      vGot := t.payload;
      nId := r.id;
      nToken := t.token;
    END IF;
  END LOOP;
  ASSERT nGot <= 1, format('%s rows of key %s handed out at once', nGot, pKey);
  IF pAck AND nId IS NOT NULL THEN
    PERFORM notify.ack(nId, nToken);
  END IF;
  RETURN vGot;
END $$;

DO $$
DECLARE
  s       integer;
  sDead   integer;
  t       record;
  nFirst  bigint;
  vOrder  text := '';
  vGot    text;
  nWoken  bigint;
BEGIN
  INSERT INTO notify.channel (code, mode, affinity, grace, sweep_every) VALUES
    ('tt_pr_key',   'single', 'key', interval '3 seconds', interval '1 hour'),
    ('tt_pr_plain', 'single', 'key', interval '3 seconds', interval '1 hour');

  s := notify.subscribe('node-live', 'tt_pr_key');

  -- P1: a command in flight, five boot reports behind it, then a start
  nFirst := notify.send('tt_pr_key', 'avail', 'K');
  SELECT * INTO t FROM notify.take(nFirst, s);
  ASSERT t.token IS NOT NULL, 'P1: the first row was not handed out';

  PERFORM notify.send('tt_pr_key', 'report' || g, 'K', null, null, -1) FROM generate_series(1, 5) g;
  PERFORM notify.send('tt_pr_key', 'start', 'K');

  ASSERT pg_temp.tt_next('tt_pr_key', 'K', s) IS NULL, 'P1: a row was handed out while the key had a taken row';

  PERFORM notify.ack(nFirst, t.token);

  -- P3 (wake_next): the confirmation woke the start, not the first report
  SELECT payload INTO vGot FROM notify.queue WHERE channel = 'tt_pr_key' AND key = 'K' AND state = 0 AND woken IS NOT NULL;
  ASSERT vGot = 'start', format('P3: wake_next woke %s, expected start', coalesce(vGot, 'nothing'));

  LOOP
    vGot := pg_temp.tt_next('tt_pr_key', 'K', s);
    EXIT WHEN vGot IS NULL;
    vOrder := vOrder || vGot || ' ';
  END LOOP;

  RAISE NOTICE 'P1: %', vOrder;
  ASSERT vOrder = 'start report1 report2 report3 report4 report5 ',
    format('P1: order %s', vOrder);

  -- a start that came while a report is taken waits for that report, and passes the others
  PERFORM notify.send('tt_pr_key', 'report' || g, 'K2', null, null, -1) FROM generate_series(1, 3) g;
  vGot := pg_temp.tt_next('tt_pr_key', 'K2', s, false);
  ASSERT vGot = 'report1', format('P1: first handed out %s', vGot);
  PERFORM notify.send('tt_pr_key', 'start', 'K2');
  ASSERT pg_temp.tt_next('tt_pr_key', 'K2', s) IS NULL, 'P1: the start passed a taken report';
  PERFORM notify.ack(q.id, q.token) FROM notify.queue q WHERE q.channel = 'tt_pr_key' AND q.key = 'K2' AND q.state = 1;
  ASSERT pg_temp.tt_next('tt_pr_key', 'K2', s) = 'start', 'P1: the start did not follow the taken report';
  RAISE NOTICE 'P1 ok';

  -- P2: the commands of priority 0 keep their order among themselves, the reports theirs
  vOrder := '';
  PERFORM notify.send('tt_pr_key', 'report1', 'K3', null, null, -1);
  PERFORM notify.send('tt_pr_key', 'avail', 'K3');
  PERFORM notify.send('tt_pr_key', 'report2', 'K3', null, null, -1);
  PERFORM notify.send('tt_pr_key', 'trigger', 'K3');
  PERFORM notify.send('tt_pr_key', 'start', 'K3');
  PERFORM notify.send('tt_pr_key', 'report3', 'K3', null, null, -1);
  PERFORM notify.send('tt_pr_key', 'stop', 'K3');

  LOOP
    vGot := pg_temp.tt_next('tt_pr_key', 'K3', s);
    EXIT WHEN vGot IS NULL;
    vOrder := vOrder || vGot || ' ';
  END LOOP;

  RAISE NOTICE 'P2: %', vOrder;
  ASSERT vOrder = 'avail trigger start stop report1 report2 report3 ', format('P2: order %s', vOrder);
  RAISE NOTICE 'P2 ok';

  -- P3 (retarget, sweep): rows addressed to a dead subscriber, seen past the grace
  sDead := notify.subscribe('node-dead', 'tt_pr_key');
  UPDATE notify.subscriber SET seen = clock_timestamp() - interval '1 hour' WHERE id = sDead;

  PERFORM notify.send('tt_pr_key', 'report' || g, 'K4', null, null, -1) FROM generate_series(1, 2) g;
  PERFORM notify.send('tt_pr_key', 'start', 'K4');
  UPDATE notify.queue SET target = sDead, woken = NULL, seen = clock_timestamp() - interval '10 seconds'
   WHERE channel = 'tt_pr_key' AND key = 'K4';

  PERFORM notify.retarget('tt_pr_key', 'K4');
  SELECT payload INTO vGot FROM notify.queue WHERE channel = 'tt_pr_key' AND key = 'K4' AND woken IS NOT NULL;
  ASSERT vGot = 'start', format('P3: retarget woke %s, expected start', coalesce(vGot, 'nothing'));

  UPDATE notify.queue SET target = sDead, woken = NULL WHERE channel = 'tt_pr_key' AND key = 'K4';
  PERFORM notify.sweep_channel('tt_pr_key', 100);
  SELECT string_agg(payload, ' ' ORDER BY id) INTO vGot
    FROM notify.queue WHERE channel = 'tt_pr_key' AND key = 'K4' AND woken IS NOT NULL;
  ASSERT vGot = 'start', format('P3: the sweep woke %s, expected start', coalesce(vGot, 'nothing'));

  -- a key whose row is taken has nothing woken by the sweep, whatever waits behind it
  vGot := pg_temp.tt_next('tt_pr_key', 'K4', s, false);
  ASSERT vGot = 'start', format('P3: handed out %s', vGot);
  UPDATE notify.queue SET target = sDead, woken = NULL WHERE channel = 'tt_pr_key' AND key = 'K4' AND state = 0;
  PERFORM notify.sweep_channel('tt_pr_key', 100);
  SELECT count(*) INTO nWoken FROM notify.queue WHERE channel = 'tt_pr_key' AND key = 'K4' AND state = 0 AND woken IS NOT NULL;
  ASSERT nWoken = 0, format('P3: the sweep woke %s rows behind a taken one', nWoken);
  RAISE NOTICE 'P3 ok';

  -- P4: no priority named: the order by id
  vOrder := '';
  s := notify.subscribe('node-plain', 'tt_pr_plain');
  PERFORM notify.send('tt_pr_plain', 'c' || g, 'K') FROM generate_series(1, 5) g;

  LOOP
    vGot := pg_temp.tt_next('tt_pr_plain', 'K', s);
    EXIT WHEN vGot IS NULL;
    vOrder := vOrder || vGot || ' ';
  END LOOP;

  ASSERT vOrder = 'c1 c2 c3 c4 c5 ', format('P4: order %s', vOrder);
  ASSERT (SELECT count(*) FROM notify.queue WHERE channel = 'tt_pr_plain' AND priority <> 0) = 0, 'P4: a priority other than 0';
  RAISE NOTICE 'P4 ok';
END $$;

ROLLBACK;
