--------------------------------------------------------------------------------
-- VERIFICATION ----------------------------------------------------------------
--------------------------------------------------------------------------------

--------------------------------------------------------------------------------
-- api.verification_code -------------------------------------------------------
--------------------------------------------------------------------------------

CREATE OR REPLACE VIEW api.verification_code
AS
  SELECT * FROM VerificationCode;

GRANT SELECT ON api.verification_code TO administrator;

--------------------------------------------------------------------------------
-- api.new_verification_code ---------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Generate a new verification code and return the record.
 * @param {char} pType - Channel type: M = email, P = phone
 * @param {text} pCode - Explicit code value (NULL to auto-generate)
 * @param {uuid} pUserId - User account identifier; defaults to current session user
 * @return {SETOF api.verification_code} - The newly created verification code row
 * @see NewVerificationCode
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION api.new_verification_code (
  pType         char,
  pCode         text DEFAULT null,
  pUserId       uuid DEFAULT current_userid()
) RETURNS       SETOF api.verification_code
AS $$
DECLARE
  uId           uuid;
BEGIN
  uId := NewVerificationCode(pUserId, pType, pCode);
  RETURN QUERY SELECT * FROM api.verification_code WHERE id = uId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- api.confirm_verification_code -----------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Confirm a verification code and mark email/phone as verified.
 * @param {char} pType - Channel type: M = email, P = phone
 * @param {text} pCode - Code value to confirm
 * @param {bool} result - (OUT) TRUE on successful confirmation
 * @param {text} message - (OUT) Human-readable result message
 * @return {record} - {result, message}
 * @see ConfirmVerificationCode
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION api.confirm_verification_code (
  pType         char,
  pCode         text,
  OUT result    bool,
  OUT message   text
) RETURNS       record
AS $$
DECLARE
  uUserId       uuid;
  vOAuthSecret  text;
BEGIN
  uUserId := ConfirmVerificationCode(pType, pCode);

  result := uUserId IS NOT NULL;
  message := GetErrorMessage();

  IF result AND IsUserRole(GetGroup('system'), session_userid()) THEN
    SELECT a.secret INTO vOAuthSecret FROM oauth2.audience a WHERE a.code = session_username();
    IF FOUND THEN
      PERFORM SubstituteUser(GetUser('apibot'), vOAuthSecret);
      IF pType = 'M' THEN
        PERFORM DoConfirmEmail(uUserId);
      ELSIF pType = 'P' THEN
        PERFORM DoConfirmPhone(uUserId);
      END IF;
      PERFORM SubstituteUser(session_userid(), vOAuthSecret);
    END IF;
  END IF;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- api.confirm_email_code ------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Confirm an email address by the code of the letter, for a server-side
 *        caller with no user session of its own (the page a letter links to).
 *        Only an email code: it is a UUID, so the parameter is one and a value
 *        of any other shape is refused by the cast; a phone code is confirmed
 *        under the person's own session, never here. Only a service
 *        session: a session of a public client or of a person is refused.
 *
 *        The profile flag is set as in ConfirmVerificationCode. The client
 *        action "confirm" needs rights the service session lacks, so it runs
 *        in the system context (EnterSystemContext / LeaveSystemContext, which
 *        put the caller's session back), not by a substitution of the user:
 *        the form can be registered for the gateway.
 * @param {uuid} pCode - Code from the letter
 * @param {bool} result - (OUT) TRUE on successful confirmation
 * @param {text} message - (OUT) Human-readable result message
 * @return {record} - {result, message}
 * @throws AccessDenied - the session is not a service session
 * @see ConfirmVerificationCode, api.confirm_verification_code
 * @since 1.2.55
 */
CREATE OR REPLACE FUNCTION api.confirm_email_code (
  pCode         uuid,
  OUT result    bool,
  OUT message   text
) RETURNS       record
AS $$
DECLARE
  uUserId       uuid;
  jContext      jsonb;
BEGIN
  IF current_session() IS NULL OR NOT coalesce(IsSystem(), false) OR IsPublicClientSession() THEN
    PERFORM AccessDenied();
  END IF;

  uUserId := ConfirmVerificationCode('M', pCode::text);

  result := uUserId IS NOT NULL;
  message := GetErrorMessage();

  IF result THEN
    jContext := EnterSystemContext();
    BEGIN
      PERFORM DoConfirmEmail(uUserId);
    EXCEPTION WHEN others THEN
      PERFORM LeaveSystemContext(jContext);
      RAISE;
    END;
    PERFORM LeaveSystemContext(jContext);
  END IF;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- api.get_verification_code ---------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve a single verification code by identifier.
 * @param {uuid} pId - Verification code identifier
 * @return {SETOF api.verification_code} - Matching verification code row
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION api.get_verification_code (
  pId       uuid
) RETURNS   SETOF api.verification_code
AS $$
  SELECT * FROM api.verification_code WHERE id = pId;
$$ LANGUAGE SQL
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- api.count_verification_code -------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Count verification code records matching search/filter criteria.
 * @param {jsonb} pSearch - Search conditions array
 * @param {jsonb} pFilter - Exact-match filter object
 * @return {SETOF bigint} - Record count
 * @since 1.2.1
 */
CREATE OR REPLACE FUNCTION api.count_verification_code (
  pSearch    jsonb default null,
  pFilter    jsonb default null
) RETURNS    SETOF bigint
AS $$
BEGIN
  RETURN QUERY EXECUTE api.sql('api', 'verification_code', pSearch, pFilter, 0, null, '{}'::jsonb, '["count(id)"]'::jsonb);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- api.list_verification_code --------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief List verification codes with dynamic search, filter, and pagination.
 * @param {jsonb} pSearch - Search conditions: '[{"condition": "AND|OR", "field": "<col>", "compare": "EQL|NEQ|LSS|LEQ|GTR|GEQ|GIN|LKE|ISN|INN", "value": "<val>"}]'
 * @param {jsonb} pFilter - Simple key-value filter: '{"<col>": "<val>"}'
 * @param {integer} pLimit - Maximum number of rows to return
 * @param {integer} pOffSet - Number of rows to skip
 * @param {jsonb} pOrderBy - Array of column names to sort by
 * @return {SETOF api.verification_code} - Matching verification code rows
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION api.list_verification_code (
  pSearch   jsonb DEFAULT null,
  pFilter   jsonb DEFAULT null,
  pLimit    integer DEFAULT null,
  pOffSet   integer DEFAULT null,
  pOrderBy  jsonb DEFAULT null
) RETURNS   SETOF api.verification_code
AS $$
BEGIN
  RETURN QUERY EXECUTE api.sql('api', 'verification_code', pSearch, pFilter, pLimit, pOffSet, pOrderBy);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

