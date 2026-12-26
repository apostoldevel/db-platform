--------------------------------------------------------------------------------
-- Notification ----------------------------------------------------------------
--------------------------------------------------------------------------------

/**
 * @brief Retrieve notifications since a given date, filtered by object-level access control and by area.
 * @param {timestamptz} pDateFrom - Start timestamp (inclusive)
 * @param {uuid} pUserId - User whose permissions are checked; defaults to current session user
 * @return {SETOF Notification} - Accessible notification rows
 * @note Of the objects pUserId may read: an object that is not a document, a
 *       document of the session's area tree (the rule of CheckObjectArea), or an
 *       object read is granted on to pUserId personally, not to a group. An
 *       administrator and the bot are not bound by the area. The area tree and
 *       that exemption are the session's, not those of pUserId.
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION Notification (
  pDateFrom     timestamptz,
  pUserId       uuid DEFAULT current_userid()
) RETURNS       SETOF Notification
AS $$
  WITH access AS (
    WITH member_group AS (
        SELECT pUserId AS userid UNION SELECT userid FROM db.member_group WHERE member = pUserId
    )
    SELECT a.object, bit_or(a.allow) & ~bit_or(a.deny) AS mask,
           bool_or(a.userid = pUserId AND a.allow & B'100' = B'100') AS own
      FROM db.notification n INNER JOIN db.aou       a ON n.object = a.object
                             INNER JOIN member_group m ON a.userid = m.userid
     WHERE n.datetime >= pDateFrom
     GROUP BY a.object
  ), given AS (
    SELECT a.object
      FROM access a LEFT JOIN db.document d ON a.object = d.id
     WHERE a.mask & B'100' = B'100'
       AND ((SELECT IsAdminOrBot()) OR a.own OR d.id IS NULL OR d.area IN (SELECT id FROM DocumentAreaTreeId))
  )
  -- IS TRUE keeps the set a hashed subplan: joined, it is taken for a few rows
  -- and read once for every notification.
  SELECT n.* FROM Notification n
   WHERE n.datetime >= pDateFrom
     AND (n.object IN (SELECT object FROM given)) IS TRUE
$$ LANGUAGE SQL STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION CheckNotificationArea ----------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Whether the area lets the events of an object through to a user.
 * @param {uuid} pObject - Object identifier
 * @param {uuid} pUserId - User the event is for; defaults to current session user
 * @return {boolean} - true if the area does not keep the event from the user
 * @note The area is the session's, not that of pUserId. A configuration may
 *       redefine the function where users are given events by more than the area.
 * @see CheckObjectArea, FilterListener
 * @since 1.2.74
 */
CREATE OR REPLACE FUNCTION CheckNotificationArea (
  pObject       uuid,
  pUserId       uuid DEFAULT current_userid()
) RETURNS       boolean
AS $$
BEGIN
  RETURN CheckObjectArea(pObject);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION CreateNotification -------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Insert a new notification record into the audit trail.
 * @param {uuid} pEntity - Entity type identifier
 * @param {uuid} pClass - Class identifier
 * @param {uuid} pAction - Workflow action identifier
 * @param {uuid} pMethod - Workflow method identifier
 * @param {uuid} pStateOld - Previous state identifier (nullable)
 * @param {uuid} pStateNew - New state identifier (nullable)
 * @param {uuid} pObject - Affected object identifier
 * @param {uuid} pUserId - User who triggered the action; defaults to current session user
 * @param {timestamptz} pDateTime - Event timestamp; defaults to now
 * @return {uuid} - New notification identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CreateNotification (
  pEntity       uuid,
  pClass        uuid,
  pAction       uuid,
  pMethod       uuid,
  pStateOld     uuid,
  pStateNew     uuid,
  pObject       uuid,
  pUserId       uuid DEFAULT current_userid(),
  pDateTime     timestamptz DEFAULT Now()
) RETURNS       uuid
AS $$
DECLARE
  uId           uuid;
BEGIN
  INSERT INTO db.notification (entity, class, action, method, state_old, state_new, object, userid, datetime)
  VALUES (pEntity, pClass, pAction, pMethod, pStateOld, pStateNew, pObject, pUserId, pDateTime)
  RETURNING id INTO uId;

  RETURN uId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION EditNotification ---------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Update an existing notification record (NULL parameters keep current values).
 * @param {uuid} pId - Notification identifier
 * @param {uuid} pEntity - Entity type identifier
 * @param {uuid} pClass - Class identifier
 * @param {uuid} pAction - Workflow action identifier
 * @param {uuid} pMethod - Workflow method identifier
 * @param {uuid} pStateOld - Previous state identifier
 * @param {uuid} pStateNew - New state identifier
 * @param {uuid} pObject - Affected object identifier
 * @param {uuid} pUserId - User identifier
 * @param {timestamptz} pDateTime - Event timestamp
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION EditNotification (
  pId           uuid,
  pEntity       uuid DEFAULT null,
  pClass        uuid DEFAULT null,
  pAction       uuid DEFAULT null,
  pMethod       uuid DEFAULT null,
  pStateOld     uuid DEFAULT null,
  pStateNew     uuid DEFAULT null,
  pObject       uuid DEFAULT null,
  pUserId       uuid DEFAULT null,
  pDateTime     timestamptz DEFAULT null
) RETURNS       void
AS $$
BEGIN
  UPDATE db.notification
     SET entity = coalesce(pEntity, entity),
         class = coalesce(pClass, class),
         action = coalesce(pAction, action),
         method = coalesce(pMethod, method),
         state_old = coalesce(pStateOld, state_old),
         state_new = coalesce(pStateNew, state_new),
         object = coalesce(pObject, object),
         userid = coalesce(pUserId, userid),
         datetime = coalesce(pDateTime, datetime)
   WHERE id = pId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION DeleteNotification -------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Delete a notification record by identifier.
 * @param {uuid} pId - Notification identifier
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION DeleteNotification (
  pId            uuid
) RETURNS        void
AS $$
BEGIN
  DELETE FROM db.notification WHERE id = pId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION AddNotification ----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Add a notification, resolving the entity from the class tree automatically.
 * @param {uuid} pClass - Class identifier (entity is derived from it)
 * @param {uuid} pAction - Workflow action identifier
 * @param {uuid} pMethod - Workflow method identifier
 * @param {uuid} pStateOld - Previous state identifier (nullable)
 * @param {uuid} pStateNew - New state identifier (nullable)
 * @param {uuid} pObject - Affected object identifier
 * @param {uuid} pUserId - User who triggered the action; defaults to current session user
 * @param {timestamptz} pDateTime - Event timestamp; defaults to now
 * @return {void}
 * @see CreateNotification
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION AddNotification (
  pClass        uuid,
  pAction       uuid,
  pMethod       uuid,
  pStateOld     uuid,
  pStateNew     uuid,
  pObject       uuid,
  pUserId       uuid DEFAULT current_userid(),
  pDateTime     timestamptz DEFAULT Now()
) RETURNS       void
AS $$
DECLARE
  uEntity        uuid;
BEGIN
  SELECT entity INTO uEntity FROM db.class_tree WHERE id = pClass;
  PERFORM CreateNotification(uEntity, pClass, pAction, pMethod, pStateOld, pStateNew, pObject, pUserId, pDateTime);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION MuteNotification ---------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Mark the run of a method as no news: its notification is stored, but not sent on the notify channel.
 *
 * For a frequent method that usually changes nothing: every send serializes the commits of its transactions with the
 * others. An event handler calls it when the run changed nothing its subscribers need. The mark lives until the end of
 * the transaction and is taken once, by the notification of this object and this method; a notification that carries a
 * change of state is sent all the same. The inbox, outbox and report channels are not affected. Without a running
 * method (no context) nothing is marked.
 * @param {uuid} pObject - Object identifier; defaults to the object of the running method
 * @param {uuid} pMethod - Method identifier; defaults to the running method
 * @return {void}
 * @see AddNotification
 * @since 1.2.59
 */
CREATE OR REPLACE FUNCTION MuteNotification (
  pObject       uuid DEFAULT context_object(),
  pMethod       uuid DEFAULT context_method()
) RETURNS       void
AS $$
BEGIN
  IF pObject IS NOT NULL AND pMethod IS NOT NULL THEN
    PERFORM set_config('notification.mute', concat_ws(':', pObject, pMethod), true);
  END IF;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;
