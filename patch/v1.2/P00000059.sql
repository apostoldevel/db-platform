--------------------------------------------------------------------------------
-- P00000059 -------------------------------------------------------------------
--------------------------------------------------------------------------------
-- N-1: expand; old binary: the same notifications, until a configuration calls MuteNotification.
--
-- An event handler may keep the notification of its own run off the notify channel (MuteNotification).
--
-- The trigger t_notification_after_insert exists; only its function is replaced. The text is the text of
-- notification/table.sql, byte for byte (update.psql does not reload table.sql -- hence this patch). Kernel phase, no
-- \connect, no session, repeatable.
--------------------------------------------------------------------------------

/**
 * @brief Dispatch pg_notify signals after a notification insert (notify, inbox, outbox, report channels).
 * A row marked by MuteNotification whose state did not change is kept but not sent on the notify channel.
 * @see MuteNotification
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION db.ft_notification_after_insert()
RETURNS     trigger
AS $$
DECLARE
  vClass    text;
  vEntity   text;
  vAction   text;
  bMute     boolean := false;
BEGIN
  -- The mark of MuteNotification is taken once, by the row it names. A change of state is always sent.
  IF current_setting('notification.mute', true) = concat_ws(':', NEW.object, NEW.method) THEN
    PERFORM set_config('notification.mute', '', true);
    bMute := NEW.state_old IS NOT DISTINCT FROM NEW.state_new;
  END IF;

  IF NOT GetNotificationMode() THEN
	RETURN NEW;
  END IF;

  IF NOT bMute THEN
    PERFORM notify.send('notify', row_to_json(NEW)::text);
  END IF;

  vEntity := GetEntityCode(NEW.entity);

  IF vEntity = 'message' THEN

    vClass := GetClassCode(NEW.class);
    vAction := GetActionCode(NEW.action);

    IF vClass = 'inbox' THEN
      IF vAction = 'create' THEN
        PERFORM notify.send('inbox', NEW.object::text);
      END IF;
    ELSIF vClass = 'outbox' THEN
      IF vAction = 'submit' OR vAction = 'repeat' THEN
        PERFORM notify.send('outbox', NEW.object::text);
      END IF;
    END IF;

  ELSIF vEntity = 'report_ready' THEN

    vAction := GetActionCode(NEW.action);

    IF vAction = 'execute' THEN
      PERFORM notify.send('report', json_build_object('session', current_session(), 'id', NEW.object)::text);
    END IF;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;
