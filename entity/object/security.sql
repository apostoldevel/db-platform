--------------------------------------------------------------------------------
-- FUNCTION aou ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Compute aggregated access masks for all objects accessible by a user.
 * @param {uuid} pUserId - User identifier
 * @return {SETOF record} - (object, deny, allow, mask) per accessible object
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION aou (
  pUserId       uuid,
  OUT object    uuid,
  OUT deny      bit,
  OUT allow     bit,
  OUT mask      bit
) RETURNS       SETOF record
AS $$
  WITH member_group AS (
      SELECT pUserId AS userid UNION SELECT userid FROM db.member_group WHERE member = pUserId
  )
  SELECT a.object, bit_or(a.deny), bit_or(a.allow), bit_or(a.allow) & ~bit_or(a.deny)
    FROM db.aou a INNER JOIN member_group m ON a.userid = m.userid
   GROUP BY a.object;
$$ LANGUAGE SQL
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION aou ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Compute aggregated access mask for a specific object and user.
 * @param {uuid} pUserId - User identifier
 * @param {uuid} pObject - Object identifier
 * @return {SETOF record} - (object, deny, allow, mask) for the given object
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION aou (
  pUserId       uuid,
  pObject       uuid,
  OUT object    uuid,
  OUT deny      bit,
  OUT allow     bit,
  OUT mask      bit
) RETURNS       SETOF record
AS $$
  WITH member_group AS (
      SELECT pUserId AS userid UNION SELECT userid FROM db.member_group WHERE member = pUserId
  )
  SELECT a.object, bit_or(a.deny), bit_or(a.allow), bit_or(a.allow) & ~bit_or(a.deny)
    FROM db.aou a INNER JOIN member_group m ON a.userid = m.userid
   WHERE a.object = pObject
   GROUP BY a.object
$$ LANGUAGE SQL
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION access_entity ------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Compute aggregated access masks for all objects of a given entity.
 * @param {uuid} pUserId - User identifier
 * @param {uuid} pEntity - Entity identifier to filter by
 * @return {SETOF record} - (object, deny, allow, mask) per accessible object
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION access_entity (
  pUserId       uuid,
  pEntity       uuid,
  OUT object    uuid,
  OUT deny      bit,
  OUT allow     bit,
  OUT mask      bit
) RETURNS       SETOF record
AS $$
  WITH member_group AS (
      SELECT pUserId AS userid UNION SELECT userid FROM db.member_group WHERE member = pUserId
  )
  SELECT a.object, bit_or(a.deny), bit_or(a.allow), bit_or(a.allow) & ~bit_or(a.deny)
    FROM db.aou a INNER JOIN member_group m ON a.userid = m.userid
   WHERE a.entity = pEntity
   GROUP BY a.object;
$$ LANGUAGE SQL STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetObjectMask ---------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Fetch the POSIX-style access mask segment for an object based on user role.
 * @param {uuid} pObject - Object identifier
 * @param {uuid} pUserId - User identifier (defaults to current)
 * @return {bit} - 3-bit mask (owner/group/other segment from aom)
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetObjectMask (
  pObject    uuid,
  pUserId    uuid DEFAULT current_userid()
) RETURNS    bit
AS $$
  SELECT CASE
         WHEN pUserId = o.owner THEN SubString(mask FROM 1 FOR 3)
         WHEN EXISTS (SELECT id FROM db.user WHERE id = pUserId AND type = 'G') THEN SubString(mask FROM 4 FOR 3)
         ELSE SubString(mask FROM 7 FOR 3)
         END
    FROM db.aom a INNER JOIN db.object o ON o.id = a.object
   WHERE object = pObject
$$ LANGUAGE SQL
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetObjectAccessMask ---------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Fetch the effective per-user access mask for an object (from AOU).
 * @param {uuid} pObject - Object identifier
 * @param {uuid} pUserId - User identifier (defaults to current)
 * @return {bit} - 3-bit effective mask (allow & ~deny)
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetObjectAccessMask (
  pObject    uuid,
  pUserId    uuid DEFAULT current_userid()
) RETURNS    bit
AS $$
  SELECT mask FROM aou(pUserId, pObject)
$$ LANGUAGE SQL
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- IsReadOnlyExempt ------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Tell whether a read-only account may change an object it did not
 *        create, by the rights it holds.
 *
 * The platform knows no such object and answers false. A configuration where
 * the system creates an object on behalf of the account redefines this
 * function, and nothing else, to name it. TRUE grants nothing: the rights on
 * the object are asked as before.
 *
 * @param {uuid} pObject - Object identifier
 * @param {uuid} pUserId - User identifier (defaults to current)
 * @return {boolean} - TRUE if the rights of the account decide
 * @see IsReadOnlyObject
 * @since 1.2.78
 */
CREATE OR REPLACE FUNCTION IsReadOnlyExempt (
  pObject    uuid,
  pUserId    uuid DEFAULT current_userid()
) RETURNS    boolean
AS $$
BEGIN
  RETURN false;
END;
$$ LANGUAGE plpgsql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- IsReadOnlyObject ------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Tell whether an object is closed to changes by a user because the
 *        account is read-only (db.user.readonly) and the object was created by
 *        somebody else (db.object.suid).
 *
 * What a read-only account was given it only reads, whatever db.aou allows;
 * what it has created itself it changes and deletes by its rights. The owner
 * is not looked at: an object made for the account belongs to it too. The
 * accounts the platform keeps for itself (IsReservedUser) are read-only as
 * accounts and work on any object; so do, outside a request of /api/v2, the
 * services a configuration names (IsServiceCaller). The connections of kernel
 * and postgres are not asked, as by CheckMethodObjectAccess. Nor is a session of
 * an account the platform keeps for itself (session_userid) while it acts as the
 * user: what is created there carries the account of the session as its creator.
 * Only for the current user: a question about another one is about that one.
 *
 * @param {uuid} pObject - Object identifier
 * @param {uuid} pUserId - User identifier (defaults to current)
 * @return {boolean} - TRUE if the user may not change the object; false (never NULL) otherwise
 * @see CheckObjectAccess, IsReadOnlyExempt
 * @since 1.2.78
 */
CREATE OR REPLACE FUNCTION IsReadOnlyObject (
  pObject    uuid,
  pUserId    uuid DEFAULT current_userid()
) RETURNS    boolean
AS $$
BEGIN
  IF session_user IN ('kernel', 'postgres') THEN
    RETURN false;
  END IF;

  IF NOT EXISTS (SELECT FROM db.user WHERE id = pUserId AND type = 'U' AND readonly) THEN
    RETURN false;
  END IF;

  IF NOT EXISTS (SELECT FROM db.object WHERE id = pObject AND suid IS DISTINCT FROM pUserId) THEN
    RETURN false;
  END IF;

  IF pUserId = current_userid() AND IsReservedUser(session_userid()) THEN
    RETURN false;
  END IF;

  IF IsReservedUser(pUserId) OR (NOT IsGatewayRequest() AND IsServiceCaller(pUserId)) THEN
    RETURN false;
  END IF;

  RETURN NOT coalesce(IsReadOnlyExempt(pObject, pUserId), false);
END;
$$ LANGUAGE plpgsql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CheckObjectAccess -----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Check whether a user has a specific access permission on an object.
 *
 * A mask with update or delete is refused to a read-only account on an object
 * it did not create, whatever its rights (IsReadOnlyObject, 1.2.78).
 *
 * @param {uuid} pObject - Object identifier
 * @param {bit} pMask - Required permission bits (e.g. B'100' for select)
 * @param {uuid} pUserId - User identifier (defaults to current)
 * @return {boolean} - TRUE if the user has the required permission
 * @see IsReadOnlyObject
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CheckObjectAccess (
  pObject    uuid,
  pMask      bit,
  pUserId    uuid DEFAULT current_userid()
) RETURNS    boolean
AS $$
BEGIN
  IF pMask & B'011' <> B'000' AND IsReadOnlyObject(pObject, pUserId) THEN
    RETURN false;
  END IF;

  RETURN coalesce(coalesce(GetObjectAccessMask(pObject, pUserId), GetObjectMask(pObject, pUserId)) & pMask = pMask, false);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CheckObjectArea -------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Check whether an object is inside the area the current session sees.
 *
 * The second half of visibility, next to CheckObjectAccess. db.aou answers who
 * holds which bits, but class-level masks put a row of every role group on
 * every object of the class — so a user of one tenant holds a read bit on the
 * documents of another. What separates tenants is the AREA: a document is
 * visible when its area is in DocumentAreaTree of the session, and every
 * Document view joins that tree statically. A generic path that reaches a
 * document by id alone (api.object_file, api.object_data) has to ask the same
 * question, and this is it: true for anything that is not a document, and for
 * a document whose area the session sees; false for a document outside it —
 * the same answer as for a document that does not exist (1.2.24).
 *
 * plpgsql, not SQL, and not for style: db.document and DocumentAreaTree belong
 * to the document module, which create.psql loads after this file; a SQL body
 * is checked when it is created. Per call it is one primary-key read and the
 * area tree of the session (a recursive walk over db.area, tens of rows);
 * views that filter every row by it are the attachment views, which a caller
 * narrows by object first.
 *
 * @param {uuid} pObject - Object identifier
 * @return {boolean} - TRUE unless the object is a document outside the session's area tree
 * @see CheckObjectAccess, DocumentAreaTree
 * @since 1.2.24
 */
CREATE OR REPLACE FUNCTION CheckObjectArea (
  pObject    uuid
) RETURNS    boolean
AS $$
BEGIN
  IF pObject IS NULL THEN
    RETURN false;
  END IF;

  RETURN (
    SELECT coalesce(bool_or(a.id IS NOT NULL), true)
      FROM db.document d LEFT JOIN DocumentAreaTree a ON a.id = d.area
     WHERE d.id = pObject
  );
END;
$$ LANGUAGE plpgsql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CheckObjectTarget -----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Refuses an object named as the target of a write -- a parent, the
 *        other end of a link -- that the caller does not see.
 *
 * The right on the object being written says nothing about the one it is tied
 * to. An object that does not exist is refused the same way, so the answer
 * does not tell the two apart. The kernel connection is not asked.
 *
 * @param {uuid} pTarget - The object asked for; null and null_uuid() name none
 * @param {uuid} pCurrent - The one already there: sent back unchanged, it passes
 * @return {void}
 * @throws AccessDenied - The target is not readable, is outside the area of the session or does not exist
 * @see CheckObjectAccess, CheckObjectArea
 * @since 1.2.72
 */
CREATE OR REPLACE FUNCTION CheckObjectTarget (
  pTarget    uuid,
  pCurrent   uuid DEFAULT null
) RETURNS    void
AS $$
BEGIN
  IF session_user = 'kernel' OR CheckNull(pTarget) IS NULL OR pTarget = pCurrent THEN
    RETURN;
  END IF;

  IF NOT (CheckObjectAccess(pTarget, B'100') AND CheckObjectArea(pTarget)) THEN
    PERFORM AccessDenied();
  END IF;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- ObjectReadBound -------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief The filter that bounds a journal read to the objects the caller names
 *        and may read.
 *
 * Journals such as api.object_method_history and api.object_state_history
 * use ObjectReadBound. The notification list and count use NotificationReadBound.
 *
 * A non-administrator can read rows only for objects named in the filter
 * ("object": a uuid or an array) or, when the filter names none, in the search
 * (field "object", compare EQL or IN). Each object must pass both
 * CheckObjectAccess (B'100') and CheckObjectArea. The result is the caller's filter with
 * "object" set to that set; api.sql applies the filter as a bound to the whole
 * search (WHERE (<search>) AND <filter>), so no OR of the search widens it.
 * An empty set is NULL, not an empty array: the caller returns no row itself,
 * because a configuration may redefine api.sql, and a redefinition may read an
 * empty array as no condition at all.
 *
 * The check runs once per distinct named object, not once per row: a condition
 * on every row of a journal of millions of rows costs minutes and keeps the
 * planner off the datetime index.
 *
 * @param {jsonb} pSearch - The caller's search array
 * @param {jsonb} pFilter - The caller's filter object
 * @return {jsonb} - The bounded filter; NULL when no named object may be read
 * @see CheckObjectAccess, CheckObjectArea, api.sql
 * @since 1.2.40
 */
CREATE OR REPLACE FUNCTION ObjectReadBound (
  pSearch    jsonb,
  pFilter    jsonb
) RETURNS    jsonb
AS $$
DECLARE
  jObject    jsonb;
  arNamed    uuid[];
  arObjects  uuid[];
BEGIN
  jObject := pFilter->'object';

  IF jsonb_typeof(jObject) = 'array' THEN
    arNamed := ARRAY(SELECT v::uuid FROM jsonb_array_elements_text(jObject) v WHERE nullif(v, '') IS NOT NULL);
  ELSIF jsonb_typeof(jObject) = 'string' THEN
    arNamed := ARRAY(SELECT v::uuid FROM nullif(jObject #>> '{}', '') v WHERE v IS NOT NULL);
  ELSIF jObject IS NULL AND jsonb_typeof(pSearch) = 'array' THEN
    arNamed := ARRAY(
      SELECT x.v::uuid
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

  SELECT array_agg(u.o) INTO arObjects
    FROM (SELECT DISTINCT unnest(arNamed) AS o) u
   WHERE CheckObjectAccess(u.o, B'100') AND CheckObjectArea(u.o);

  IF arObjects IS NULL THEN
    RETURN null;
  END IF;

  RETURN coalesce(pFilter, '{}'::jsonb) || jsonb_build_object('object', to_jsonb(arObjects));
END;
$$ LANGUAGE plpgsql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- DecodeObjectAccess ----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Decode the access mask for an object into boolean flags.
 * @param {uuid} pObject - Object identifier
 * @param {uuid} pUserId - User identifier (defaults to current)
 * @return {record} - (s: select, u: update, d: delete) booleans
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION DecodeObjectAccess (
  pObject    uuid,
  pUserId    uuid DEFAULT current_userid(),
  OUT s      boolean,
  OUT u      boolean,
  OUT d      boolean
) RETURNS    record
AS $$
DECLARE
  bMask        bit(3);
BEGIN
  bMask := coalesce(GetObjectAccessMask(pObject, pUserId), GetObjectMask(pObject, pUserId));

  s := bMask & B'100' = B'100';
  u := bMask & B'010' = B'010';
  d := bMask & B'001' = B'001';
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetObjectMethodAccessMask ---------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Fetch the cached method access mask for an object+method+user triple.
 * @param {uuid} pObject - Object identifier
 * @param {uuid} pMethod - Method identifier
 * @param {uuid} pUserId - User identifier (defaults to current)
 * @return {bit} - 3-bit method mask (x=execute, v=visible, e=enable)
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetObjectMethodAccessMask (
  pObject    uuid,
  pMethod    uuid,
  pUserId    uuid default current_userid()
) RETURNS    bit
AS $$
  SELECT mask FROM db.oma WHERE object = pObject AND method = pMethod AND userid = pUserId
$$ LANGUAGE SQL
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CheckObjectMethodAccess -----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Check whether a user has method-level access on an object. The cached
 *        mask (db.oma) is used when there is one; without it the mask is counted
 *        from db.amu and not stored: ExecuteMethod asks this before any lock of
 *        the object, and a row written here would be the first of them.
 *        api.get_object_methods fills the cache.
 * @param {uuid} pObject - Object identifier
 * @param {uuid} pMethod - Method identifier
 * @param {bit} pMask - Required method permission bits
 * @param {uuid} pUserId - User identifier (defaults to current)
 * @return {boolean} - TRUE if the user has the required method permission
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CheckObjectMethodAccess (
  pObject    uuid,
  pMethod    uuid,
  pMask      bit,
  pUserId    uuid default current_userid()
) RETURNS    boolean
AS $$
BEGIN
  RETURN coalesce(coalesce(GetObjectMethodAccessMask(pObject, pMethod, pUserId), GetMethodAccessMask(pMethod, pUserId)) & pMask = pMask, false);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CheckMethodOfObject ---------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Check whether a method is one the object can run now: a method of its
 *        class, for the state the object is in.
 *
 * The class is the object's own or one above it, walked as GetMethod walks the
 * tree. A method with a state is run in that state alone. A method without a
 * state is run on an object that has none yet; once the object has a state,
 * only when the method moves nothing: it has no transition and its action is
 * not one of the life cycle (create, enable, disable, delete, restore, drop).
 * Those are then run by the methods of the current state.
 *
 * It is a rule of the workflow, not a right: ExecuteMethod asks it of an
 * administrator too, and apart from CheckObjectMethodAccess, which a
 * configuration may redefine. A method resolved by GetMethod(class, action,
 * state) or GetObjectMethod meets it by construction.
 *
 * @param {uuid} pObject - Object identifier
 * @param {uuid} pMethod - Method identifier
 * @return {boolean} - TRUE if the object can run the method in its current state
 * @see ExecuteMethod, GetMethod, GetObjectMethod
 * @since 1.2.71
 */
CREATE OR REPLACE FUNCTION CheckMethodOfObject (
  pObject    uuid,
  pMethod    uuid
) RETURNS    boolean
AS $$
DECLARE
  uClass     uuid;
  uState     uuid;
  uMClass    uuid;
  uMState    uuid;
  vAction    text;
BEGIN
  SELECT class, state INTO uClass, uState FROM db.object WHERE id = pObject;

  IF NOT FOUND THEN
    RETURN false;
  END IF;

  SELECT m.class, m.state, a.code INTO uMClass, uMState, vAction
    FROM db.method m INNER JOIN db.action a ON a.id = m.action
   WHERE m.id = pMethod;

  IF NOT FOUND THEN
    RETURN false;
  END IF;

  IF uMState IS NOT NULL THEN
    IF uMState IS DISTINCT FROM uState THEN
      RETURN false;
    END IF;
  ELSIF uState IS NOT NULL THEN
    IF vAction IN ('create', 'enable', 'disable', 'delete', 'restore', 'drop')
       OR EXISTS (SELECT FROM db.transition WHERE method = pMethod) THEN
      RETURN false;
    END IF;
  END IF;

  IF uMClass = uClass THEN
    RETURN true;
  END IF;

  RETURN EXISTS (
    WITH RECURSIVE _class_tree(id, parent) AS (
      SELECT id, parent FROM db.class_tree WHERE id = uClass
       UNION
      SELECT c.id, c.parent FROM db.class_tree c INNER JOIN _class_tree ct ON ct.parent = c.id AND NOT c.abstract
    ) SELECT FROM _class_tree WHERE id = uMClass
  );
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- IsServiceCaller -------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Tell whether the caller is a service of the configuration, which
 *        runs methods by the right on the method alone.
 *
 * The platform knows no such service and answers false. A configuration with
 * service roles or accounts of its own redefines this function, and nothing
 * else, to name them; CheckMethodObjectAccess does not ask it on a request of
 * /api/v2.
 *
 * @param {uuid} pUserId - User identifier (defaults to current)
 * @return {boolean} - TRUE if the caller is a service of the configuration
 * @see CheckMethodObjectAccess
 * @since 1.2.70
 */
CREATE OR REPLACE FUNCTION IsServiceCaller (
  pUserId    uuid DEFAULT current_userid()
) RETURNS    boolean
AS $$
BEGIN
  RETURN false;
END;
$$ LANGUAGE plpgsql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CheckMethodObjectAccess -----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Check whether a user has the object right that running a method asks for:
 *        select for the action 'open', update for every other action.
 *
 * ExecuteMethod asks it after the right on the method itself
 * (CheckObjectMethodAccess). An administrator and the bot apibot are not
 * asked, nor the connections of kernel and postgres, which the triggers of
 * db.object do not ask either, nor, outside a request of /api/v2, the services
 * a configuration names (IsServiceCaller): a request of /api/v2 is a person's,
 * whatever service the pool logs in as.
 *
 * @param {uuid} pObject - Object identifier
 * @param {uuid} pMethod - Method identifier
 * @param {uuid} pUserId - User identifier (defaults to current)
 * @return {boolean} - TRUE if the user has the object right the method asks for
 * @see ExecuteMethod, CheckObjectAccess, CheckObjectMethodAccess, IsServiceCaller
 * @since 1.2.70
 */
CREATE OR REPLACE FUNCTION CheckMethodObjectAccess (
  pObject    uuid,
  pMethod    uuid,
  pUserId    uuid DEFAULT current_userid()
) RETURNS    boolean
AS $$
DECLARE
  vAction    text;
BEGIN
  IF session_user IN ('kernel', 'postgres') OR IsAdminOrBot(pUserId) THEN
    RETURN true;
  END IF;

  IF NOT IsGatewayRequest() AND IsServiceCaller(pUserId) THEN
    RETURN true;
  END IF;

  SELECT a.code INTO vAction FROM db.method m INNER JOIN db.action a ON a.id = m.action WHERE m.id = pMethod;

  RETURN CheckObjectAccess(pObject, CASE WHEN vAction = 'open' THEN B'100' ELSE B'010' END, pUserId);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- AccessObjectUser ------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief List all objects of a given entity accessible (select) to a user in a scope.
 * @param {uuid} pEntity - Entity identifier
 * @param {uuid} pUserId - User identifier (defaults to current)
 * @param {uuid} pScope - Scope identifier (defaults to current)
 * @return {TABLE(object uuid)} - Accessible object identifiers
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION AccessObjectUser (
  pEntity    uuid,
  pUserId    uuid DEFAULT current_userid(),
  pScope     uuid DEFAULT current_scope()
) RETURNS TABLE (
    object  uuid
)
AS $$
  WITH _membergroup AS (
      SELECT pUserId AS userid UNION SELECT userid FROM db.member_group WHERE member = pUserId
  )
  SELECT a.object
    FROM db.aou a INNER JOIN _membergroup m ON a.userid = m.userid
                  INNER JOIN db.object o ON a.object = o.id
   WHERE a.entity = pEntity
     AND o.scope = pScope
   GROUP BY object
  HAVING (bit_or(a.allow) & ~bit_or(a.deny)) & B'100' = B'100'
$$ LANGUAGE SQL STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- chmodo ----------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Set the access bitmask (deny+allow) for an object and user pair.
 * @param {uuid} pObject - Object identifier
 * @param {bit} pMask - 6-bit mask: {deny:sud}{allow:sud} (NULL or B'000000' to remove)
 * @param {uuid} pUserId - User or group identifier (defaults to current)
 * @return {void}
 * @throws AccessDenied - When the caller is not an administrator
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION chmodo (
  pObject       uuid,
  pMask         bit,
  pUserId       uuid DEFAULT current_userid()
) RETURNS       void
AS $$
DECLARE
  bDeny         bit(3);
  bAllow        bit(3);
BEGIN
  IF session_user <> 'kernel' THEN
    IF NOT IsUserRole(GetGroup('administrator')) THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  pMask := NULLIF(pMask, B'000000');

  IF pMask IS NOT NULL THEN
    bDeny := coalesce(SubString(pMask FROM 1 FOR 3), B'000');
    bAllow := coalesce(SubString(pMask FROM 4 FOR 3), B'000');

    INSERT INTO db.aou SELECT pObject, pUserId, bDeny, bAllow
      ON CONFLICT (object, userid) DO UPDATE SET deny = bDeny, allow = bAllow;
  ELSE
    DELETE FROM db.aou WHERE object = pObject AND userid = pUserId;
  END IF;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;
