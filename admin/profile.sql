--------------------------------------------------------------------------------
-- api.set_my_profile ----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Updates the name and the picture of the caller's own profile and
 *        returns the caller's user record. The user is always the session's:
 *        the function takes no user identifier, so it is the form opened to
 *        an ordinary session on /api/v2, beside api.set_user_profile, which
 *        changes any user's profile and stays an administrator's. A NULL
 *        parameter keeps the stored value. The locale, area and interface of
 *        a session are set by api.set_session_locale, api.set_session_area
 *        and api.set_session_interface.
 * @param {text} pFamilyName - Family name (surname)
 * @param {text} pGivenName - Given name (first name)
 * @param {text} pPatronymicName - Patronymic name
 * @param {text} pPicture - Profile picture URL
 * @return {SETOF api.user}
 * @throws AccessDenied - no user in the session
 * @throws ReadOnlyError - by api.update_profile: a read-only account changing its name or picture
 * @see api.update_profile
 * @since 1.2.47
 */
CREATE OR REPLACE FUNCTION api.set_my_profile (
  pFamilyName       text DEFAULT null,
  pGivenName        text DEFAULT null,
  pPatronymicName   text DEFAULT null,
  pPicture          text DEFAULT null
) RETURNS           SETOF api.user
AS $$
DECLARE
  uUserId           uuid;
BEGIN
  uUserId := current_userid();

  IF uUserId IS NULL THEN
    PERFORM AccessDenied();
  END IF;

  PERFORM api.update_profile(uUserId, pFamilyName, pGivenName, pPatronymicName, null::uuid, null::uuid, null::uuid, null::bool, null::bool, pPicture);

  RETURN QUERY SELECT * FROM api.user WHERE id = uUserId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- api.my_member_area ----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Areas accessible to the caller (own membership, the groups' and the
 *        child areas'). The user is always the session's: the function takes
 *        no user identifier, so it is the form opened to an ordinary session on
 *        /api/v2, beside api.member_area(uuid), which answers for any user and
 *        stays an administrator's. It calls api.member_area, so a configuration
 *        that redefines that function decides what "accessible" means here too.
 * @return {SETOF api.area}
 * @throws AccessDenied - no user in the session
 * @see api.member_area
 * @since 1.2.55
 */
CREATE OR REPLACE FUNCTION api.my_member_area ()
RETURNS         SETOF api.area
AS $$
DECLARE
  uUserId       uuid;
BEGIN
  uUserId := current_userid();

  IF uUserId IS NULL THEN
    PERFORM AccessDenied();
  END IF;

  RETURN QUERY SELECT * FROM api.member_area(uUserId);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- api.my_member_interface -----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Interfaces accessible to the caller (own membership and the groups').
 *        The user is always the session's: no user identifier is taken;
 *        api.member_interface(uuid) answers for any user and stays an
 *        administrator's.
 * @return {SETOF api.interface}
 * @throws AccessDenied - no user in the session
 * @see api.member_interface
 * @since 1.2.55
 */
CREATE OR REPLACE FUNCTION api.my_member_interface ()
RETURNS         SETOF api.interface
AS $$
DECLARE
  uUserId       uuid;
BEGIN
  uUserId := current_userid();

  IF uUserId IS NULL THEN
    PERFORM AccessDenied();
  END IF;

  RETURN QUERY SELECT * FROM api.member_interface(uUserId);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- api.change_my_password ------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Changes the caller's own password after verifying the old one. The
 *        user is always the session's: the function takes no user identifier,
 *        so it is the form opened to an ordinary session on /api/v2, beside
 *        api.change_password(uuid, text, text), which takes any user's
 *        identifier and stays an
 *        administrator's. The rules of SetPassword apply as they do there: a
 *        read-only account and the account of an OAuth 2.0 client are refused.
 * @param {text} pOldPass - Current password
 * @param {text} pNewPass - New password
 * @return {void}
 * @throws AccessDenied - no user in the session
 * @throws ERR-40000 - the old password is incorrect
 * @see api.change_password
 * @since 1.2.55
 */
CREATE OR REPLACE FUNCTION api.change_my_password (
  pOldPass      text,
  pNewPass      text
) RETURNS       void
AS $$
DECLARE
  uUserId       uuid;
BEGIN
  uUserId := current_userid();

  IF uUserId IS NULL THEN
    PERFORM AccessDenied();
  END IF;

  IF pNewPass IS NULL OR pNewPass = '' THEN
    RAISE EXCEPTION 'ERR-40000: %', 'The new password must not be empty.';
  END IF;

  PERFORM api.change_password(uUserId, pOldPass, pNewPass);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, public, pg_temp;

--------------------------------------------------------------------------------
-- api.decode_my_object_access -------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Decodes the caller's own access to an object into flags (select,
 *        update, delete). The user is always the session's: no user identifier
 *        is taken; api.decode_object_access(uuid, uuid) answers for any user
 *        and stays an administrator's.
 * @param {uuid} pId - Object identifier
 * @param {boolean} s - (OUT) select
 * @param {boolean} u - (OUT) update
 * @param {boolean} d - (OUT) delete
 * @return {record}
 * @throws AccessDenied - no user in the session
 * @see api.decode_object_access
 * @since 1.2.55
 */
CREATE OR REPLACE FUNCTION api.decode_my_object_access (
  pId           uuid,
  OUT s         boolean,
  OUT u         boolean,
  OUT d         boolean
) RETURNS       record
AS $$
DECLARE
  uUserId       uuid;
BEGIN
  uUserId := current_userid();

  IF uUserId IS NULL THEN
    PERFORM AccessDenied();
  END IF;

  SELECT a.s, a.u, a.d INTO s, u, d FROM DecodeObjectAccess(pId, uUserId) a;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;
