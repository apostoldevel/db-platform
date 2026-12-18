-- Priority of a row inside its key on an ordered notify channel.
-- The column notify.queue.priority (0 for every existing row) and notify.send with a sixth argument pPriority.
-- The five-argument form is dropped and the new one created in one transaction: producers call notify.send on hot
-- paths, and two forms with defaults would make every call of five arguments or fewer ambiguous.
-- take, wake_next, retarget and sweep_channel come with update.psql; until then the order stays by id.
-- N-1: expand; old binary: unchanged, the subscribers call take, ack, nack, hold and sweep with the same arguments, and a call of notify.send with five arguments or fewer resolves to the new form.
BEGIN;
SET LOCAL lock_timeout = '3s';

ALTER TABLE notify.queue ADD COLUMN IF NOT EXISTS priority integer NOT NULL DEFAULT 0;
COMMENT ON COLUMN notify.queue.priority IS 'Order inside a key of an ordered channel: no taken row of the key, then the highest priority, then the lowest id. Default 0.';

DROP FUNCTION IF EXISTS notify.send(text, text, text, interval, integer);

CREATE OR REPLACE FUNCTION notify.send (
  pChannel      text,
  pPayload      text,
  pKey          text DEFAULT null,
  pExpire       interval DEFAULT null,
  pMaxAttempts  integer DEFAULT null,
  pPriority     integer DEFAULT null
) RETURNS       bigint
AS $$
DECLARE
  c             record;
  nId           bigint;
  nTarget       integer;
BEGIN
  SELECT mode, affinity, target_fn, alive INTO c FROM notify.channel WHERE code = pChannel;

  IF NOT FOUND THEN
    -- A channel nobody classified is a broadcast, as it always was; it is
    -- written down so that someone looks at it. The exception never leaves
    -- this block: the producer is not rolled back for want of a policy.
    BEGIN
      INSERT INTO notify.channel (code, mode, classified, description)
      VALUES (pChannel, 'broadcast', false, 'recorded by notify.send on first sight')
      ON CONFLICT DO NOTHING;
    EXCEPTION
    WHEN OTHERS THEN
      NULL;
    END;

    PERFORM pg_notify(pChannel, pPayload);
    RETURN NULL;
  END IF;

  IF c.mode <> 'single' THEN
    PERFORM pg_notify(pChannel, pPayload);
    RETURN NULL;
  END IF;

  nTarget := notify.pick_target(pChannel, c.affinity, pKey, c.target_fn, c.alive);

  -- a negative number of repeats is "none": the CHECK of the queue would refuse it, and the
  -- producer would be rolled back for a number it passes through (http.request has no CHECK).
  INSERT INTO notify.queue (channel, payload, key, expire, max_attempts, dedupe, target, priority)
  SELECT pChannel, pPayload, pKey, pExpire,
         CASE WHEN pMaxAttempts < 0 THEN 0 ELSE pMaxAttempts END,
         (d.dedupe AND pKey IS NOT NULL), nTarget, coalesce(pPriority, 0)
    FROM notify.channel d
   WHERE d.code = pChannel
  ON CONFLICT (channel, key) WHERE dedupe DO NOTHING
  RETURNING id INTO nId;

  IF nId IS NULL THEN
    -- a duplicate of a dedupe channel: the row that is already there is the answer.
    SELECT id INTO nId FROM notify.queue WHERE channel = pChannel AND key = pKey AND dedupe;
    RETURN nId;
  END IF;

  -- nobody to name (a route without a live holder, a channel without a live
  -- subscriber): the row waits, the sweep of whoever comes first readdresses it or
  -- closes it unrouted. A wake-up has nobody to go to.
  IF nTarget IS NOT NULL THEN
    PERFORM notify.wake(pChannel, nId, nTarget);
  END IF;

  RETURN nId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

REVOKE ALL ON FUNCTION notify.send(text, text, text, interval, integer, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION notify.send(text, text, text, interval, integer, integer) TO daemon, apibot;

COMMIT;
