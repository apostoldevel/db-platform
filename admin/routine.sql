--------------------------------------------------------------------------------
-- SECURITY --------------------------------------------------------------------
--------------------------------------------------------------------------------

--------------------------------------------------------------------------------
-- GetAreaType -----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Resolve an area type code to its identifier.
 * @param {text} pCode - Area type code
 * @return {uuid} Area type identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetAreaType (
  pCode       text
) RETURNS     uuid
AS $$
  SELECT id FROM db.area_type WHERE code = pCode;
$$ LANGUAGE sql STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetAreaTypeCode -------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the area type code by its identifier.
 * @param {uuid} pId - Area type identifier
 * @return {text} Area type code
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetAreaTypeCode (
  pId       uuid
) RETURNS   text
AS $$
  SELECT code FROM db.area_type WHERE id = pId;
$$ LANGUAGE sql STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetAreaTypeName -------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the area type name by its identifier.
 * @param {uuid} pId - Area type identifier
 * @return {text} Area type name
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetAreaTypeName (
  pId       uuid
) RETURNS   text
AS $$
  SELECT name FROM db.area_type WHERE id = pId;
$$ LANGUAGE sql STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetProjectLocale ------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Returns the locale of the project, the registry value CONFIG\System\LocaleCode.
 * @return {uuid} Locale identifier, or NULL when the key is not set or names no locale
 * @since 1.2.58
 */
CREATE OR REPLACE FUNCTION GetProjectLocale()
RETURNS         uuid
AS $$
BEGIN
  -- The users of the module's init.sql are created before the registry is.
  IF to_regprocedure('kernel.reggetvaluestring(text,text,text,uuid)') IS NULL THEN
    RETURN NULL;
  END IF;

  RETURN GetLocale(lower(RegGetValueString('CURRENT_CONFIG', 'CONFIG\System', 'LocaleCode')));
END;
$$ LANGUAGE plpgsql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CreateProfile ---------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Creates a user profile record for the given scope.
 * @param {uuid} pUserId - User identifier
 * @param {uuid} pScope - Scope identifier
 * @param {text} pFamilyName - Family (last) name
 * @param {text} pGivenName - Given (first) name
 * @param {text} pPatronymicName - Patronymic (middle) name
 * @param {uuid} pLocale - Locale identifier; NULL gives the locale of the project
 * @param {uuid} pArea - Area identifier
 * @param {uuid} pInterface - Interface identifier
 * @param {bool} pEmailVerified - Whether the email is verified
 * @param {bool} pPhoneVerified - Whether the phone is verified
 * @param {text} pPicture - URL to user avatar/picture
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CreateProfile (
  pUserId           uuid,
  pScope            uuid,
  pFamilyName       text,
  pGivenName        text,
  pPatronymicName   text,
  pLocale           uuid,
  pArea             uuid,
  pInterface        uuid,
  pEmailVerified    bool,
  pPhoneVerified    bool,
  pPicture          text
) RETURNS           void
AS $$
BEGIN
  INSERT INTO db.profile (userid, scope, family_name, given_name, patronymic_name, locale, area, interface, email_verified, phone_verified, picture)
  VALUES (pUserId, pScope, pFamilyName, pGivenName, pPatronymicName, coalesce(pLocale, GetProjectLocale()), pArea, pInterface, pEmailVerified, pPhoneVerified, pPicture);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- UpdateProfile ---------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Updates an existing user profile. NULL parameters are left unchanged.
 * @param {uuid} pUserId - User identifier
 * @param {uuid} pScope - Scope identifier
 * @param {text} pFamilyName - Family (last) name
 * @param {text} pGivenName - Given (first) name
 * @param {text} pPatronymicName - Patronymic (middle) name
 * @param {uuid} pLocale - Locale identifier
 * @param {uuid} pArea - Area identifier
 * @param {uuid} pInterface - Interface identifier
 * @param {bool} pEmailVerified - Whether the email is verified
 * @param {bool} pPhoneVerified - Whether the phone is verified
 * @param {text} pPicture - URL to user avatar/picture
 * @return {boolean} true if a row was updated
 * @throws ReadOnlyError - When the account belongs to an OAuth 2.0 client, or is read-only and the caller does not pass it (CanPassReadOnly), and the call changes its name or picture to a different value (not on a kernel connection)
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION UpdateProfile (
  pUserId           uuid,
  pScope            uuid,
  pFamilyName       text DEFAULT null,
  pGivenName        text DEFAULT null,
  pPatronymicName   text DEFAULT null,
  pLocale           uuid DEFAULT null,
  pArea             uuid DEFAULT null,
  pInterface        uuid DEFAULT null,
  pEmailVerified    bool DEFAULT null,
  pPhoneVerified    bool DEFAULT null,
  pPicture          text DEFAULT null
) RETURNS           boolean
AS $$
BEGIN
  -- The name and the picture of a read-only account, and of the account of an
  -- OAuth 2.0 client, stay as they are, as its other data do in UpdateUser; the
  -- locale, area and interface may change. A value equal to the stored one is
  -- no change: a form that sends the whole profile back with a new locale passes.
  -- A platform administrator that is not read-only itself changes a read-only
  -- account that is not one of the platform's own (CanPassReadOnly).
  IF session_user <> 'kernel'
     AND num_nonnulls(pFamilyName, pGivenName, pPatronymicName, pPicture) > 0
     AND ((coalesce((SELECT readonly FROM db.user WHERE id = pUserId AND type = 'U'), false) AND NOT CanPassReadOnly(pUserId))
       OR IsOAuth2ClientUser(pUserId))
     AND EXISTS (
       SELECT FROM db.profile p
        WHERE p.userid = pUserId AND p.scope = pScope
          AND (coalesce(pFamilyName, p.family_name) IS DISTINCT FROM p.family_name
            OR coalesce(pGivenName, p.given_name) IS DISTINCT FROM p.given_name
            OR coalesce(pPatronymicName, p.patronymic_name) IS DISTINCT FROM p.patronymic_name
            OR coalesce(pPicture, p.picture) IS DISTINCT FROM p.picture)
     ) THEN
    PERFORM ReadOnlyError();
  END IF;

  UPDATE db.profile
     SET family_name = coalesce(pFamilyName, family_name),
         given_name = coalesce(pGivenName, given_name),
         patronymic_name = coalesce(pPatronymicName, patronymic_name),
         locale = coalesce(pLocale, locale),
         area = coalesce(pArea, area),
         interface = coalesce(pInterface, interface),
         email_verified = coalesce(pEmailVerified, email_verified),
         phone_verified = coalesce(pPhoneVerified, phone_verified),
         picture = coalesce(pPicture, picture)
   WHERE userid = pUserId AND scope = pScope;

  RETURN FOUND;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CheckUserProfile ------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Ensures the user has a profile in one of the OAuth 2.0 scopes.
 *        If no profile exists, creates an area, interface membership, and profile.
 * @param {bigint} pOAuth2 - OAuth 2.0 session parameters identifier
 * @param {uuid} pUserId - User identifier
 * @return {uuid} Scope identifier for the matched or newly created profile
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CheckUserProfile (
  pOAuth2       bigint,
  pUserId       uuid
) RETURNS       uuid
AS $$
DECLARE
  r             record;
  e             record;

  uRoot         uuid;
  uArea         uuid;
  uScope        uuid;
  uLocale       uuid;
  uInterface    uuid;

  arTypes       uuid[];
BEGIN
  FOR r IN SELECT GetOAuth2Scopes(pOAuth2) AS id
  LOOP
    SELECT scope INTO uScope FROM db.profile WHERE userid = pUserId AND scope = r.id;
    EXIT WHEN uScope IS NOT NULL;
  END LOOP;

  IF uScope IS NULL THEN
    uScope := r.id;
    uLocale := coalesce(GetProjectLocale(), GetLocale(locale_code()));

    IF IsUserRole('00000000-0000-4000-a000-000000000001'::uuid, pUserId) THEN -- administrator
      arTypes := ARRAY['00000000-0000-4002-a001-000000000001'::uuid, '00000000-0000-4002-a001-000000000002'::uuid, '00000000-0000-4002-a001-000000000003'::uuid, '00000000-0000-4002-a001-000000000000'::uuid, '00000000-0000-4002-a000-000000000002'::uuid];
      uInterface := '00000000-0000-4004-a000-000000000001'::uuid; -- administrator
    ELSE
      arTypes := ARRAY['00000000-0000-4002-a000-000000000002'::uuid]; -- guest
      uInterface := '00000000-0000-4004-a000-000000000003'::uuid; -- guest
    END IF;

    FOR e IN SELECT unnest(arTypes) AS type
    LOOP
      SELECT id INTO uArea FROM db.area WHERE type = e.type AND scope = uScope;
      EXIT WHEN uArea IS NOT NULL;
    END LOOP;

    IF uArea IS NULL THEN
      uRoot := GetAreaRoot(uScope);

      IF uRoot IS NULL THEN
        INSERT INTO db.area (id, parent, type, code, name, description, validfromdate, validtodate, scope, level, sequence)
        VALUES (gen_kernel_uuid('8'), null, '00000000-0000-4002-a000-000000000000', 'R-' || uScope, 'Root', null, Now(), MAXDATE(), uScope, 0, 1);
      END IF;

      INSERT INTO db.area (id, parent, type, code, name, description, validfromdate, validtodate, scope, level, sequence)
      VALUES (gen_kernel_uuid('8'), uRoot, '00000000-0000-4002-a000-000000000002', 'G-' || uScope, 'Guest', null, Now(), MAXDATE(), uScope, 1, 1);
    END IF;

    INSERT INTO db.member_area (area, member) VALUES (uArea, pUserId) ON CONFLICT DO NOTHING;
    INSERT INTO db.member_interface (interface, member) VALUES (uInterface, pUserId) ON CONFLICT DO NOTHING;
    INSERT INTO db.profile (userid, scope, locale, area, interface) VALUES (pUserId, uScope, uLocale, uArea, uInterface);
  END IF;

  RETURN uScope;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- AddRecoveryTicket -----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Inserts a new password recovery ticket for a user.
 * @param {uuid} pUserId - User identifier
 * @param {text} pSecurityAnswer - Hashed security answer
 * @param {text} pInitiator - Who initiated the recovery (e.g. 'system', 'user')
 * @param {timestamptz} pDateFrom - Validity start (defaults to now)
 * @param {timestamptz} pDateTo - Validity end (defaults to max date)
 * @return {uuid} Newly created ticket identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION AddRecoveryTicket (
  pUserId           uuid,
  pSecurityAnswer   text,
  pInitiator        text,
  pDateFrom         timestamptz DEFAULT null,
  pDateTo           timestamptz DEFAULT null
) RETURNS           uuid
AS $$
DECLARE
  uTicket           uuid;
BEGIN
  uTicket := gen_random_uuid();

  INSERT INTO db.recovery_ticket (ticket, userid, securityAnswer, initiator, validFromDate, validtodate)
  VALUES (uTicket, pUserId, pSecurityAnswer, pInitiator, coalesce(pDateFrom, Now()), coalesce(pDateTo, MAXDATE()));

  RETURN uTicket;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, public, pg_temp;

--------------------------------------------------------------------------------
-- NewRecoveryTicket -----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Creates a recovery ticket with a bcrypt-hashed security answer and 1-hour validity.
 * @param {uuid} pUserId - User identifier
 * @param {text} pSecurityAnswer - Plain-text security answer (will be hashed)
 * @param {text} pInitiator - Who initiated the recovery
 * @param {timestamptz} pDateFrom - Validity start (defaults to now)
 * @param {timestamptz} pDateTo - Validity end (defaults to now + 1 hour)
 * @return {uuid} Newly created ticket identifier
 * @see AddRecoveryTicket
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION NewRecoveryTicket (
  pUserId           uuid,
  pSecurityAnswer   text,
  pInitiator        text,
  pDateFrom         timestamptz DEFAULT Now(),
  pDateTo           timestamptz DEFAULT Now() + INTERVAL '1 hour'
) RETURNS           uuid
AS $$
BEGIN
  RETURN AddRecoveryTicket(pUserId, crypt(pSecurityAnswer, gen_salt('bf')), pInitiator, pDateFrom, pDateTo);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, public, pg_temp;

--------------------------------------------------------------------------------
-- GetRecoveryTicket -----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieves a valid recovery ticket for the given user at the specified time.
 * @param {uuid} pUserId - User identifier
 * @param {timestamptz} pDateFrom - Point in time to check validity (defaults to now)
 * @return {uuid} Ticket identifier, or NULL if none found
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetRecoveryTicket (
  pUserId           uuid,
  pDateFrom         timestamptz DEFAULT Now()
) RETURNS           uuid
AS $$
DECLARE
  uTicket           uuid;
BEGIN
  SELECT ticket INTO uTicket
    FROM db.recovery_ticket
   WHERE userid = pUserId
     AND validFromDate <= pDateFrom
     AND validToDate > pDateFrom;

  RETURN uTicket;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CheckRecoveryTicket ---------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Validates a ticket of the given type against a security answer.
 *        Returns the user id on success, NULL on failure. Sets an error message
 *        and a machine reason (GetErrorReason): wrong_code, attempts_exhausted,
 *        already_used or not_found; NULL on success.
 *
 *        The type is what keeps a registration code from resetting a password:
 *        a registration ticket is issued to whoever asked for it -- the
 *        caller's own account when the caller is signed in -- so a consumer that
 *        acts on the owner's account (reset the password, sign in) asks for R.
 *        A ticket of another type answers exactly like a missing one and costs
 *        no attempt: the type is not something a caller gets to probe.
 * @param {uuid} pTicket - Recovery ticket identifier
 * @param {text} pSecurityAnswer - Plain-text security answer to verify
 * @param {text} pType - R = password recovery, V = address verification; NULL = V
 * @return {uuid} User identifier on success, NULL on failure
 * @since 1.2.36
 */
CREATE OR REPLACE FUNCTION CheckRecoveryTicket (
  pTicket           uuid,
  pSecurityAnswer   text,
  pType             text
) RETURNS           uuid
AS $$
DECLARE
  uUserId           uuid;
  passed            boolean;
  utilized          boolean;
  nAttempts         integer := coalesce(nullif(greatest(RegGetValueInteger('CURRENT_CONFIG', 'CONFIG\CurrentProject\Ticket', 'Attempts', null), 0), 0), 5);
  messages          text[];
BEGIN
  -- No type means a verification ticket: a password recovery ticket answers
  -- only to a caller that asks for R by name.
  pType := coalesce(pType, 'V');
  PERFORM SetErrorReason(null);

  IF locale_code() = 'ru' THEN
    messages[1] := 'Секретный код уже был использован.';
    messages[2] := 'Успешно.';
    messages[3] := 'Секретный код не прошёл проверку.';
    messages[4] := 'Талон не найден.';
    messages[5] := 'Превышено количество попыток. Запросите новый код.';
  ELSE
    messages[1] := 'The secret code has already been used.';
    messages[2] := 'Successful.';
    messages[3] := 'Secret code failed verification.';
    messages[4] := 'Ticket not found.';
    messages[5] := 'Too many attempts. Please request a new code.';
  END IF;

  SELECT userId, (securityAnswer = crypt(pSecurityAnswer, securityAnswer)), used IS NOT NULL INTO uUserId, passed, utilized
    FROM db.recovery_ticket
   WHERE ticket = pTicket
     AND type = pType
     AND validFromDate <= Now()
     AND validtoDate > Now()
     AND attempts < nAttempts
     FOR UPDATE;

  IF FOUND THEN
    IF utilized THEN
      PERFORM SetErrorMessage(messages[1]);
      PERFORM SetErrorReason('already_used');
    ELSE
      IF passed THEN
        PERFORM SetErrorMessage(messages[2]);
        RETURN uUserId;
      ELSE
        UPDATE db.recovery_ticket SET attempts = attempts + 1 WHERE ticket = pTicket;
        PERFORM SetErrorMessage(messages[3]);
        PERFORM SetErrorReason('wrong_code');
      END IF;
    END IF;
  ELSE
    -- Check if ticket exists but exceeded attempts
    PERFORM FROM db.recovery_ticket WHERE ticket = pTicket AND type = pType AND attempts >= nAttempts;
    IF FOUND THEN
      PERFORM SetErrorMessage(messages[5]);
      PERFORM SetErrorReason('attempts_exhausted');
    ELSE
      PERFORM SetErrorMessage(messages[4]);
      PERFORM SetErrorReason('not_found');
    END IF;
  END IF;

  RETURN null;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, public, pg_temp;

--------------------------------------------------------------------------------
/**
 * @brief Validates a verification ticket (type V) against a security answer.
 *        Kept for callers that predate the ticket type -- project signups among
 *        them. A password recovery ticket (type R) never answers here.
 * @deprecated Pass the type ('R' or 'V') through CheckRecoveryTicket(uuid, text, text).
 * @param {uuid} pTicket - Recovery ticket identifier
 * @param {text} pSecurityAnswer - Plain-text security answer to verify
 * @return {uuid} User identifier on success, NULL on failure
 * @see CheckRecoveryTicket(uuid, text, text)
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CheckRecoveryTicket (
  pTicket           uuid,
  pSecurityAnswer   text
) RETURNS           uuid
AS $$
BEGIN
  RETURN CheckRecoveryTicket(pTicket, pSecurityAnswer, null::text);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, public, pg_temp;

--------------------------------------------------------------------------------
-- CreateAuth ------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Creates an authorization record binding a user to an OAuth 2.0 audience.
 *        Requires administrator role unless called by the kernel.
 * @param {uuid} pUserId - User identifier
 * @param {integer} pAudience - OAuth 2.0 audience identifier
 * @param {text} pCode - Authorization code
 * @return {void}
 * @throws ACCESS_DENIED if caller lacks administrator role
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CreateAuth (
  pUserId           uuid,
  pAudience         integer,
  pCode             text
) RETURNS           void
AS $$
BEGIN
  IF session_user <> 'kernel' THEN
    IF NOT IsUserRole(GetGroup('administrator')) THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  INSERT INTO db.auth (userId, audience, code) VALUES (pUserId, pAudience, pCode)
    ON CONFLICT (userid, audience) DO NOTHING;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetIPTableStr ---------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the IP access list for a user as a comma-separated string.
 *        Formats CIDR, range, and wildcard notations for display.
 * @param {uuid} pUserId - User identifier
 * @param {char} pType - List type: 'A' = allow, 'D' = deny (defaults to 'A')
 * @return {text} Comma-separated IP addresses/ranges, or NULL if empty
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetIPTableStr (
  pUserId       uuid,
  pType         char DEFAULT 'A'
) RETURNS       text
AS $$
DECLARE
  r             record;
  ip            integer[4];
  vHost         text;
  aResult       text[];
BEGIN
  FOR r IN SELECT * FROM db.iptable WHERE userid = pUserId AND type = pType
  LOOP
    IF r.range IS NOT NULL THEN
      vHost := host(r.addr) || '-' || host(r.addr + r.range - 1);
    ELSE
      CASE masklen(r.addr)
      WHEN 8 THEN
        ip := inet_to_array(r.addr);
        ip[1] := null;
        ip[2] := null;
        ip[3] := null;
        vHost := array_to_string(ip, '.', '*');
      WHEN 16 THEN
        ip := inet_to_array(r.addr);
        ip[2] := null;
        ip[3] := null;
        vHost := array_to_string(ip, '.', '*');
      WHEN 24 THEN
        ip := inet_to_array(r.addr);
        ip[3] := null;
        vHost := array_to_string(ip, '.', '*');
      WHEN 32 THEN
        vHost := host(r.addr);
      ELSE
        vHost := text(r.addr);
      END CASE;
    END IF;

    aResult := array_append(aResult, vHost);
  END LOOP;

  RETURN array_to_string(aResult, ', ');
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- SetIPTableStr ---------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Replaces the IP access list for a user from a comma-separated string.
 *        Deletes all existing entries of the given type, then parses and inserts new ones.
 * @param {uuid} pUserId - User identifier
 * @param {char} pType - List type: 'A' = allow, 'D' = deny
 * @param {text} pIpTable - Comma-separated IP addresses/ranges/CIDRs
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SetIPTableStr (
  pUserId       uuid,
  pType         char,
  pIpTable      text
) RETURNS       void
AS $$
DECLARE
  i             int;

  vStr          text;
  arrIp         text[];

  iHost         inet;
  nRange        int;
BEGIN
  pType := coalesce(pType, 'A');

  DELETE FROM db.iptable WHERE type = pType AND userid = pUserId;

  vStr := NULLIF(pIpTable, '');
  IF vStr IS NOT NULL THEN

    arrIp := string_to_array_trim(vStr, ',');

    FOR i IN 1..array_length(arrIp, 1)
    LOOP
      SELECT host, range INTO iHost, nRange FROM str_to_inet(arrIp[i]);

      INSERT INTO db.iptable (type, userid, addr, range)
      VALUES (pType, pUserId, iHost, nRange);
    END LOOP;
  END IF;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CheckIPTable ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Checks whether a host IP matches any entry in the user's IP table of the given type.
 * @param {uuid} pUserId - User identifier
 * @param {char} pType - List type: 'A' = allow, 'D' = deny
 * @param {inet} pHost - IP address to check
 * @return {boolean} true if the host matches at least one entry
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CheckIPTable (
  pUserId       uuid,
  pType         char,
  pHost         inet
) RETURNS       boolean
AS $$
DECLARE
  r             record;
  passed        boolean;
BEGIN
  FOR r IN SELECT * FROM db.iptable WHERE type = pType AND userid = pUserId
  LOOP
    IF r.range IS NOT NULL THEN
      passed := (pHost >= r.addr) AND (pHost <= r.addr + (r.range - 1));
    ELSE
      passed := pHost <<= r.addr;
    END IF;

    EXIT WHEN coalesce(passed, false);
  END LOOP;

  RETURN passed;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CheckIPTable ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Checks IP access for a user: deny list takes precedence over allow list.
 *        Sets an error message if access is restricted.
 *
 *        pHost NULL means «no address given here», and what that is depends on
 *        where we are. Inside a client request — a daemon.* entry, which calls
 *        SetClientHost first — it is that client's address, and a client whose
 *        address did not arrive is checked as UnspecifiedHost(), which no allow
 *        list admits. Outside one — a provider callback re-entering a stored
 *        session, LeaveSystemContext restoring the previous one — there is no
 *        client address to check, and NULL passes (1.2.27).
 *
 * @param {uuid} pUserId - User identifier
 * @param {inet} pHost - IP address to check; NULL — see above
 * @return {boolean} true if access is allowed
 * @see SetClientHost, UnspecifiedHost
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CheckIPTable (
  pUserId       uuid,
  pHost         inet
) RETURNS       boolean
AS $$
DECLARE
  denied        boolean;
  allow         boolean;
BEGIN
  IF pHost IS NULL THEN
    pHost := NULLIF(current_setting('daemon.client_host', true), '')::inet;
  END IF;

  denied := coalesce(CheckIPTable(pUserId, 'D', pHost), false);

  IF NOT denied THEN
    allow := coalesce(CheckIPTable(pUserId, 'A', pHost), true);
  ELSE
    allow := NOT denied;
  END IF;

  IF NOT allow THEN
    PERFORM SetErrorMessage('Access denied by IP address.');
  END IF;

  RETURN allow;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION UnspecifiedHost ----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief The address a client request is checked as when its host is unknown.
 *
 *        0.0.0.0, the unspecified address: inside no allow-list range a real
 *        client would be given, so a user with an IP table is refused, while
 *        one without it passes as before. A deny-all entry (0.0.0.0/0) still
 *        denies it. Used for the check only — no stored host is replaced.
 *
 * @return {inet} '0.0.0.0'
 * @see CheckIPTable, SetClientHost
 * @since 1.2.27
 */
CREATE OR REPLACE FUNCTION UnspecifiedHost()
RETURNS         inet
AS $$
  SELECT '0.0.0.0'::inet;
$$ LANGUAGE sql IMMUTABLE;

--------------------------------------------------------------------------------
-- FUNCTION SetClientHost ------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Marks the current transaction as a client request from pHost.
 *
 *        Called first by every daemon.* entry that receives a client host.
 *        CheckIPTable reads it when it is handed no address, so a request
 *        whose host did not arrive cannot pass a user's allow list by that
 *        absence, while a server-side re-entry — not inside a client request —
 *        still passes. Transaction-local: it does not outlive the request on a
 *        pooled connection.
 *
 * @param {inet} pHost - Client address; NULL = unknown
 * @return {void}
 * @see CheckIPTable, UnspecifiedHost
 * @since 1.2.27
 */
CREATE OR REPLACE FUNCTION SetClientHost (
  pHost         inet
) RETURNS       void
AS $$
BEGIN
  PERFORM set_config('daemon.client_host', host(coalesce(pHost, UnspecifiedHost())), true);
END;
$$ LANGUAGE plpgsql;

--------------------------------------------------------------------------------
-- CheckSessionLimit -----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Enforces the per-user session limit by closing the oldest sessions that exceed the threshold.
 * @param {uuid} pUserId - User identifier
 * @return {void}
 * @see SessionOut
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CheckSessionLimit (
  pUserId       uuid
) RETURNS       void
AS $$
DECLARE
  nCount        integer;
  nLimit        integer;

  r             record;
BEGIN
  SELECT session_limit INTO nLimit FROM db.profile WHERE userid = pUserId AND scope = current_scope();

  IF coalesce(nLimit, 0) > 0 THEN

    SELECT count(*) INTO nCount FROM db.session WHERE userid = pUserId;

    FOR r IN SELECT code FROM db.session WHERE userid = pUserId ORDER BY created
    LOOP
      EXIT WHEN nCount = 0;
      EXIT WHEN nCount < nLimit;

      PERFORM SessionOut(r.code, false, 'Превышен лимит.');

      nCount := nCount - 1;
    END LOOP;
  END IF;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION StrPwKey -----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Builds a password key string from user hash, secret, database name, and timestamp,
 *        then returns its SHA-1 digest as a hex string.
 * @param {uuid} pUserId - User identifier
 * @param {text} pSecret - Session secret
 * @param {timestamptz} pCreated - Session creation timestamp
 * @return {text} SHA-1 hex digest of the password key
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION StrPwKey (
  pUserId       uuid,
  pSecret       text,
  pCreated      timestamptz
) RETURNS       text
AS $$
DECLARE
  vHash         text;
  vStrPwKey     text DEFAULT null;
BEGIN
  SELECT hash INTO vHash FROM db.user WHERE id = pUserId;

  IF FOUND THEN
    vStrPwKey := '{' || pUserId::text || '-' || vHash || '-' || pSecret || '-' || current_database() || '-' || DateToStr(pCreated AT TIME ZONE 'UTC', 'YYYYMMDDHH24MISS') || '}';
  END IF;

  RETURN encode(digest(vStrPwKey, 'sha1'), 'hex');
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, public, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION CreateAccessToken --------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Creates a signed JWT access token for the given audience and subject.
 * @param {integer} pAudience - OAuth 2.0 audience identifier
 * @param {text} pSubject - Token subject (typically the session code)
 * @param {timestamptz} pDateFrom - Token validity start (defaults to now)
 * @param {timestamptz} pDateTo - Token validity end (defaults to now + 60 min)
 * @return {text} Signed JWT access token
 * @throws IssuerNotFound if the issuer for the audience is not configured
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CreateAccessToken (
  pAudience     integer,
  pSubject      text,
  pDateFrom     timestamptz DEFAULT Now(),
  pDateTo       timestamptz DEFAULT Now() + INTERVAL '60 min'
) RETURNS       text
AS $$
DECLARE
  token         json;
  nProvider     integer;
  vSecret       text;
  iss           text;
  aud           text;
BEGIN
  SELECT provider, code, secret INTO nProvider, aud, vSecret FROM oauth2.audience WHERE id = pAudience;
  SELECT code INTO iss FROM oauth2.issuer WHERE provider = nProvider;

  IF NOT FOUND THEN
    PERFORM IssuerNotFound(coalesce(iss, 'null'));
  END IF;

  token := json_build_object('iss', iss, 'aud', aud, 'sub', pSubject, 'iat', trunc(extract(EPOCH FROM pDateFrom)), 'exp', trunc(extract(EPOCH FROM pDateTo)));

  RETURN sign(token, vSecret);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION CreateIdToken ------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Creates a signed JWT ID token containing user profile claims.
 *        Includes profile data when the 'profile' scope is requested.
 * @param {integer} pAudience - OAuth 2.0 audience identifier
 * @param {uuid} pUserId - User identifier
 * @param {text[]} pScopes - Requested OAuth 2.0 scopes
 * @param {timestamptz} pDateFrom - Token validity start (defaults to now)
 * @param {timestamptz} pDateTo - Token validity end (defaults to now + 60 min)
 * @return {text} Signed JWT ID token
 * @throws UserNotFound if the user is not found in the requested scopes
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CreateIdToken (
  pAudience     integer,
  pUserId       uuid,
  pScopes       text[],
  pDateFrom     timestamptz DEFAULT Now(),
  pDateTo       timestamptz DEFAULT Now() + INTERVAL '60 min'
) RETURNS       text
AS $$
DECLARE
  p             record;

  nProvider     integer;

  vSecret       text;

  iss           text;
  aud           text;

  payload       jsonb;
BEGIN
  SELECT provider, code, secret INTO nProvider, aud, vSecret FROM oauth2.audience WHERE id = pAudience;
  SELECT code INTO iss FROM oauth2.issuer WHERE provider = nProvider;

  SELECT id, username, name, given_name, family_name, patronymic_name,
         email, email_verified, phone, phone_verified, session_limit,
         created, locale, area, interface, description, picture
    INTO p
    FROM users WHERE id = pUserId AND array_position(pScopes, scope_code) IS NOT NULL;

  IF NOT FOUND THEN
    PERFORM UserNotFound(pUserId);
  END IF;

  payload := jsonb_build_object('iss', iss, 'aud', aud, 'sub', p.username, 'uid', p.id, 'iat', trunc(extract(EPOCH FROM pDateFrom)), 'exp', trunc(extract(EPOCH FROM pDateTo)));

  IF pScopes && ARRAY['profile'] THEN
    payload := payload || row_to_json(p)::jsonb;
  END IF;

  RETURN sign(payload::json, vSecret);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION CreateIdToken ------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Create a signed JWT ID token by resolving the user from a session code.
 * @param {integer} pAudience - OAuth 2.0 audience identifier
 * @param {varchar} pSession - Session code to resolve the user
 * @param {text[]} pScopes - Requested OAuth 2.0 scopes
 * @param {timestamptz} pDateFrom - Token validity start (defaults to now)
 * @param {timestamptz} pDateTo - Token validity end (defaults to now + 1 hour)
 * @return {text} Signed JWT ID token
 * @see CreateIdToken(integer, uuid, text[], timestamptz, timestamptz)
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CreateIdToken (
  pAudience     integer,
  pSession      varchar,
  pScopes       text[],
  pDateFrom     timestamptz DEFAULT Now(),
  pDateTo       timestamptz DEFAULT Now() + INTERVAL '1 hour'
) RETURNS       text
AS $$
DECLARE
  uUserId       uuid;
BEGIN
  SELECT userId INTO uUserId FROM db.session WHERE code = pSession;
  RETURN CreateIdToken(pAudience, uUserId, pScopes, pDateFrom, pDateTo);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION DoubleSHA256 -------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Computes a double SHA-256 hash (SHA-256 of SHA-256) on binary data.
 * @param {bytea} pData - Binary data to hash
 * @return {bytea} Double SHA-256 digest
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION DoubleSHA256 (
  pData         bytea
) RETURNS       bytea
AS $$
BEGIN
  RETURN digest(digest(pData, 'sha256'), 'sha256');
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, public, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION DoubleSHA256 -------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Compute a double SHA-256 on text data, returning hex.
 * @param {text} pData - Text data to hash
 * @return {text} Hex-encoded double SHA-256 digest
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION DoubleSHA256 (
  pData         text
) RETURNS       text
AS $$
BEGIN
  RETURN encode(DoubleSHA256(pData), 'hex');
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION GetHashCash --------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Computes a HashCash proof-of-work digest (double SHA-256 in little-endian byte order).
 * @param {bytea} pData - Binary data to hash
 * @return {bytea} Little-endian double SHA-256 digest
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetHashCash (
  pData         bytea
) RETURNS       bytea
AS $$
BEGIN
  RETURN to_little_endian(DoubleSHA256(pData));
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION HashCash -----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Performs a HashCash proof-of-work search: increments a nonce until the hash
 *        meets the difficulty target defined by pBits.
 * @param {bytea} pData - Base data to hash
 * @param {integer} pBits - Compact difficulty target (exponent + mantissa)
 * @param {integer} pNonce - Starting nonce value
 * @param {text} hash - (OUT) Hex-encoded hash that meets the target
 * @param {integer} nonce - (OUT) Nonce value that produced the valid hash
 * @return {record} (hash text, nonce integer)
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION HashCash (
  pData         bytea,
  pBits         integer,
  pNonce        integer,
  OUT hash      text,
  OUT nonce     integer
) RETURNS       record
AS $$
DECLARE
  tmp           bytea;
  exp           numeric;
  mnt           numeric;
  trg           numeric;
BEGIN
  nonce := pNonce;

  exp := bit_copy(pBits, 24, 8);
  mnt := pBits & 16777215; -- 0xffffff
  trg := mnt * power(2::numeric, 8 * (exp - 3));

  WHILE nonce < 4294967296
  LOOP
    tmp := pData || decode(dec_to_hex(pBits, 8), 'hex') || decode(dec_to_hex(nonce, 8), 'hex');
    hash := encode(GetHashCash(tmp), 'hex');
    EXIT WHEN hex_to_dec(hash) <= trg;
    nonce := nonce + 1;
  END LOOP;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION SessionKey ---------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Derives a session key using HMAC-SHA1 from a password key and a pass key.
 * @param {text} pPwKey - Password key (output of StrPwKey)
 * @param {text} pPassKey - Encryption pass key (salt)
 * @return {text} Hex-encoded HMAC-SHA1 session key, or NULL if pPwKey is NULL
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SessionKey (
  pPwKey        text,
  pPassKey      text
) RETURNS       text
AS $$
DECLARE
  vSession      text DEFAULT null;
BEGIN
  IF pPwKey IS NOT NULL THEN
    vSession := encode(hmac(pPwKey, pPassKey, 'sha1'), 'hex');
  END IF;

  RETURN vSession;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, public, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION GetTokenHash -------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Computes the HMAC-SHA1 hash of a token using the given pass key.
 *        Used for token lookup by hash instead of raw token value.
 * @param {text} pToken - Token string to hash
 * @param {text} pPassKey - Secret key for HMAC
 * @return {text} Hex-encoded HMAC-SHA1 digest
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetTokenHash (
  pToken        text,
  pPassKey      text
) RETURNS       text
AS $$
BEGIN
  RETURN encode(hmac(pToken, pPassKey, 'sha1'), 'hex');
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, public, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION GenSecretKey -------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Generates a cryptographically random secret key encoded in base64.
 * @param {integer} pSize - Number of random bytes (defaults to 48)
 * @return {text} Base64-encoded random key
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GenSecretKey (
  pSize         integer DEFAULT 48
)
RETURNS         text
AS $$
BEGIN
  RETURN encode(gen_random_bytes(pSize), 'base64');
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, public, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION GenTokenKey --------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Generates a token key by HMAC-SHA256 signing a random secret with the pass key.
 * @param {text} pPassKey - Secret key for HMAC-SHA256
 * @return {text} Hex-encoded HMAC-SHA256 token key
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GenTokenKey (
  pPassKey      text
) RETURNS       text
AS $$
BEGIN
  RETURN encode(hmac(GenSecretKey(), pPassKey, 'sha256'), 'hex');
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, public, pg_temp;

--------------------------------------------------------------------------------
-- GetSignature ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Computes an HMAC-SHA256 request signature from path, nonce, JSON body, and secret.
 * @param {text} pPath - Request path
 * @param {double precision} pNonce - Timestamp in milliseconds (replay protection)
 * @param {json} pJson - Request body (or NULL)
 * @param {text} pSecret - Secret key for HMAC
 * @return {text} Hex-encoded HMAC-SHA256 signature
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetSignature (
  pPath         text,
  pNonce        double precision,
  pJson         json,
  pSecret       text
) RETURNS       text
AS $$
BEGIN
  RETURN encode(hmac(pPath || trim(to_char(pNonce, '9999999999999999')) || coalesce(pJson, 'null'), pSecret, 'sha256'), 'hex');
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, public, pg_temp;

--------------------------------------------------------------------------------
-- ScopeToArray ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Parses a space-separated scope string into a validated array of scope codes.
 *        Includes scope aliases. Raises InvalidScope if any scope is unrecognized.
 *        If pScope is empty/NULL, returns all available scopes.
 * @param {text} pScope - Space-separated scope codes (e.g. 'openid profile')
 * @return {text[]} Array of valid scope codes
 * @throws InvalidScope if any requested scope is not recognized
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION ScopeToArray (
  pScope        text
) RETURNS       text[]
AS $$
DECLARE
  r             record;
  e             record;

  scopes        text[];
  arValid       text[];
  arInvalid     text[];
  arScopes      text[];
BEGIN
  IF NULLIF(pScope, '') IS NOT NULL THEN

    arScopes := array_cat(arScopes, ARRAY[current_database()::text]);

    FOR r IN SELECT id, code FROM db.scope
    LOOP
      arScopes := array_append(arScopes, r.code);

      FOR e IN SELECT code FROM db.scope_alias WHERE scope = r.id
      LOOP
        arScopes := array_append(arScopes, e.code);
      END LOOP;
    END LOOP;

    scopes := string_to_array(pScope, ' ');

    FOR i IN 1..array_length(scopes, 1)
    LOOP
      IF array_position(arScopes, scopes[i]) IS NULL THEN
        arInvalid := array_append(arInvalid, scopes[i]);
      ELSE
        arValid := array_append(arValid, scopes[i]);
      END IF;
    END LOOP;

    IF arInvalid IS NOT NULL THEN

      IF arValid IS NULL THEN
        arValid := array_append(arValid, '');
      END IF;

      PERFORM InvalidScope(arValid, arInvalid);
    END IF;

  ELSE
    FOR r IN SELECT id, code FROM db.scope
    LOOP
      arValid := array_append(arValid, r.code);

      FOR e IN SELECT code FROM db.scope_alias WHERE scope = r.id
      LOOP
        arValid := array_append(arValid, e.code);
      END LOOP;
    END LOOP;
  END IF;

  RETURN arValid;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CreateOAuth2 ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Creates an OAuth 2.0 session record with the given audience, scopes, and parameters.
 * @param {integer} pAudience - OAuth 2.0 audience identifier
 * @param {text[]} pScopes - Array of scope codes
 * @param {text} pAccessType - 'online' or 'offline' (defaults to 'online')
 * @param {text} pRedirectURI - OAuth 2.0 redirect URI
 * @param {text} pState - OAuth 2.0 state parameter for CSRF protection
 * @return {bigint} Newly created OAuth 2.0 session identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CreateOAuth2 (
  pAudience     integer,
  pScopes       text[],
  pAccessType   text DEFAULT null,
  pRedirectURI  text DEFAULT null,
  pState        text DEFAULT null
) RETURNS       bigint
AS $$
DECLARE
  nId           bigint;
BEGIN
  pAccessType := coalesce(pAccessType, 'online');

  INSERT INTO db.oauth2 (audience, scopes, access_type, redirect_uri, state)
  VALUES (pAudience, pScopes, pAccessType, pRedirectURI, pState)
  RETURNING id INTO nId;

  RETURN nId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CreateOAuth2 ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Create an OAuth 2.0 session from a space-separated scope string.
 * @param {integer} pAudience - OAuth 2.0 audience identifier
 * @param {text} pScope - Space-separated scope codes
 * @param {text} pAccessType - 'online' or 'offline' (defaults to 'online')
 * @param {text} pRedirectURI - OAuth 2.0 redirect URI
 * @param {text} pState - OAuth 2.0 state parameter
 * @return {bigint} Newly created OAuth 2.0 session identifier
 * @see ScopeToArray
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CreateOAuth2 (
  pAudience     integer,
  pScope        text,
  pAccessType   text DEFAULT null,
  pRedirectURI  text DEFAULT null,
  pState        text DEFAULT null
) RETURNS       bigint
AS $$
BEGIN
  pAccessType := coalesce(pAccessType, 'online');
  RETURN CreateOAuth2(pAudience, ScopeToArray(pScope), pAccessType, pRedirectURI, pState);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CreateSystemOAuth2 ----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Creates an OAuth 2.0 session using the system client ID and default scope.
 * @param {text} pScope - Scope code (defaults to the primary scope or database name)
 * @return {bigint} Newly created OAuth 2.0 session identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CreateSystemOAuth2 (
  pScope        text DEFAULT null
) RETURNS       bigint
AS $$
BEGIN
  IF pScope IS NULL THEN
    SELECT code INTO pScope FROM db.scope WHERE id = '00000000-0000-4006-a000-000000000000';
  END IF;

  RETURN CreateOAuth2(GetAudience(oauth2_system_client_id()), coalesce(pScope, current_database()));
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CheckOAuth2Consent ----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Check whether the user has granted this client access to the requested scopes.
 *
 * Handing an authorization code to an already signed-in user is only safe when
 * the user has said so. Membership in oauth2.audience is registration, not
 * permission: it is enough to verify a token, and a client registered for that
 * alone must not be able to collect codes by sending the browser to
 * /oauth2/authorize.
 *
 * Deliberately not STRICT, and NULL-checked: a permission check must answer
 * false — never NULL — when it cannot tell who is asking. See IsSystem/IsAdmin,
 * which had that defect and where `NOT NULL` fell straight through the guard.
 *
 * @param {uuid} pUserId - User the code would be issued for
 * @param {integer} pAudience - OAuth 2.0 client (audience) asking for the code
 * @param {text[]} pScopes - Requested scope codes; NULL or empty asks only that some consent stands
 * @return {boolean} true when an unrevoked consent covers every requested scope
 * @see SetOAuth2Consent, RevokeOAuth2Consent
 * @since 1.2.11
 */
CREATE OR REPLACE FUNCTION CheckOAuth2Consent (
  pUserId       uuid,
  pAudience     integer,
  pScopes       text[] DEFAULT null
) RETURNS       boolean
AS $$
DECLARE
  arGranted     text[];
BEGIN
  IF pUserId IS NULL OR pAudience IS NULL THEN
    RETURN false;
  END IF;

  SELECT scopes INTO arGranted
    FROM db.oauth2_consent
   WHERE userid = pUserId
     AND audience = pAudience
     AND revoked IS NULL;

  IF NOT FOUND THEN
    RETURN false;
  END IF;

  IF pScopes IS NULL OR array_length(pScopes, 1) IS NULL THEN
    RETURN true;
  END IF;

  RETURN coalesce(arGranted, ARRAY[]::text[]) @> pScopes;
END;
$$ LANGUAGE plpgsql
   STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- SetOAuth2Consent ------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Record that the user granted this client access to the given scopes.
 *
 * Widens an existing consent rather than replacing it, and clears any earlier
 * revocation. Called when the user answers the consent screen — never from a
 * plain GET, which a third-party page can trigger with the user's cookies.
 *
 * @param {uuid} pUserId - User granting the consent
 * @param {integer} pAudience - OAuth 2.0 client (audience) being granted access
 * @param {text[]} pScopes - Scope codes being granted
 * @return {bigint} Consent record identifier
 * @see CheckOAuth2Consent, RevokeOAuth2Consent
 * @since 1.2.11
 */
CREATE OR REPLACE FUNCTION SetOAuth2Consent (
  pUserId       uuid,
  pAudience     integer,
  pScopes       text[] DEFAULT null
) RETURNS       bigint
AS $$
DECLARE
  nId           bigint;
BEGIN
  IF pUserId IS NULL OR pAudience IS NULL THEN
    PERFORM AccessDenied();
  END IF;

  -- Consent is the user's to give. SECURITY DEFINER means this body runs with the
  -- owner's rights, so the caller's must be checked here and nowhere else.
  IF pUserId <> current_userid() AND NOT IsAdmin() THEN
    PERFORM AccessDenied();
  END IF;

  pScopes := coalesce(pScopes, ARRAY[]::text[]);

  -- One statement, not read-then-write: two "Allow" clicks racing (a double click,
  -- a browser retry) would both miss the row and both insert, and the unique index
  -- would turn the second into an unhandled exception.
  INSERT INTO db.oauth2_consent AS c (userid, audience, scopes)
  VALUES (pUserId, pAudience, pScopes)
      ON CONFLICT (userid, audience) DO UPDATE
     SET scopes = ARRAY(SELECT DISTINCT unnest(c.scopes || EXCLUDED.scopes) ORDER BY 1),
         updated = Now(),
         revoked = null
  RETURNING id INTO nId;

  RETURN nId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- RevokeOAuth2Consent ---------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Withdraw the user's consent for this client.
 *
 * The record is kept and stamped rather than deleted: who granted what, and
 * when it was taken back, is part of the audit trail.
 *
 * @param {uuid} pUserId - User withdrawing the consent
 * @param {integer} pAudience - OAuth 2.0 client (audience) losing access
 * @return {boolean} true when a standing consent was withdrawn
 * @see CheckOAuth2Consent, SetOAuth2Consent
 * @since 1.2.11
 */
CREATE OR REPLACE FUNCTION RevokeOAuth2Consent (
  pUserId       uuid,
  pAudience     integer
) RETURNS       boolean
AS $$
DECLARE
  nId           bigint;
BEGIN
  IF pUserId IS NULL OR pAudience IS NULL THEN
    RETURN false;
  END IF;

  IF pUserId <> current_userid() AND NOT IsAdmin() THEN
    PERFORM AccessDenied();
  END IF;

  UPDATE db.oauth2_consent
     SET revoked = Now(),
         updated = Now()
   WHERE userid = pUserId
     AND audience = pAudience
     AND revoked IS NULL
  RETURNING id INTO nId;

  RETURN nId IS NOT NULL;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CreateTokenHeader -----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Creates a token header record linking an OAuth 2.0 session to a client session.
 * @param {bigint} pOAuth2 - OAuth 2.0 session identifier
 * @param {varchar} pSession - Client session code
 * @param {text} pSalt - Authentication salt
 * @param {text} pAgent - User-Agent string
 * @param {inet} pHost - Client IP address
 * @return {bigint} Newly created token header identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CreateTokenHeader (
  pOAuth2       bigint,
  pSession      varchar,
  pSalt         text,
  pAgent        text,
  pHost         inet
) RETURNS       bigint
AS $$
DECLARE
  nId           bigint;
BEGIN
  INSERT INTO db.token_header (oauth2, session, salt, agent, host)
  VALUES (pOAuth2, pSession, pSalt, pAgent, pHost)
  RETURNING id INTO nId;

  RETURN nId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- AddToken --------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Adds or updates a token in the temporal token store.
 *        If the current date range matches, updates the token value in place;
 *        otherwise closes the old range and inserts a new record.
 * @param {bigint} pHeader - Token header identifier
 * @param {char} pType - Token type: 'C' = authorization code, 'A' = access, 'R' = refresh, 'I' = id
 * @param {text} pToken - Token string value
 * @param {timestamptz} pDateFrom - Validity start
 * @param {timestamptz} pDateTo - Validity end
 * @return {bigint} Token record identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION AddToken (
  pHeader       bigint,
  pType         char,
  pToken        text,
  pDateFrom     timestamptz,
  pDateTo       timestamptz DEFAULT null
) RETURNS       bigint
AS $$
DECLARE
  nId           bigint;
  dtDateFrom    timestamptz;
  dtDateTo      timestamptz;
BEGIN
  -- Find the existing token record in the current date range
  SELECT id, validFromDate, validToDate INTO nId, dtDateFrom, dtDateTo
    FROM db.token
   WHERE header = pHeader
     AND type = pType
     AND validFromDate <= pDateFrom
     AND validToDate > pDateFrom;

  IF coalesce(dtDateFrom, MINDATE()) = pDateFrom THEN
    -- Update the token value within the current date range
    UPDATE db.token SET token = pToken
     WHERE header = pHeader
       AND type = pType
       AND validFromDate <= pDateFrom
       AND validToDate > pDateFrom;
  ELSE
    -- Close the current date range and insert a new record
    UPDATE db.token SET validToDate = pDateFrom
     WHERE header = pHeader
       AND type = pType
       AND validFromDate <= pDateFrom
       AND validToDate > pDateFrom;

    INSERT INTO db.token (header, type, token, validFromDate, validtodate)
    VALUES (pHeader, pType, pToken, pDateFrom, pDateTo)
    RETURNING id INTO nId;
  END IF;

  RETURN nId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- NewTokenCode ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Creates a new authorization code token with a header and random 48-byte secret.
 * @param {bigint} pOAuth2 - OAuth 2.0 session identifier
 * @param {varchar} pSession - Client session code
 * @param {text} pSalt - Authentication salt
 * @param {text} pAgent - User-Agent string
 * @param {inet} pHost - Client IP address
 * @param {timestamptz} pCreated - Token creation timestamp
 * @return {bigint} Token header identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION NewTokenCode (
  pOAuth2       bigint,
  pSession      varchar,
  pSalt         text,
  pAgent        text,
  pHost         inet,
  pCreated      timestamptz
) RETURNS       bigint
AS $$
DECLARE
  nHeader       bigint;
BEGIN
  nHeader := CreateTokenHeader(pOAuth2, pSession, pSalt, pAgent, pHost);
  RETURN AddToken(nHeader, 'C', GenSecretKey(48), pCreated);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- NewToken --------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Issues a full OAuth 2.0 token set (access, optional refresh, optional id_token)
 *        for the given token header and audience.
 * @param {integer} pAudience - OAuth 2.0 audience identifier
 * @param {bigint} pHeader - Token header identifier
 * @param {timestamptz} pDateFrom - Token validity start (defaults to now)
 * @param {timestamptz} pDateTo - Token validity end (defaults to now + 1 hour)
 * @return {jsonb} JSON object with session, secret, access_token, token_type, expires_in, scope,
 *                 and optionally refresh_token, id_token, state
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION NewToken (
  pAudience     integer,
  pHeader       bigint,
  pDateFrom     timestamptz DEFAULT Now(),
  pDateTo       timestamptz DEFAULT Now() + INTERVAL '1 hour'
) RETURNS       jsonb
AS $$
DECLARE
  nOauth2       bigint;

  access_token  text;
  refresh_token text;
  id_token      text;

  expires_in    double precision;

  arScopes      text[];

  vSession      text;

  vAccessType   text;
  vState        text;

  Token         jsonb;
BEGIN
  -- Every rotation takes the header lock first, whichever token it came from
  -- (refresh, or token exchange of an access/id token): two rotations of one
  -- header at once close each other's refresh token.
  SELECT oauth2, session INTO nOauth2, vSession
    FROM db.token_header WHERE id = pHeader
     FOR UPDATE;

  SELECT access_type, scopes, state INTO vAccessType, arScopes, vState
    FROM db.oauth2 WHERE id = nOauth2;

  IF NOT FOUND THEN
    RETURN json_build_object('error', json_build_object('code', 400, 'error', 'invalid_request', 'message', 'The OAuth 2.0 params was not FOUND.'));
  END IF;

  expires_in := trunc(extract(EPOCH FROM pDateTo)) - trunc(extract(EPOCH FROM pDateFrom));

  access_token := CreateAccessToken(pAudience, vSession, pDateFrom, pDateTo);
  PERFORM AddToken(pHeader, 'A', access_token, pDateFrom, pDateTo);

  Token := jsonb_build_object('session', vSession, 'secret', session_secret(vSession), 'access_token', access_token, 'token_type', 'Bearer', 'expires_in', expires_in, 'scope', array_to_string(arScopes, ' '));

  IF vState IS NOT NULL THEN
    Token := Token || jsonb_build_object('state', vState);
  END IF;

  IF vAccessType = 'offline' THEN
    refresh_token := GenSecretKey(54);
    PERFORM AddToken(pHeader, 'R', refresh_token, pDateFrom, MAXDATE());
    Token := Token || jsonb_build_object('refresh_token', refresh_token);
  END IF;

  IF arScopes && ARRAY['openid', 'profile'] THEN
    id_token := CreateIdToken(pAudience, vSession, arScopes, pDateFrom, pDateTo);
    PERFORM AddToken(pHeader, 'I', id_token, pDateFrom, pDateTo);
    Token := Token || jsonb_build_object('id_token', id_token);
  END IF;

  UPDATE db.token_header SET updated = Now() WHERE id = pHeader;

  RETURN Token;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CurrentToken ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Returns the token set currently live under a header, without issuing a new one.
 *        Used by ExchangeToken for a refresh token presented again within the reuse window.
 * @param {bigint} pHeader - Token header identifier
 * @return {jsonb} Same shape as NewToken, expires_in counted from now; NULL when the header
 *                 holds no live access and refresh pair
 * @see NewToken, ExchangeToken
 * @since 1.2.28
 */
CREATE OR REPLACE FUNCTION CurrentToken (
  pHeader       bigint
) RETURNS       jsonb
AS $$
DECLARE
  access_token  text;
  refresh_token text;
  id_token      text;

  dtAccessTo    timestamptz;

  arScopes      text[];

  vSession      text;
  vState        text;

  Token         jsonb;
BEGIN
  SELECT h.session, o.scopes, o.state INTO vSession, arScopes, vState
    FROM db.token_header h INNER JOIN db.oauth2 o ON o.id = h.oauth2
   WHERE h.id = pHeader;

  IF NOT FOUND THEN
    RETURN null;
  END IF;

  -- Wall clock and newest first: the caller may have waited for the rotation, whose
  -- Now() is ahead of the caller's, so the range it closed still looks open by Now().
  SELECT t.token, t.validToDate INTO access_token, dtAccessTo
    FROM db.token t
   WHERE t.header = pHeader AND t.type = 'A' AND t.validToDate > clock_timestamp()
   ORDER BY t.validFromDate DESC
   LIMIT 1;

  SELECT t.token INTO refresh_token
    FROM db.token t
   WHERE t.header = pHeader AND t.type = 'R' AND t.used IS NULL AND t.validToDate > clock_timestamp()
   ORDER BY t.validFromDate DESC
   LIMIT 1;

  IF access_token IS NULL OR refresh_token IS NULL THEN
    RETURN null;
  END IF;

  Token := jsonb_build_object('session', vSession, 'secret', session_secret(vSession), 'access_token', access_token, 'token_type', 'Bearer', 'expires_in', trunc(extract(EPOCH FROM dtAccessTo)) - trunc(extract(EPOCH FROM clock_timestamp())), 'scope', array_to_string(arScopes, ' '));

  IF vState IS NOT NULL THEN
    Token := Token || jsonb_build_object('state', vState);
  END IF;

  Token := Token || jsonb_build_object('refresh_token', refresh_token);

  IF arScopes && ARRAY['openid', 'profile'] THEN
    SELECT t.token INTO id_token
      FROM db.token t
     WHERE t.header = pHeader AND t.type = 'I' AND t.validToDate > clock_timestamp()
     ORDER BY t.validFromDate DESC
     LIMIT 1;

    IF id_token IS NOT NULL THEN
      Token := Token || jsonb_build_object('id_token', id_token);
    END IF;
  END IF;

  RETURN Token;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- RefreshTokenReuseWindow -----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief How long a rotated refresh token still counts as live: the refresh
 *        grant returns the pair its rotation issued, and revocation
 *        (daemon.session_revoke) finds it. One value for both, so a token the
 *        grant accepts is never one revocation reports as gone.
 * @return {interval}
 * @since 1.2.32
 */
CREATE OR REPLACE FUNCTION RefreshTokenReuseWindow()
RETURNS         interval
AS $$
  SELECT interval '30 sec';
$$ LANGUAGE sql IMMUTABLE;

--------------------------------------------------------------------------------
-- ExchangeToken ---------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Exchanges an authorization code or refresh token for a new token set.
 *        Marks single-use tokens (code, refresh) as used. A code presented
 *        again, or a refresh token presented again after the reuse window,
 *        revokes the session and tokens of its grant (event 4001).
 * @param {integer} pAudience - OAuth 2.0 audience identifier
 * @param {text} pToken - Token string to exchange
 * @param {interval} pInterval - Validity duration for new tokens (defaults to '1 hour')
 * @param {char} pType - Token type to exchange: 'A', 'C', 'R', or 'I' (defaults to 'A')
 *        Every type but the code must belong to pAudience.
 * @return {json} New token set or error JSON object
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION ExchangeToken (
  pAudience     integer,
  pToken        text,
  pInterval     interval DEFAULT '1 hour',
  pType         char DEFAULT 'A'
) RETURNS       json
AS $$
DECLARE
  nHeader       bigint;
  nToken        bigint;
  nClaimed      bigint;
  nAudience     integer;

  dtUsed        timestamptz;
  dtValidTo     timestamptz;

  jToken        jsonb;
  jMalformed    json;

  vType         text;
  vHash         text;

  -- How long a rotated refresh token still returns the pair its rotation issued.
  cReuseWindow  constant interval := RefreshTokenReuseWindow();
BEGIN
  vHash := GetTokenHash(pToken, GetSecretKey());

  CASE pType
  WHEN 'C' THEN
    vType := 'authorization code.';
  WHEN 'A' THEN
    vType := 'access token.';
  WHEN 'R' THEN
    vType := 'refresh token.';
  WHEN 'I' THEN
    vType := 'id token.';
  END CASE;

  jMalformed := json_build_object('error', json_build_object('code', 400, 'error', 'invalid_grant', 'message', format('Malformed %s', vType)));

  -- A spent authorization code is found here on purpose; the claim below decides.
  -- Filtering it out made a sequential replay indistinguishable from a code that
  -- never existed — "Malformed" and nothing else — so the revocation RFC 6749
  -- §4.1.2 asks for never happened on the commonest path. A code leaks through a
  -- redirect, a Referer or a proxy log and is presented later, not in a race.
  --
  -- A rotated refresh token is found too, however long ago it was rotated: its
  -- range is already closed by the rotation, and the branch below decides what
  -- it gets -- the current pair within the reuse window, the revocation of its
  -- grant after it. Rotated rows live as long as their header does.
  SELECT h.id, t.id, a.audience INTO nHeader, nToken, nAudience
    FROM db.token t INNER JOIN db.token_header h ON h.id = t.header AND t.type = pType
                    INNER JOIN db.oauth2 a ON a.id = h.oauth2
   WHERE t.hash = vHash
     AND t.validFromDate <= Now()
     AND (t.validtoDate > Now() OR (pType = 'R' AND t.used IS NOT NULL));

  IF NOT FOUND THEN
    RETURN jMalformed;
  END IF;

  -- A token belongs to the client it was issued to and to no one else. Without
  -- this a refresh token issued to one client was rotated under another client's
  -- credentials and came back with that client's audience; an access or id token
  -- presented to the token-exchange grant did the same. Checked before the
  -- rotation below, so a refused attempt does not spend the owner's token. An
  -- authorization code is checked by its caller (daemon.token), which also
  -- compares the redirect URI.
  IF pType <> 'C' AND nAudience IS DISTINCT FROM pAudience THEN
    RETURN jMalformed;
  END IF;

  IF pType = 'C' THEN

    -- Claimed in one statement, not read-then-write.
    --
    -- The SELECT above already skips a spent code, but only for a caller that
    -- arrives after the UPDATE has committed. Two exchanges of the same code at
    -- once both passed it under READ COMMITTED: the second UPDATE waited for the
    -- first, then applied, and NewToken ran twice — two independent sets of tokens
    -- from one code. The WHERE clause makes the claim the thing that decides, so
    -- exactly one of them can win.
    UPDATE db.token SET used = Now()
     WHERE id = nToken
       AND used IS NULL
    RETURNING id INTO nClaimed;

    IF nClaimed IS NULL THEN

      -- RFC 6749 §4.1.2: "If an authorization code is used more than once, the
      -- authorization server MUST deny the request and SHOULD revoke (when
      -- possible) all tokens previously issued based on that authorization code."
      --
      -- A second presentation means the code reached someone it should not have —
      -- it travels through a browser redirect, so the address bar, the Referer and
      -- any logging proxy have all seen it. Denying alone would leave whoever won
      -- the race holding working tokens.
      -- Order matters and is not free to choose. db.session.token is NOT NULL and
      -- references db.token, so deleting the tokens first raises
      -- session_token_fkey, the whole exchange rolls back, and the caller gets a
      -- server_error while the winner keeps working tokens — the opposite of a
      -- revocation. Sessions go first; the header then cascades to its tokens
      -- (db.token.header is ON DELETE CASCADE). Same order SessionOut uses.
      DELETE FROM db.session
       WHERE token IN (SELECT id FROM db.token WHERE header = nHeader)
          OR code IN (SELECT session FROM db.token_header WHERE id = nHeader);

      DELETE FROM db.token_header WHERE id = nHeader;

      PERFORM WriteToEventLog('E', 4001, 'auth', 'error',
        format('Authorization code presented more than once; the session and tokens issued from it were revoked (header %s).', nHeader));

      RETURN json_build_object('error', json_build_object('code', 400, 'error', 'invalid_grant', 'message', 'Malformed authorization code.'));
    END IF;

  ELSIF pType = 'R' THEN

    -- Rotation is serialised on the header, and a refresh used moments ago gets
    -- the pair its rotation issued instead of a refusal.
    --
    -- A client that finds its access token expired often refreshes from several
    -- requests at once, all carrying the same refresh token. Without a lock both
    -- passed the SELECT above, both rotated, and the second AddToken closed the
    -- refresh token the first had just handed out; the client kept whichever
    -- response it processed last — in about half the races a closed one — and
    -- was refused on the next expiry. A plain claim, as for a code, would log the
    -- loser out instead. So the loser waits for the winner and receives the
    -- header's current pair; both clients end up holding the same live tokens.
    --
    -- Outside the window a spent refresh token is refused and its grant revoked
    -- (below). The lock is the header's, not the token's, because the rotation
    -- writes new rows; NewToken takes the same lock again. Under READ COMMITTED
    -- the loser re-reads below; a stricter isolation level would fail it with a
    -- serialization error instead.
    PERFORM FROM db.token_header WHERE id = nHeader FOR UPDATE;

    IF NOT FOUND THEN
      RETURN jMalformed;
    END IF;

    -- A fresh statement, so a rotation committed while we waited is visible.
    SELECT used, validToDate INTO dtUsed, dtValidTo FROM db.token WHERE id = nToken;

    IF NOT FOUND THEN
      RETURN jMalformed;
    END IF;

    IF dtUsed IS NOT NULL THEN
      -- clock_timestamp(), not Now(): our transaction may have started before the
      -- rotation we waited for, and the window is measured from that rotation.
      IF clock_timestamp() - dtUsed <= cReuseWindow THEN
        jToken := CurrentToken(nHeader);
        IF jToken IS NOT NULL THEN
          RETURN jToken;
        END IF;

        RETURN jMalformed;
      END IF;

      -- RFC 9700 §4.14.2: a refresh token presented again after its rotation
      -- means that two parties hold it, and the server cannot tell which one is
      -- the legitimate client. The whole grant is revoked: whoever rotated
      -- first -- the client or someone else -- loses the session, and both have
      -- to authenticate again. Only the session this grant belongs to is
      -- revoked, with every token header it holds (deleting a session deletes
      -- its headers), never the user's other sessions. A replay within the
      -- window is the concurrent refresh handled above and revokes nothing.
      --
      -- The order is the one of the authorization code replay above: sessions
      -- first, then the header, which cascades to its tokens.
      DELETE FROM db.session
       WHERE token IN (SELECT id FROM db.token WHERE header = nHeader)
          OR code IN (SELECT session FROM db.token_header WHERE id = nHeader);

      DELETE FROM db.token_header WHERE id = nHeader;

      PERFORM WriteToEventLog('E', 4001, 'auth', 'error',
        format('Refresh token presented again after its rotation; the session and tokens issued with it were revoked (header %s).', nHeader));

      RETURN jMalformed;
    END IF;

    -- Closed by a rotation we waited for, which may be later than our Now().
    IF dtValidTo <= clock_timestamp() THEN
      RETURN jMalformed;
    END IF;

    UPDATE db.token SET used = Now() WHERE id = nToken;
  END IF;

  RETURN NewToken(pAudience, nHeader, Now(), Now() + pInterval);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CreateToken -----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Exchanges an authorization code for a full token set.
 * @param {integer} pAudience - OAuth 2.0 audience identifier
 * @param {text} pCode - Authorization code to exchange
 * @param {interval} pInterval - Token validity duration (defaults to '1 hour')
 * @return {jsonb} Token set JSON
 * @see ExchangeToken
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CreateToken (
  pAudience     integer,
  pCode         text,
  pInterval     interval DEFAULT '1 hour'
) RETURNS       jsonb
AS $$
BEGIN
  RETURN ExchangeToken(pAudience, pCode, pInterval, 'C');
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- UpdateToken -----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Exchanges a refresh token for a new token set.
 * @param {integer} pAudience - OAuth 2.0 audience identifier
 * @param {text} pRefresh - Refresh token to exchange
 * @param {interval} pInterval - Token validity duration (defaults to '1 hour')
 * @return {json} New token set JSON
 * @see ExchangeToken
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION UpdateToken (
  pAudience     integer,
  pRefresh      text,
  pInterval     interval DEFAULT '1 hour'
) RETURNS       json
AS $$
BEGIN
  RETURN ExchangeToken(pAudience, pRefresh, pInterval, 'R');
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetToken --------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve a token string by its record identifier.
 * @param {bigint} pId - Token record identifier
 * @return {text} Token string value
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetToken (
  pId       bigint
) RETURNS   text
AS $$
  SELECT token FROM db.token WHERE id = pId;
$$ LANGUAGE sql STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetAccessToken --------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieves a valid access token of the user's own OAuth 2.0 audience,
 *        or creates a new one via SignIn if no matching active token exists.
 *        A user that is not an OAuth 2.0 client gets any active token of its
 *        last session, as before.
 * @param {text} pUserName - Username (login)
 * @param {text} pPassword - Password
 * @return {text} JWT access token, or NULL on failure
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetAccessToken (
  pUserName     text,
  pPassword     text
) RETURNS       text
AS $$
DECLARE
  uUserId       uuid;

  vToken        text;
  vSession      text;

  nAudience     int;
BEGIN
  uUserId := GetUser(pUserName);

  SELECT id INTO nAudience FROM oauth2.audience WHERE code = pUserName;

  SELECT code INTO vSession FROM db.session WHERE userid = uUserId ORDER BY created DESC LIMIT 1;

  -- An OAuth2 client-user accumulates tokens of different audiences on its
  -- sessions (anyone can log it in via another client); the reuse branch must
  -- return a token of the requested audience, not any active one.
  SELECT t.token INTO vToken
    FROM db.token_header h
         INNER JOIN db.oauth2 o ON h.oauth2 = o.id
         INNER JOIN db.token t ON h.id = t.header AND t.type = 'A'
   WHERE h.session = vSession
     AND t.validFromDate <= Now()
     AND t.validtoDate > Now()
     AND (nAudience IS NULL OR o.audience = nAudience)
   ORDER BY t.validtoDate DESC
   LIMIT 1;

  IF vToken IS NULL AND nAudience IS NOT NULL THEN
    vSession := SignIn(CreateOAuth2(nAudience, ScopeToArray(null), 'offline'), pUserName, pPassword);
    SELECT t->>'access_token' INTO vToken FROM CreateToken(nAudience, oauth2_current_code(vSession), INTERVAL '1 day') AS t;
  END IF;

  RETURN vToken;
END
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION SafeSetVar ---------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Safely sets a session-level configuration variable under the 'current.' namespace.
 * @param {text} pName - Variable name (without 'current.' prefix)
 * @param {text} pValue - Value to set
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SafeSetVar (
  pName         text,
  pValue        text
) RETURNS       void
AS $$
BEGIN
  PERFORM set_config('current.' || pName, pValue, false);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION SafeGetVar ---------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Safely retrieves a session-level configuration variable from the 'current.' namespace.
 *        Returns NULL if the variable does not exist or is empty.
 * @param {text} pName - Variable name (without 'current.' prefix)
 * @return {text} Variable value, or NULL
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SafeGetVar (
  pName     text
) RETURNS   text
AS $$
BEGIN
  RETURN NULLIF(current_setting('current.' || pName), '');
EXCEPTION
WHEN syntax_error_or_access_rule_violation THEN
  RETURN null;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION GetSecretKey -------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the secret key from session variables, falling back to a default key.
 * @param {text} pName - Variable name (defaults to 'key')
 * @return {text} Secret key string
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetSecretKey (
  pName         text DEFAULT 'key'
) RETURNS       text
AS $$
DECLARE
  vDefaultKey   text DEFAULT 'MYXIWngoebYUkOPlGYdXuy6n';
  vSecretKey    text DEFAULT SafeGetVar(pName);
BEGIN
  RETURN coalesce(vSecretKey, vDefaultKey);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   IMMUTABLE
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION oauth2_system_client_id --------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the system OAuth 2.0 client identifier (equals the current database name).
 * @return {text} OAuth 2.0 client_id
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION oauth2_system_client_id()
RETURNS         text
AS $$
BEGIN
  RETURN current_database();
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION SetOAuth2ClientId --------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Stores the OAuth 2.0 client_id in the session variable.
 * @param {text} pClientId - OAuth 2.0 client_id
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SetOAuth2ClientId (
  pClientId     text
) RETURNS       void
AS $$
BEGIN
  PERFORM SafeSetVar('client_id', pClientId);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION GetOAuth2ClientId --------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the OAuth 2.0 client_id stored in the session variable.
 * @return {text} OAuth 2.0 client_id
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetOAuth2ClientId()
RETURNS         text
AS $$
BEGIN
  RETURN SafeGetVar('client_id');
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION oauth2_current_client_id -------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the current OAuth 2.0 client identifier from the session.
 * @return {text} OAuth 2.0 client_id
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION oauth2_current_client_id()
RETURNS         text
AS $$
BEGIN
  RETURN GetOAuth2ClientId();
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION SetLogMode ---------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Enables or disables logging mode for the current session.
 * @param {boolean} pValue - true to enable, false to disable
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SetLogMode (
  pValue        boolean
) RETURNS       void
AS $$
BEGIN
  PERFORM SafeSetVar('log', pValue::text);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION GetLogMode ---------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the current logging mode (defaults to true).
 * @return {boolean} true if logging is enabled
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetLogMode()
RETURNS         boolean
AS $$
BEGIN
  RETURN coalesce(SafeGetVar('log')::boolean, true);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION SetDebugMode -------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Enables or disables debug mode for the current session.
 * @param {boolean} pValue - true to enable, false to disable
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SetDebugMode (
  pValue        boolean
) RETURNS       void
AS $$
BEGIN
  PERFORM SafeSetVar('debug', pValue::text);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION GetDebugMode -------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the current debug mode (defaults to false).
 * @return {boolean} true if debug mode is enabled
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetDebugMode()
RETURNS         boolean
AS $$
BEGIN
  RETURN coalesce(SafeGetVar('debug')::boolean, false);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION SetAccessMode ------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Enables or disables access mode (AOU) for the current session.
 * @param {boolean} pValue - true to enable, false to disable
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SetAccessMode (
  pValue        boolean
) RETURNS       void
AS $$
BEGIN
  PERFORM SafeSetVar('access', pValue::text);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION GetAccessMode ------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the current access mode (defaults to true).
 * @return {boolean} true if access mode is enabled
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetAccessMode()
RETURNS         boolean
AS $$
BEGIN
  RETURN coalesce(SafeGetVar('access')::boolean, true);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION SetNotificationMode ------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Enables or disables notification mode (NOTIFY) for the current session.
 * @param {boolean} pValue - true to enable, false to disable
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SetNotificationMode (
  pValue        boolean
) RETURNS       void
AS $$
BEGIN
  PERFORM SafeSetVar('notification', pValue::text);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION GetAccessMode ------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the current notification mode (defaults to true).
 * @return {boolean} true if access mode is enabled
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetNotificationMode()
RETURNS         boolean
AS $$
BEGIN
  RETURN coalesce(SafeGetVar('notification')::boolean, true);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION SetCurrentSession --------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Stores the current session code in a session variable.
 * @param {text} pValue - Session code
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SetCurrentSession (
  pValue        text
) RETURNS       void
AS $$
BEGIN
  PERFORM SafeSetVar('session', pValue);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION GetCurrentSession --------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the current session code from the session variable.
 * @return {text} Session code, or NULL
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetCurrentSession()
RETURNS         text
AS $$
BEGIN
  RETURN SafeGetVar('session');
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION SetCurrentUserId ---------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Stores the current user identifier in a session variable.
 * @param {uuid} pValue - User identifier
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SetCurrentUserId (
  pValue        uuid
) RETURNS       void
AS $$
BEGIN
  PERFORM SafeSetVar('user', pValue::text);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION GetCurrentUserId ---------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the current user identifier from the session variable.
 * @return {uuid} User identifier, or NULL
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetCurrentUserId()
RETURNS         uuid
AS $$
BEGIN
  RETURN SafeGetVar('user')::uuid;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION current_session ----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the current session code, validated against the session table.
 * @return {text} Session code, or NULL if no valid session exists
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION current_session()
RETURNS         text
AS $$
DECLARE
  vCode         text;
  vSession      text;
BEGIN
  vCode := GetCurrentSession();
  IF vCode IS NOT NULL THEN
    SELECT code INTO vSession FROM db.session WHERE code = vCode;
    IF FOUND THEN
      RETURN vSession;
    END IF;
  END IF;
  RETURN null;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   STABLE
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION session_secret -----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the secret key for a session.
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {text} Session secret key
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION session_secret (
  pSession      varchar DEFAULT current_session()
)
RETURNS         text
AS $$
DECLARE
  vSecret       text;
BEGIN
  IF pSession IS NOT NULL THEN
    SELECT secret INTO vSecret FROM db.session WHERE code = pSession;
  END IF;
  RETURN vSecret;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION current_scope ------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Resolve the scope identifier for the current session's area.
 *        Falls back to the default scope if no session is active.
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {uuid} Scope identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION current_scope (
  pSession      varchar DEFAULT current_session()
)
RETURNS         uuid
AS $$
DECLARE
  uArea         uuid;
  uScope        uuid;
BEGIN
  SELECT area INTO uArea FROM db.session WHERE code = pSession;

  IF FOUND THEN
    SELECT scope INTO uScope FROM db.area WHERE id = uArea;
  ELSE
    uScope := '00000000-0000-4006-a000-000000000000';
  END IF;

  RETURN uScope;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   STABLE
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION current_scope_code -------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Resolve the scope code for the current session.
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {text} Scope code
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION current_scope_code (
  pSession      varchar DEFAULT current_session()
)
RETURNS         text
AS $$
  SELECT code FROM db.scope WHERE id = current_scope(pSession);
$$ LANGUAGE sql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION GetOAuth2Scopes ----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Resolves OAuth 2.0 scope codes to scope UUIDs, including aliases.
 * @param {bigint} pOAuth2 - OAuth 2.0 session identifier
 * @return {SETOF uuid} Set of scope identifiers
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetOAuth2Scopes (
  pOAuth2       bigint
)
RETURNS         SETOF uuid
AS $$
DECLARE
  i             integer;
  uScope        uuid;
  arScopes      text[];
BEGIN
  SELECT scopes INTO arScopes FROM db.oauth2 WHERE id = pOAuth2;

  IF arScopes IS NOT NULL THEN
    FOR i IN 1..array_length(arScopes, 1)
    LOOP
      SELECT id INTO uScope FROM db.scope WHERE code = arScopes[i];
      IF FOUND THEN
        RETURN NEXT uScope;
      ELSE
        SELECT scope INTO uScope FROM db.scope_alias WHERE code = arScopes[i];
        IF FOUND THEN
          RETURN NEXT uScope;
        END IF;
      END IF;
    END LOOP;
  END IF;

  RETURN;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION current_scopes -----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Fetch all scope identifiers for the current session's OAuth 2.0 parameters.
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {SETOF uuid} Set of scope identifiers
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION current_scopes (
  pSession      varchar DEFAULT current_session()
)
RETURNS         SETOF uuid
AS $$
DECLARE
  nOAuth2       bigint;
BEGIN
  SELECT oauth2 INTO nOAuth2 FROM db.session WHERE code = pSession;
  RETURN QUERY SELECT * FROM GetOAuth2Scopes(nOAuth2);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   STABLE
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION session_area -------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the area identifier for the given session.
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {text} Area identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION session_area (
  pSession      varchar DEFAULT current_session()
)
RETURNS         text
AS $$
DECLARE
  vArea         text;
BEGIN
  IF pSession IS NOT NULL THEN
    SELECT area INTO vArea FROM db.session WHERE code = pSession;
  END IF;
  RETURN vArea;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION session_agent ------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the User-Agent string for the given session.
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {text} User-Agent string
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION session_agent (
  pSession      varchar DEFAULT current_session()
)
RETURNS         text
AS $$
DECLARE
  vAgent        text;
BEGIN
  IF pSession IS NOT NULL THEN
    SELECT agent INTO vAgent FROM db.session WHERE code = pSession;
  END IF;
  RETURN vAgent;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION session_host -------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the client IP address for the given session.
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {text} IP address as text
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION session_host (
  pSession      varchar DEFAULT current_session()
)
RETURNS         text
AS $$
DECLARE
  iHost         inet;
BEGIN
  IF pSession IS NOT NULL THEN
    SELECT host INTO iHost FROM db.session WHERE code = pSession;
  END IF;
  RETURN host(iHost);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION session_userid -----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the original (substitute-aware) user identifier for the session.
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {uuid} User identifier (suid field)
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION session_userid (
  pSession      varchar DEFAULT current_session()
)
RETURNS         uuid
AS $$
DECLARE
  uUserId       uuid;
BEGIN
  IF pSession IS NOT NULL THEN
    SELECT suid INTO uUserId FROM db.session WHERE code = pSession;
  END IF;
  RETURN uUserId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   STABLE
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION current_userid -----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Resolve the current user identifier from session if not cached.
 * @return {uuid} Current user identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION current_userid()
RETURNS         uuid
AS $$
DECLARE
  uUserId       uuid;
  vSession      text;
BEGIN
  uUserId := GetCurrentUserId();
  IF uUserId IS NULL THEN
    vSession := current_session();
    IF vSession IS NOT NULL THEN
      SELECT userid INTO uUserId FROM db.session WHERE code = vSession;
      PERFORM SetCurrentUserId(uUserId);
    END IF;
  END IF;
  RETURN uUserId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   STABLE
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION session_username ---------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the username for the given session's user.
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {text} Username
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION session_username (
  pSession      varchar DEFAULT current_session()
)
RETURNS         text
AS $$
  SELECT username FROM db.user WHERE id = session_userid(pSession) AND type = 'U';
$$ LANGUAGE sql STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION current_username ---------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the username of the currently authenticated user.
 * @return {text} Username
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION current_username ()
RETURNS         text
AS $$
  SELECT username FROM db.user WHERE id = current_userid();
$$ LANGUAGE sql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION oauth2_current_code ------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the current valid OAuth 2.0 authorization code for the session.
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {text} Authorization code token, or NULL if expired/absent
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION oauth2_current_code (
  pSession      varchar DEFAULT current_session()
)
RETURNS         text
AS $$
DECLARE
  vCode         text;
BEGIN
  SELECT t.token INTO vCode
    FROM db.token_header h INNER JOIN db.token t ON h.id = t.header AND t.type = 'C'
   WHERE h.session = pSession
     AND t.validFromDate <= Now()
     AND t.validToDate > Now();

  RETURN vCode;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION SetCurrentArea -----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Updates the area for the current session.
 * @param {uuid} pArea - Area identifier
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SetCurrentArea (
  pArea         uuid
) RETURNS       void
AS $$
BEGIN
  PERFORM SafeSetVar('area', pArea::text);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION GetCurrentArea -----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the area identifier for the current session.
 * @return {uuid} Area identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetCurrentArea()
RETURNS         uuid
AS $$
BEGIN
  RETURN SafeGetVar('area');
END
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   STABLE
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION SetSessionArea -----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Updates the area for the given session.
 * @param {uuid} pArea - Area identifier
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SetSessionArea (
  pArea         uuid,
  pSession      varchar DEFAULT current_session()
) RETURNS       void
AS $$
BEGIN
  UPDATE db.session SET area = pArea WHERE code = pSession;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION GetSessionArea -----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the area identifier for the given session.
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {uuid} Area identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetSessionArea (
  pSession      varchar DEFAULT current_session()
)
RETURNS         uuid
AS $$
  SELECT area FROM db.session WHERE code = pSession;
$$ LANGUAGE sql STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION current_area_type --------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Resolve the area type for the current session's area.
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {uuid} Area type identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION current_area_type (
  pSession      varchar DEFAULT current_session()
)
RETURNS         uuid
AS $$
  SELECT type FROM db.area WHERE id = GetSessionArea(pSession);
$$ LANGUAGE sql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION current_area -------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Resolve the current area, falling back to the default guest area.
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {uuid} Area identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION current_area (
  pSession      varchar DEFAULT current_session()
)
RETURNS         uuid
AS $$
BEGIN
  RETURN coalesce(GetCurrentArea(), GetSessionArea(pSession), '00000000-0000-4003-a000-000000000002');
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   STABLE
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION SetSessionInterface ------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Updates the interface for the given session.
 * @param {uuid} pInterface - Interface identifier
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SetSessionInterface (
  pInterface    uuid,
  pSession      varchar DEFAULT current_session()
) RETURNS       void
AS $$
BEGIN
  UPDATE db.session SET interface = pInterface WHERE code = pSession;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION GetSessionInterface ------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the interface identifier for the given session.
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {uuid} Interface identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetSessionInterface (
  pSession      varchar DEFAULT current_session()
)
RETURNS         uuid
AS $$
DECLARE
  uInterface    uuid;
BEGIN
  IF pSession IS NOT NULL THEN
    SELECT interface INTO uInterface FROM db.session WHERE code = pSession;
  END IF;
  RETURN uInterface;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION current_interface --------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Resolve the current interface, falling back to the default guest interface.
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {uuid} Interface identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION current_interface (
  pSession      varchar DEFAULT current_session()
)
RETURNS         uuid
AS $$
BEGIN
  RETURN coalesce(GetSessionInterface(pSession), '00000000-0000-4004-a000-000000000003');
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   STABLE
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION SetOperDate --------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Sets the operational date for the given session.
 * @param {timestamptz} pOperDate - Operational (business) date
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SetOperDate (
  pOperDate     timestamptz
) RETURNS       void
AS $$
BEGIN
  PERFORM SafeSetVar('oper_date', DateToStr(pOperDate));
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION GetOperDate --------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the operational date for the given session.
 * @return {timestamptz} Operational date, or NULL if not set
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetOperDate()
RETURNS     timestamptz
AS $$
BEGIN
  RETURN StrToTimeStampTZ(SafeGetVar('oper_date'));
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   STABLE
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION SetSessionOperDate -------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Sets the operational date for the given session.
 * @param {timestamptz} pOperDate - Operational (business) date
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SetSessionOperDate (
  pOperDate     timestamptz,
  pSession      varchar DEFAULT current_session()
) RETURNS       void
AS $$
BEGIN
  UPDATE db.session SET oper_date = pOperDate WHERE code = pSession;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION GetSessionOperDate -------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the operational date for the given session.
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {timestamptz} Operational date, or NULL if not set
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetSessionOperDate (
  pSession      varchar DEFAULT current_session()
)
RETURNS         timestamptz
AS $$
DECLARE
  dtOperDate    timestamptz;
BEGIN
  IF pSession IS NOT NULL THEN
    SELECT oper_date INTO dtOperDate FROM db.session WHERE code = pSession;
  END IF;
  RETURN dtOperDate;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION oper_date ----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Resolve the operational date, falling back to now() if not set.
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {timestamptz} Operational date
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION oper_date (
  pSession  varchar DEFAULT current_session()
) RETURNS   timestamptz
AS $$
BEGIN
  RETURN coalesce(GetOperDate(), GetSessionOperDate(pSession), Now());
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   STABLE
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION SetSessionLocale ---------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Sets the locale of a session by identifier. The user's default (db.profile) is not changed;
 *        SetLocale or SetDefaultLocale change it.
 * @param {uuid} pLocale - Locale identifier
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SetSessionLocale (
  pLocale       uuid,
  pSession      varchar DEFAULT current_session()
) RETURNS       void
AS $$
BEGIN
  UPDATE db.session SET locale = pLocale WHERE code = pSession;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION SetSessionLocale ---------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Set the session locale by language code (e.g. 'en', 'ru').
 * @param {text} pCode - Locale code (defaults to 'ru')
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SetSessionLocale (
  pCode         text DEFAULT 'ru',
  pSession      varchar DEFAULT current_session()
) RETURNS       void
AS $$
DECLARE
  uLocale       uuid;
BEGIN
  SELECT id INTO uLocale FROM db.locale WHERE code = pCode;
  IF FOUND THEN
    PERFORM SetSessionLocale(uLocale, pSession);
  END IF;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION GetSessionLocale ---------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the locale identifier for the given session.
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {uuid} Locale identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetSessionLocale (
  pSession      varchar DEFAULT current_session()
) RETURNS       uuid
AS $$
  SELECT locale FROM db.session WHERE code = pSession;
$$ LANGUAGE sql STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION locale_code --------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Resolve the locale code for the current session, falling back to system config then 'ru'.
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {text} Locale code (e.g. 'en', 'ru')
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION locale_code (
  pSession      varchar DEFAULT current_session()
) RETURNS       text
AS $$
DECLARE
  vCode         text;
BEGIN
  SELECT code INTO vCode FROM db.locale WHERE id = GetSessionLocale(pSession);

  IF vCode IS NULL THEN
    vCode := RegGetValueString('CURRENT_CONFIG', 'CONFIG\System', 'LocaleCode');
  END IF;

  RETURN coalesce(vCode, 'ru');
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   STABLE
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION current_locale -----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Resolve the current locale identifier, falling back to the default Russian locale.
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {uuid} Locale identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION current_locale (
  pSession      varchar DEFAULT current_session()
)
RETURNS         uuid
AS $$
BEGIN
  RETURN coalesce(GetSessionLocale(pSession), '00000000-0000-4001-a000-000000000002');
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   STABLE
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- SetDefaultLocale ------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Persists the locale as the user's default in the current scope profile.
 * @param {uuid} pLocale - Locale identifier (defaults to current locale)
 * @param {uuid} pUserId - User identifier (defaults to current user)
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SetDefaultLocale (
  pLocale       uuid DEFAULT current_locale(),
  pUserId       uuid DEFAULT current_userid()
) RETURNS       void
AS $$
BEGIN
  UPDATE db.profile SET locale = pLocale WHERE userid = pUserId AND scope = current_scope();
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetDefaultLocale ------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the user's default locale from the current scope profile; without one, the locale
 *        of the project, then the locale of the current session.
 * @param {uuid} pUserId - User identifier (defaults to current user)
 * @return {uuid} Locale identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetDefaultLocale (
  pUserId       uuid DEFAULT current_userid()
) RETURNS       uuid
AS $$
DECLARE
  uLocale       uuid;
BEGIN
  SELECT locale INTO uLocale FROM db.profile WHERE userid = pUserId AND scope = current_scope();

  IF uLocale IS NULL THEN
    uLocale := coalesce(GetProjectLocale(), current_locale());
  END IF;

  RETURN uLocale;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- SetLocale -------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Sets the locale for both the session and the user's profile in the current scope.
 * @param {uuid} pLocale - Locale identifier
 * @param {uuid} pUserId - User identifier (defaults to current user)
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SetLocale (
  pLocale       uuid,
  pUserId       uuid DEFAULT current_userid(),
  pSession      varchar DEFAULT current_session()
) RETURNS       void
AS $$
BEGIN
  UPDATE db.session SET locale = pLocale WHERE code = pSession;
  UPDATE db.profile SET locale = pLocale WHERE userid = pUserId AND scope = current_scope();
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION current_application ------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Resolve the application identifier for the current session's OAuth 2.0 audience.
 * @param {text} pSession - Session code (defaults to current session)
 * @return {integer} Application identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION current_application (
  pSession      text DEFAULT current_session()
) RETURNS       integer
AS $$
DECLARE
  nOAuth2       bigint;
  nAudience     integer;
  nApplication  integer;
BEGIN
  SELECT oauth2 INTO nOAuth2 FROM db.session WHERE code = pSession;
  SELECT audience INTO nAudience FROM db.oauth2 WHERE id = nOAuth2;
  SELECT application INTO nApplication FROM oauth2.audience WHERE id = nAudience;

  RETURN nApplication;
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION current_application_code -------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Resolve the application code for the current session.
 * @param {integer} pApplication - Application identifier (defaults to current application)
 * @return {text} Application code
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION current_application_code (
  pApplication  integer DEFAULT current_application()
) RETURNS       text
AS $$
BEGIN
  RETURN GetApplicationCode(pApplication);
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION current_provider ---------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Resolve the provider identifier for the current session's OAuth 2.0 audience.
 *
 * Who authenticated this session, as opposed to which application it belongs
 * to. The two are not interchangeable: a portal's own sign-in form and a sign-in
 * through an external identity provider on that same portal are the same
 * application by construction -- the external audience has to be registered
 * under it, or daemon.login could not find the portal's own audience to issue
 * the session with. The provider is what tells them apart.
 *
 * Which matters wherever an implicit decision is taken about a caller who has
 * just arrived: an external provider vouches for an identity, not for a right
 * to create anything.
 *
 * @param {text} pSession - Session code (defaults to current session)
 * @return {integer} Provider identifier
 * @since 1.2.16
 */
CREATE OR REPLACE FUNCTION current_provider (
  pSession      text DEFAULT current_session()
) RETURNS       integer
AS $$
DECLARE
  nOAuth2       bigint;
  nAudience     integer;
  nProvider     integer;
BEGIN
  SELECT oauth2 INTO nOAuth2 FROM db.session WHERE code = pSession;
  SELECT audience INTO nAudience FROM db.oauth2 WHERE id = nOAuth2;
  SELECT provider INTO nProvider FROM oauth2.audience WHERE id = nAudience;

  RETURN nProvider;
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION current_provider_code ----------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Resolve the provider code for the current session.
 * @param {integer} pProvider - Provider identifier (defaults to current provider)
 * @return {text} Provider code
 * @since 1.2.16
 */
CREATE OR REPLACE FUNCTION current_provider_code (
  pProvider     integer DEFAULT current_provider()
) RETURNS       text
AS $$
BEGIN
  RETURN GetProviderCode(pProvider);
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION current_provider_type ----------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Resolve the provider type for the current session: 'I' internal, 'E' external.
 *
 * The question worth asking in most cases is not which provider, but whether it
 * is one of ours at all.
 *
 * @param {integer} pProvider - Provider identifier (defaults to current provider)
 * @return {char} Provider type
 * @since 1.2.16
 */
CREATE OR REPLACE FUNCTION current_provider_type (
  pProvider     integer DEFAULT current_provider()
) RETURNS       char
AS $$
BEGIN
  RETURN GetProviderType(pProvider);
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION acl ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Computes the aggregated ACL bitmask for a user, including inherited group permissions.
 *        Returns deny, allow, and effective mask (allow AND NOT deny).
 * @param {uuid} pUserId - User identifier
 * @param {bit varying} deny - (OUT) Aggregated deny bits
 * @param {bit varying} allow - (OUT) Aggregated allow bits
 * @param {bit varying} mask - (OUT) Effective permission mask
 * @return {SETOF record} Single row with (deny, allow, mask)
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION acl (
  pUserId       uuid,
  OUT deny      bit varying,
  OUT allow     bit varying,
  OUT mask      bit varying
) RETURNS       SETOF record
AS $$
  WITH mg AS (
      SELECT pUserId AS userid UNION SELECT userid FROM db.member_group WHERE member = pUserId
  )
  SELECT bit_or(a.deny), bit_or(a.allow), bit_or(a.allow) & ~bit_or(a.deny)
    FROM db.acl a INNER JOIN mg ON a.userid = mg.userid;
$$ LANGUAGE SQL STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetAccessControlListMask ----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the effective ACL bitmask for the given user.
 * @param {uuid} pUserId - User identifier (defaults to current user)
 * @return {bit varying} Effective permission mask
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetAccessControlListMask (
  pUserId       uuid DEFAULT current_userid()
) RETURNS       bit varying
AS $$
  SELECT mask FROM acl(pUserId)
$$ LANGUAGE SQL STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CheckAccessControlList ------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Checks whether the user has the required ACL permission bits set.
 * @param {bit} pMask - Required permission bits
 * @param {uuid} pUserId - User identifier (defaults to current user)
 * @return {boolean} true if all required bits are present in the effective mask
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CheckAccessControlList (
  pMask         bit,
  pUserId       uuid DEFAULT current_userid()
) RETURNS       boolean
AS $$
BEGIN
  RETURN coalesce(GetAccessControlListMask(pUserId) & pMask = pMask, false);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- chmod -----------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Sets the ACL bitmask for a user or group.
 *        Requires administrator role unless called by the kernel.
 *        Passing an all-zero mask deletes the ACL entry.
 * @param {bit varying} pMask - Access mask (d:{reasLlEIDUCpducoi}a:{reasLlEIDUCpducoi})
 *   where d = deny bits, a = allow bits:
 *   16: r - delete area
 *   15: e - update area
 *   14: a - create area
 *   13: s - substitute user
 *   12: L - unlock user
 *   11: l - lock user
 *   10: E - exclude user from group
 *   09: I - include user to group
 *   08: D - delete group
 *   07: U - update group
 *   06: C - create group
 *   05: p - set user password
 *   04: d - delete user
 *   03: u - update user
 *   02: c - create user
 *   01: o - logout
 *   00: i - login
 * @param {uuid} pUserId - User or group identifier (defaults to current user)
 * @return {void}
 * @throws ACCESS_DENIED if caller lacks administrator role
 * @since 1.1.0
 */
CREATE OR REPLACE FUNCTION chmod (
  pMask         bit varying,
  pUserId       uuid DEFAULT current_userid()
) RETURNS       void
AS $$
DECLARE
  nSize         integer;
  bDeny         bit varying;
  bAllow        bit varying;
BEGIN
  IF session_user <> 'kernel' THEN
    IF NOT IsUserRole(GetGroup('administrator')) THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  nSize := bit_length(pMask) / 2;

  pMask := NULLIF(pMask, dec_to_bin(0, nSize * 2)::varbit);

  IF pMask IS NOT NULL THEN
    bDeny := coalesce(SubString(pMask FROM 1 FOR nSize), dec_to_bin(0, nSize)::varbit);
    bAllow := coalesce(SubString(pMask FROM nSize + 1 FOR nSize), dec_to_bin(0, nSize)::varbit);

    INSERT INTO db.acl SELECT pUserId, bDeny, bAllow
      ON CONFLICT (userid) DO UPDATE SET deny = bDeny, allow = bAllow;
  ELSE
    DELETE FROM db.acl WHERE userid = pUserId;
  END IF;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- IsPhoneVerified -------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Tell whether the user's phone number is verified in the current scope.
 * @param {uuid} pUserId - User identifier
 * @return {bool} - TRUE only when the user has a phone number and the profile of the current scope marks it verified;
 *                  a user without a profile in that scope is not verified
 * @since 1.2.43
 */
CREATE OR REPLACE FUNCTION IsPhoneVerified (
  pUserId         uuid
) RETURNS         bool
AS $$
  SELECT coalesce((
    SELECT p.phone_verified
      FROM db.user u INNER JOIN db.profile p ON p.userid = u.id AND p.scope = current_scope()
     WHERE u.id = pUserId
       AND u.phone IS NOT NULL
  ), false);
$$ LANGUAGE sql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION IsOAuth2ClientUser -------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Tells the account of an OAuth 2.0 client from every other account.
 *
 * A client signs in with the client_credentials grant as the user whose username
 * is its client_id (oauth2.audience.code) and whose password is its secret. Such an
 * account belongs to the client registry, not to a person: a change of its username
 * or password makes the client unable to sign in, a change of its other data is
 * seen by every session of that client.
 *
 * The username is compared without regard to case, as Login compares it.
 *
 * @param {uuid} pUserId - User identifier
 * @return {boolean} - true for the account of an OAuth 2.0 client; false (never NULL) otherwise
 * @see UpdateUser, UpdateProfile
 * @since 1.2.45
 */
CREATE OR REPLACE FUNCTION IsOAuth2ClientUser (
  pUserId       uuid
) RETURNS       boolean
AS $$
  SELECT EXISTS (SELECT 1
                   FROM db.user u
                        INNER JOIN oauth2.audience a ON lower(a.code) = lower(u.username)
                  WHERE u.id = pUserId
                    AND u.type = 'U');
$$ LANGUAGE sql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION IsPublicClientSession ----------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Tells a session of a public application from every other one.
 *
 * True for a session issued to a public application (oauth2.application type W, web,
 * or N, native), and for a session of any audience whose owner (suid) is the user of
 * such a client.
 *
 * It keys on the owner (suid) and on the audience (oauth2) of the session. SubstituteUser
 * changes neither, so a public session stays public after it has stepped to another user,
 * apibot included.
 *
 * What a public client may do is limited by this function in two places that must
 * agree: SubstituteUser (the targets) and the gates of api.send_message / send_mail /
 * send_sms / send_push / send_push_data (the sending).
 *
 * It answers false when nothing says the session is public: a NULL or an unknown session
 * code included. Use it as a condition to deny, never as a condition to allow.
 *
 * @param {varchar} pSession - Session code (defaults to the current session)
 * @return {boolean} - true for a session of a public application; false (never NULL) otherwise
 * @see SubstituteUser
 * @since 1.2.39
 */
CREATE OR REPLACE FUNCTION IsPublicClientSession (
  pSession      varchar DEFAULT current_session()
) RETURNS       boolean
AS $$
BEGIN
  RETURN EXISTS (SELECT 1
                   FROM db.session s
                        INNER JOIN db.oauth2 o ON o.id = s.oauth2
                        INNER JOIN oauth2.audience a ON a.id = o.audience
                        INNER JOIN oauth2.application p ON p.id = a.application
                  WHERE s.code = pSession
                    AND p.type IN ('W', 'N'))
      OR EXISTS (SELECT 1
                   FROM db.user u
                        INNER JOIN oauth2.audience b ON b.code = u.username
                        INNER JOIN oauth2.application q ON q.id = b.application
                  WHERE u.id = session_userid(pSession)
                    AND u.type = 'U'
                    AND q.type IN ('W', 'N'));
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION SubstituteUser -----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Substitutes the active user in the current session with another user.
 *        Requires the 'substitute user' ACL bit and the current user's password.
 *
 * A session of a public application (IsPublicClientSession: issued to a web or
 * native client, or owned by the user of one) may go only
 * to the user apibot or back to its own owner (suid); the ACL bit and the password
 * are checked as for any session. These are the two targets the guest routes use:
 * the helper user and the way back.
 *
 * The check keys on session_user like the ACL check before it: the kernel is exempt.
 *
 * @param {uuid} pUserId - Target user identifier to switch to
 * @param {text} pPassword - Current user's password for verification
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {void}
 * @throws ACCESS_DENIED if caller lacks substitute permission, or a public-application session names another target
 * @throws ERR-40300 if password verification fails, and for nothing else:
 *         the route /su counts this error as a wrong password (api.su)
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SubstituteUser (
  pUserId       uuid,
  pPassword     text,
  pSession      varchar DEFAULT current_session()
) RETURNS       void
AS $$
BEGIN
  IF session_user <> 'kernel' THEN
    IF NOT CheckAccessControlList(B'00010000000000000', session_userid(pSession)) THEN
      PERFORM AccessDenied();
    END IF;

    IF IsPublicClientSession(pSession) THEN
      IF pUserId IS DISTINCT FROM session_userid(pSession)
         AND NOT EXISTS (SELECT 1 FROM db.user WHERE id = pUserId AND type = 'U' AND lower(username) = 'apibot') THEN
        PERFORM AccessDenied();
      END IF;
    END IF;
  END IF;

  IF CheckPassword(session_username(pSession), pPassword) THEN

    UPDATE db.session
       SET userid = pUserId, area = GetDefaultArea(pUserId), interface = GetDefaultInterface(pUserId)
     WHERE code = pSession;

    IF FOUND THEN
      PERFORM SetCurrentUserId(pUserId);
    END IF;
  ELSE
    RAISE EXCEPTION 'ERR-40300: %', GetErrorMessage() USING DETAIL = 'wrong_password';
  END IF;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION SubstituteUser -----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Substitute the active user by username.
 * @param {text} pRoleName - Target username to switch to
 * @param {text} pPassword - Current user's password for verification
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {void}
 * @see SubstituteUser(uuid, text, varchar)
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SubstituteUser (
  pRoleName     text,
  pPassword     text,
  pSession      varchar DEFAULT current_session()
) RETURNS       void
AS $$
BEGIN
  PERFORM SubstituteUser(GetUser(pRoleName), pPassword, pSession);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- IsUserRole ------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Checks whether a user belongs to a given role (group).
 * @param {uuid} pRoleId - Role (group) identifier
 * @param {uuid} pUserId - User identifier (defaults to current user)
 * @return {boolean} true if the user is a member of the role
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION IsUserRole (
  pRoleId       uuid,
  pUserId       uuid DEFAULT current_userid()
) RETURNS       boolean
AS $$
BEGIN
  IF pRoleId IS NULL OR pUserId IS NULL THEN
    RETURN false;
  END IF;

  PERFORM FROM db.member_group WHERE userid = pRoleId AND member = pUserId;
  RETURN FOUND;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   STABLE
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- IsUserRole ------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Check role membership by username strings.
 * @param {text} pRole - Role (group) username
 * @param {text} pUser - User username (defaults to current username)
 * @return {boolean} true if the user is a member of the role
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION IsUserRole (
  pRole         text,
  pUser         text DEFAULT current_username()
) RETURNS       boolean
AS $$
DECLARE
  uUserId       uuid;
  uRoleId       uuid;
BEGIN
  IF pRole IS NULL OR pUser IS NULL THEN
    RETURN false;
  END IF;

  SELECT id INTO uUserId FROM db.user WHERE lower(username) = lower(pUser) AND type = 'U';
  SELECT id INTO uRoleId FROM db.user WHERE lower(username) = lower(pRole) AND type = 'G';

  RETURN IsUserRole(uRoleId, uUserId);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   STABLE
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- IsSystem --------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Checks if the user belongs to the "System" group.
 *
 * Returns false — never NULL — when there is no user. The function used to be
 * STRICT, and outside a platform session current_userid() is NULL, so it
 * answered NULL without running. Callers are written as
 * `IF NOT IsSystem() THEN AccessDenied()`, and `NOT NULL` is NULL: the IF fell
 * through and the guard silently let the call past. A permission check must
 * refuse when it cannot tell who is asking.
 *
 * The explicit check replaces STRICT rather than joining it — with STRICT the
 * body never runs for a NULL argument, so the check would be unreachable.
 *
 * @param {uuid} pMember - User ID (default: current user)
 * @return {boolean}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION IsSystem (
  pMember   uuid DEFAULT current_userid()
) RETURNS   boolean
AS $$
BEGIN
  IF pMember IS NULL THEN
    RETURN false;
  END IF;

  RETURN coalesce(IsUserRole(GetGroup('system'), pMember), false);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   STABLE
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- IsAdmin ---------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Checks if the user belongs to the "Administrators" group.
 *
 * Returns false — never NULL — when there is no user. See IsSystem above for
 * the whole of the reasoning; this function had the same defect and it is the
 * one guards are actually written against: `IF NOT IsAdmin() THEN
 * AccessDenied()` appears 55 times in one configuration project alone, and
 * every one of them was a no-op for a caller without a session.
 *
 * Not to be confused with is_admin() below, which also answers true for the
 * apibot service account. That one is a convenience for code that wants to
 * treat the API bot as privileged; it is not a substitute in a guard, where it
 * would widen access rather than close it.
 *
 * @param {uuid} pMember - User ID (default: current user)
 * @return {boolean}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION IsAdmin (
  pMember   uuid DEFAULT current_userid()
) RETURNS   boolean
AS $$
BEGIN
  IF pMember IS NULL THEN
    RETURN false;
  END IF;

  RETURN coalesce(IsUserRole(GetGroup('administrator'), pMember), false);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   STABLE
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- IsAdminOrBot ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Checks if the user is a platform administrator or the internal bot apibot.
 *
 * The gate for what the platform does on its own behalf — the bot sessions of
 * FileServer and PGFile reading files, the kernel registry, the attachments of
 * every document — instead of IsSystem(). The group system is not asked at all:
 * an administrator, or the user named apibot.
 *
 * The member is the argument, not current_userid(): CheckFileAccess and the
 * views ask about a user they were handed. The bot is told by the name of the
 * user — a lookup that raises nothing, unlike GetUser(): a guard must refuse,
 * not fail, when the user is missing.
 *
 * Not is_admin() below: that one compares current_userid() with apibot whatever
 * the argument is, and is meant as a convenience, not a guard.
 *
 * Returns false — never NULL — when there is no user (see IsSystem).
 *
 * @param {uuid} pMember - User ID (default: current user)
 * @return {boolean}
 * @see IsAdmin, IsSystem
 * @since 1.2.39
 */
CREATE OR REPLACE FUNCTION IsAdminOrBot (
  pMember   uuid DEFAULT current_userid()
) RETURNS   boolean
AS $$
BEGIN
  IF pMember IS NULL THEN
    RETURN false;
  END IF;

  IF IsAdmin(pMember) THEN
    RETURN true;
  END IF;

  RETURN EXISTS (SELECT FROM db.user WHERE id = pMember AND type = 'U' AND lower(username) = 'apibot');
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   STABLE
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- IsReservedUser --------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Tells the accounts the platform keeps for itself: the built-in ones
 *        (system, administrator, guest, daemon, apibot, mailbot) and the
 *        account of an OAuth 2.0 client — by the audience's code (its
 *        client_id, IsOAuth2ClientUser) or by its name, as the user trigger
 *        marks it read-only. No administrator changes them through the API.
 * @param {uuid} pUserId - User identifier
 * @return {boolean} - false (never NULL) for any other account, or no account
 * @see CanPassReadOnly
 * @since 1.2.50
 */
CREATE OR REPLACE FUNCTION IsReservedUser (
  pUserId       uuid
) RETURNS       boolean
AS $$
  SELECT EXISTS (SELECT FROM db.user u
                  WHERE u.id = pUserId
                    AND u.type = 'U'
                    AND (lower(u.username) IN ('system', 'administrator', 'guest', 'daemon', 'apibot', 'mailbot')
                      OR EXISTS (SELECT FROM oauth2.audience a WHERE lower(a.name) = lower(u.username) OR lower(a.code) = lower(u.username))));
$$ LANGUAGE sql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CanPassReadOnly -------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Whether the caller passes a ReadOnlyError refusal: the caller is a
 *        platform administrator (IsAdmin, the group administrator — not an
 *        administrator of a tenant or of an area) and is not read-only
 *        itself, and the account to be changed, when named, is not one the
 *        platform keeps for itself (IsReservedUser). A read-only
 *        administrator passes nothing: it changes neither itself nor another
 *        read-only account.
 * @param {uuid} pUserId - The read-only account to be changed; NULL when the
 *        refusal is about the caller's own flag
 * @return {boolean} - false (never NULL) without a session
 * @see IsAdmin, IsReservedUser
 * @since 1.2.50
 */
CREATE OR REPLACE FUNCTION CanPassReadOnly (
  pUserId       uuid DEFAULT null
) RETURNS       boolean
AS $$
DECLARE
  uCaller       uuid;
BEGIN
  uCaller := current_userid();

  IF uCaller IS NULL OR NOT IsAdmin(uCaller) THEN
    RETURN false;
  END IF;

  IF coalesce((SELECT readonly FROM db.user WHERE id = uCaller AND type = 'U'), true) THEN
    RETURN false;
  END IF;

  RETURN pUserId IS NULL OR NOT IsReservedUser(pUserId);
END;
$$ LANGUAGE plpgsql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- is_admin --------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Checks whether the user is an administrator or the apibot service account.
 * @param {uuid} pMember - User identifier (defaults to current user)
 * @return {boolean} true if admin or apibot
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION is_admin (
  pMember       uuid DEFAULT current_userid()
) RETURNS       boolean
AS $$
BEGIN
  IF pMember IS NULL THEN
    RETURN false;
  END IF;

  RETURN IsAdmin(pMember) OR current_userid() = '00000000-0000-4000-a002-000000000001'::uuid;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   STABLE
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CreateUser ------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Creates a new user account with profile, default interface memberships, and password.
 *        Requires the 'create user' ACL bit.
 * @param {text} pRoleName - Username (login)
 * @param {text} pPassword - Password (if NULL, an auto-generated password is used)
 * @param {text} pName - Full display name
 * @param {text} pPhone - Phone number
 * @param {text} pEmail - Email address
 * @param {text} pDescription - Description
 * @param {boolean} pPasswordChange - Force password change on next login
 * @param {boolean} pPasswordNotChange - Prevent user from changing own password
 * @param {uuid} pId - User identifier (defaults to auto-generated)
 * @return {uuid} Newly created user identifier
 * @throws ACCESS_DENIED if caller lacks create user permission
 * @throws RoleExists if username already exists
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CreateUser (
  pRoleName             text,
  pPassword             text,
  pName                 text,
  pPhone                text DEFAULT null,
  pEmail                text DEFAULT null,
  pDescription          text DEFAULT null,
  pPasswordChange       boolean DEFAULT true,
  pPasswordNotChange    boolean DEFAULT false,
  pId                   uuid DEFAULT gen_kernel_uuid('a')
) RETURNS               uuid
AS $$
DECLARE
  uId                   uuid;
  uScope                uuid;
  vSecret               text;
BEGIN
  IF session_user <> 'kernel' THEN
    IF NOT CheckAccessControlList(B'00000000000000100') THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  SELECT id INTO uId FROM db.user WHERE lower(username) = lower(pRoleName) AND type = 'U';

  IF FOUND THEN
    PERFORM RoleExists(pRoleName);
  END IF;

  INSERT INTO db.user (id, type, username, name, phone, email, description, passwordchange, passwordnotchange)
  VALUES (pId, 'U', pRoleName, pName, pPhone, pEmail, pDescription, pPasswordChange, pPasswordNotChange)
  RETURNING secret INTO vSecret;

  PERFORM AddMemberToInterface(pId, '00000000-0000-4004-a000-000000000000'); -- all
  PERFORM AddMemberToInterface(pId, '00000000-0000-4004-a000-000000000003'); -- guest

  SELECT scope INTO uScope FROM db.area WHERE id = current_area();

  INSERT INTO db.profile (userid, scope, locale, area, interface)
  VALUES (pId, uScope, coalesce(GetProjectLocale(), current_locale()), current_area(), '00000000-0000-4004-a000-000000000003');

  IF NULLIF(pPassword, '') IS NULL THEN
    pPassword := encode(hmac(vSecret, GetSecretKey(), 'sha1'), 'hex');
  END IF;

  PERFORM SetPassword(pId, pPassword);

  PERFORM DoCreateRole(pId);

  RETURN pId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, public, pg_temp;

--------------------------------------------------------------------------------
-- CreateGroup -----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Creates a new group. Requires the 'create group' ACL bit.
 * @param {text} pRoleName - Group username
 * @param {text} pName - Group display name
 * @param {text} pDescription - Description
 * @param {uuid} pId - Group identifier (defaults to auto-generated)
 * @return {uuid} Newly created group identifier
 * @throws ACCESS_DENIED if caller lacks create group permission
 * @throws RoleExists if group name already exists
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CreateGroup (
  pRoleName     text,
  pName         text,
  pDescription  text,
  pId           uuid DEFAULT gen_kernel_uuid('a')
) RETURNS       uuid
AS $$
DECLARE
  uId           uuid;
BEGIN
  IF session_user <> 'kernel' THEN
    IF NOT CheckAccessControlList(B'00000000001000000') THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  SELECT id INTO uId FROM groups WHERE lower(username) = lower(pRoleName);

  IF FOUND THEN
    PERFORM RoleExists(pRoleName);
  END IF;

  INSERT INTO db.user (id, type, username, name, description)
  VALUES (pId, 'G', pRoleName, pName, pDescription);

  PERFORM DoCreateRole(pId);

  RETURN pId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- UpdateUser ------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Updates a user account. NULL parameters are left unchanged; an empty
 *        string clears pPhone (and pDescription). pName and pEmail cannot be
 *        cleared: an empty string for a value the account holds is refused
 *        (an empty string for an already empty email is a no-op).
 *        Requires the 'update user' ACL bit when updating another user.
 * @param {uuid} pId - User identifier
 * @param {text} pRoleName - New username
 * @param {text} pPassword - New password
 * @param {text} pName - Full display name (NULL keeps, '' is refused)
 * @param {text} pPhone - Phone number (NULL keeps, '' clears)
 * @param {text} pEmail - Email address (NULL keeps, '' is refused unless already empty)
 * @param {text} pDescription - Description (NULL keeps, '' clears)
 * @param {boolean} pPasswordChange - Force password change on next login
 * @param {boolean} pPasswordNotChange - Prevent user from changing own password
 * @return {void}
 * @throws UserNotFound if user does not exist
 * @throws ACCESS_DENIED if caller lacks update permission
 * @throws ClearFieldError if pName or pEmail is '' and the account holds a value (ERR-400-054)
 * @throws ReadOnlyError if the account belongs to an OAuth 2.0 client, or is read-only and the caller does not pass it (CanPassReadOnly) (not on a kernel connection)
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION UpdateUser (
  pId                   uuid,
  pRoleName             text DEFAULT null,
  pPassword             text DEFAULT null,
  pName                 text DEFAULT null,
  pPhone                text DEFAULT null,
  pEmail                text DEFAULT null,
  pDescription          text DEFAULT null,
  pPasswordChange       boolean DEFAULT null,
  pPasswordNotChange    boolean DEFAULT null
) RETURNS               void
AS $$
DECLARE
  r                        db.user%rowtype;
BEGIN
  SELECT * INTO r FROM db.user WHERE id = pId AND type = 'U';
  IF NOT FOUND THEN
    PERFORM UserNotFound(pId);
  END IF;

  IF session_user <> 'kernel' THEN
    IF pId <> current_userid() THEN
      IF NOT CheckAccessControlList(B'00000000000001000') THEN
        PERFORM AccessDenied();
      END IF;
    END IF;

    -- The account of an OAuth 2.0 client is changed through its audience only:
    -- its username and password are the client_id and the secret. A read-only
    -- account is changed by a platform administrator only (CanPassReadOnly).
    IF (r.readonly AND NOT CanPassReadOnly(pId)) OR IsOAuth2ClientUser(pId) THEN
      PERFORM ReadOnlyError();
    END IF;
  END IF;

  IF coalesce((SELECT true FROM pg_roles WHERE rolname = lower(r.username)), false) THEN
    IF lower(r.username) <> lower(pRoleName) THEN
      PERFORM SystemRoleError();
    END IF;
  END IF;

  -- Renaming has to ask the same question creating does: without an occupancy
  -- check the only thing standing between a rename and a duplicate is the unique
  -- index. With the index case-insensitive, "Ivan.Petrov" → "ivan.petrov" is a
  -- refusal rather than a silent second account — but without this check the
  -- refusal arrives as a bare 23505 from the index, which the transport turns
  -- into an empty 500 (a raw exception cannot be shown to the caller). The
  -- catalogue answer already exists; this is what makes it reachable.
  --
  -- Two doors lead here and both are outside-facing: /user/set through
  -- api.update_user, and /client/set /tenant/set through EditClient, whose
  -- trigger renames the user when the client code changes.
  IF pRoleName IS NOT NULL AND lower(pRoleName) <> lower(r.username) THEN
    PERFORM FROM db.user WHERE type = 'U' AND lower(username) = lower(pRoleName) AND id <> pId;
    IF FOUND THEN
      PERFORM RoleExists(pRoleName);
    END IF;
  END IF;

  -- An empty string is the only "clear this" a caller can say. Both doors
  -- (rest.* through jsonb_to_record, /api/v2 through a Go *string) turn an
  -- absent key and a JSON null into the same NULL, and NULL keeps the stored
  -- value. Were '' folded into NULL as well, a form that emptied the phone
  -- would get 200 with the old number in the answer. So '' clears phone
  -- (as it always did description); name and email are what the login and the
  -- notifications stand on, so a value they hold is refused rather than
  -- dropped — and '' for an email that is already empty is the no-op it asks
  -- for (a user may have no email at all; a form that sends every field must
  -- stay usable).
  IF pName = '' THEN
    PERFORM ClearFieldError('name');
  END IF;

  IF pEmail = '' AND NULLIF(r.email, '') IS NOT NULL THEN
    PERFORM ClearFieldError('email');
  END IF;

  pName := coalesce(pName, r.name);
  pPhone := coalesce(pPhone, r.phone);
  pEmail := coalesce(pEmail, r.email);
  pDescription := coalesce(pDescription, r.description);

  pPasswordChange := coalesce(pPasswordChange, r.passwordchange);
  pPasswordNotChange := coalesce(pPasswordNotChange, r.passwordnotchange);

  UPDATE db.user
     SET username = coalesce(pRoleName, username),
         name = coalesce(pName, username),
         phone = CheckNull(pPhone),
         email = CheckNull(pEmail),
         description = CheckNull(pDescription),
         passwordchange = pPasswordChange,
         passwordnotchange = pPasswordNotChange
   WHERE id = pId;

  IF NULLIF(pPassword, '') IS NOT NULL THEN
    PERFORM SetPassword(pId, pPassword);
  END IF;

  PERFORM DoUpdateRole(pId);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- UpdateGroup -----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Updates a group record. Requires the 'update group' ACL bit.
 * @param {uuid} pId - Group identifier
 * @param {text} pRoleName - New group username
 * @param {text} pName - New display name
 * @param {text} pDescription - New description
 * @return {void}
 * @throws UserNotFound if group does not exist
 * @throws ACCESS_DENIED if caller lacks update group permission
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION UpdateGroup (
  pId           uuid,
  pRoleName     text DEFAULT null,
  pName         text DEFAULT null,
  pDescription  text DEFAULT null
) RETURNS       void
AS $$
DECLARE
  r             db.user%rowtype;
BEGIN
  SELECT * INTO r FROM db.user WHERE id = pId AND type = 'G';
  IF NOT FOUND THEN
    PERFORM UserNotFound(pId);
  END IF;

  IF session_user <> 'kernel' THEN
    IF NOT CheckAccessControlList(B'00000000010000000') OR r.readonly THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  IF coalesce((SELECT true FROM pg_roles WHERE rolname = lower(r.username)), false) THEN
    IF lower(r.username) <> lower(pRoleName) THEN
      PERFORM SystemRoleError();
    END IF;
  END IF;

  UPDATE db.user
     SET username = coalesce(pRoleName, username),
         name = coalesce(pName, name),
         description = coalesce(pDescription, description)
   WHERE id = pId;

  PERFORM DoUpdateRole(pId);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- DeleteUser ------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Deletes a user account and all related data (sessions, profiles, memberships, ACL).
 *        Reassigns owned objects to the administrator. Requires the 'delete user' ACL bit.
 * @param {uuid} pId - User identifier
 * @return {void}
 * @throws ACCESS_DENIED if caller lacks delete user permission
 * @throws DeleteUserError if trying to delete the current user
 * @throws SystemRoleError if user corresponds to a PostgreSQL system role
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION DeleteUser (
  pId           uuid
) RETURNS       void
AS $$
DECLARE
  vUserName     text;
BEGIN
  IF session_user <> 'kernel' THEN
    IF NOT CheckAccessControlList(B'00000000000010000') THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  IF pId = current_userid() THEN
    PERFORM DeleteUserError();
  END IF;

  SELECT username INTO vUserName FROM db.user WHERE id = pId;

  IF coalesce((SELECT true FROM pg_roles WHERE rolname = lower(vUserName)), false) THEN
    PERFORM SystemRoleError();
  END IF;

  IF FOUND THEN

    PERFORM DoDeleteRole(pId);

    UPDATE db.object SET oper = '00000000-0000-4000-a000-000000000001' WHERE oper = pId;
    UPDATE db.object SET owner = '00000000-0000-4000-a000-000000000001' WHERE owner = pId;
    UPDATE db.object SET suid = '00000000-0000-4000-a000-000000000001' WHERE suid = pId;

    UPDATE db.file SET owner = '00000000-0000-4000-a000-000000000001' WHERE owner = pId;

    DELETE FROM db.acl WHERE userid = pId;
    DELETE FROM db.aou WHERE userid = pId;

    DELETE FROM db.member_area WHERE member = pId;
    DELETE FROM db.member_interface WHERE member = pId;
    DELETE FROM db.member_group WHERE member = pId;
    PERFORM ClearMethodAccessCache(ARRAY[pId]);
    DELETE FROM db.notice WHERE userid = pId;
    DELETE FROM db.session WHERE userid = pId;
    DELETE FROM db.profile WHERE userid = pId;
    DELETE FROM db.user WHERE id = pId;
  ELSE
    PERFORM UserNotFound(pId);
  END IF;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- DeleteUser ------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Delete a user account by username.
 * @param {text} pRoleName - Username (login)
 * @return {void}
 * @see DeleteUser(uuid)
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION DeleteUser (
  pRoleName     text
) RETURNS       void
AS $$
DECLARE
  uId           uuid;
BEGIN
  SELECT id INTO uId FROM db.user WHERE type = 'U' AND lower(username) = lower(pRoleName);

  IF NOT FOUND THEN
    PERFORM UserNotFound(pRoleName);
  END IF;

  PERFORM DeleteUser(uId);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- DeleteGroup -----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Deletes a group and all its memberships. Requires the 'delete group' ACL bit.
 * @param {uuid} pId - Group identifier
 * @return {void}
 * @throws ACCESS_DENIED if caller lacks delete group permission
 * @throws SystemRoleError if group corresponds to a PostgreSQL system role
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION DeleteGroup (
  pId           uuid
) RETURNS       void
AS $$
DECLARE
  vGroupName    text;
  arMembers     uuid[];
BEGIN
  IF session_user <> 'kernel' THEN
    IF NOT CheckAccessControlList(B'00000000010000000') THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  SELECT username INTO vGroupName FROM db.user WHERE id = pId;

  IF coalesce((SELECT true FROM pg_roles WHERE rolname = lower(vGroupName)), false) THEN
    PERFORM SystemRoleError();
  END IF;

  DELETE FROM db.member_area WHERE member = pId;
  DELETE FROM db.member_interface WHERE member = pId;
  WITH removed AS (
    DELETE FROM db.member_group WHERE userid = pId RETURNING member
  )
  SELECT array_agg(member) INTO arMembers FROM removed;

  PERFORM ClearMethodAccessCache(arMembers);

  DELETE FROM db.profile WHERE userid = pId;
  DELETE FROM db.user WHERE id = pId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- DeleteGroup -----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Delete a group by username.
 * @param {text} pRoleName - Group username
 * @return {void}
 * @see DeleteGroup(uuid)
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION DeleteGroup (
  pRoleName     text
) RETURNS       void
AS $$
BEGIN
  PERFORM DeleteGroup(GetGroup(pRoleName));
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetUser ---------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Look up the user identifier by username. Raises an error if not found.
 * @param {text} pRoleName - Username (login)
 * @return {uuid} User identifier
 * @throws UserNotFound if the user does not exist
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetUser (
  pRoleName     text
) RETURNS       uuid
AS $$
DECLARE
  uId           uuid;
BEGIN
  SELECT id INTO uId FROM db.user WHERE type = 'U' AND lower(username) = lower(pRoleName);

  IF NOT FOUND THEN
    PERFORM UserNotFound(pRoleName);
  END IF;

  RETURN uId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   STABLE
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetGroup --------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Look up the group identifier by group name. Raises an error if not found.
 * @param {text} pRoleName - Group username
 * @return {uuid} Group identifier
 * @throws UnknownRoleName if the group does not exist
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetGroup (
  pRoleName     text
) RETURNS       uuid
AS $$
DECLARE
  uId           uuid;
BEGIN
  SELECT id INTO uId FROM db.user WHERE type = 'G' AND lower(username) = lower(pRoleName);

  IF NOT FOUND THEN
    PERFORM UnknownRoleName(pRoleName);
  END IF;

  RETURN uId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   STABLE
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- SetPassword -----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Sets the password for a user (bcrypt hash with md5 salt).
 *        Requires 'set password' ACL bit when setting another user's password.
 *        Logs the password change event.
 * @param {uuid} pId - User identifier
 * @param {text} pPassword - New password in plain text
 * @return {void}
 * @throws ACCESS_DENIED if caller lacks set password permission
 * @throws ReadOnlyError if the account is read-only and the caller does not pass it (CanPassReadOnly), or belongs to an OAuth 2.0 client and already has a password (not on a kernel connection)
 * @throws UserPasswordChange if user is not allowed to change own password
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SetPassword (
  pId               uuid,
  pPassword         text
) RETURNS           void
AS $$
DECLARE
  uUserId           uuid;
  bPasswordChange   boolean;
  r                 record;
BEGIN
  uUserId := current_userid();

  SELECT username, passwordchange, passwordnotchange, readonly, pswhash INTO r FROM db.user WHERE id = pId AND type = 'U';

  IF session_user <> 'kernel' THEN
    IF pId <> uUserId THEN
      IF NOT CheckAccessControlList(B'00000000000100000') THEN
        PERFORM AccessDenied();
      END IF;
    END IF;

    -- The password of an OAuth 2.0 client account is the client secret: it is
    -- set once, when CreateUser makes the account, and is not changed after.
    -- A read-only account takes a password from a platform administrator only.
    IF (r.readonly AND NOT CanPassReadOnly(pId)) OR (r.pswhash IS NOT NULL AND IsOAuth2ClientUser(pId)) THEN
      PERFORM ReadOnlyError();
    END IF;
  END IF;

  IF FOUND THEN
    bPasswordChange := r.PasswordChange;

    IF pId = uUserId THEN
      IF r.PasswordNotChange THEN
        PERFORM UserPasswordChange();
      END IF;

      IF r.PasswordChange THEN
        bPasswordChange := false;
      END IF;
    END IF;

    UPDATE db.user
       SET passwordchange = bPasswordChange,
           pswhash = crypt(pPassword, gen_salt('bf'))
     WHERE id = pId;

    -- Invalidate all other sessions for this user (security: prevent stolen token reuse)
    DELETE FROM db.session WHERE userid = pId AND code <> current_session();

    IF session_user <> 'kernel' THEN
      INSERT INTO db.log (type, code, scope, username, session, event, text)
      VALUES ('W', 6012, 'auth', r.username, current_session(), 'password', 'Password changed.');
    END IF;
  ELSE
    PERFORM UserNotFound(pId);
  END IF;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, public, pg_temp;

--------------------------------------------------------------------------------
-- ChangePassword --------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Changes a user's password after verifying the old password.
 *        Also updates the PostgreSQL role password if the user has a system role.
 * @param {uuid} pId - User identifier
 * @param {text} pOldPass - Current password for verification
 * @param {text} pNewPass - New password
 * @return {boolean} true on success, false if verification failed
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION ChangePassword (
  pId           uuid,
  pOldPass      text,
  pNewPass      text
) RETURNS       boolean
AS $$
DECLARE
  r             record;
BEGIN
  SELECT username, system INTO r FROM users WHERE id = pId AND scope = current_scope();

  IF FOUND THEN
    IF CheckPassword(r.username, pOldPass) THEN

      PERFORM SetPassword(pId, pNewPass);

      IF r.system THEN
        EXECUTE 'ALTER ROLE ' || r.username || ' WITH PASSWORD ' || quote_literal(pNewPass);
      END IF;

      RETURN true;
    END IF;
  ELSE
    PERFORM UserNotFound(pId);
  END IF;

  RETURN false;
END;
$$ LANGUAGE plpgsql;

--------------------------------------------------------------------------------
-- UserLock --------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Locks a user account by setting the locked status bit.
 *        Requires the 'lock user' ACL bit when locking another user.
 * @param {uuid} pId - User identifier
 * @return {void}
 * @throws ACCESS_DENIED if caller lacks lock user permission
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION UserLock (
  pId           uuid
) RETURNS       void
AS $$
DECLARE
  uId           uuid;
BEGIN
  IF session_user <> 'kernel' THEN
    IF pId <> current_userid() THEN
      IF NOT CheckAccessControlList(B'00000100000000000') THEN
        PERFORM AccessDenied();
      END IF;
    END IF;
  END IF;

  SELECT id INTO uId FROM db.user WHERE id = pId AND type = 'U';

  IF FOUND THEN
    UPDATE db.user SET status = set_bit(set_bit(status, 3, 0), 1, 1), lock_date = now() WHERE id = pId;
  ELSE
    PERFORM UserNotFound(pId);
  END IF;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- UserUnLock ------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Unlocks a user account by resetting the status to 'open'.
 *        Requires the 'unlock user' ACL bit.
 * @param {uuid} pId - User identifier
 * @return {void}
 * @throws ACCESS_DENIED if caller lacks unlock user permission
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION UserUnLock (
  pId           uuid
) RETURNS       void
AS $$
DECLARE
  uId           uuid;
BEGIN
  IF session_user <> 'kernel' THEN
    IF NOT CheckAccessControlList(B'00001000000000000') THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  SELECT id INTO uId FROM db.user WHERE id = pId AND type = 'U';

  IF FOUND THEN
    UPDATE db.user SET status = B'0001', lock_date = null, expiry_date = null WHERE id = pId;
  ELSE
    PERFORM UserNotFound(pId);
  END IF;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- RegisterProtectedGroup ------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Marks a group as protected: its membership grants rights by itself,
 *        so only an administrator includes into or excludes from it.
 *        Re-runnable. The platform registers administrator, system, message,
 *        replication and mq; a configuration adds its own (a group checked by
 *        name in its code, such as a superuser group).
 * @param {text} pCode - Group name
 * @return {void}
 * @throws GroupNotFound when there is no such group
 * @since 1.2.31
 */
CREATE OR REPLACE FUNCTION RegisterProtectedGroup (
  pCode         text
) RETURNS       void
AS $$
BEGIN
  INSERT INTO db.protected_group (id) VALUES (GetGroup(pCode)) ON CONFLICT (id) DO NOTHING;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- IsProtectedGroup ------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Whether a group is protected (see RegisterProtectedGroup).
 * @param {uuid} pGroup - Group identifier
 * @return {boolean}
 * @since 1.2.31
 */
CREATE OR REPLACE FUNCTION IsProtectedGroup (
  pGroup        uuid
) RETURNS       boolean
AS $$
BEGIN
  RETURN EXISTS (SELECT FROM db.protected_group WHERE id = pGroup);
END;
$$ LANGUAGE plpgsql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CheckGroupChange ------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Refuses a change of a group's members that would raise someone above
 *        the caller. The ACL bits of AddMemberToGroup and the two exclusions
 *        say only that the caller may change memberships at all, not of which
 *        group — so this check decides which groups the caller may change.
 *
 *        The kernel role and an administrator pass. A protected group
 *        (db.protected_group) is refused to everyone else. Then, for a user
 *        session, the group's own ACL must not grant a bit the caller's
 *        effective ACL lacks. apibot is not held to that last rule: the
 *        service flows (sign-up, registration by code) run as apibot
 *        (SubstituteUser), whose ACL has no sign-in bits, and include the new
 *        user into ordinary groups that do — the rule would break them; what
 *        they may reach is decided by the protected list. The other members
 *        of system have no inclusion bit at all.
 *
 *        pGroup must be a group: a user in that place is refused.
 *
 *        Only the ACL of the group is compared — not its class, method and
 *        object grants: a group whose membership means more than its ACL
 *        (a name checked in code, such as a superuser group) is to be
 *        registered as protected (RegisterProtectedGroup).
 * @param {uuid} pGroup - Group whose members change
 * @param {boolean} pInclude - An inclusion (true) or an exclusion
 * @return {void}
 * @throws ProtectedGroupError, GroupExceedsRightsError
 * @since 1.2.31
 */
CREATE OR REPLACE FUNCTION CheckGroupChange (
  pGroup        uuid,
  pInclude      boolean DEFAULT true
) RETURNS       void
AS $$
DECLARE
  vGroup        text;
  bGroup        bit varying;
  bOwn          bit varying;
BEGIN
  SELECT username INTO vGroup FROM db.user WHERE id = pGroup AND type = 'G';

  -- a user is not a group: a membership row "member of a user" would read as
  -- membership in that user's areas and rights (IsMemberArea, acl, IsUserRole).
  -- Refused on inclusion; an exclusion of such a row left from before is let
  -- through, so that it can be cleaned up
  IF vGroup IS NULL THEN
    IF pInclude THEN
      PERFORM ObjectNotFound('group', 'id', pGroup);
    END IF;
    RETURN;
  END IF;

  IF session_user = 'kernel' OR IsAdmin() THEN
    RETURN;
  END IF;

  IF IsProtectedGroup(pGroup) THEN
    PERFORM ProtectedGroupError(vGroup);
  END IF;

  IF current_userid() = GetUser('apibot') THEN
    RETURN;
  END IF;

  SELECT mask INTO bGroup FROM db.acl WHERE userid = pGroup;

  IF bGroup IS NULL THEN
    RETURN;
  END IF;

  bOwn := GetAccessControlListMask();

  IF bOwn IS NULL OR length(bOwn) <> length(bGroup) OR bit_count(bGroup & ~bOwn) > 0 THEN
    PERFORM GroupExceedsRightsError(vGroup);
  END IF;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- ClearMethodAccessCache ------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Drops the cached method rights (db.oma) of the given users, so that
 *        the next CheckObjectMethodAccess computes them from their current
 *        groups. Called on every change of group membership.
 * @param {uuid[]} pMembers - User identifiers (NULL or empty: nothing to do)
 * @return {void}
 * @see CheckObjectMethodAccess
 * @since 1.2.44
 */
CREATE OR REPLACE FUNCTION ClearMethodAccessCache (
  pMembers      uuid[]
) RETURNS       void
AS $$
BEGIN
  -- db.oma belongs to the entity module, created after this one: the first
  -- install adds members to groups before the table exists.
  IF cardinality(pMembers) > 0 AND to_regclass('db.oma') IS NOT NULL THEN
    DELETE FROM db.oma WHERE userid = ANY (pMembers);
  END IF;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- AddMemberToGroup ------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Adds a user to a group. Requires the 'include user to group' ACL bit
 *        and passes CheckGroupChange: a protected group only for an
 *        administrator, and no group granting more than the caller holds.
 * @param {uuid} pMember - User identifier
 * @param {uuid} pGroup - Group identifier
 * @return {void}
 * @throws ACCESS_DENIED if caller lacks membership permission
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION AddMemberToGroup (
  pMember       uuid,
  pGroup        uuid
) RETURNS       void
AS $$
BEGIN
  IF session_user <> 'kernel' THEN
    IF NOT CheckAccessControlList(B'00000001000000000') THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  PERFORM CheckGroupChange(pGroup, true);

  INSERT INTO db.member_group (userid, member) VALUES (pGroup, pMember) ON CONFLICT (userid, member) DO NOTHING;

  PERFORM ClearMethodAccessCache(ARRAY[pMember]);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- DeleteGroupForMember --------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Removes a user from a group, or from all groups if pGroup is NULL.
 *        Requires the 'exclude user from group' ACL bit.
 * @param {uuid} pMember - User identifier
 * @param {uuid} pGroup - Group identifier (NULL = remove from all groups)
 * @return {void}
 * @throws ACCESS_DENIED if caller lacks membership permission
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION DeleteGroupForMember (
  pMember       uuid,
  pGroup        uuid DEFAULT null
) RETURNS       void
AS $$
BEGIN
  IF session_user <> 'kernel' THEN
    IF NOT CheckAccessControlList(B'00000010000000000') THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  PERFORM CheckGroupChange(userid, false) FROM db.member_group WHERE userid = coalesce(pGroup, userid) AND member = pMember;

  DELETE FROM db.member_group WHERE userid = coalesce(pGroup, userid) AND member = pMember;

  PERFORM ClearMethodAccessCache(ARRAY[pMember]);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- DeleteMemberFromGroup -------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Removes a member from a group, or all members if pMember is NULL.
 *        Requires the 'exclude user from group' ACL bit.
 * @param {uuid} pGroup - Group identifier
 * @param {uuid} pMember - User identifier (NULL = remove all members)
 * @return {void}
 * @throws ACCESS_DENIED if caller lacks membership permission
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION DeleteMemberFromGroup (
  pGroup        uuid,
  pMember       uuid DEFAULT null
) RETURNS       void
AS $$
DECLARE
  arMembers     uuid[];
BEGIN
  IF session_user <> 'kernel' THEN
    IF NOT CheckAccessControlList(B'00000010000000000') THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  PERFORM CheckGroupChange(pGroup, false);

  WITH removed AS (
    DELETE FROM db.member_group WHERE userid = pGroup AND member = coalesce(pMember, member) RETURNING member
  )
  SELECT array_agg(member) INTO arMembers FROM removed;

  PERFORM ClearMethodAccessCache(arMembers);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetUsername -----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve a user's username by identifier.
 * @param {uuid} pId - User identifier
 * @return {text} Username, or NULL if not found
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetUsername (
  pId           uuid
) RETURNS       text
AS $$
  SELECT username FROM db.user WHERE id = pId AND type = 'U';
$$ LANGUAGE sql STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetUserFullName -------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve a user's full display name by identifier.
 * @param {uuid} pId - User identifier
 * @return {text} Full name, or NULL if not found
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetUserFullName (
  pId           uuid
) RETURNS       text
AS $$
  SELECT name FROM db.user WHERE id = pId AND type = 'U';
$$ LANGUAGE sql STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetGroupUsername ------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve a group's username by identifier.
 * @param {uuid} pId - Group identifier
 * @return {text} Group username, or NULL if not found
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetGroupUsername (
  pId           uuid
) RETURNS       text
AS $$
  SELECT username FROM db.user WHERE id = pId AND type = 'G';
$$ LANGUAGE sql STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetGroupName ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve a group's display name by identifier.
 * @param {uuid} pId - Group identifier
 * @return {text} Group name, or NULL if not found
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetGroupName (
  pId           uuid
) RETURNS       text
AS $$
  SELECT name FROM db.user WHERE id = pId AND type = 'G';
$$ LANGUAGE sql STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CreateScope -----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Creates a new scope. Requires administrator role.
 * @param {text} pCode - Unique scope code
 * @param {text} pName - Scope display name
 * @param {text} pDescription - Description
 * @param {uuid} pId - Scope identifier (defaults to auto-generated)
 * @return {uuid} Newly created scope identifier
 * @throws ACCESS_DENIED if caller is not an administrator
 * @throws RecordExists if scope code already exists
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CreateScope (
  pCode         text,
  pName         text,
  pDescription  text DEFAULT null,
  pId           uuid DEFAULT gen_kernel_uuid('8')
) RETURNS       uuid
AS $$
DECLARE
  uId           uuid;
BEGIN
  IF session_user <> 'kernel' THEN
    IF NOT IsUserRole(GetGroup('administrator')) THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  SELECT id INTO uId FROM db.scope WHERE code = pCode;
  IF FOUND THEN
    PERFORM RecordExists(pCode);
  END IF;

  INSERT INTO db.scope (id, code, name, description)
  VALUES (pId, pCode, pName, pDescription) RETURNING Id INTO uId;

  RETURN uId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- EditScope -------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Updates a scope record. Requires administrator role. NULL params are left unchanged.
 * @param {uuid} pId - Scope identifier
 * @param {text} pCode - New scope code
 * @param {text} pName - New display name
 * @param {text} pDescription - New description
 * @return {void}
 * @throws ACCESS_DENIED if caller is not an administrator
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION EditScope (
  pId           uuid,
  pCode         text DEFAULT null,
  pName         text DEFAULT null,
  pDescription  text DEFAULT null
) RETURNS void
AS $$
DECLARE
  vCode         text;
BEGIN
  IF session_user <> 'kernel' THEN
    IF NOT IsUserRole(GetGroup('administrator')) THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  SELECT code INTO vCode FROM db.scope WHERE id = pId;
  IF NOT FOUND THEN
    PERFORM AreaError();
  END IF;

  pCode := coalesce(pCode, vCode);
  IF pCode <> vCode THEN
    SELECT code INTO vCode FROM db.scope WHERE code = pCode;
    IF FOUND THEN
      PERFORM RecordExists(pCode);
    END IF;
  END IF;

  UPDATE db.scope
     SET code = coalesce(pCode, code),
         name = coalesce(pName, name),
         description = CheckNull(coalesce(pDescription, description, ''))
   WHERE id = pId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- DeleteScope -----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Deletes a scope. Requires administrator role.
 * @param {uuid} pId - Scope identifier
 * @return {void}
 * @throws ACCESS_DENIED if caller is not an administrator
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION DeleteScope (
  pId           uuid
) RETURNS       void
AS $$
DECLARE
  uId           uuid;
BEGIN
  IF session_user <> 'kernel' THEN
    IF NOT IsUserRole(GetGroup('administrator')) THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  SELECT id INTO uId FROM db.scope WHERE id = pId;
  IF NOT FOUND THEN
    PERFORM AreaError();
  END IF;

  DELETE FROM db.scope WHERE Id = pId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetScope --------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Resolve a scope code to its identifier.
 * @param {text} pCode - Scope code
 * @return {uuid} Scope identifier, or NULL if not found
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetScope (
  pCode         text
) RETURNS       uuid
AS $$
  SELECT id FROM db.scope WHERE code = pCode;
$$ LANGUAGE sql STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetScopeName ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve a scope name by its identifier.
 * @param {uuid} pId - Scope identifier
 * @return {text} Scope name
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetScopeName (
  pId           uuid
) RETURNS       text
AS $$
  SELECT name FROM db.scope WHERE id = pId;
$$ LANGUAGE sql STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION SetAreaSequence ----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Recursively sets the display sequence of an area, shifting siblings as needed.
 * @param {uuid} pId - Area identifier
 * @param {integer} pSequence - Target sequence number
 * @param {integer} pDelta - Shift direction for colliding siblings (+1 or -1; 0 = no shift)
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SetAreaSequence (
  pId           uuid,
  pSequence     integer,
  pDelta        integer
) RETURNS       void
AS $$
DECLARE
  uId           uuid;
  uParent       uuid;
BEGIN
  IF pDelta <> 0 THEN
    SELECT parent INTO uParent FROM db.area WHERE id = pId;
    SELECT id INTO uId
      FROM db.area
     WHERE parent IS NOT DISTINCT FROM uParent
       AND sequence = pSequence
       AND id <> pId;

    IF FOUND THEN
      PERFORM SetAreaSequence(uId, pSequence + pDelta, pDelta);
    END IF;
  END IF;

  UPDATE db.area SET sequence = pSequence WHERE id = pId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION SortArea -----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Re-numbers the sequence of all child areas under the given parent.
 * @param {uuid} pParent - Parent area identifier (NULL for root-level areas)
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SortArea (
  pParent       uuid
) RETURNS       void
AS $$
DECLARE
  r             record;
BEGIN
  FOR r IN
    SELECT id, (row_number() OVER(order by sequence))::int as newsequence
      FROM db.area
     WHERE parent IS NOT DISTINCT FROM pParent
  LOOP
    PERFORM SetAreaSequence(r.id, r.newsequence, 0);
  END LOOP;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CreateArea ------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Creates a new area in the hierarchy. Requires administrator role.
 * @param {uuid} pId - Area identifier (defaults to auto-generated)
 * @param {uuid} pParent - Parent area identifier (NULL for root children)
 * @param {uuid} pType - Area type identifier
 * @param {uuid} pScope - Scope identifier (defaults to current scope)
 * @param {text} pCode - Unique area code within the scope
 * @param {text} pName - Area display name
 * @param {text} pDescription - Description
 * @param {integer} pSequence - Display sequence (auto-assigned if NULL/0)
 * @return {uuid} Newly created area identifier
 * @throws ACCESS_DENIED if caller is not an administrator
 * @throws RecordExists if area code already exists in the scope
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CreateArea (
  pId           uuid,
  pParent       uuid,
  pType         uuid,
  pScope        uuid,
  pCode         text,
  pName         text,
  pDescription  text DEFAULT null,
  pSequence     integer DEFAULT null
) RETURNS       uuid
AS $$
DECLARE
  uId           uuid;
  nLevel        integer;
BEGIN
  IF session_user <> 'kernel' THEN
    IF NOT CheckAccessControlList(B'00100000000000000') THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  nLevel := 0;
  pParent := CheckNull(pParent);
  pScope := coalesce(pScope, current_scope());

  SELECT id INTO uId FROM db.area WHERE scope = pScope AND code = pCode;
  IF FOUND THEN
    PERFORM RecordExists(pCode);
  END IF;

  IF pParent IS NOT NULL THEN
    SELECT level + 1 INTO nLevel FROM db.area WHERE id = pParent;
  END IF;

  IF NULLIF(pSequence, 0) IS NULL THEN
    SELECT max(sequence) + 1 INTO pSequence FROM db.area WHERE parent IS NOT DISTINCT FROM pParent;
  ELSE
    PERFORM SetAreaSequence(pParent, pSequence, 1);
  END IF;

  INSERT INTO db.area (id, parent, type, scope, code, name, description, level, sequence)
  VALUES (coalesce(pId, gen_kernel_uuid('8')), coalesce(pParent, GetAreaRoot()), pType, pScope, pCode, pName, pDescription, nLevel, coalesce(pSequence, 1))
  RETURNING Id INTO uId;

  PERFORM DoCreateArea(uId);

  RETURN uId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- EditArea --------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Updates an area record. Requires administrator role. NULL params are left unchanged.
 *        Re-sorts sibling areas when parent or sequence changes.
 * @param {uuid} pId - Area identifier
 * @param {uuid} pParent - New parent area
 * @param {uuid} pType - New area type
 * @param {uuid} pScope - New scope
 * @param {text} pCode - New area code
 * @param {text} pName - New display name
 * @param {text} pDescription - New description
 * @param {integer} pSequence - New display sequence
 * @param {timestamptz} pValidFromDate - Validity start
 * @param {timestamptz} pValidToDate - Validity end
 * @return {void}
 * @throws ACCESS_DENIED if caller is not an administrator
 * @throws AreaParentCycle if the new parent is the area itself or one of its descendants (since 1.2.32)
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION EditArea (
  pId               uuid,
  pParent           uuid DEFAULT null,
  pType             uuid DEFAULT null,
  pScope            uuid DEFAULT null,
  pCode             text DEFAULT null,
  pName             text DEFAULT null,
  pDescription      text DEFAULT null,
  pSequence         integer DEFAULT null,
  pValidFromDate    timestamptz DEFAULT null,
  pValidToDate      timestamptz DEFAULT null
) RETURNS void
AS $$
DECLARE
  vCode             text;
  uType             uuid;
  uParent           uuid;
  uNewParent        uuid;
  uScope            uuid;

  nLevel            integer;
  nSequence         integer;
BEGIN
  IF session_user <> 'kernel' THEN
    IF NOT CheckAccessControlList(B'01000000000000000') THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  SELECT parent, type, code, level, scope, sequence INTO uParent, uType, vCode, nLevel, uScope, nSequence FROM db.area WHERE id = pId;
  IF NOT FOUND THEN
    PERFORM AreaError();
  END IF;

  pCode := coalesce(pCode, vCode);
  IF pCode <> vCode THEN
    SELECT code INTO vCode FROM db.area WHERE scope = coalesce(pScope, uScope, current_scope()) AND code = pCode;
    IF FOUND THEN
      PERFORM RecordExists(pCode);
    END IF;
  END IF;

  -- the parent the caller asked for; NULL keeps the one in the row
  uNewParent := CheckNull(pParent);

  pParent := coalesce(uNewParent, uParent);
  pSequence := coalesce(pSequence, nSequence);

  IF uNewParent IS NOT NULL THEN
    -- Every named parent is checked, not only one that differs from uParent:
    -- uParent was read before any lock, and a move committed since then would
    -- make a stale comparison skip the check.
    --
    -- Two moves checked at once would each see the tree before the other and
    -- could close a cycle together (X under Y's child, Y under X's child), so
    -- moves are serialised; the walk below is a new statement and, under READ
    -- COMMITTED, reads the tree as the previous move committed it (under
    -- REPEATABLE READ it would read the transaction's snapshot and miss it).
    -- The lock is taken after the area rows this transaction may already
    -- hold; two transactions each editing several areas can deadlock on it,
    -- and the server answers one of them 40P01 rather than hanging. The key is
    -- in the two-integer space, apart from the single bigint keys projects use.
    PERFORM pg_advisory_xact_lock(hashtext('platform'), 'db.area'::regclass::oid::integer);

    -- UNION, not UNION ALL, and no depth cap: the walk ends even over a cycle
    -- already in the data, and a cap would let a longer chain through.
    PERFORM FROM (
      WITH RECURSIVE up AS (
        SELECT a.id, a.parent FROM db.area a WHERE a.id = uNewParent
         UNION
        SELECT a.id, a.parent FROM db.area a INNER JOIN up u ON a.id = u.parent
      ) SELECT 1 FROM up WHERE up.id = pId
    ) AS cycle;

    IF FOUND THEN
      PERFORM AreaParentCycle(pCode, GetAreaCode(uNewParent));
    END IF;
  END IF;

  UPDATE db.area
     SET parent = coalesce(uNewParent, parent),
         type = coalesce(pType, type),
         scope = coalesce(pScope, scope),
         code = coalesce(pCode, code),
         name = coalesce(pName, name),
         description = CheckNull(coalesce(pDescription, description, '')),
         level = coalesce(nLevel, level),
         sequence = pSequence,
         validFromDate = coalesce(pValidFromDate, validFromDate),
         validToDate = coalesce(pValidToDate, validToDate)
   WHERE id = pId;

  IF uParent IS DISTINCT FROM pParent THEN
    SELECT max(sequence) + 1 INTO nSequence FROM db.area WHERE parent IS NOT DISTINCT FROM pParent;
    PERFORM SortArea(uParent);
  END IF;

  IF pSequence < nSequence THEN
    PERFORM SetAreaSequence(pId, pSequence, 1);
  END IF;

  IF pSequence > nSequence THEN
    PERFORM SetAreaSequence(pId, pSequence, -1);
  END IF;

  PERFORM DoUpdateArea(pId);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- DeleteArea ------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Deletes an area. Requires administrator role.
 * @param {uuid} pId - Area identifier
 * @return {void}
 * @throws ACCESS_DENIED if caller is not an administrator
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION DeleteArea (
  pId           uuid
) RETURNS       void
AS $$
DECLARE
  uId           uuid;
BEGIN
  IF session_user <> 'kernel' THEN
    IF NOT CheckAccessControlList(B'10000000000000000') THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  SELECT id INTO uId FROM db.area WHERE id = pId;
  IF NOT FOUND THEN
    PERFORM AreaError();
  END IF;

  PERFORM DoDeleteArea(pId);

  DELETE FROM db.area WHERE Id = pId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetAreaScope ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Resolve the scope for the given area.
 * @param {uuid} pArea - Area identifier
 * @return {uuid} Scope identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetAreaScope (
  pArea         uuid
) RETURNS       uuid
AS $$
  SELECT scope FROM db.area WHERE id = pArea;
$$ LANGUAGE sql STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetArea ---------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Look up an area identifier by code within a scope.
 * @param {text} pCode - Area code
 * @param {uuid} pScope - Scope identifier (defaults to current scope)
 * @return {uuid} Area identifier, or NULL if not found
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetArea (
  pCode         text,
  pScope        uuid default current_scope()
) RETURNS       uuid
AS $$
  SELECT id FROM db.area WHERE scope = pScope AND code = pCode;
$$ LANGUAGE sql STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetAreaRoot -----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the root area for the given scope.
 * @param {uuid} pScope - Scope identifier (defaults to current scope)
 * @return {uuid} Root area identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetAreaRoot (
  pScope        uuid default current_scope()
) RETURNS       uuid
AS $$
  SELECT id FROM db.area WHERE scope = pScope AND type = '00000000-0000-4002-a000-000000000000';
$$ LANGUAGE sql STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetAreaSystem ---------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the system area for the given scope.
 * @param {uuid} pScope - Scope identifier (defaults to current scope)
 * @return {uuid} System area identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetAreaSystem (
  pScope        uuid default current_scope()
) RETURNS       uuid
AS $$
  SELECT id FROM db.area WHERE scope = pScope AND type = '00000000-0000-4002-a000-000000000001';
$$ LANGUAGE sql STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetAreaGuest ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the guest area for the given scope.
 * @param {uuid} pScope - Scope identifier (defaults to current scope)
 * @return {uuid} Guest area identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetAreaGuest (
  pScope        uuid default current_scope()
) RETURNS       uuid
AS $$
  SELECT id FROM db.area WHERE scope = pScope AND type = '00000000-0000-4002-a000-000000000002';
$$ LANGUAGE sql STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetAreaDefault --------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the default area for the given scope.
 * @param {uuid} pScope - Scope identifier (defaults to current scope)
 * @return {uuid} Default area identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetAreaDefault (
  pScope        uuid default current_scope()
) RETURNS       uuid
AS $$
  SELECT id FROM db.area WHERE scope = pScope AND type = '00000000-0000-4002-a001-000000000000';
$$ LANGUAGE sql STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetAreaCode -----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve an area code by its identifier.
 * @param {uuid} pId - Area identifier
 * @return {text} Area code
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetAreaCode (
  pId           uuid
) RETURNS       text
AS $$
  SELECT code FROM db.area WHERE id = pId;
$$ LANGUAGE sql STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetAreaName -----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve an area name by its identifier.
 * @param {uuid} pId - Area identifier
 * @return {text} Area name
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetAreaName (
  pId           uuid
) RETURNS       text
AS $$
  SELECT name FROM db.area WHERE id = pId;
$$ LANGUAGE sql STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- AreaTree --------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Fetch a recursive area tree starting from the given area, filtered by current scopes.
 * @param {uuid} pArea - Root area identifier
 * @return {SETOF AreaTree} Sorted hierarchical area records
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION AreaTree (
  pArea         uuid
) RETURNS       SETOF AreaTree
AS $$
  WITH RECURSIVE tree AS (
    SELECT *, ARRAY[row_number() OVER (ORDER BY level, sequence)] AS sortlist FROM Area WHERE id IS NOT DISTINCT FROM pArea
    UNION ALL
      SELECT a.*, array_append(t.sortlist, row_number() OVER (ORDER BY a.level, a.sequence))
        FROM Area a INNER JOIN tree t ON a.parent = t.id
    )
    SELECT *
      FROM tree
     WHERE scope IN (SELECT current_scopes())
     ORDER BY sortlist;
$$ LANGUAGE sql STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- AddMemberToArea -------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Adds a user to an area membership. Requires the 'include to group' ACL bit.
 * @param {uuid} pMember - User identifier
 * @param {uuid} pArea - Area identifier
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION AddMemberToArea (
  pMember       uuid,
  pArea         uuid
) RETURNS       void
AS $$
BEGIN
  IF session_user <> 'kernel' THEN
    IF NOT CheckAccessControlList(B'01000000000000000') THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  INSERT INTO db.member_area (area, member) VALUES (pArea, pMember) ON CONFLICT DO NOTHING;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- DeleteAreaForMember ---------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Removes an area membership for a user, or all areas if pArea is NULL.
 *        Requires the 'exclude from group' ACL bit.
 * @param {uuid} pMember - User identifier
 * @param {uuid} pArea - Area identifier (NULL = remove from all areas)
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION DeleteAreaForMember (
  pMember       uuid,
  pArea         uuid DEFAULT null
) RETURNS       void
AS $$
BEGIN
  IF session_user <> 'kernel' THEN
    IF NOT CheckAccessControlList(B'01000000000000000') THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  DELETE FROM db.member_area WHERE area = coalesce(pArea, area) AND member = pMember;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- DeleteMemberFromArea --------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Removes a member from an area, or all members if pMember is NULL.
 *        Requires the 'exclude from group' ACL bit.
 * @param {uuid} pArea - Area identifier
 * @param {uuid} pMember - User identifier (NULL = remove all members)
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION DeleteMemberFromArea (
  pArea         uuid,
  pMember       uuid DEFAULT null
) RETURNS       void
AS $$
BEGIN
  IF session_user <> 'kernel' THEN
    IF NOT CheckAccessControlList(B'01000000000000000') THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  DELETE FROM db.member_area WHERE area = pArea AND member = coalesce(pMember, member);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- SetArea ---------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Switches the active area for a session and persists it as the user's default.
 *        Validates that the user is a member of the target area.
 * @param {uuid} pArea - Target area identifier
 * @param {uuid} pMember - User identifier (defaults to current user)
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {void}
 * @throws AreaError if area does not exist
 * @throws UserNotMemberArea if user is not a member of the area
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SetArea (
  pArea         uuid,
  pMember       uuid DEFAULT current_userid(),
  pSession      varchar DEFAULT current_session()
) RETURNS       void
AS $$
DECLARE
  vUserName     text;
  vDepName      text;
BEGIN
  vDepName := GetAreaName(pArea);
  IF vDepName IS NULL THEN
    PERFORM AreaError();
  END IF;

  vUserName := GetUserName(pMember);
  IF vDepName IS NULL THEN
    PERFORM UserNotFound(pMember);
  END IF;

  IF NOT IsMemberArea(pArea, pMember) THEN
    PERFORM UserNotMemberArea(vUserName, vDepName);
  END IF;

  UPDATE db.session SET area = pArea WHERE code = pSession;
  UPDATE db.profile SET area = pArea WHERE userid = pMember AND scope = current_scope();
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- IsMemberArea ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Checks whether a user has access to an area (including inherited parent areas
 *        and group memberships).
 *
 * STABLE since 1.2.24: it only reads. Marked VOLATILE (the default) the planner
 * had to call it once per row wherever it stood in a WHERE clause with
 * constant arguments, and GetFileMask / CheckFileAccess — STABLE themselves —
 * were built on a volatile call.
 *
 * @param {uuid} pArea - Area identifier
 * @param {uuid} pMember - User or group identifier (defaults to current user)
 * @return {boolean} true if the user has area access
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION IsMemberArea (
  pArea         uuid,
  pMember       uuid DEFAULT current_userid()
) RETURNS       boolean
AS $$
DECLARE
  nCount        bigint;
BEGIN
  IF pArea IS NULL OR pMember IS NULL THEN
    RETURN false;
  END IF;

  WITH RECURSIVE area_tree(id, parent) AS (
    SELECT id, parent FROM db.area WHERE id = pArea
     UNION ALL
    SELECT a.id, a.parent
      FROM db.area a, area_tree t
     WHERE a.id = t.parent
  ) SELECT count(m.member) INTO nCount
      FROM db.member_area m INNER JOIN area_tree a ON m.area = a.id
       AND member IN (
         SELECT pMember
          UNION ALL
         SELECT userid FROM db.member_group WHERE member = pMember
       );

  RETURN coalesce(nCount, 0) <> 0;
END;
$$ LANGUAGE plpgsql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- SetDefaultArea --------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Persists the area as the user's default in the current scope profile.
 * @param {uuid} pArea - Area identifier (defaults to current area)
 * @param {uuid} pMember - User identifier (defaults to current user)
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SetDefaultArea (
  pArea         uuid DEFAULT current_area(),
  pMember       uuid DEFAULT current_userid()
) RETURNS       void
AS $$
BEGIN
  UPDATE db.profile SET area = pArea WHERE userid = pMember AND scope = current_scope();
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetDefaultArea --------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the user's default area from the current scope profile.
 *        Falls back to the guest area if no profile is found.
 * @param {uuid} pMember - User identifier (defaults to current user)
 * @return {uuid} Default area identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetDefaultArea (
  pMember       uuid DEFAULT current_userid()
) RETURNS       uuid
AS $$
DECLARE
  uArea         uuid;
BEGIN
  SELECT area INTO uArea FROM db.profile WHERE userid = pMember AND scope = current_scope();

  IF NOT FOUND THEN
    SELECT id INTO uArea FROM db.area WHERE scope = current_scope() AND type = '00000000-0000-4002-a000-000000000002'; -- guest
  END IF;

  RETURN uArea;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CreateInterface -------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Creates a new interface. Requires administrator role.
 * @param {text} pCode - Unique interface code
 * @param {text} pName - Interface display name
 * @param {text} pDescription - Description
 * @param {uuid} pId - Interface identifier (defaults to auto-generated)
 * @return {uuid} Newly created interface identifier
 * @throws ACCESS_DENIED if caller is not an administrator
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CreateInterface (
  pCode         text,
  pName         text,
  pDescription  text,
  pId           uuid DEFAULT gen_kernel_uuid('8')
) RETURNS       uuid
AS $$
DECLARE
  uId           uuid;
BEGIN
  IF session_user <> 'kernel' THEN
    IF NOT IsUserRole(GetGroup('administrator')) THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  INSERT INTO db.interface (id, code, name, description)
  VALUES (pId, pCode, pName, pDescription) RETURNING Id INTO uId;

  RETURN uId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- UpdateInterface -------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Updates an interface record. Requires administrator role.
 * @param {uuid} pId - Interface identifier
 * @param {text} pCode - New interface code
 * @param {text} pName - New display name
 * @param {text} pDescription - New description
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION UpdateInterface (
  pId           uuid,
  pCode         text DEFAULT null,
  pName         text DEFAULT null,
  pDescription  text DEFAULT null
) RETURNS       void
AS $$
BEGIN
  IF session_user <> 'kernel' THEN
    IF NOT IsUserRole(GetGroup('administrator')) THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  UPDATE db.interface
     SET code = coalesce(pCode, code),
         name = coalesce(pName, name),
         description = CheckNull(coalesce(pDescription, description, ''))
   WHERE Id = pId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- DeleteInterface -------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Deletes an interface. Requires administrator role.
 * @param {uuid} pId - Interface identifier
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION DeleteInterface (
  pId           uuid
) RETURNS       void
AS $$
BEGIN
  IF session_user <> 'kernel' THEN
    IF NOT IsUserRole(GetGroup('administrator')) THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  DELETE FROM db.interface WHERE Id = pId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- AddMemberToInterface --------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Adds a user to an interface membership. Requires the 'include to group' ACL bit.
 * @param {uuid} pMember - User identifier
 * @param {uuid} pInterface - Interface identifier
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION AddMemberToInterface (
  pMember       uuid,
  pInterface    uuid
) RETURNS       void
AS $$
BEGIN
  IF session_user <> 'kernel' THEN
    IF NOT CheckAccessControlList(B'00000001000000000') THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  INSERT INTO db.member_interface (interface, member) VALUES (pInterface, pMember) ON CONFLICT DO NOTHING;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- DeleteInterfaceForMember ----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Removes interface membership for a user, or all interfaces if pInterface is NULL.
 * @param {uuid} pMember - User identifier
 * @param {uuid} pInterface - Interface identifier (NULL = remove from all interfaces)
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION DeleteInterfaceForMember (
  pMember       uuid,
  pInterface    uuid DEFAULT null
) RETURNS       void
AS $$
BEGIN
  IF session_user <> 'kernel' THEN
    IF NOT CheckAccessControlList(B'00000010000000000') THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  DELETE FROM db.member_interface WHERE interface = coalesce(pInterface, interface) AND member = pMember;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- DeleteMemberFromInterface ---------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Removes a member from an interface, or all members if pMember is NULL.
 * @param {uuid} pInterface - Interface identifier
 * @param {uuid} pMember - User identifier (NULL = remove all members)
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION DeleteMemberFromInterface (
  pInterface    uuid,
  pMember       uuid DEFAULT null
) RETURNS       void
AS $$
BEGIN
  IF session_user <> 'kernel' THEN
    IF NOT CheckAccessControlList(B'00000010000000000') THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  DELETE FROM db.member_interface WHERE interface = pInterface AND member = coalesce(pMember, member);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetInterface ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Resolve an interface code to its identifier.
 * @param {text} pCode - Interface code
 * @return {uuid} Interface identifier, or NULL if not found
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetInterface (
  pCode         text
) RETURNS       uuid
AS $$
  SELECT id FROM db.interface WHERE code = pCode;
$$ LANGUAGE sql STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetInterfaceName ------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve an interface name by its identifier.
 * @param {uuid} pId - Interface identifier
 * @return {text} Interface name
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetInterfaceName (
  pId           uuid
) RETURNS       text
AS $$
  SELECT name FROM db.interface WHERE id = pId;
$$ LANGUAGE sql STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- SetInterface ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Switches the active interface for a session. Validates user membership.
 * @param {uuid} pInterface - Target interface identifier
 * @param {uuid} pMember - User identifier (defaults to current user)
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {void}
 * @throws InterfaceError if interface does not exist
 * @throws UserNotMemberInterface if user is not a member of the interface
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SetInterface (
  pInterface    uuid,
  pMember       uuid DEFAULT current_userid(),
  pSession      varchar DEFAULT current_session()
) RETURNS       void
AS $$
DECLARE
  vUserName     text;
  vInterface    text;
BEGIN
  vInterface := GetInterfaceName(pInterface);
  IF vInterface IS NULL THEN
    PERFORM InterfaceError();
  END IF;

  vUserName := GetUserName(pMember);
  IF vUserName IS NULL THEN
    PERFORM UserNotFound(pMember);
  END IF;

  IF NOT IsMemberInterface(pInterface, pMember) THEN
    PERFORM UserNotMemberInterface(vUserName, vInterface);
  END IF;

  UPDATE db.session SET interface = pInterface WHERE code = pSession;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- IsMemberInterface -----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Checks whether a user has access to an interface (including group memberships).
 * @param {uuid} pInterface - Interface identifier
 * @param {uuid} pMember - User or group identifier (defaults to current user)
 * @return {boolean} true if the user has interface access
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION IsMemberInterface (
  pInterface    uuid,
  pMember       uuid DEFAULT current_userid()
) RETURNS       boolean
AS $$
DECLARE
  nCount        bigint;
BEGIN
  IF pInterface IS NULL OR pMember IS NULL THEN
    RETURN false;
  END IF;

  SELECT count(member) INTO nCount
    FROM db.member_interface
   WHERE interface = pInterface
     AND member IN (
       SELECT pMember
        UNION ALL
       SELECT userid FROM db.member_group WHERE member = pMember
     );

  RETURN coalesce(nCount, 0) <> 0;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- SetDefaultInterface ---------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Persists the interface as the user's default in the current scope profile.
 * @param {uuid} pInterface - Interface identifier (defaults to current interface)
 * @param {uuid} pMember - User identifier (defaults to current user)
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SetDefaultInterface (
  pInterface    uuid DEFAULT current_interface(),
  pMember       uuid DEFAULT current_userid()
) RETURNS       void
AS $$
BEGIN
  UPDATE db.profile SET interface = pInterface WHERE userid = pMember AND scope = current_scope();
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetDefaultInterface ---------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Retrieve the user's default interface from the current scope profile.
 *        Falls back to the guest interface if no profile is found.
 * @param {uuid} pMember - User identifier (defaults to current user)
 * @return {uuid} Default interface identifier
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetDefaultInterface (
  pMember       uuid DEFAULT current_userid()
) RETURNS       uuid
AS $$
DECLARE
  uInterface    uuid;
BEGIN
  SELECT interface INTO uInterface FROM db.profile WHERE userid = pMember AND scope = current_scope();

  IF NOT FOUND THEN
    uInterface := '00000000-0000-4004-a000-000000000003'::uuid;
  END IF;

  RETURN uInterface;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CheckOffline ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Marks users as offline if their sessions have not been updated within the given interval.
 * @param {interval} pOffTime - Inactivity threshold (defaults to '5 minute'). Must be
 *        longer than a minute: UpdateSessionStats writes the activity
 *        of a session once a minute
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CheckOffline (
  pOffTime      interval DEFAULT '5 minute'
) RETURNS       void
AS $$
DECLARE
  r             record;
BEGIN
  FOR r IN
    SELECT userid
      FROM db.session s INNER JOIN db.user u ON s.userid = u.id
     WHERE userid <> current_userid()
       AND updated < now() - pOffTime
       AND status & B'0010' = B'0010'
     GROUP BY userid
  LOOP
    UPDATE db.user SET status = set_bit(set_bit(status, 3, 1), 2, 0) WHERE id = r.userid;
    UPDATE db.profile SET state = B'000' WHERE userid = r.userid AND scope = current_scope();
  END LOOP;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CheckSession ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Cleans up stale sessions: signs out sessions older than pOffTime,
 *        web-* sessions older than 10 days, and all python-* agent sessions.
 * @param {interval} pOffTime - Inactivity threshold (defaults to '3 month')
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CheckSession (
  pOffTime      interval DEFAULT '3 month'
) RETURNS       void
AS $$
DECLARE
  r             record;
BEGIN
  FOR r IN
    SELECT code
      FROM Session
     WHERE username NOT IN (session_user, 'admin')
       AND code IS DISTINCT FROM current_session()
       AND input_last < Now() - pOffTime
  LOOP
    PERFORM SignOut(r.code);
  END LOOP;

  FOR r IN
    SELECT code
      FROM Session
     WHERE username LIKE 'web-%'
       AND code IS DISTINCT FROM current_session()
       AND input_last < Now() - INTERVAL '10 day'
     LIMIT 5000
  LOOP
    PERFORM SignOut(r.code);
  END LOOP;

  FOR r IN
    SELECT code
      FROM db.session
     WHERE code IS DISTINCT FROM current_session()
       AND agent LIKE 'python-%'
  LOOP
    PERFORM SignOut(r.code);
  END LOOP;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- AUTHENTICATE ----------------------------------------------------------------
--------------------------------------------------------------------------------

--------------------------------------------------------------------------------
-- CheckPassword ---------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Verifies a user's password against the stored bcrypt hash.
 *        Sets an error message with the result.
 * @param {uuid} pUserId - User identifier
 * @param {text} pPassword - Password to verify
 * @return {boolean} true if the password matches
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CheckPassword (
  pUserId       uuid,
  pPassword     text
) RETURNS       boolean
AS $$
DECLARE
  passed        boolean;
BEGIN
  SELECT (pswhash = crypt(pPassword, pswhash)) INTO passed
    FROM db.user
   WHERE id = pUserId;

  IF FOUND THEN
    IF passed THEN
      PERFORM SetErrorMessage('Success.');
    ELSE
      PERFORM SetErrorMessage('Password verification failed.');
    END IF;
  ELSE
    PERFORM SetErrorMessage('User not found.');
  END IF;

  RETURN coalesce(passed, false);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, public, pg_temp;

--------------------------------------------------------------------------------
-- CheckPassword ---------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Verify a password by username.
 * @param {text} pRoleName - Username
 * @param {text} pPassword - Password to verify
 * @return {boolean} true if the password matches
 * @see CheckPassword(uuid, text)
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CheckPassword (
  pRoleName     text,
  pPassword     text
) RETURNS       boolean
AS $$
BEGIN
  RETURN CheckPassword(GetUser(pRoleName), pPassword);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- TokenValidation -------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Validates a JWT token: verifies signature, checks expiry, and confirms audience ownership.
 * @param {text} pToken - JWT token string to validate
 * @return {jsonb} Decoded JWT payload on success
 * @throws IssuerNotFound if the issuer is not configured
 * @throws AudienceNotFound if the audience is not found
 * @throws TokenError if the signature is invalid
 * @throws TokenExpired if the token has expired
 * @throws TokenBelong if the token does not belong to the expected audience
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION TokenValidation (
  pToken        text
) RETURNS       jsonb
AS $$
DECLARE
  r             record;

  payload       jsonb;

  vHash         text;
  vSecret       text;

  iss           text;
  aud           text;

  nOauth2       bigint;
  nProvider     integer;
  nAudience     integer;

  belong        boolean;
BEGIN
  SELECT convert_from(url_decode(data[2]), 'utf8')::jsonb INTO payload FROM regexp_split_to_array(pToken, '\.') data;

  iss := payload->>'iss';

  SELECT i.provider INTO nProvider FROM oauth2.issuer i WHERE i.code = iss;

  IF NOT FOUND THEN
    PERFORM IssuerNotFound(coalesce(iss, 'null'));
  END IF;

  aud := payload->>'aud';

  SELECT a.id, a.secret INTO nAudience, vSecret FROM oauth2.audience a WHERE a.provider = nProvider AND a.code = aud;

  IF NOT FOUND THEN
    PERFORM AudienceNotFound();
  END IF;

  SELECT * INTO r FROM verify(pToken, vSecret);

  IF NOT coalesce(r.valid, false) THEN
    PERFORM TokenError();
  END IF;

  vHash := GetTokenHash(pToken, GetSecretKey());

  SELECT h.oauth2 INTO nOauth2
    FROM db.token t INNER JOIN db.token_header h ON h.id = t.header
   WHERE t.hash = vHash
     AND t.validFromDate <= Now()
     AND t.validtoDate > Now();

  IF NOT FOUND THEN
    PERFORM TokenExpired();
  END IF;

  SELECT (audience = nAudience) INTO belong FROM db.oauth2 WHERE id = nOauth2;

  IF NOT coalesce(belong, false) THEN
    PERFORM TokenBelong();
  END IF;

  RETURN payload;
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- RefreshToken ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Refreshes an access token: if still valid returns it, otherwise exchanges the refresh token.
 * @param {text} pToken - Current JWT access token
 * @param {text} pRefresh - Refresh token
 * @return {json} Token set JSON or error object
 * @throws IssuerNotFound, AudienceNotFound, TokenError, TokenExpired, TokenBelong on validation failure
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION RefreshToken (
  pToken        text,
  pRefresh      text
) RETURNS       json
AS $$
DECLARE
  r             record;

  payload       jsonb;
  token         jsonb;

  vHash         text;
  vSecret       text;

  iss           text;
  aud           text;

  nOauth2       bigint;
  nProvider     integer;
  nAudience     integer;

  belong        boolean;

  expires_in    double precision;

  dtValidToDate timestamptz;
BEGIN
  IF pRefresh IS NULL THEN
    RETURN json_build_object('error', json_build_object('code', 400, 'error', 'invalid_request', 'message', 'Missing parameter: refresh_token'));
  END IF;

  SELECT convert_from(url_decode(data[2]), 'utf8')::jsonb INTO payload FROM regexp_split_to_array(pToken, '\.') data;

  iss := payload->>'iss';

  SELECT i.provider INTO nProvider FROM oauth2.issuer i WHERE i.code = iss;

  IF NOT FOUND THEN
    PERFORM IssuerNotFound(coalesce(iss, 'null'));
  END IF;

  aud := payload->>'aud';

  SELECT a.id, a.secret INTO nAudience, vSecret FROM oauth2.audience a WHERE a.provider = nProvider AND a.code = aud;

  IF NOT FOUND THEN
    PERFORM AudienceNotFound();
  END IF;

  SELECT * INTO r FROM verify(pToken, vSecret);

  IF NOT coalesce(r.valid, false) THEN
    PERFORM TokenError();
  END IF;

  vHash := GetTokenHash(pToken, GetSecretKey());

  SELECT h.oauth2, t.validtodate INTO nOauth2, dtValidToDate
    FROM db.token t INNER JOIN db.token_header h ON h.id = t.header
   WHERE t.hash = vHash;

  IF NOT FOUND THEN
    PERFORM TokenExpired();
  END IF;

  SELECT (audience = nAudience) INTO belong FROM db.oauth2 WHERE id = nOauth2;

  IF NOT coalesce(belong, false) THEN
    PERFORM TokenBelong();
  END IF;

  IF dtValidToDate > Now() THEN
    expires_in := trunc(extract(EPOCH FROM dtValidToDate)) - trunc(extract(EPOCH FROM Now()));

    token := jsonb_build_object('session', payload->>'sub', 'access_token', pToken, 'token_type', 'Bearer', 'expires_in', expires_in);

    IF NULLIF(pRefresh, '') IS NOT NULL THEN
      token := token || jsonb_build_object('refresh_token', pRefresh);
    END IF;

    RETURN token;
  END IF;

  RETURN UpdateToken(nAudience, NULLIF(pRefresh, ''));
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- ValidSession ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Validates a session by checking its password key hash.
 *        Sets an error message with the result.
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {boolean} true if the session is valid
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION ValidSession (
  pSession      varchar DEFAULT current_session()
) RETURNS       boolean
AS $$
DECLARE
  passed        boolean;
BEGIN
  SELECT (pwkey = crypt(StrPwKey(suid, secret, created), pwkey)) INTO passed
    FROM db.session
   WHERE code = pSession;

  IF FOUND THEN
    IF coalesce(passed, false) THEN
      PERFORM SetErrorMessage('Success.');
    ELSE
      PERFORM SetErrorMessage('Session code verification failed.');
    END IF;
  ELSE
    PERFORM SetErrorMessage('Session code not found.');
  END IF;

  RETURN coalesce(passed, false);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, public, pg_temp;

--------------------------------------------------------------------------------
-- ValidSecret -----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Validates a session secret by comparing it with the stored secret.
 *        Sets an error message with the result.
 * @param {text} pSecret - Secret to validate
 * @param {varchar} pSession - Session code (defaults to current session)
 * @return {boolean} true if the secret matches
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION ValidSecret (
  pSecret       text,
  pSession      varchar DEFAULT current_session()
) RETURNS       boolean
AS $$
DECLARE
  passed        boolean;
BEGIN
  SELECT (pSecret = secret) INTO passed
    FROM db.session
   WHERE code = pSession;

  IF FOUND THEN
    IF coalesce(passed, false) THEN
      PERFORM SetErrorMessage('Success.');
    ELSE
      PERFORM SetErrorMessage('Session secret verification failed.');
    END IF;
  ELSE
    PERFORM SetErrorMessage('Session code not found.');
  END IF;

  RETURN coalesce(passed, false);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION UpdateSessionUserStats ---------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Marks the user online and records the last input and IP in the profile.
 *        A row another transaction holds is skipped, never waited for. The
 *        user row is written only when its online bits are not set yet.
 * @param {uuid} pUserId - User identifier
 * @param {uuid} pScope - Scope of the profile
 * @param {inet} pHost - Client IP address
 * @return {void}
 * @since 1.2.57
 */
CREATE OR REPLACE FUNCTION UpdateSessionUserStats (
  pUserId       uuid,
  pScope        uuid,
  pHost         inet DEFAULT null
)
RETURNS         void
AS $$
BEGIN
  -- Session requests may later record a failed password. Take the same
  -- writer lock first, keeping activity updates non-blocking.
  IF NOT pg_try_advisory_xact_lock(hashtextextended(pUserId::text, 9002)) THEN
    RETURN;
  END IF;

  PERFORM FROM db.user
    WHERE id = pUserId AND (get_bit(status, 2) = 0 OR get_bit(status, 3) = 1)
      FOR NO KEY UPDATE SKIP LOCKED;

  IF FOUND THEN
    UPDATE db.user SET status = set_bit(set_bit(status, 3, 0), 2, 1) WHERE id = pUserId;
  END IF;

  PERFORM FROM db.profile WHERE userid = pUserId AND scope = pScope FOR NO KEY UPDATE SKIP LOCKED;

  IF FOUND THEN
    UPDATE db.profile
       SET input_last = now(),
           lc_ip = coalesce(pHost, lc_ip)
     WHERE userid = pUserId AND scope = pScope;
  END IF;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION UpdateSessionStats -------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Updates session activity statistics: marks user as online, updates last input time and IP.
 *
 *        Written at most once a minute, so most requests only read. The marks
 *        of the user and the profile are written at once when the user does
 *        not read online, the address changed, or the connection state is
 *        empty while an address is known (after CheckOffline, or after the
 *        first request from a new address: the state counts the sessions at
 *        the address, and the session takes it after the profile). The session
 *        is written at once when its agent or host changed. Readers of
 *        db.profile.input_last and db.session.updated may therefore see a time
 *        up to a minute old. Re-authentication (SessionIn with a salt) has no
 *        such limit.
 *
 *        Statistics, not state, and written at the end of a request whose own
 *        work may already hold rows of the same user (SetArea and SetLocale take
 *        the session, then the profile). Waiting here for a row another
 *        request holds closes a cycle — user → profile → session against the
 *        order the request's work took — and PostgreSQL answers 40P01 to one
 *        of them. So a row another transaction holds is skipped, not waited
 *        for, and the next request of the user writes it again. The holder is
 *        usually a request of the same user, but may be CheckOffline or
 *        SessionOut writing the opposite: the user then reads offline until
 *        the next request. A row this transaction already holds is not
 *        skipped. The user row is written only when its online bits are not
 *        set yet. One wait remains: when the session has been idle for over
 *        an hour, the trigger rotates its token (a unique key), and the
 *        update waits for a transaction adding a listener to the session.
 *
 *        A session or a profile this transaction has already stamped
 *        (SessionIn with a salt, on the authentication request) is not written
 *        again, whatever changed: a second write of one row re-checks its
 *        foreign keys and waits for the user row, which a change of e-mail or
 *        phone holds while it goes on to the profile and the sessions.
 * @param {varchar} pSession - Session code
 * @param {text} pAgent - User-Agent string
 * @param {inet} pHost - Client IP address
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION UpdateSessionStats (
  pSession      varchar,
  pAgent        text DEFAULT null,
  pHost         inet DEFAULT null
)
RETURNS         void
AS $$
DECLARE
  uUserId       uuid;
  uScope        uuid;
BEGIN
  SELECT s.userid, a.scope INTO uUserId, uScope
    FROM db.session s INNER JOIN db.area a ON s.area = a.id
   WHERE s.code = pSession;

  IF FOUND THEN
    PERFORM FROM db.user u LEFT JOIN db.profile p ON p.userid = u.id AND p.scope = uScope
      WHERE u.id = uUserId
        AND p.input_last IS DISTINCT FROM now()
        AND (get_bit(u.status, 2) = 0 OR get_bit(u.status, 3) = 1
             OR p.input_last IS NULL
             OR p.input_last < now() - INTERVAL '1 minute'
             OR p.lc_ip IS DISTINCT FROM coalesce(pHost, p.lc_ip)
             OR (p.state = B'000' AND p.lc_ip IS NOT NULL));

    IF FOUND THEN
      PERFORM UpdateSessionUserStats(uUserId, uScope, pHost);
    END IF;

    PERFORM FROM db.session
      WHERE code = pSession
        AND updated <> now()
        AND (updated < now() - INTERVAL '1 minute'
             OR agent <> coalesce(pAgent, agent)
             OR host IS DISTINCT FROM coalesce(pHost, host))
        FOR NO KEY UPDATE SKIP LOCKED;

    IF FOUND THEN
      UPDATE db.session
         SET updated = now(),
             agent = coalesce(pAgent, agent),
             host = coalesce(pHost, host)
       WHERE code = pSession;
    END IF;
  END IF;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION CheckSessionUser ---------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Whether a user may still act through a session: exists, not locked,
 *        password not expired, host allowed. Raises the same errors SessionIn
 *        always raised; answers nothing on success.
 *
 *        Locked means by an administrator (UserLock, status bit 1). The temporary
 *        lock SignInFailed sets after failed sign-ins (lock_date ahead of now)
 *        refuses the password only, in Login and api.su: an open session goes on.
 *
 *        Split out of SessionIn so that a caller which skips the costly session
 *        key check (ValidSession runs crypt()) on a connection that already
 *        carries the user — daemon.observer, once per event — still refuses a
 *        user locked or expired since then.
 *
 *        A refusal by the IP table is ERR-401-009 here, not the ERR-400-044 of
 *        a password login: the session exists and cannot be used from this
 *        address, which is an authentication failure a client must act on.
 *
 * @param {uuid} pUserId - User identifier
 * @param {inet} pHost - Client IP address
 * @return {void}
 * @throws LoginError, UserLockError, PasswordExpired, SessionIpTableError
 * @see SessionIn
 * @since 1.2.26
 */
CREATE OR REPLACE FUNCTION CheckSessionUser (
  pUserId       uuid,
  pHost         inet DEFAULT null
) RETURNS       void
AS $$
DECLARE
  up            db.user%rowtype;
BEGIN
  SELECT * INTO up FROM db.user WHERE id = pUserId;

  IF NOT FOUND THEN
    PERFORM LoginError();
  END IF;

  IF get_bit(up.status, 1) = 1 THEN
    PERFORM UserLockError();
  END IF;

  -- lock_date is not read here. UserLock stamps it with now() — "locked since" —
  -- and sets status bit 1, which the check just above catches. SignInFailed writes
  -- a time ahead — "no password until" — and sets no bit: that one is for Login
  -- and api.su, which check a password.

  IF get_bit(up.status, 0) = 1 THEN
    PERFORM PasswordExpired();
  END IF;

  IF up.expiry_date IS NOT NULL AND up.expiry_date <= now() THEN
    PERFORM PasswordExpired();
  END IF;

  IF NOT CheckIPTable(up.id, pHost) THEN
    PERFORM SessionIpTableError(pHost);
  END IF;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION SessionIn ----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Resumes a session by session key. Validates the session, checks user status and IP,
 *        updates session stats, and returns the current authorization token.
 *
 *        With a salt the session row is written first, and no user or profile
 *        row is waited for after it. A change of the session context takes the
 *        session, then the profile (SetArea, SetLocale), so waiting for
 *        the user or the profile here would close a cycle with it (40P01). The
 *        session is written once: a second write of the same row in one
 *        transaction re-checks its foreign keys, which waits for the user row.
 *
 *        The write may wait for a transaction holding the session. The marks
 *        follow the row as written: none for a session closed meanwhile, else
 *        the user and the scope the session has by then.
 * @param {varchar} pSession - Session code
 * @param {text} pAgent - User-Agent string
 * @param {inet} pHost - Client IP address
 * @param {text} pSalt - New authentication salt (if provided, refreshes the session)
 * @return {text} Authorization token, or NULL on failure (call GetErrorMessage for details)
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SessionIn (
  pSession      varchar,
  pAgent        text DEFAULT null,
  pHost         inet DEFAULT null,
  pSalt         text DEFAULT null
)
RETURNS         text
AS $$
DECLARE
  up            db.user%rowtype;

  uUserId       uuid;
  uArea         uuid;
  uScope        uuid;

  nToken        bigint;
  nOAuth2       bigint;

  nAudience     integer;
BEGIN
  IF ValidSession(pSession) THEN

    SELECT oauth2, token, userid INTO nOAuth2, nToken, uUserId
      FROM db.session
     WHERE code = pSession;

    SELECT * INTO up FROM db.user WHERE id = uUserId;

    PERFORM CheckSessionUser(uUserId, pHost);

    SELECT audience INTO nAudience FROM db.oauth2 WHERE id = nOAuth2;

    PERFORM SetCurrentSession(pSession);
    PERFORM SetCurrentUserId(up.id);
    PERFORM SetOAuth2ClientId(GetAudienceCode(nAudience));
    PERFORM SetAccessMode(NOT IsUserRole(GetGroup('administrator'), uUserId));
    PERFORM SetNotificationMode(true);

    IF pSalt IS NOT NULL THEN
      UPDATE db.session
         SET updated = now(),
             agent = coalesce(pAgent, agent),
             host = coalesce(pHost, host),
             salt = coalesce(pSalt, salt)
       WHERE code = pSession
      RETURNING token, area, userid INTO nToken, uArea, uUserId;

      IF FOUND THEN
        SELECT scope INTO uScope FROM db.area WHERE id = uArea;
        PERFORM UpdateSessionUserStats(uUserId, uScope, pHost);
      END IF;
    END IF;

    RETURN GetToken(nToken);
  END IF;

  RETURN null;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION IsSystemContextLogin -----------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Whether the login or logout in progress is the system client of a
 *        system context. Both must hold: EnterSystemContext() or
 *        LeaveSystemContext() has raised the transaction-local setting
 *        context.system_login, and the user is a client of the 'system'
 *        application. The setting alone changes nothing for any other user.
 * @param {text} pRoleName - Username (login)
 * @return {boolean}
 * @see EnterSystemContext
 * @since 1.2.57
 */
CREATE OR REPLACE FUNCTION IsSystemContextLogin (
  pRoleName     text
) RETURNS       boolean
AS $$
BEGIN
  IF current_setting('context.system_login', true) IS DISTINCT FROM 'on' THEN
    RETURN false;
  END IF;

  PERFORM FROM oauth2.audience a
    WHERE a.application = GetApplication('system') AND lower(a.code) = lower(pRoleName);

  RETURN FOUND;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   STABLE
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- AuthenticateError -----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Raise an authentication error that carries a machine-readable reason in
 *        its DETAIL. What was set in the session before the error is rolled back
 *        with it; the DETAIL reaches the handler, which passes it to SetErrorReason.
 *        Here and not in the module exception: an update loads that one after this,
 *        and the callers below must not run without it.
 * @param {text} pMessage - Explanation of the authentication failure
 * @param {text} pReason - Reason code, or NULL for none
 * @return {void}
 * @since 1.2.77
 * @see AuthenticateError, SetErrorReason
 */
CREATE OR REPLACE FUNCTION AuthenticateError (
  pMessage    text,
  pReason     text
) RETURNS     void
AS $$
BEGIN
  IF pReason IS NULL THEN
    PERFORM AuthenticateError(pMessage);
  END IF;

  RAISE EXCEPTION '%', format(GetExceptionStr(401, 2), pMessage) USING DETAIL = pReason;
END;
$$ LANGUAGE plpgsql;

--------------------------------------------------------------------------------
-- LoginError ------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Raise the error of LoginError with a machine-readable reason.
 * @param {text} pReason - Reason code: 'wrong_password' when the password was checked
 *        and did not match
 * @return {void}
 * @since 1.2.77
 * @see LoginError, AuthenticateError
 */
CREATE OR REPLACE FUNCTION LoginError (
  pReason     text
) RETURNS     void
AS $$
BEGIN
  PERFORM AuthenticateError(GetResource(GetExceptionUUID(401, 3)), pReason);
END;
$$ LANGUAGE plpgsql;

--------------------------------------------------------------------------------
-- Login -----------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Authenticates a user by username and password. Creates a new session,
 *        checks all pre-conditions (lock, expiry, IP), and logs the event.
 *
 *        The login of a system context writes no login marks (the online bits
 *        and lock date of the user, the counters, last input and IP of the
 *        profile). They would be held until COMMIT, and every system context
 *        is a login of one account: each would queue behind the longest open
 *        transaction holding one, and a transaction that held a row of its own
 *        before entering would close a cycle with one that took the same row
 *        after (40P01). Such a login therefore does not serialise callers: work
 *        that must not run twice at once has to lock what it reads.
 * @param {bigint} pOAuth2 - OAuth 2.0 session parameters identifier
 * @param {text} pRoleName - Username (login)
 * @param {text} pPassword - Password
 * @param {text} pAgent - User-Agent string
 * @param {inet} pHost - Client IP address
 * @return {text} Session code, or NULL on failure (call GetErrorMessage for details)
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION Login (
  pOAuth2       bigint,
  pRoleName     text,
  pPassword     text,
  pAgent        text DEFAULT null,
  pHost         inet DEFAULT null
) RETURNS       text
AS $$
DECLARE
  up            db.user%rowtype;

  uArea         uuid;
  uScope        uuid;
  uLocale       uuid;
  uInterface    uuid;

  nAudience     integer DEFAULT null;
  vSession      text DEFAULT null;
BEGIN
  IF NULLIF(pRoleName, '') IS NULL THEN
    PERFORM LoginError();
  END IF;

  IF NULLIF(pPassword, '') IS NULL THEN
    PERFORM LoginError();
  END IF;

  SELECT * INTO up FROM db.user WHERE type = 'U' AND lower(username) = lower(pRoleName);

  IF NOT FOUND THEN
    PERFORM LoginError();
  END IF;

  IF NOT CheckAccessControlList(B'00000000000000001', up.id) THEN
    PERFORM AccessDenied();
  END IF;

  IF get_bit(up.status, 1) = 1 THEN
    PERFORM UserLockError();
  END IF;

  PERFORM CheckSignInLock(up.id, pHost);

  IF get_bit(up.status, 0) = 1 THEN
    PERFORM PasswordExpired();
  END IF;

  IF up.expiry_date IS NOT NULL AND up.expiry_date <= now() THEN
    PERFORM PasswordExpired();
  END IF;

  IF NOT CheckIPTable(up.id, pHost) OR
     (pHost <<= '::ffff:0:0/96'::inet AND CheckIPTable(up.id, 'D', SignInHost(pHost))) THEN
    PERFORM LoginIPTableError(pHost);
  END IF;

  IF CheckPassword(pRoleName, pPassword) THEN

    IF NOT IsSystemContextLogin(up.username) THEN
      PERFORM pg_advisory_xact_lock(hashtextextended(up.id::text, 9002));
      PERFORM FROM db.user WHERE id = up.id FOR NO KEY UPDATE;
    END IF;

    PERFORM CheckSessionLimit(up.id);

    uScope := CheckUserProfile(pOAuth2, up.id);

    SELECT locale, area, interface INTO uLocale, uArea, uInterface FROM db.profile WHERE userid = up.id AND scope = uScope;

    IF NOT FOUND THEN
      RAISE EXCEPTION '[%] [%] Not found scope: %', pOAuth2, pRoleName, uScope;
    END IF;

    INSERT INTO db.session (oauth2, userid, locale, area, interface, scope, agent, host)
    VALUES (pOAuth2, up.id, uLocale, uArea, uInterface, uScope, pAgent, pHost)
    RETURNING code INTO vSession;

    IF vSession IS NULL THEN
      PERFORM AccessDenied();
    END IF;

    SELECT audience INTO nAudience FROM db.oauth2 WHERE id = pOAuth2;

    PERFORM SetCurrentSession(vSession);
    PERFORM SetCurrentUserId(up.id);
    PERFORM SetOAuth2ClientId(GetAudienceCode(nAudience));
    PERFORM SetAccessMode(NOT IsUserRole(GetGroup('administrator'), up.id));
    PERFORM SetNotificationMode(true);

    IF NOT IsSystemContextLogin(up.username) THEN
      UPDATE db.user SET status = set_bit(set_bit(status, 3, 0), 2, 1),
             lock_date = CASE WHEN lock_date >= now() THEN lock_date END
       WHERE id = up.id;

      -- A successful password clears only this network's history.
      DELETE FROM db.signin_failure
       WHERE userid = up.id AND network = SignInNetwork(SignInHost(pHost));

      UPDATE db.profile
         SET (input_error, input_error_last) =
             (SELECT coalesce(sum(failures), 0), max(attempts[cardinality(attempts)])
                FROM db.signin_failure WHERE userid = up.id),
             input_count = input_count + CASE WHEN scope = uScope THEN 1 ELSE 0 END,
             input_last = CASE WHEN scope = uScope THEN now() ELSE input_last END,
             lc_ip = CASE WHEN scope = uScope THEN pHost ELSE lc_ip END
       WHERE userid = up.id AND (scope = uScope OR input_error <> 0 OR input_error_last IS NOT NULL);
    END IF;

    PERFORM DoLogin(up.id);

  ELSE

    PERFORM SetCurrentSession(null);
    PERFORM SetCurrentUserId(null);
    PERFORM SetOAuth2ClientId(null);

    PERFORM LoginError('wrong_password');

  END IF;

  INSERT INTO db.log (type, code, scope, username, session, event, text)
  VALUES ('M', 6010, 'auth', pRoleName, vSession, 'login', 'User logged in.');

  RETURN vSession;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- SignIn ----------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Safe login wrapper: calls Login and catches exceptions.
 *        On failure, records it (SignInFailed): the account counter and lock,
 *        and the block of the address. GetErrorReason then answers
 *        'wrong_password' if the password was checked and did not match, and
 *        NULL after any other refusal.
 * @param {bigint} pOAuth2 - OAuth 2.0 session parameters identifier
 * @param {text} pRoleName - Username (login)
 * @param {text} pPassword - Password
 * @param {text} pAgent - User-Agent string
 * @param {inet} pHost - Client IP address
 * @return {text} Session code, or NULL on failure (call GetErrorMessage for details)
 * @see Login
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SignIn (
  pOAuth2       bigint,
  pRoleName     text,
  pPassword     text,
  pAgent        text DEFAULT null,
  pHost         inet DEFAULT null
) RETURNS       text
AS $$
DECLARE
  vClient       text;
  vMessage      text;
  vDetail       text;
  vContext      text;
BEGIN
  PERFORM SetErrorMessage('Success.');
  PERFORM SetErrorReason(null);

  -- Inside a client request the address is the one the transport gave
  -- (SetClientHost), not one the caller passed along: a sign-in nested in
  -- another route must not choose the address it is checked and counted by.
  vClient := NULLIF(current_setting('daemon.client_host', true), '');

  IF vClient IS NOT NULL THEN
    BEGIN
      pHost := vClient::inet;
    EXCEPTION
    WHEN others THEN
      pHost := null;  -- CheckIPTable reads the setting itself and refuses
    END;
  END IF;

  -- expired automatic address blocks go before Login checks the deny list
  PERFORM SignInUnblock(pRoleName);

  BEGIN
    RETURN Login(pOAuth2, pRoleName, pPassword, pAgent, pHost);
  EXCEPTION
  WHEN others THEN
    GET STACKED DIAGNOSTICS vMessage = MESSAGE_TEXT, vDetail = PG_EXCEPTION_DETAIL, vContext = PG_EXCEPTION_CONTEXT;

    PERFORM SetErrorMessage(vMessage);
    PERFORM SetErrorReason(CASE WHEN vDetail = 'wrong_password' THEN vDetail END);

    PERFORM SetCurrentSession(null);
    PERFORM SetCurrentUserId(null);
    PERFORM SetOAuth2ClientId(null);

    PERFORM SignInFailed(pRoleName, pHost, vMessage);

    INSERT INTO db.log (type, code, scope, username, event, text)
    VALUES ('D', 9001, 'auth', coalesce(pRoleName, session_user), 'context', vContext);

    RETURN null;
  END;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- SignInHost ------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief The client address a sign-in attempt is counted and blocked by.
 *        Inside a client request — the client host of the request
 *        (SetClientHost), whatever the caller passed; outside one — the given
 *        host. NULL when it is not known, and for the unspecified address that
 *        stands in for a missing one: such an attempt is not counted by
 *        address, and no deny entry is written for it.
 * @param {inet} pHost - Client IP address, as the caller of SignIn passed it
 * @return {inet} - Single-host address, or NULL
 * @see SignInFailed, SetClientHost, UnspecifiedHost
 * @since 1.2.63
 */
CREATE OR REPLACE FUNCTION SignInHost (
  pHost         inet
) RETURNS       inet
AS $$
DECLARE
  vClient       text;
  vHost         inet;
BEGIN
  vClient := NULLIF(current_setting('daemon.client_host', true), '');

  IF vClient IS NOT NULL THEN
    vHost := vClient::inet;
  ELSE
    vHost := pHost;
  END IF;

  vHost := host(vHost)::inet;
  IF vHost <<= '::ffff:0:0/96'::inet THEN
    vHost := '0.0.0.0'::inet + (vHost - '::ffff:0:0'::inet);
  END IF;

  IF vHost IS NULL OR vHost = UnspecifiedHost() THEN
    RETURN null;
  END IF;

  RETURN vHost;
EXCEPTION
WHEN invalid_text_representation THEN
  RETURN null;
END;
$$ LANGUAGE plpgsql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- SignInNetwork ---------------------------------------------------------------
--------------------------------------------------------------------------------
/** @brief Network of a normalized sign-in address. */
CREATE OR REPLACE FUNCTION SignInNetwork(pHost inet) RETURNS cidr
AS $$
  SELECT network(set_masklen(pHost, CASE family(pHost) WHEN 4 THEN 32 ELSE 64 END));
$$ LANGUAGE sql IMMUTABLE STRICT
   SET search_path = kernel, pg_temp;

/** @brief Whether the address is exempt from network and address limits. */
CREATE OR REPLACE FUNCTION SignInWhitelisted(pHost inet) RETURNS boolean
AS $$
DECLARE
  vNet text;
BEGIN
  FOREACH vNet IN ARRAY coalesce(string_to_array_trim(RegGetValueString('CURRENT_CONFIG', 'CONFIG\Security\SignIn', 'Whitelist', null), ','), '{}'::text[])
  LOOP
    CONTINUE WHEN NULLIF(vNet, '') IS NULL;

    BEGIN
      IF pHost <<= vNet::inet THEN
        RETURN true;
      END IF;
    EXCEPTION
    WHEN invalid_text_representation THEN
      NULL;  -- a malformed entry is skipped; the others still apply
    END;
  END LOOP;
  RETURN false;
END;
$$ LANGUAGE plpgsql STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

/** @brief Check temporary password locks for the account and the client's network. */
CREATE OR REPLACE FUNCTION CheckSignInLock(pUserId uuid, pHost inet) RETURNS void
AS $$
DECLARE
  dtLock timestamptz;
  vHost inet := SignInHost(pHost);
BEGIN
  SELECT lock_date INTO dtLock FROM db.user WHERE id = pUserId;
  IF dtLock >= now() THEN
    PERFORM UserTempLockError(dtLock);
  END IF;

  IF vHost IS NOT NULL AND NOT SignInWhitelisted(vHost) THEN
    SELECT locked_until INTO dtLock FROM db.signin_failure
     WHERE userid = pUserId AND network = SignInNetwork(vHost);
    IF dtLock >= now() THEN
      PERFORM UserTempLockError(dtLock);
    END IF;
  END IF;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- SignInMinutes ---------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief A sign-in window or lock duration from the registry
 *        (CONFIG\Security\SignIn), in minutes, held between 1 minute and
 *        one year.
 * @param {text} pName - Registry value name
 * @param {integer} pDefault - Value when the registry has none
 * @return {interval}
 * @see SignInFailed, SignInUnblock
 * @since 1.2.63
 */
CREATE OR REPLACE FUNCTION SignInMinutes (
  pName         text,
  pDefault      integer
) RETURNS       interval
AS $$
BEGIN
  RETURN make_interval(mins => least(greatest(coalesce(RegGetValueInteger('CURRENT_CONFIG', 'CONFIG\Security\SignIn', pName, null), pDefault), 1), 525600));
END;
$$ LANGUAGE plpgsql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- SignInUnblock ---------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Removes the expired automatic deny entries of a user.
 *
 *        SignInFailed denies an address to a user by a one-address entry in
 *        db.iptable (type 'D', range = 1) and logs it (scope 'auth', event
 *        'block', text '<address> #<entry id>'). An entry is removed once that
 *        log record is older than the block period (BlockMinutes). An entry
 *        without such a record — entered by hand — is never removed here.
 *
 *        Never raises: a failure is reported as a warning and the sign-in
 *        goes on.
 *
 * @param {text} pRoleName - Username (login)
 * @return {void}
 * @see SignInFailed
 * @since 1.2.63
 */
CREATE OR REPLACE FUNCTION SignInUnblock (
  pRoleName     text
) RETURNS       void
AS $$
DECLARE
  uUserId       uuid;
  vUserName     text;
BEGIN
  IF NULLIF(pRoleName, '') IS NULL THEN
    RETURN;
  END IF;

  SELECT id, username INTO uUserId, vUserName FROM db.user WHERE type = 'U' AND lower(username) = lower(pRoleName);

  IF NOT FOUND THEN
    RETURN;
  END IF;

  PERFORM FROM db.iptable WHERE userid = uUserId AND type = 'D' AND range = 1;

  IF NOT FOUND THEN
    RETURN;
  END IF;

  DELETE FROM db.iptable t
   WHERE t.userid = uUserId AND t.type = 'D' AND t.range = 1
     AND EXISTS (
           SELECT FROM db.log l
            WHERE l.username = vUserName AND l.scope = 'auth' AND l.event = 'block'
              AND l.text = host(t.addr) || ' #' || t.id
              AND l.datetime <= now() - SignInMinutes('BlockMinutes', 15)
         );
EXCEPTION
WHEN others THEN
  RAISE WARNING 'SignInUnblock: %', SQLERRM;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- SignInFailed ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Records a failed sign-in: the account counter and lock, the event log
 *        and the address block.
 *
 *        Each checked wrong password counts toward the rolling account limit.
 *        A known host also counts toward the network limit (IPv4 or IPv6 /64).
 *        Read-only, demo and reserved accounts use only the address rule.
 *
 *        Address: every failure from an address is logged (scope 'auth', event
 *        'failure', the address in text), the unknown login included. When the
 *        failures from that address within the window reach the threshold, the
 *        address is denied to the user being tried: a one-address entry in the
 *        user's deny list (db.iptable, type 'D', range = 1), which Login checks
 *        before the password, logged with event 'block' and text
 *        '<address> #<entry id>'. The entry is removed by SignInUnblock after
 *        the block period. Other users, and this user from another address,
 *        are not affected.
 *
 *        Settings, registry CONFIG\Security\SignIn (integer values):
 *          Failures      - threshold, failures from one address (default 20; 0 = off);
 *          NetworkFailures - failures per step (5), delays 1, 5, 25, 120 and 600 minutes
 *          AccountFailures - account threshold (100)
 *          AccountWindowMinutes - rolling window (60)
 *          AccountBlockMinutes - account lock duration (60)
 *          WindowMinutes - window the failures are counted in (default 10)
 *          BlockMinutes  - how long the address stays denied (default 15)
 *        and the string value Whitelist: comma-separated addresses or networks
 *        in CIDR notation that are never blocked by network or address (a malformed entry
 *        is skipped, the others apply).
 *
 *        The failure of the system client of a system context is only logged.
 *
 *        Called by SignIn, and again by the daemon entries whose transaction
 *        part is rolled back by the error that ends a failed sign-in — what
 *        SignIn recorded is lost with it, and is written here once more. The
 *        reason is lost as well: such a caller carries it over in the DETAIL of
 *        the error and sets it again (SetErrorReason) before the call.
 *
 *        Never raises: a failure is reported as a warning, and the refusal of
 *        the sign-in stays what it was.
 *
 * @param {text} pRoleName - Username (login), as given; may be unknown or NULL
 * @param {inet} pHost - Client IP address
 * @param {text} pMessage - The error message of the failure
 * @return {void}
 * @see SignIn, SignInUnblock, SignInHost, IsReservedUser
 * @since 1.2.63
 */
CREATE OR REPLACE FUNCTION SignInFailed (
  pRoleName     text,
  pHost         inet,
  pMessage      text
) RETURNS       void
AS $$
DECLARE
  up            db.user%rowtype;

  vHost         inet;
  vNetwork      cidr;
  vKey          constant text := 'CONFIG\Security\SignIn';
  nStep         integer;
  dtSince       timestamptz;
  nFailures     integer;
  nThreshold    integer;
  nEntry        integer;
BEGIN
  INSERT INTO db.log (type, code, scope, username, event, text)
  VALUES ('E', 9001, 'auth', coalesce(pRoleName, session_user), 'error', coalesce(pMessage, 'Login failed.'));

  IF IsSystemContextLogin(pRoleName) THEN
    RETURN;
  END IF;

  vHost := SignInHost(pHost);
  vNetwork := SignInNetwork(vHost);

  -- Queue writers before requesting the row lock. A request can roll back its
  -- first write and re-enter here while other connections wait for that row.
  SELECT * INTO up FROM db.user WHERE type = 'U' AND lower(username) = lower(pRoleName);
  IF FOUND THEN
    PERFORM pg_advisory_xact_lock(hashtextextended(up.id::text, 9002));
    SELECT * INTO up FROM db.user WHERE id = up.id FOR NO KEY UPDATE;
  END IF;

  IF up.id IS NOT NULL AND NOT up.readonly AND lower(up.username) <> 'demo'
     AND GetErrorReason() = 'wrong_password' AND NOT IsReservedUser(up.id) THEN
    nStep := greatest(1, coalesce(RegGetValueInteger('CURRENT_CONFIG', vKey, 'NetworkFailures', null), 5));
    dtSince := now() - SignInMinutes('AccountWindowMinutes', 60);

    INSERT INTO db.signin_failure AS f (userid, network, failures, attempts)
    VALUES (up.id, vNetwork, 1, ARRAY[now()])
    ON CONFLICT (userid, (coalesce(network, '0.0.0.0/0'::cidr))) DO UPDATE
       SET failures = f.failures + 1,
           attempts = ARRAY(SELECT t FROM unnest(f.attempts) t WHERE t > dtSince) || ARRAY[now()]
    RETURNING failures INTO nFailures;

    IF vNetwork IS NOT NULL AND nFailures >= nStep AND NOT SignInWhitelisted(vHost) THEN
      UPDATE db.signin_failure
         SET locked_until = greatest(locked_until, now() + make_interval(
               mins => (ARRAY[1,5,25,120,600])[least(nFailures / nStep, 5)]))
       WHERE userid = up.id AND network = vNetwork;
    END IF;

    UPDATE db.profile
       SET input_error = input_error + 1,
           input_error_last = now(),
           input_error_all = input_error_all + 1
     WHERE userid = up.id;

    nThreshold := greatest(1, coalesce(RegGetValueInteger('CURRENT_CONFIG', vKey, 'AccountFailures', null), 100));
    SELECT count(*) INTO nFailures
      FROM db.signin_failure f CROSS JOIN LATERAL unnest(f.attempts) t
     WHERE f.userid = up.id AND t > dtSince;
    IF nFailures >= nThreshold THEN
      UPDATE db.user SET lock_date = greatest(lock_date, now() + SignInMinutes('AccountBlockMinutes', 60))
       WHERE id = up.id;
    END IF;
  END IF;

  IF vHost IS NULL THEN
    RETURN;
  END IF;

  INSERT INTO db.log (type, code, scope, username, event, text)
  VALUES ('W', 9002, 'auth', coalesce(pRoleName, session_user), 'failure', host(vHost));

  nThreshold := coalesce(RegGetValueInteger('CURRENT_CONFIG', 'CONFIG\Security\SignIn', 'Failures', null), 20);

  IF nThreshold <= 0 OR up.id IS NULL OR SignInWhitelisted(vHost) THEN
    RETURN;
  END IF;

  SELECT count(*) INTO nFailures
    FROM db.log
   WHERE type = 'W' AND scope = 'auth' AND datetime > now() - SignInMinutes('WindowMinutes', 10)
     AND event = 'failure' AND text = host(vHost);

  IF nFailures < nThreshold THEN
    RETURN;
  END IF;

  -- an expired entry of this address goes first: the block is set again,
  -- also when SignIn's removal of it was rolled back with the failure
  PERFORM SignInUnblock(up.username);

  IF NOT coalesce(CheckIPTable(up.id, 'D', vHost), false) THEN
    INSERT INTO db.iptable (type, userid, addr, range)
    VALUES ('D', up.id, vHost, 1)
    RETURNING id INTO nEntry;

    INSERT INTO db.log (type, code, scope, username, event, text)
    VALUES ('W', 9003, 'auth', up.username, 'block', host(vHost) || ' #' || nEntry);
  END IF;
EXCEPTION
WHEN others THEN
  RAISE WARNING 'SignInFailed: %', SQLERRM;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- ApiRoute --------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief The route of a request path as api.run dispatches it: the /api/v1
 *        prefix dropped, empty segments and a trailing '/' ignored
 *        ('/api/v1//sign/in/' -> '/sign/in'). The transport passes the whole
 *        path; a check of the route compares this, never the raw path.
 * @param {text} pPath - Request path
 * @return {text} - Route, beginning with '/'
 * @since 1.2.63
 */
CREATE OR REPLACE FUNCTION ApiRoute (
  pPath         text
) RETURNS       text
AS $$
DECLARE
  arPath        text[];
BEGIN
  arPath := path_to_array(lower(pPath));

  IF arPath[1] = 'api' AND arPath[2] = 'v1' THEN
    arPath := arPath[3:];
  END IF;

  RETURN '/' || coalesce(array_to_string(arPath, '/'), '');
END;
$$ LANGUAGE plpgsql STABLE
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- SignInRouteFailed -----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Records a failed sign-in by a route that checks a password. The
 *        route raises its failure, the handler of api.run rolls back what was
 *        recorded, and calls this to record it again:
 *          /sign/in - ERR-401-002, counted for the username of the payload;
 *          /su      - ERR-403-000 (the password of the session's own user did
 *                     not match, SubstituteUser), counted for that user;
 *          /user/password and /admin/user/password - a wrong old password,
 *                     counted for the session owner.
 *        The address is the client host of the request (SetClientHost), never
 *        one of the payload. Whether the password did not match is the reason the
 *        handler has set from the error (SetErrorReason); see SignInFailed.
 * @param {text} pPath - The path of the request
 * @param {jsonb} pPayload - The request payload (username)
 * @param {text} pErrorId - Error identifier of the failure (ParseMessage)
 * @param {text} pMessage - Error message
 * @return {void}
 * @see SignInFailed, ApiRoute, SubstituteUser
 * @since 1.2.63
 */
CREATE OR REPLACE FUNCTION SignInRouteFailed (
  pPath         text,
  pPayload      jsonb,
  pErrorId      text,
  pMessage      text
) RETURNS       void
AS $$
DECLARE
  vRoute        text;
  vUserName     text;
BEGIN
  vRoute := ApiRoute(pPath);

  IF vRoute = '/sign/in' AND pErrorId = 'ERR-401-002' AND jsonb_typeof(pPayload) = 'object' THEN
    PERFORM SignInFailed(NULLIF(pPayload->>'username', ''), null, pMessage);
  ELSIF (vRoute = '/su' AND pErrorId = 'ERR-403-000')
     OR (vRoute IN ('/user/password', '/admin/user/password') AND GetErrorReason() = 'wrong_password') THEN
    -- Both substitution and password changes count against the session owner.
    vUserName := session_username();

    IF vUserName IS NOT NULL THEN
      PERFORM SignInFailed(vUserName, null, pMessage);
    END IF;
  END IF;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- SessionClose ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Closes a session by key without any access check: the caller vouches
 *        for the right. SessionOut calls this after the logout ACL check;
 *        daemon.session_revoke calls it for the holder of a live token
 *        (RFC 7009 knows no refusal by the user's rights). Optionally closes
 *        all user sessions. Marks the user as offline when no sessions remain,
 *        except for the system client of a system context, which was never
 *        marked online by it (see Login).
 * @param {varchar} pSession - Session code
 * @param {boolean} pCloseAll - true to close all sessions for the user
 * @param {text} pMessage - Optional log message
 * @return {boolean} true when the session existed and was closed
 * @since 1.2.32
 */
CREATE OR REPLACE FUNCTION SessionClose (
  pSession      varchar,
  pCloseAll     boolean,
  pMessage      text DEFAULT null
) RETURNS       boolean
AS $$
DECLARE
  uUserId       uuid;
  nCount        integer;

  message       text;
BEGIN
  IF ValidSession(pSession) THEN

    message := 'Выход из системы';

    SELECT userid INTO uUserId FROM db.session WHERE code = pSession;

    PERFORM DoLogout(uUserId);

    IF pCloseAll THEN
      DELETE FROM db.session WHERE userid = uUserId;
      -- Revoke orphaned tokens (session deleted, token_header remains)
      DELETE FROM db.token WHERE header IN (SELECT h.id FROM db.token_header h LEFT JOIN db.session s ON h.session = s.code WHERE s.code IS NULL AND h.session IS NOT NULL);
      DELETE FROM db.token_header h WHERE NOT EXISTS (SELECT 1 FROM db.session s WHERE s.code = h.session) AND h.session IS NOT NULL;
      message := message || ' (с закрытием всех активных сессий)';
    ELSE
      DELETE FROM db.session WHERE code = pSession;
      -- Revoke orphaned tokens for this session
      DELETE FROM db.token WHERE header IN (SELECT id FROM db.token_header WHERE session = pSession);
      DELETE FROM db.token_header WHERE session = pSession;
    END IF;

    SELECT count(code) INTO nCount FROM db.session WHERE userid = uUserId;

    IF nCount = 0 AND NOT IsSystemContextLogin(GetUserName(uUserId)) THEN
      UPDATE db.user SET status = set_bit(set_bit(status, 3, 1), 2, 0) WHERE id = uUserId;
      UPDATE db.profile SET state = B'000' WHERE userid = uUserId AND scope = current_scope();
    END IF;

    message := message || coalesce('. ' || pMessage, '.');

    INSERT INTO db.log (type, code, scope, username, session, event, text)
    VALUES ('M', 6011, 'auth', GetUserName(uUserId), pSession, 'logout', message);

    PERFORM SetErrorMessage(message);

    PERFORM SetCurrentSession(null);
    PERFORM SetCurrentUserId(null);
    PERFORM SetOAuth2ClientId(null);

    RETURN true;
  END IF;

  RETURN false;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- SessionOut ------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Signs out by session key. Optionally closes all user sessions.
 *        Requires the 'logout' ACL bit; the closing itself is SessionClose.
 * @param {varchar} pSession - Session code
 * @param {boolean} pCloseAll - true to close all sessions for the user
 * @param {text} pMessage - Optional log message
 * @return {boolean} true on success
 * @throws ACCESS_DENIED if caller lacks logout permission
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SessionOut (
  pSession      varchar,
  pCloseAll     boolean,
  pMessage      text DEFAULT null
) RETURNS       boolean
AS $$
DECLARE
  uUserId       uuid;
BEGIN
  IF ValidSession(pSession) THEN

    SELECT userid INTO uUserId FROM db.session WHERE code = pSession;

    IF NOT CheckAccessControlList(B'00000000000000010', uUserId) THEN
      PERFORM AccessDenied();
    END IF;

    RETURN SessionClose(pSession, pCloseAll, pMessage);
  END IF;

  RAISE EXCEPTION 'ERR-40000: %', GetErrorMessage();
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- SignOut ---------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Safe sign-out wrapper: calls SessionOut and catches exceptions. Logs errors.
 * @param {varchar} pSession - Session code (defaults to current session)
 * @param {boolean} pCloseAll - true to close all sessions (defaults to false)
 * @return {boolean} true on success, false on failure
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SignOut (
  pSession      varchar DEFAULT current_session(),
  pCloseAll     boolean DEFAULT false
) RETURNS       boolean
AS $$
DECLARE
  uUserId       uuid;

  vMessage      text;
  vContext      text;
BEGIN
  RETURN SessionOut(pSession, pCloseAll);
EXCEPTION
WHEN others THEN
  GET STACKED DIAGNOSTICS vMessage = MESSAGE_TEXT, vContext = PG_EXCEPTION_CONTEXT;

  PERFORM SetErrorMessage(vMessage);

  PERFORM SetCurrentSession(null);
  PERFORM SetCurrentUserId(null);
  PERFORM SetOAuth2ClientId(null);

  IF pSession IS NOT NULL THEN
    SELECT userid INTO uUserId FROM db.session WHERE code = pSession;
  END IF;

  INSERT INTO db.log (type, code, scope, username, session, event, text)
  VALUES ('E', 9001, 'auth', coalesce(GetUserName(uUserId), session_user), pSession, 'error', 'Logout failed. ' || vMessage);

  INSERT INTO db.log (type, code, scope, username, session, event, text)
  VALUES ('D', 9001, 'auth', coalesce(GetUserName(uUserId), session_user), pSession, 'context', vContext);

  RETURN false;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION Authenticate -------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Authenticates a session using its secret key. On success, refreshes the session
 *        with a new salt and returns a new authorization token. On failure (wrong secret, unknown code)
 *        returns NULL with the reason in GetErrorMessage() and leaves the session untouched: a wrong
 *        secret does not prove ownership, so it must not end the session.
 * @param {varchar} pSession - Session code
 * @param {text} pSecret - Session secret for verification
 * @param {text} pAgent - User-Agent string
 * @param {inet} pHost - Client IP address
 * @return {text} New authorization token, or NULL on failure
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION Authenticate (
  pSession      varchar,
  pSecret       text,
  pAgent        text DEFAULT null,
  pHost         inet DEFAULT null
)
RETURNS         text
AS $$
DECLARE
  vCode         text;
BEGIN
  IF ValidSecret(pSecret, pSession) THEN
    vCode := SessionIn(pSession, pAgent, pHost, gen_salt('bf'));
  END IF;

  RETURN vCode;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, public, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION Authorize ----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Authorizes a session (validates it and resumes). Returns boolean indicating success.
 * @param {varchar} pSession - Session code
 * @param {text} pAgent - User-Agent string
 * @param {inet} pHost - Client IP address
 * @return {boolean} true if authorization succeeded
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION Authorize (
  pSession      varchar,
  pAgent        text DEFAULT null,
  pHost         inet DEFAULT null
)
RETURNS         boolean
AS $$
BEGIN
  RETURN SessionIn(pSession, pAgent, pHost) IS NOT NULL;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetSession ------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Creates or reuses a session for the given user programmatically (e.g. for service accounts).
 *        Requires the 'substitute user' ACL bit unless called by the kernel or apibot.
 * @param {uuid} pUserId - User identifier
 * @param {bigint} pOAuth2 - OAuth 2.0 session parameters (defaults to system OAuth2)
 * @param {text} pAgent - User-Agent string
 * @param {inet} pHost - Client IP address
 * @param {bool} pNew - Force create a new session (defaults to false)
 * @param {bool} pLogin - Set session context after creation (defaults to true)
 * @return {text} Session code
 * @throws ACCESS_DENIED if caller lacks substitute permission
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetSession (
  pUserId       uuid,
  pOAuth2       bigint DEFAULT null,
  pAgent        text DEFAULT null,
  pHost         inet DEFAULT null,
  pNew          bool DEFAULT null,
  pLogin        bool DEFAULT null
) RETURNS       text
AS $$
DECLARE
  up            db.user%rowtype;

  uSUID         uuid;
  uArea         uuid;
  uScope        uuid;
  uLocale       uuid;
  uInterface    uuid;

  nAudience     integer;

  vSession      text;
BEGIN
  pOAuth2 := coalesce(pOAuth2, CreateSystemOAuth2());
  pNew := coalesce(pNew, false);
  pLogin := coalesce(pLogin, true);

  IF session_user <> 'kernel' AND NOT (session_user = 'apibot' AND pUserId = '00000000-0000-4000-a002-000000000001'::uuid) THEN
    uSUID := coalesce(session_userid(), GetUser(session_user));
    IF NOT CheckAccessControlList(B'00010000000000000', uSUID) THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  SELECT * INTO up FROM db.user WHERE id = pUserId;

  IF NOT FOUND THEN
    PERFORM LoginError();
  END IF;

  IF get_bit(up.status, 1) = 1 THEN
    PERFORM UserLockError();
  END IF;

  -- No password is checked here, so the temporary lock of failed sign-ins
  -- (lock_date) does not apply; see CheckSessionUser.

  IF get_bit(up.status, 0) = 1 THEN
    PERFORM PasswordExpired();
  END IF;

  IF up.expiry_date IS NOT NULL AND up.expiry_date <= now() THEN
    PERFORM PasswordExpired();
  END IF;

  IF NOT CheckIPTable(up.id, pHost) THEN
    PERFORM LoginIPTableError(pHost);
  END IF;

  IF pAgent IS NULL THEN
    SELECT coalesce(application_name, current_database()) INTO pAgent FROM pg_stat_activity WHERE pid = pg_backend_pid();
  END IF;

  uScope := CheckUserProfile(pOAuth2, up.id);

  IF NOT pNew THEN
    SELECT code INTO vSession
      FROM db.session
     WHERE suid = up.id
       AND suid = userid
       AND scope = uScope
       AND agent IS NOT DISTINCT FROM pAgent
     ORDER BY created DESC
     LIMIT 1;

    pNew := NOT FOUND;
  END IF;

  IF pNew THEN
    SELECT locale, area, interface INTO uLocale, uArea, uInterface FROM db.profile WHERE userid = up.id AND scope = uScope;

    IF NOT FOUND THEN
      PERFORM AccessDenied();
    END IF;

    INSERT INTO db.session (oauth2, userid, locale, area, interface, scope, agent, host)
    VALUES (pOAuth2, up.id, uLocale, uArea, uInterface, uScope, pAgent, pHost)
    RETURNING code INTO vSession;
  END IF;

  IF pLogin THEN
    SELECT audience INTO nAudience FROM db.oauth2 WHERE id = pOAuth2;

    PERFORM SetCurrentSession(vSession);
    PERFORM SetCurrentUserId(up.id);
    PERFORM SetOAuth2ClientId(GetAudienceCode(nAudience));
  END IF;

  RETURN vSession;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION EnterSystemContext -------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Signs the current connection in as the system OAuth 2.0 client and
 *        substitutes the given user, returning a handle that
 *        LeaveSystemContext() uses to put everything back.
 *
 *        Server-side code that must act with more authority than its caller — a
 *        webhook creating a guest account, a user deleting their own, a job that
 *        runs on nobody's behalf — used to open-code the same seven lines of
 *        SignIn and SubstituteUser wherever it was needed. Every one of those
 *        copies that forgot to close what it opened left a row in db.session
 *        behind: measured at 89 per test run in one project before this pair
 *        replaced the copies there.
 *
 *        Restoring is the caller's job and belongs in an EXCEPTION block, because
 *        a raise inside a block with no handler of its own propagates past the
 *        close:
 *
 *          jContext := EnterSystemContext();
 *          BEGIN
 *            ... work ...
 *          EXCEPTION WHEN others THEN
 *            PERFORM LeaveSystemContext(jContext);
 *            RAISE;
 *          END;
 *          PERFORM LeaveSystemContext(jContext);
 *
 * @param {text} pUserName - User to substitute into (default 'apibot')
 * @param {text} pApplication - OAuth 2.0 application whose audience to sign in as
 *                              (default 'system')
 * @param {text[]} pTrustedRoles - Database roles that may enter without holding
 *                                 the substitute-user bit. null means the three
 *                                 server roles this platform connects as — kernel,
 *                                 daemon, apibot — and deliberately not admin,
 *                                 which is a DBA login rather than a service. A
 *                                 project that connects as a role of its own and
 *                                 reaches this on a path with no session — a
 *                                 provider webhook has none — names it here rather
 *                                 than replacing the function. NULL elements are
 *                                 dropped: one would otherwise make the check below
 *                                 answer NULL and be skipped.
 * @return {jsonb} Context handle: {"session": <opened>, "restore": <previous>}
 * @throws ACCESS_DENIED when the caller is neither a trusted role nor holds the
 *                       substitute-user bit
 * @see LeaveSystemContext
 * @since 1.2.14
 */
CREATE OR REPLACE FUNCTION EnterSystemContext (
  pUserName     text DEFAULT 'apibot',
  pApplication  text DEFAULT 'system',
  pTrustedRoles text[] DEFAULT null
) RETURNS       jsonb
AS $$
DECLARE
  nAudience     integer;
  vClient       text;
  vSecret       text;
  vPrevious     text;
  vSession      text;
  vFlag         text;
BEGIN
  -- The three server roles this platform creates and connects as. Not 'admin':
  -- that is a DBA login with CREATEROLE, it reaches kernel through membership in
  -- administrator, and it holds no session of its own — so trusting it here would
  -- hand a system context to anyone at a psql prompt, which the version this comes
  -- from did not do.
  --
  -- array_remove, and not for tidiness. A NULL element makes = ANY() answer NULL
  -- rather than false, NOT NULL is NULL, and IF NULL THEN does not run its body —
  -- so a single NULL in this array skips the check below entirely and lets anyone
  -- in. A caller building the list from current_setting(..., true) on an unset GUC
  -- produces exactly that array.
  pTrustedRoles := array_remove(
                     coalesce(pTrustedRoles, ARRAY['kernel', 'daemon', 'apibot']),
                     null);

  -- Two ways through, and the second is the real one. A trusted role passes
  -- unconditionally because production code reaches here on paths with no session
  -- of its own — there is no session owner to check. Everyone else passes only by
  -- already holding the substitute-user bit, the same guard SubstituteUser carries
  -- and for the same reason: whoever satisfies it can call SubstituteUser directly,
  -- so this grants nothing new. What it denies is a client that merely has EXECUTE
  -- here reaching the system client's secret, which is otherwise out of reach —
  -- schema oauth2 is not readable by application roles.
  --
  -- session_userid() returns suid, the original session owner, unchanged by an
  -- earlier substitution. So this cannot be ratcheted: entering once does not make
  -- the next entry cheaper.
  IF NOT coalesce(session_user = ANY(pTrustedRoles), false) THEN
    IF NOT CheckAccessControlList(B'00010000000000000', session_userid()) THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  SELECT a.id, a.code, a.secret INTO nAudience, vClient, vSecret
    FROM oauth2.audience a
   WHERE a.application = GetApplication(pApplication)
   ORDER BY a.code
   LIMIT 1;

  IF NOT FOUND THEN
    PERFORM AuthenticateError(format('OAuth2 audience not found for application "%s".', pApplication));
  END IF;

  vPrevious := current_session();

  -- Raised around this login only, so that it writes no marks (see Login).
  -- SignIn does not raise; anything that does rolls the setting back with it.
  vFlag := current_setting('context.system_login', true);
  PERFORM set_config('context.system_login', 'on', true);

  vSession := SignIn(CreateSystemOAuth2(), vClient, vSecret);

  PERFORM set_config('context.system_login', coalesce(vFlag, ''), true);

  IF vSession IS NULL THEN
    PERFORM AuthenticateError(GetErrorMessage());
  END IF;

  PERFORM SubstituteUser(GetUser(pUserName), vSecret);

  -- The audience travels in the handle. LeaveSystemContext used to find it again
  -- by code, and oauth2.audience is unique by (provider, code) rather than by code
  -- alone — the same client_id under two providers is a normal layout — so that
  -- lookup could return either row and hand back a secret belonging to the other.
  RETURN jsonb_build_object('session', vSession,
                            'restore', vPrevious,
                            'audience', nAudience);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION LeaveSystemContext -------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Closes the session EnterSystemContext() opened and re-enters the one
 *        that was active before it. Idempotent and never raises, so it is safe in
 *        an EXCEPTION handler — where a second failure would otherwise replace the
 *        error the caller was already handling.
 *
 *        Substituting back before SessionOut is required, not tidiness: SessionOut
 *        checks the logout ACL bit of the session's CURRENT user, and the
 *        substituted user is not guaranteed to hold it. session_userid() returns
 *        suid — the original owner — so the session is always handed back to the
 *        client that opened it before being closed.
 *
 *        When the previous session cannot be re-entered, the connection is left
 *        with no session and an E 5003 entry gives the reason.
 *
 * @param {jsonb} pContext - Handle returned by EnterSystemContext()
 * @return {void}
 * @see EnterSystemContext
 * @since 1.2.14
 */
CREATE OR REPLACE FUNCTION LeaveSystemContext (
  pContext      jsonb
) RETURNS       void
AS $$
DECLARE
  nAudience     integer;
  vSession      text;
  vRestore      text;
  vSecret       text;
  vFlag         text;
BEGIN
  IF pContext IS NULL THEN
    RETURN;
  END IF;

  vSession  := pContext->>'session';
  vRestore  := pContext->>'restore';
  nAudience := (pContext->>'audience')::integer;

  IF vSession IS NOT NULL THEN

    -- Substituting back first. SessionOut checks the logout ACL bit of the
    -- session's CURRENT user, and the substituted user is not guaranteed to hold
    -- it; session_userid() returns suid, so the session goes back to whoever
    -- opened it.
    BEGIN
      IF nAudience IS NOT NULL THEN
        SELECT a.secret INTO vSecret FROM oauth2.audience a WHERE a.id = nAudience;
      ELSE
        -- A handle made before the audience travelled in it. Ordered, so that at
        -- least the same row comes back every time.
        SELECT a.secret INTO vSecret
          FROM oauth2.audience a
         WHERE a.code = session_username(vSession)
         ORDER BY a.id
         LIMIT 1;
      END IF;

      IF FOUND THEN
        PERFORM SubstituteUser(session_userid(vSession), vSecret, vSession);
      END IF;
    EXCEPTION WHEN others THEN
      -- Report, do not raise: this is called from the caller's own EXCEPTION
      -- block, where raising would replace the error being handled with this one.
      PERFORM SafeWriteToEventLog('W', 5001, 'session',
        format('LeaveSystemContext: could not substitute back into the session: %s',
               SQLERRM));
    END;

    -- Its own block. Closing the session is the whole purpose of this function,
    -- and it must not be skipped because the substitution above failed — that is
    -- exactly how a row is left in db.session for good, which is what the pair
    -- exists to stop.
    BEGIN
      IF ValidSession(vSession) THEN
        vFlag := current_setting('context.system_login', true);
        PERFORM set_config('context.system_login', 'on', true);
        PERFORM SessionOut(vSession, false);
        PERFORM set_config('context.system_login', coalesce(vFlag, ''), true);
      END IF;
    EXCEPTION WHEN others THEN
      -- Not silence. A session that is still valid and would not close is a leak,
      -- and the only place it can be noticed is here.
      PERFORM SafeWriteToEventLog('E', 5002, 'session',
        format('LeaveSystemContext: the session could not be closed: %s',
               SQLERRM));
    END;
  END IF;

  IF vRestore IS NOT NULL THEN
    BEGIN
      PERFORM SessionIn(vRestore);

      -- SessionIn does not raise for a session that is no longer valid: it leaves
      -- the connection as it was. So the session itself is compared.
      IF current_session() IS DISTINCT FROM vRestore THEN
        PERFORM SafeWriteToEventLog('E', 5003, 'session',
          format('LeaveSystemContext: could not re-enter the session: %s',
                 coalesce(GetErrorMessage(), 'no reason given')));
      END IF;
    EXCEPTION WHEN others THEN
      -- SessionOut clears the connection's session either way, so failing to get
      -- back in leaves it with none at all — and the caller finds out from the
      -- next api call rather than from here.
      PERFORM SafeWriteToEventLog('E', 5003, 'session',
        format('LeaveSystemContext: could not re-enter the session: %s',
               SQLERRM));
    END;
  END IF;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;
