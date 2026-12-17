--------------------------------------------------------------------------------
-- CheckCommentAccess ----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Whether the current user may read the comments of an object and leave
 *        one: an administrator on any object, anyone else on an object he may
 *        read (CheckObjectAccess B'100' and CheckObjectArea). Writing the
 *        object is not asked for: a comment does not change it.
 * @param {uuid} pObject - Object identifier
 * @return {boolean} - false (never NULL) when the object does not exist, for an administrator too
 * @see CheckObjectAccess, CheckObjectArea
 * @since 1.2.62
 */
CREATE OR REPLACE FUNCTION CheckCommentAccess (
  pObject       uuid
) RETURNS       boolean
AS $$
BEGIN
  IF NOT EXISTS (SELECT FROM db.object WHERE id = pObject) THEN
    RETURN false;
  END IF;

  RETURN coalesce(IsAdmin() OR (CheckObjectAccess(pObject, B'100') AND CheckObjectArea(pObject)), false);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CheckCommentReadOnly --------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Refuse a read-only account: it writes, changes and deletes no comment,
 *        as it stores no file (api.set_file). The bot apibot (itself read-only)
 *        keeps the right; an administrator passes only when it is not read-only
 *        itself (CanPassReadOnly).
 * @return {void}
 * @throws ReadOnlyError - When the session's account is read-only and is not apibot (not on a kernel connection)
 * @see CanPassReadOnly
 * @since 1.2.62
 */
CREATE OR REPLACE FUNCTION CheckCommentReadOnly (
) RETURNS       void
AS $$
BEGIN
  IF session_user <> 'kernel'
     AND coalesce((SELECT readonly FROM db.user WHERE id = current_userid() AND type = 'U'), false)
     AND NOT CanPassReadOnly()
     AND NOT EXISTS (SELECT FROM db.user WHERE id = current_userid() AND type = 'U' AND lower(username) = 'apibot') THEN
    PERFORM ReadOnlyError();
  END IF;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CreateComment ---------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Create a new threaded comment on an object. Asks for no right: the
 *        caller does (api.add_comment).
 * @param {uuid} pParent - Parent comment identifier (NULL for top-level)
 * @param {uuid} pObject - Target object identifier
 * @param {uuid} pOwner - Author user identifier
 * @param {integer} pPriority - Sort priority (defaults to 0)
 * @param {text} pText - Comment body text
 * @param {jsonb} pData - Arbitrary JSON payload
 * @return {uuid} - New comment identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CreateComment (
  pParent       uuid,
  pObject       uuid,
  pOwner        uuid,
  pPriority     integer,
  pText         text,
  pData         jsonb default null
) RETURNS       uuid
AS $$
DECLARE
  uComment      uuid;
BEGIN
  INSERT INTO db.comment (parent, object, owner, priority, text, data)
  VALUES (pParent, pObject, pOwner, coalesce(pPriority, 0), pText, pData)
  RETURNING id INTO uComment;

  RETURN uComment;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- EditComment -----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Update an existing comment (NULL parameters keep current values).
 *        Asks for no right: the caller does (api.update_comment).
 * @param {uuid} pId - Comment identifier
 * @param {integer} pPriority - Sort priority
 * @param {text} pText - Comment body text
 * @param {jsonb} pData - Arbitrary JSON payload
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION EditComment (
  pId           uuid,
  pPriority     integer default null,
  pText         text default null,
  pData         jsonb default null
) RETURNS       void
AS $$
BEGIN
  UPDATE db.comment
     SET priority = coalesce(pPriority, priority),
         text = coalesce(pText, text),
         data = CheckNull(coalesce(pData, data, '{}'::jsonb))
   WHERE id = pId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- DeleteComment ---------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Delete a comment by identifier. Asks for no right: the caller does
 *        (api.delete_comment).
 * @param {uuid} pId - Comment identifier
 * @return {boolean} - TRUE if a row was deleted
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION DeleteComment (
  pId           uuid
) RETURNS    	boolean
AS $$
BEGIN
  DELETE FROM db.comment WHERE id = pId;
  RETURN FOUND;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;
