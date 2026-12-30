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
 * @see CheckObjectArea, CheckNotificationAccess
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
-- FUNCTION CheckNotificationAccess --------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Whether a user is given the events of an object: one answer for the
 *        live event of the publisher notify and for a read of the journal.
 * @param {uuid} pObject - Object identifier
 * @param {uuid} pUserId - User the event is for; defaults to current session user
 * @return {boolean} - true if the user may read the object (CheckObjectAccess)
 *                     and the area does not keep it from him: an administrator,
 *                     the bot, a user read is granted to personally, or anyone
 *                     CheckNotificationArea lets it through to
 * @note The area is the session's, not that of pUserId. A configuration may
 *       redefine the function; Notification() asks it only of the objects the
 *       access list or the mask of the object lets the user read.
 * @see CheckObjectAccess, CheckNotificationArea, FilterListener, Notification
 * @since 1.2.76
 */
CREATE OR REPLACE FUNCTION CheckNotificationAccess (
  pObject       uuid,
  pUserId       uuid DEFAULT current_userid()
) RETURNS       boolean
AS $$
BEGIN
  IF CheckObjectAccess(pObject, B'100', pUserId) IS NOT TRUE THEN
    RETURN false;
  END IF;

  RETURN IsAdminOrBot(pUserId) OR
         EXISTS (SELECT FROM db.aou a WHERE a.object = pObject AND a.userid = pUserId AND a.allow & B'100' = B'100') OR
         CheckNotificationArea(pObject, pUserId);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- Notification ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve notifications since a given date: those whose live event the user would be given.
 * @param {timestamptz} pDateFrom - Start timestamp (inclusive)
 * @param {uuid} pUserId - User whose permissions are checked; defaults to current session user
 * @return {SETOF Notification} - Accessible notification rows
 * @note The objects are picked by the access list and the mask first, read as
 *       sets; CheckNotificationAccess is asked once of each object picked, not
 *       of each row. The area it asks about is the session's, not that of pUserId.
 * @see CheckNotificationAccess
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION Notification (
  pDateFrom     timestamptz,
  pUserId       uuid DEFAULT current_userid()
) RETURNS       SETOF Notification
AS $$
  WITH noted AS MATERIALIZED (
    SELECT DISTINCT object FROM db.notification WHERE datetime >= pDateFrom
  ), access AS (
    WITH member_group AS (
        SELECT pUserId AS userid UNION SELECT userid FROM db.member_group WHERE member = pUserId
    )
    SELECT a.object, bit_or(a.allow) & ~bit_or(a.deny) AS mask
      FROM noted n INNER JOIN db.aou       a ON n.object = a.object
                   INNER JOIN member_group m ON a.userid = m.userid
     GROUP BY a.object
  ), picked AS MATERIALIZED (
    -- Materialized: the check below is not to be asked before the pick.
    SELECT n.object
      FROM noted n LEFT JOIN access a ON a.object = n.object
     WHERE coalesce(a.mask, GetObjectMask(n.object, pUserId)) & B'100' = B'100'
  ), given AS MATERIALIZED (
    SELECT object FROM picked WHERE CheckNotificationAccess(object, pUserId)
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
-- FUNCTION NotificationObjects ------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief The objects a caller of the journal names: in the filter ("object": a
 *        uuid or an array) or, when the filter names none, in the search (field
 *        "object", compare EQL or IN).
 * @param {jsonb} pSearch - The caller's search array
 * @param {jsonb} pFilter - The caller's filter object
 * @return {uuid[]} - Distinct objects; NULL when none is named
 * @see NotificationReadBound, ObjectReadBound
 * @since 1.2.76
 */
CREATE OR REPLACE FUNCTION NotificationObjects (
  pSearch       jsonb,
  pFilter       jsonb
) RETURNS       uuid[]
AS $$
DECLARE
  jObject       jsonb;
BEGIN
  jObject := pFilter->'object';

  IF jsonb_typeof(jObject) = 'array' THEN
    RETURN (SELECT array_agg(DISTINCT v::uuid) FROM jsonb_array_elements_text(jObject) v WHERE nullif(v, '') IS NOT NULL);
  ELSIF jsonb_typeof(jObject) = 'string' THEN
    RETURN (SELECT array_agg(v::uuid) FROM nullif(jObject #>> '{}', '') v WHERE v IS NOT NULL);
  ELSIF jObject IS NULL AND jsonb_typeof(pSearch) = 'array' THEN
    RETURN (
      SELECT array_agg(DISTINCT x.v::uuid)
        FROM jsonb_array_elements(pSearch) e,
             LATERAL (SELECT e->>'value' AS v WHERE jsonb_typeof(e->'value') = 'string'
                      UNION ALL
                      SELECT jsonb_array_elements_text(e->'valarr') WHERE jsonb_typeof(e->'valarr') = 'array') x
       WHERE jsonb_typeof(e) = 'object'
         AND lower(e->>'field') = 'object'
         AND upper(coalesce(e->>'compare', 'EQL')) IN ('EQL', 'IN')
         AND nullif(x.v, '') IS NOT NULL
    );
  END IF;

  RETURN null;
END;
$$ LANGUAGE plpgsql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION NotificationReadBound ----------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief The filter that bounds a list and a count of the notifications to the
 *        objects the caller names and is given the events of.
 * @param {jsonb} pSearch - The caller's search array
 * @param {jsonb} pFilter - The caller's filter object
 * @return {jsonb} - The caller's filter with "object" set to those objects;
 *                   NULL when there is none: the caller returns no row itself
 * @note ObjectReadBound for the notifications: the same bound with
 *       CheckNotificationAccess for the condition, asked once of each object.
 * @see NotificationObjects, CheckNotificationAccess, ObjectReadBound
 * @since 1.2.76
 */
CREATE OR REPLACE FUNCTION NotificationReadBound (
  pSearch       jsonb,
  pFilter       jsonb
) RETURNS       jsonb
AS $$
DECLARE
  arObjects     uuid[];
BEGIN
  SELECT array_agg(o) INTO arObjects
    FROM unnest(NotificationObjects(pSearch, pFilter)) o
   WHERE CheckNotificationAccess(o);

  IF arObjects IS NULL THEN
    RETURN null;
  END IF;

  RETURN coalesce(pFilter, '{}'::jsonb) || jsonb_build_object('object', to_jsonb(arObjects));
END;
$$ LANGUAGE plpgsql STABLE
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
