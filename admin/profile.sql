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
