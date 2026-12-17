--------------------------------------------------------------------------------
-- COMMENT ---------------------------------------------------------------------
--------------------------------------------------------------------------------

--------------------------------------------------------------------------------
-- api.comment -----------------------------------------------------------------
--------------------------------------------------------------------------------

-- The contacts of an author (username, email, phone and their flags) are shown to
-- an administrator and to the author himself, and are NULL to anyone else. They
-- are hidden here, not in the answer: a search or a sort by them finds nothing.
CREATE OR REPLACE VIEW api.comment
AS
  WITH RECURSIVE tree AS (
    SELECT *, ARRAY[row_number() OVER (ORDER BY priority DESC)] AS sortlist FROM Comment WHERE parent IS NULL
     UNION ALL
    SELECT c.*, array_append(t.sortlist, row_number() OVER (ORDER BY c.priority DESC))
      FROM Comment c INNER JOIN tree t ON c.parent = t.id
  ) SELECT t.id, t.parent, t.object,
           t.entity, t.entitycode, t.entityname,
           t.class, t.classcode, t.classlabel,
           t.type, t.typecode, t.typename, t.typedescription, t.label,
           t.owner,
           CASE WHEN v.contacts THEN t.username END AS username,
           t.name, t.given_name, t.family_name, t.patronymic_name,
           CASE WHEN v.contacts THEN t.email END AS email,
           CASE WHEN v.contacts THEN t.email_verified END AS email_verified,
           CASE WHEN v.contacts THEN t.phone END AS phone,
           CASE WHEN v.contacts THEN t.phone_verified END AS phone_verified,
           t.priority, t.created, t.updated, t.text, t.data, t.picture,
           t.sortlist, array_to_string(t.sortlist, '.', '0') AS Index
      FROM tree t CROSS JOIN LATERAL (SELECT (SELECT IsAdmin()) OR t.owner = (SELECT current_userid()) AS contacts) v;

GRANT SELECT ON api.comment TO administrator;

-- The view holds the comments of every object; the right to the object is asked
-- for by the functions below. The default privileges of schema api grant every
-- new view to apibot as well (kernel/schema.sql, kernel/api.sql): that role reads
-- the comments through the functions, not the view.
REVOKE ALL ON api.comment FROM apibot;

--------------------------------------------------------------------------------
-- FUNCTION api.comment --------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve all comments for a given object, sorted by priority and creation date.
 * @param {uuid} pObject - Target object identifier
 * @return {SETOF api.comment} - Threaded comment rows; none when the caller may not read the object
 * @see CheckCommentAccess
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION api.comment (
  pObject   uuid
) RETURNS   SETOF api.comment
AS $$
  SELECT * FROM api.comment WHERE object = pObject AND (SELECT CheckCommentAccess(pObject)) ORDER BY priority DESC, created DESC
$$ LANGUAGE SQL
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- api.add_comment -------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Add a new comment as the current user, to an object he may read.
 * @param {uuid} pParent - Parent comment identifier, a comment of the same object (NULL for top-level)
 * @param {uuid} pObject - Target object identifier
 * @param {integer} pPriority - Sort priority (defaults to 0)
 * @param {text} pText - Comment body text
 * @param {jsonb} pData - Arbitrary JSON payload
 * @return {uuid} - New comment identifier
 * @throws ReadOnlyError - When the session's account is read-only (CheckCommentReadOnly)
 * @throws AccessDenied - When the object does not exist or the caller may not read it
 * @throws NotFound - When pParent is not a comment of the object
 * @see CreateComment, CheckCommentAccess
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION api.add_comment (
  pParent       uuid,
  pObject       uuid,
  pPriority     integer,
  pText         text,
  pData         jsonb default null
) RETURNS       uuid
AS $$
BEGIN
  PERFORM CheckCommentReadOnly();

  IF NOT CheckCommentAccess(pObject) THEN
    PERFORM AccessDenied();
  END IF;

  IF pParent IS NOT NULL AND NOT EXISTS (SELECT FROM db.comment WHERE id = pParent AND object = pObject) THEN
    PERFORM NotFound();
  END IF;

  RETURN CreateComment(pParent, pObject, current_userid(), coalesce(pPriority, 0), pText, pData);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- api.update_comment ----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Update a comment: the owner while he may read the object, an administrator always.
 * @param {uuid} pId - Comment identifier
 * @param {integer} pPriority - Sort priority (NULL keeps the current one)
 * @param {text} pText - Comment body text (NULL keeps the current one)
 * @param {jsonb} pData - Arbitrary JSON payload (NULL keeps the current one)
 * @return {void}
 * @throws ReadOnlyError - When the session's account is read-only (CheckCommentReadOnly)
 * @throws NotFound - When the comment does not exist
 * @throws AccessDenied - When the caller is not an administrator and is not the owner, or may no longer read the object
 * @see EditComment
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION api.update_comment (
  pId           uuid,
  pPriority     integer default null,
  pText         text default null,
  pData         jsonb default null
) RETURNS       void
AS $$
DECLARE
  uOwner        uuid;
  uObject       uuid;
BEGIN
  PERFORM CheckCommentReadOnly();

  SELECT owner, object INTO uOwner, uObject FROM db.comment WHERE id = pId;

  IF NOT FOUND THEN
    PERFORM NotFound();
  END IF;

  IF NOT IsAdmin() AND (uOwner IS DISTINCT FROM current_userid() OR NOT CheckCommentAccess(uObject)) THEN
    PERFORM AccessDenied();
  END IF;

  PERFORM EditComment(pId, pPriority, pText, pData);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- api.set_comment -------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Upsert a comment and return the resulting row.
 * @param {uuid} pId - Comment identifier (NULL to create)
 * @param {uuid} pParent - Parent comment identifier (a new comment only)
 * @param {uuid} pObject - Target object identifier (a new comment only)
 * @param {integer} pPriority - Sort priority (NULL: 0 for a new comment, the current one for an existing)
 * @param {text} pText - Comment body text
 * @param {jsonb} pData - Arbitrary JSON payload
 * @return {SETOF api.comment} - The created or updated comment row
 * @see api.add_comment, api.update_comment
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION api.set_comment (
  pId        	uuid,
  pParent		uuid default null,
  pObject		uuid default null,
  pPriority		integer default null,
  pText			text default null,
  pData         jsonb default null
) RETURNS		SETOF api.comment
AS $$
BEGIN
  IF pId IS NULL THEN
    pId := api.add_comment(pParent, pObject, pPriority, pText, pData);
  ELSE
    PERFORM api.update_comment(pId, pPriority, pText, pData);
  END IF;

  RETURN QUERY SELECT * FROM api.comment WHERE id = pId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- api.get_comment -------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve a single comment by identifier.
 * @param {uuid} pId - Comment identifier
 * @return {SETOF api.comment} - Matching comment row; none when the caller may not read its object
 * @see CheckCommentAccess
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION api.get_comment (
  pId		uuid
) RETURNS	SETOF api.comment
AS $$
  SELECT * FROM api.comment WHERE id = pId AND CheckCommentAccess(object)
$$ LANGUAGE SQL
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- api.delete_comment ----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Delete a comment: the owner while he may read the object, an administrator always.
 * @param {uuid} pId - Comment identifier
 * @return {boolean} - TRUE if deleted
 * @throws ReadOnlyError - When the session's account is read-only (CheckCommentReadOnly)
 * @throws NotFound - When the comment does not exist
 * @throws AccessDenied - When the caller is not an administrator and is not the owner, or may no longer read the object
 * @see DeleteComment
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION api.delete_comment (
  pId			uuid
) RETURNS		boolean
AS $$
DECLARE
  uOwner        uuid;
  uObject       uuid;
BEGIN
  PERFORM CheckCommentReadOnly();

  SELECT owner, object INTO uOwner, uObject FROM db.comment WHERE id = pId;

  IF NOT FOUND THEN
    PERFORM NotFound();
  END IF;

  IF NOT IsAdmin() AND (uOwner IS DISTINCT FROM current_userid() OR NOT CheckCommentAccess(uObject)) THEN
    PERFORM AccessDenied();
  END IF;

  RETURN DeleteComment(pId);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- api.count_comment -----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Count comment records matching search/filter criteria.
 * @param {jsonb} pSearch - Search conditions array
 * @param {jsonb} pFilter - Exact-match filter object
 * @return {SETOF bigint} - Record count
 * @note An administrator reads every row; anyone else the rows of the objects
 *       he names and may read (ObjectReadBound); none when he names none.
 * @since 1.2.1
 */
CREATE OR REPLACE FUNCTION api.count_comment (
  pSearch    jsonb default null,
  pFilter    jsonb default null
) RETURNS    SETOF bigint
AS $$
DECLARE
  jFilter    jsonb := pFilter;
BEGIN
  IF NOT IsAdmin() THEN
    jFilter := ObjectReadBound(pSearch, pFilter);
    IF jFilter IS NULL THEN
      RETURN NEXT 0;
      RETURN;
    END IF;
  END IF;

  RETURN QUERY EXECUTE api.sql('api', 'comment', pSearch, jFilter, 0, null, '{}'::jsonb, '["count(id)"]'::jsonb);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- api.list_comment ------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief List comments with dynamic search, filter, and pagination.
 * @param {jsonb} pSearch - Search conditions: '[{"condition": "AND|OR", "field": "<col>", "compare": "EQL|NEQ|LSS|LEQ|GTR|GEQ|GIN|LKE|ISN|INN", "value": "<val>"}]'
 * @param {jsonb} pFilter - Simple key-value filter: '{"<col>": "<val>"}'
 * @param {integer} pLimit - Maximum number of rows to return
 * @param {integer} pOffSet - Number of rows to skip
 * @param {jsonb} pOrderBy - Array of column names to sort by
 * @return {SETOF api.comment} - Matching comment rows
 * @note An administrator reads every row; anyone else the rows of the objects
 *       he names and may read (ObjectReadBound); none when he names none.
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION api.list_comment (
  pSearch	jsonb default null,
  pFilter	jsonb default null,
  pLimit	integer default null,
  pOffSet	integer default null,
  pOrderBy	jsonb default null
) RETURNS	SETOF api.comment
AS $$
DECLARE
  jFilter    jsonb := pFilter;
BEGIN
  IF NOT IsAdmin() THEN
    jFilter := ObjectReadBound(pSearch, pFilter);
    IF jFilter IS NULL THEN
      RETURN;
    END IF;
  END IF;

  RETURN QUERY EXECUTE api.sql('api', 'comment', pSearch, jFilter, pLimit, pOffSet, pOrderBy);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;
