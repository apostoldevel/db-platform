-- Measure an isolated burst on an ordered channel after it drains, before retention runs.
-- psql -X -v channel=name -v first_id=1 -v last_id=500 -f notify-free-wait.sql
-- Include the entire history of the burst for each key. Use a channel that stamps
-- seen at producer commit. A first look later than commit cannot date a blocker.
-- Times approximate visibility at commit. No retries: only the last take is stored.
-- Compare the wait after earlier ids with the time actually eligible under key_busy.
-- The latter includes separate free intervals before and after a higher priority row.
\set ON_ERROR_STOP on

WITH burst AS (
  SELECT q.id, q.key, q.priority, q.seen, q.taken, q.done, q.state, q.attempts,
         coalesce(q.taken, q.done) AS stop
    FROM notify.queue q JOIN notify.channel c ON c.code = q.channel
   WHERE q.channel = :'channel' AND c.affinity <> 'any'
     AND q.id BETWEEN :'first_id'::bigint AND :'last_id'::bigint
), invalid AS (
  SELECT count(*) AS invalid_rows FROM burst
   WHERE seen IS NULL OR done IS NULL OR state < 2 OR attempts > 1
      OR (taken IS NULL) <> (attempts = 0) OR seen > stop OR stop > done
), blockers AS (
  SELECT q.id, q.state, q.seen, q.stop,
         CASE WHEN p.id < q.id THEN p.done END AS previous_done,
         CASE WHEN p.priority > q.priority OR (p.priority = q.priority AND p.id < q.id)
              THEN p.seen ELSE p.taken END AS busy_from, p.done AS busy_until
    FROM burst q LEFT JOIN burst p ON p.key = q.key AND p.id <> q.id
   WHERE (SELECT invalid_rows FROM invalid) = 0
), waits AS (
  SELECT id, state,
         greatest(interval '0', stop - greatest(seen, max(previous_done))) AS by_id,
         tstzmultirange(tstzrange(seen, stop)) -
           coalesce(range_agg(tstzrange(busy_from, busy_until)) FILTER (WHERE busy_from IS NOT NULL),
                    '{}'::tstzmultirange) AS free
    FROM blockers GROUP BY id, state, seen, stop
), measured AS (
  SELECT id, state, by_id,
         coalesce((SELECT sum(upper(r) - lower(r)) FROM unnest(free) r), interval '0') AS eligible
    FROM waits
)
SELECT (SELECT invalid_rows FROM invalid) AS invalid_rows,
       count(*) AS measured, count(*) FILTER (WHERE state = 3) AS closed,
       count(*) FILTER (WHERE by_id > interval '4 seconds') AS by_id_over_4s,
       count(*) FILTER (WHERE eligible > interval '4 seconds') AS eligible_over_4s,
       max(by_id) AS max_by_id, max(eligible) AS max_eligible
  FROM measured;
