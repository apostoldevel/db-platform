--------------------------------------------------------------------------------
-- DAEMON API ------------------------------------------------------------------
--------------------------------------------------------------------------------

--------------------------------------------------------------------------------
-- FUNCTION WriteRequestError --------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Journals the error of a daemon entry under the identity of the request
 *        that raised it, and leaves the connection without an identity.
 *
 *        Called from the WHEN others handler of a daemon entry. The handler runs
 *        after its block is rolled back, and the rollback also undoes the session
 *        settings the request set (current.session, current.user). What remains
 *        is whatever the previous request served by the same pool connection
 *        left there, and the db.log row would be signed with that user and
 *        session. The identity is therefore set here from the session the
 *        request itself entered, or cleared when it entered none (a refused
 *        token, session, secret or signature), for the two rows only.
 *
 *        Afterwards the identity is cleared, and with it the client and the
 *        access mode, which the rollback also put back to the previous
 *        request's values: the access checks are on until a request enters a
 *        session again. With the user cleared, no entry takes the connection
 *        for warm (daemon.observer compares the user), and the next request
 *        enters its session in full.
 * @param {text} pSession - Session the request entered, or NULL
 * @param {integer} pCode - Error code
 * @param {text} pMessage - Error message
 * @param {text} pContext - Error context (PG_EXCEPTION_CONTEXT)
 * @return {void}
 * @since 1.2.59
 */
CREATE OR REPLACE FUNCTION WriteRequestError (
  pSession      text,
  pCode         integer,
  pMessage      text,
  pContext      text
) RETURNS       void
AS $$
BEGIN
  PERFORM SetCurrentSession(pSession);
  PERFORM SetCurrentUserId(null);    -- current_userid() resolves it from the session

  PERFORM WriteToEventLog('E', pCode, 'exception', 'error', pMessage);
  PERFORM WriteToEventLog('D', pCode, 'exception', 'context', pContext);

  PERFORM SetCurrentSession(null);
  PERFORM SetCurrentUserId(null);
  PERFORM SetOAuth2ClientId(null);
  PERFORM SetAccessMode(true);
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- daemon.validation -----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Validate a JWT access token and return its claims.
 * @param {text} pToken - JWT access token
 * @return {jsonb} - Token claims on success, or error object on failure
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION daemon.validation (
  pToken        text
) RETURNS       jsonb
AS $$
DECLARE
  vMessage      text;
  vContext      text;

  ErrorCode     int;
  ErrorMessage  text;
  vErrorId      text;
BEGIN
  RETURN TokenValidation(pToken);
EXCEPTION
WHEN others THEN
  GET STACKED DIAGNOSTICS vMessage = MESSAGE_TEXT, vContext = PG_EXCEPTION_CONTEXT;

  PERFORM SetErrorMessage(vMessage);

  SELECT * INTO ErrorCode, ErrorMessage, vErrorId FROM ParseMessage(vMessage);

  PERFORM WriteRequestError(null, ErrorCode, ErrorMessage, vContext);

  RETURN json_build_object('error', json_build_object('code', coalesce(nullif(ErrorCode, -1), 500), 'error', vErrorId, 'message', ErrorMessage));
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- daemon.refresh_token --------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Refresh an expired JWT access token using a refresh token.
 * @param {text} pToken - Current JWT access token
 * @param {text} pRefresh - Refresh token for obtaining a new access token
 * @return {json} - New token pair on success, or error object on failure
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION daemon.refresh_token (
  pToken        text,
  pRefresh      text
) RETURNS       json
AS $$
DECLARE
  vMessage      text;
  vContext      text;

  ErrorCode     int;
  ErrorMessage  text;
  vErrorId      text;
BEGIN
  RETURN RefreshToken(pToken, pRefresh);
EXCEPTION
WHEN others THEN
  GET STACKED DIAGNOSTICS vMessage = MESSAGE_TEXT, vContext = PG_EXCEPTION_CONTEXT;

  PERFORM SetErrorMessage(vMessage);

  SELECT * INTO ErrorCode, ErrorMessage, vErrorId FROM ParseMessage(vMessage);

  PERFORM WriteRequestError(null, ErrorCode, ErrorMessage, vContext);

  RETURN json_build_object('error', json_build_object('code', coalesce(nullif(ErrorCode, -1), 500), 'error', vErrorId, 'message', ErrorMessage));
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- daemon.identifier -----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Look up a user by username, email, or phone and return their profile summary.
 * @param {text} pToken - JWT access token for authorization
 * @param {text} pValue - User identifier (username, email, or phone number)
 * @return {json} - User profile with matched identifiers, or error object on failure
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION daemon.identifier (
  pToken        text,
  pValue        text
) RETURNS       json
AS $$
DECLARE
  r             record;
  profile       record;
  uId           uuid;
  arResult      text[];

  vMessage      text;
  vContext      text;

  ErrorCode     int;
  ErrorMessage  text;
  vErrorId      text;
BEGIN
  PERFORM TokenValidation(pToken);

  FOR r IN
    SELECT id, 'username' AS identifier FROM db.user WHERE lower(username) = lower(pValue) AND type = 'U'
    UNION
    SELECT id, 'email' AS identifier FROM db.user WHERE email = pValue AND type = 'U'
    UNION
    SELECT id, 'phone' AS identifier FROM db.user WHERE phone = pValue AND type = 'U'
  LOOP
    uId := r.id;
    arResult := array_append(arResult, r.identifier);
  END LOOP;

  SELECT username INTO profile FROM db.user WHERE id = uId AND type = 'U';

  RETURN json_build_object('id', uId, 'username', profile.username, 'identifiers', array_to_json(arResult));
EXCEPTION
WHEN others THEN
  GET STACKED DIAGNOSTICS vMessage = MESSAGE_TEXT, vContext = PG_EXCEPTION_CONTEXT;

  PERFORM SetErrorMessage(vMessage);

  SELECT * INTO ErrorCode, ErrorMessage, vErrorId FROM ParseMessage(vMessage);

  PERFORM WriteRequestError(null, ErrorCode, ErrorMessage, vContext);

  RETURN json_build_object('error', json_build_object('code', coalesce(nullif(ErrorCode, -1), 500), 'error', vErrorId, 'message', ErrorMessage));
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- daemon.observer -------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Process an observer (event listener) request within a session context.
 * @param {text} pPublisher - Event publisher channel name
 * @param {varchar} pSession - Session code for authentication
 * @param {text} pIdentity - Client-side identity within the session (e.g. WebSocket connection ID)
 * @param {jsonb} pData - Event payload
 * @param {text} pAgent - HTTP User-Agent string
 * @param {inet} pHost - Client IP address
 * @return {SETOF json} - Event listener response data
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION daemon.observer (
  pPublisher    text,
  pSession      varchar,
  pIdentity     text,
  pData         jsonb,
  pAgent        text DEFAULT null,
  pHost         inet DEFAULT null
) RETURNS       SETOF json
AS $$
DECLARE
  vRequestSession text;     -- the session this request entered, once it has

  r             record;

  uUserId       uuid;

  vMessage      text;
  vContext      text;

  ErrorCode     int;
  ErrorMessage  text;
  vErrorId      text;
BEGIN
  PERFORM SetClientHost(pHost);  -- a client request: see CheckIPTable
  SELECT userId INTO uUserId FROM db.session WHERE code = pSession;

  -- Warm only when the connection carries this very session and its user: a
  -- user substitution (SubstituteUser) changes the user of a session in place,
  -- so the user alone does not name the session the connection carries. Events
  -- of several sessions of one user on one connection therefore take the full
  -- SessionIn when the session changes.
  IF NOT FOUND OR GetCurrentSession() IS DISTINCT FROM pSession OR current_userid() IS DISTINCT FROM uUserId THEN
    -- nothing a previous request left on the connection speaks for this one
    PERFORM SetCurrentSession(null);
    PERFORM SetCurrentUserId(null);
    PERFORM SetAccessMode(true);
    IF SessionIn(pSession, pAgent, pHost) IS NULL THEN
      PERFORM AuthenticateError(GetErrorMessage());
    END IF;
  ELSE
    vRequestSession := pSession;  -- known and of this user: a refusal below is theirs

    -- A warm pool connection already carries this user, and the full SessionIn
    -- (ValidSession runs crypt()) is skipped per event on purpose. But then a
    -- user locked, or whose password expired, since the connection warmed up
    -- kept receiving events and never got the 401 WebSocketAPI closes the
    -- socket on. The status checks are one indexed read — they run every time.
    PERFORM CheckSessionUser(uUserId, pHost);

    -- The access mode is the one SessionIn sets for this user, from the user's
    -- membership in the administrators as it is now, whatever mode the
    -- connection held before. One indexed read, every time.
    PERFORM SetAccessMode(NOT IsUserRole(GetGroup('administrator'), uUserId));
  END IF;

  vRequestSession := pSession;

  FOR r IN SELECT * FROM EventListener(pPublisher, pSession, pIdentity, pData) AS data
  LOOP
    RETURN NEXT r.data;
  END LOOP;

  RETURN;
EXCEPTION
WHEN others THEN
  GET STACKED DIAGNOSTICS vMessage = MESSAGE_TEXT, vContext = PG_EXCEPTION_CONTEXT;

  PERFORM SetErrorMessage(vMessage);

  SELECT * INTO ErrorCode, ErrorMessage, vErrorId FROM ParseMessage(vMessage);

  PERFORM WriteRequestError(vRequestSession, ErrorCode, ErrorMessage, vContext);

  RETURN NEXT json_build_object('error', json_build_object('code', coalesce(nullif(ErrorCode, -1), 500), 'error', vErrorId, 'message', ErrorMessage));

  RETURN;
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- daemon.init_listen ----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Initialize PostgreSQL LISTEN channels for the C++ daemon process.
 * @return {SETOF json} - Error object on failure, empty on success
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION daemon.init_listen (
) RETURNS       SETOF json
AS $$
DECLARE
  vMessage      text;
  vContext      text;

  ErrorCode     int;
  ErrorMessage  text;
  vErrorId      text;
BEGIN
  PERFORM InitListen();
EXCEPTION
WHEN others THEN
  GET STACKED DIAGNOSTICS vMessage = MESSAGE_TEXT, vContext = PG_EXCEPTION_CONTEXT;

  PERFORM SetErrorMessage(vMessage);

  SELECT * INTO ErrorCode, ErrorMessage, vErrorId FROM ParseMessage(vMessage);

  PERFORM WriteRequestError(null, ErrorCode, ErrorMessage, vContext);

  RETURN NEXT json_build_object('error', json_build_object('code', coalesce(nullif(ErrorCode, -1), 500), 'error', vErrorId, 'message', ErrorMessage));

  RETURN;
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- daemon.login ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Sign in using an external JWT token, creating a local session.
 *
 * The token must be signed with the secret of the audience it names, so a
 * foreign provider's token reaches this only after the caller has verified it
 * and re-signed the payload -- which is also where the token is proved to have
 * been issued to us, and not to some other client of the same provider.
 *
 * Claim names are read through oauth2.provider_claim. A provider with no rule
 * there is read by the OpenID Connect names, which is right for every provider
 * that follows the specification.
 *
 * An existing account is reached by e-mail address only where the provider
 * confirmed the address -- through its own email_verified claim, or through
 * oauth2.provider_claim.email_trusted for a provider that sends none. Where the
 * address is taken but unconfirmed, the account is created without it.
 *
 * The phone number is read the same way: claim phone_number, confirmed by
 * phone_number_verified, or by the key phone_trusted of the provider's claim
 * mapping for a provider that sends none. A confirmed number that belongs to an
 * account whose own number is confirmed in this scope reaches that account.
 * A number that is unconfirmed, or taken by another account, is not stored.
 * The key phone_required refuses a login whose token carries no confirmed
 * number (PhoneNotConfirmed), whether or not the identity is linked already.
 * The number is read only for a provider whose mapping has one of these keys.
 * An account found by a confirmed address is linked as before; otherwise, where
 * the account the number leads to already holds another identity of the same
 * provider, or a different address, the login is refused (AccountConflict)
 * rather than merging anything.
 *
 * @param {text} pToken - External JWT access token
 * @param {text} pAgent - HTTP User-Agent string
 * @param {inet} pHost - Client IP address
 * @param {text} pScope - Scope code to sign into
 * @return {SETOF json} - Token pair on success, or error object on failure
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION daemon.login (
  pToken        text,
  pAgent        text DEFAULT null,
  pHost         inet DEFAULT null,
  pScope        text DEFAULT null
) RETURNS       SETOF json
AS $$
DECLARE
  payload       jsonb;

  token         record;
  claim         record;
  signup        record;

  account       db.user%rowtype;
  profile       db.profile%rowtype;

  uUserId       uuid;
  uScope        uuid;

  nProvider     integer;
  nAudience     integer;
  nApplication  integer;

  jName         jsonb;

  jPayload      jsonb;
  jClaims       jsonb;

  bEmailTrusted boolean;
  bPhoneTrusted boolean;
  bPhoneRequired boolean;
  bPhoneConfirmed boolean;

  jPhoneClaim   jsonb;

  uPhoneUserId  uuid;
  vPhoneUserType char;
  vPhoneUserEmail text;
  bPhoneUserVerified boolean;

  vPhone        text;
  vPhoneVerified text;
  vEmailVerified text;
  vLocale       text;

  vProviderType char;
  vProviderCode text;

  iss           text;
  aud           text;

  vSecret       text;
  vSession      text;
  vOAuthSession text;

  vMessage      text;
  vContext      text;

  ErrorCode     int;
  ErrorMessage  text;
  vErrorId      text;
BEGIN
  PERFORM SetClientHost(pHost);  -- a client request: see CheckIPTable
  SELECT convert_from(url_decode(r[2]), 'utf8')::jsonb INTO payload FROM regexp_split_to_array(pToken, '\.') r;

  iss := coalesce(payload->>'iss', 'null');
  aud := payload->>'aud';

  SELECT i.provider INTO nProvider FROM oauth2.issuer i WHERE i.code = iss;

  IF NOT FOUND THEN
    PERFORM IssuerNotFound(iss);
  END IF;

  SELECT a.id, a.application, a.secret INTO nAudience, nApplication, vSecret FROM oauth2.audience a WHERE a.provider = nProvider AND a.code = aud;

  IF NOT FOUND THEN
    PERFORM AudienceNotFound();
  END IF;

  SELECT * INTO token FROM verify(pToken, vSecret);

  IF NOT coalesce(token.valid, false) THEN
    PERFORM TokenError();
  END IF;

  FOR claim IN SELECT * FROM json_to_record(token.payload) AS x(iss text, aud text, sub text, exp double precision, nbf double precision, iat double precision, jti text)
  LOOP
    IF claim.exp <= trunc(extract(EPOCH FROM Now())) THEN
      PERFORM TokenExpired();
    END IF;

    vOAuthSession := SignIn(CreateOAuth2(nAudience, pScope), claim.aud, vSecret, pAgent, pHost);

    IF vOAuthSession IS NULL THEN
      RAISE EXCEPTION '%', GetErrorMessage();
    END IF;

    SELECT p.type, p.code INTO vProviderType, vProviderCode FROM oauth2.provider p WHERE p.id = nProvider;

    IF vProviderType = 'E' THEN

      uScope := current_scope();

      -- Claim names come from oauth2.provider_claim. A provider with no rule is
      -- read by the OpenID Connect names: they are right for everyone who
      -- follows the specification -- Google among them, which is why the rule
      -- table can stay empty and its fields are still read -- and wrong only
      -- where a provider invented its own, which is when a rule is written.
      jPayload := token.payload::jsonb;

      SELECT c.claims, c.email_trusted INTO jClaims, bEmailTrusted
        FROM oauth2.provider_claim c WHERE c.provider = nProvider;

      jClaims := coalesce(jClaims, '{}'::jsonb);

      account.email := jPayload->>coalesce(jClaims->>'email', 'email');
      account.name  := jPayload->>coalesce(jClaims->>'name', 'name');

      profile.given_name  := jPayload->>coalesce(jClaims->>'given_name', 'given_name');
      profile.family_name := jPayload->>coalesce(jClaims->>'family_name', 'family_name');
      profile.picture     := jPayload->>coalesce(jClaims->>'picture', 'picture');

      -- Read without a cast. With one provider the claim was always a JSON
      -- boolean; with any provider it is whatever that provider sends, and
      -- 'verified'::boolean raises -- landing in the handler at the bottom as a
      -- 500 on a login that should simply have treated the address as
      -- unconfirmed.
      --
      -- Absent and unreadable are answered differently, and the difference
      -- matters: this value is the only thing standing between a token and an
      -- account that already holds the same address. No claim at all is what
      -- the provider-level flag is for -- Yandex sends none, and without the
      -- flag its users could never reach an account they already own. A claim
      -- that is there but says something unrecognised is not a confirmation of
      -- anything, and the flag does not get to override it.
      vEmailVerified := lower(jPayload->>coalesce(jClaims->>'email_verified', 'email_verified'));

      IF vEmailVerified IS NULL THEN
        profile.email_verified := coalesce(bEmailTrusted, false);
      ELSE
        profile.email_verified := vEmailVerified IN ('true', 't', '1', 'yes', 'on');
      END IF;

      -- Phone number. The mapping entry is either a claim name or, for a
      -- provider that nests the number (Yandex: default_phone.number), a JSON
      -- array that is the path to it. A dotted string is not taken as a path:
      -- claim names may legitimately contain dots.
      --
      -- Read only for a provider whose rule names the phone at all (any of the
      -- keys phone, phone_trusted, phone_required): linking by number is an
      -- administrator's decision per provider, never a default that an update
      -- of the platform switches on for providers configured before it.
      IF jClaims ?| ARRAY['phone', 'phone_trusted', 'phone_required'] THEN
        jPhoneClaim := coalesce(jClaims->'phone', '"phone_number"'::jsonb);
      END IF;

      IF jsonb_typeof(jPhoneClaim) = 'array' AND jsonb_array_length(jPhoneClaim) > 0
         AND NOT EXISTS (SELECT FROM jsonb_array_elements(jPhoneClaim) e WHERE jsonb_typeof(e) <> 'string') THEN
        vPhone := jPayload #>> ARRAY(SELECT e FROM jsonb_array_elements_text(jPhoneClaim) WITH ORDINALITY AS x(e, n) ORDER BY n);
      ELSIF jsonb_typeof(jPhoneClaim) = 'string' THEN
        vPhone := jPayload->>(jPhoneClaim #>> '{}');
      END IF;

      -- The form db.user keeps (TrimPhone: digits only, 10 to 12 of them). A
      -- number that TrimPhone would refuse is treated as no number rather than
      -- raised: the login itself is not at fault.
      vPhone := nullif(regexp_replace(coalesce(vPhone, ''), '[^0-9]', '', 'g'), '');

      IF length(vPhone) BETWEEN 10 AND 12 THEN
        vPhone := TrimPhone(vPhone);
      ELSE
        vPhone := null;
      END IF;

      -- Confirmation follows the address rules exactly: a claim that is present
      -- decides; only its absence lets the provider-level flag speak.
      bPhoneTrusted  := coalesce(lower(jClaims->>'phone_trusted') IN ('true', 't', '1', 'yes', 'on'), false);
      bPhoneRequired := coalesce(lower(jClaims->>'phone_required') IN ('true', 't', '1', 'yes', 'on'), false);

      vPhoneVerified := lower(jPayload->>coalesce(jClaims->>'phone_verified', 'phone_number_verified'));

      IF vPhoneVerified IS NULL THEN
        bPhoneConfirmed := bPhoneTrusted;
      ELSE
        bPhoneConfirmed := vPhoneVerified IN ('true', 't', '1', 'yes', 'on');
      END IF;

      -- An unconfirmed number is neither stored nor used to find anyone.
      IF NOT bPhoneConfirmed THEN
        vPhone := null;
      END IF;

      bPhoneConfirmed := vPhone IS NOT NULL;

      IF bPhoneRequired AND NOT bPhoneConfirmed THEN
        PERFORM PhoneNotConfirmed();
      END IF;

      profile.phone_verified := false;

      -- Locale arrives as `ru`, as `ru-RU`, or not at all. GetLocale answers
      -- NULL to a code it does not know, which would leave the profile without
      -- one -- so fall back to the project's.
      vLocale := jPayload->>coalesce(jClaims->>'locale', 'locale');

      profile.scope     := uScope;
      profile.locale    := coalesce(GetLocale(vLocale), GetProjectLocale(), current_locale());
      profile.area      := GetAreaGuest(uScope);
      profile.interface := '00000000-0000-4004-a000-000000000003'::uuid;

      -- Account name: the local part of the address, or -- with no address --
      -- the provider's identifier for the user. The second reads badly, but
      -- inventing a name for a person is not the system's to do.
      IF account.email IS NOT NULL AND strpos(account.email, '@') > 1 THEN
        account.username := substr(account.email, 1, strpos(account.email, '@') - 1);
      ELSE
        account.username := claim.sub;
      END IF;

      account.name := coalesce(
        account.name,
        nullif(trim(concat_ws(' ', profile.family_name, profile.given_name)), ''),
        account.username
      );

      SELECT a.userid INTO uUserId FROM db.auth a WHERE a.audience = nAudience AND a.code = claim.sub;

      IF NOT FOUND THEN
        -- Linking to an existing account by address happens only where the
        -- provider CONFIRMED that address. Without this, a token carrying
        -- somebody else's unconfirmed address takes over the local account that
        -- holds it -- the whole point of the check, and the reason it is the
        -- only gate to the SELECT below.
        IF profile.email_verified THEN
          SELECT id INTO uUserId FROM db.user WHERE email = account.email;
        END IF;

        -- The same by phone number, under a stricter gate: the provider
        -- confirmed the number AND the account holding it confirmed it too, in
        -- this scope. Anything less is the takeover the address rule above
        -- exists to prevent. db.user(phone) is unique, so at most one holder.
        IF bPhoneConfirmed THEN
          SELECT u.id, u.type, u.email, coalesce(p.phone_verified, false)
            INTO uPhoneUserId, vPhoneUserType, vPhoneUserEmail, bPhoneUserVerified
            FROM db.user u LEFT JOIN db.profile p ON p.userid = u.id AND p.scope = uScope
           WHERE u.phone = vPhone;

          IF uPhoneUserId IS NOT NULL AND vPhoneUserType = 'U' AND bPhoneUserVerified THEN
            -- An account already found by a confirmed address stays the one
            -- linked, as before this branch existed: the number only adds a
            -- way in where the address found nobody.
            IF uUserId IS NULL THEN
              -- Never merged automatically: a different confirmed address on
              -- the token, or another identity of this provider already on
              -- the account, means the two may not be the same person.
              IF profile.email_verified AND account.email IS NOT NULL AND vPhoneUserEmail IS NOT NULL AND lower(vPhoneUserEmail) IS DISTINCT FROM lower(account.email) THEN
                PERFORM AccountConflict('the account with this phone number has another e-mail address');
              END IF;

              IF EXISTS (SELECT FROM db.auth a INNER JOIN oauth2.audience au ON au.id = a.audience
                          WHERE a.userid = uPhoneUserId AND au.provider = nProvider) THEN
                PERFORM AccountConflict('the account with this phone number is linked to another identity of this provider');
              END IF;

              uUserId := uPhoneUserId;
            END IF;
          END IF;
        END IF;

        -- Tested on uUserId rather than FOUND: the SELECT above is conditional,
        -- and would leave FOUND from whatever ran before it.
        IF uUserId IS NULL THEN
          -- An unconfirmed address is not stored either. Checking only the
          -- address arriving now would be half the invariant: an unconfirmed
          -- address written to db.user becomes, from that moment, a row that
          -- the confirmed branch above links to. Someone signing up through a
          -- provider we do not trust with addresses could claim anyone's, wait,
          -- and collect them when the owner arrives through a provider we do
          -- trust. db.user has nowhere to record that an address was never
          -- confirmed -- email_verified lives on db.profile, per scope -- so
          -- the address is simply not written.
          --
          -- Which also covers the constraint: db.user(email) is unique, and a
          -- confirmed address that is already taken was linked above rather
          -- than reaching this point.
          --
          -- The person gets in, and attaches the address later by signing in as
          -- its owner. That last part is policy rather than invariant -- a
          -- deployment would be within its rights to refuse the login outright
          -- instead, and the place for that switch is a column on
          -- oauth2.provider_claim. Not built until something needs it.
          IF NOT profile.email_verified THEN
            account.email := null;
          END IF;

          -- The number goes onto the new account only confirmed and free: a
          -- number already held belongs to its holder (unique, and the holder
          -- may confirm it later by SMS); an unconfirmed one was dropped above.
          IF bPhoneConfirmed AND uPhoneUserId IS NULL THEN
            account.phone := vPhone;
            profile.phone_verified := true;
          END IF;

          -- db.user(type, username) is unique too, and the local part of an
          -- address is a poor unique key across providers: alice@one and
          -- alice@two are both "alice". With one provider this took two
          -- accounts under the same domain rules to hit; with two it is
          -- ordinary, and api.signup would raise on the second -- leaving that
          -- person unable to sign in at all, ever. The provider's own
          -- identifier is unique within the provider, so fall back to it.
          -- lower(), because the question these two ask is not "is this string
          -- present" but "will CreateUser refuse this name" -- and CreateUser
          -- (admin/routine.sql) looks the name up as `username = lower(pRoleName)`
          -- while inserting pRoleName verbatim. Compared exactly, both checks
          -- answer "free" for Alice@Example.com while alice@example.com is
          -- sitting in the table; no surrogate is chosen, and CreateUser then
          -- raises RoleExists -- which is precisely the "unable to sign in at
          -- all, ever" this branch exists to prevent. The predicate here has to
          -- agree with the one that will actually refuse, not with the index.
          IF EXISTS (SELECT FROM db.user WHERE type = 'U' AND lower(username) = lower(account.username)) THEN
            IF nullif(account.email, '') IS NOT NULL THEN
              account.username := account.email;
            END IF;

            IF EXISTS (SELECT FROM db.user WHERE type = 'U' AND lower(username) = lower(account.username)) THEN
              account.username := vProviderCode || '-' || claim.sub;
            END IF;
          END IF;

          jName := jsonb_build_object('name', account.name, 'first', profile.given_name, 'last', profile.family_name);

          SELECT * INTO signup FROM api.signup(null, account.username, null, jName, account.phone, account.email, jsonb_build_object('provider', vProviderCode, 'sub', claim.sub) || row_to_json(profile)::jsonb);

          uUserId := signup.userid;
        END IF;

        INSERT INTO db.auth (userId, audience, code) VALUES (uUserId, nAudience, claim.sub);
      END IF;

      PERFORM FROM db.profile WHERE userid = uUserId AND scope = uScope;

      IF NOT FOUND THEN
        PERFORM CreateProfile(uUserId, uScope, profile.family_name, profile.given_name, null, profile.locale, profile.area, profile.interface, profile.email_verified, profile.phone_verified, profile.picture);
      END IF;

      -- Our own audience for the application the external one is registered
      -- under: the session being issued belongs to this portal, not to the
      -- provider. A deployment that adds a portal and registers an external
      -- audience under it without adding our own would otherwise pass NULL
      -- into CreateOAuth2 and fail somewhere further down with nothing naming
      -- the cause -- on a login that was correct in every other respect.
      SELECT id INTO nAudience FROM oauth2.audience WHERE provider = GetProvider('default') AND application = nApplication;

      IF NOT FOUND THEN
        PERFORM AudienceNotFound();
      END IF;

      vSession := GetSession(uUserId, CreateOAuth2(nAudience, pScope, 'offline'), pAgent, pHost, true, false);

      IF vSession IS NULL THEN
        RAISE EXCEPTION '%', GetErrorMessage();
      END IF;

      PERFORM SignOut(vOAuthSession);

      RETURN NEXT CreateToken(nAudience, oauth2_current_code(vSession));
    ELSE
      RETURN NEXT CreateToken(nAudience, oauth2_current_code(vOAuthSession));
    END IF;
  END LOOP;

  RETURN;
EXCEPTION
WHEN others THEN
  GET STACKED DIAGNOSTICS vMessage = MESSAGE_TEXT, vContext = PG_EXCEPTION_CONTEXT;

  PERFORM SetErrorMessage(vMessage);

  SELECT * INTO ErrorCode, ErrorMessage, vErrorId FROM ParseMessage(vMessage);

  PERFORM WriteRequestError(null, ErrorCode, ErrorMessage, vContext);

  RETURN NEXT json_build_object('error', json_build_object('code', coalesce(nullif(ErrorCode, -1), 500), 'error', vErrorId, 'message', ErrorMessage));

  RETURN;
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- daemon.authorize ------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Authorize by session code and return an active access token.
 * @param {varchar} pSession - Session code
 * @param {text} pAgent - HTTP User-Agent string
 * @param {inet} pHost - Client IP address
 * @return {json} - Access token with expiry, or error object on failure
 * @throws AuthenticateError - When session authentication fails
 * @throws TokenExpired - When no valid access token exists for the session
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION daemon.authorize (
  pSession      varchar,
  pAgent        text DEFAULT null,
  pHost         inet DEFAULT null
) RETURNS       json
AS $$
DECLARE
  vRequestSession text;     -- the session this request entered, once it has

  r             record;

  nToken        bigint;

  expires_in    double precision;

  vMessage      text;
  vContext      text;

  ErrorCode     int;
  ErrorMessage  text;
  vErrorId      text;
BEGIN
  PERFORM SetClientHost(pHost);  -- a client request: see CheckIPTable
  -- nothing a previous request left on the connection speaks for this one
  PERFORM SetCurrentSession(null);
  PERFORM SetCurrentUserId(null);
  IF SessionIn(pSession, pAgent, pHost) IS NULL THEN
    PERFORM AuthenticateError(GetErrorMessage());
  END IF;

  vRequestSession := pSession;

  SELECT t.id INTO nToken
    FROM db.token_header h INNER JOIN db.token t ON h.id = t.header AND t.type = 'A'
   WHERE h.session = pSession
     AND t.validFromDate <= Now()
     AND t.validToDate > Now();

  IF NOT FOUND THEN
    PERFORM TokenExpired();
  END IF;

  SELECT * INTO r FROM db.token WHERE id = nToken;

  expires_in := trunc(extract(EPOCH FROM r.validToDate)) - trunc(extract(EPOCH FROM Now()));

  RETURN json_build_object('access_token', r.token, 'token_type', 'Bearer', 'expires_in', expires_in, 'session', pSession);
EXCEPTION
WHEN others THEN
  GET STACKED DIAGNOSTICS vMessage = MESSAGE_TEXT, vContext = PG_EXCEPTION_CONTEXT;

  PERFORM SetErrorMessage(vMessage);

  SELECT * INTO ErrorCode, ErrorMessage, vErrorId FROM ParseMessage(vMessage);

  PERFORM WriteRequestError(vRequestSession, ErrorCode, ErrorMessage, vContext);

  RETURN json_build_object('error', json_build_object('code', coalesce(nullif(ErrorCode, -1), 500), 'error', vErrorId, 'message', ErrorMessage));
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- daemon.authorization_code ---------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Issue an OAuth 2.0 authorization code to a client on behalf of a user who
 *        is already signed in (the "session exists" branch of GET /oauth2/authorize).
 *        The caller proves possession of the user's session code; no credentials are
 *        re-entered and no password is required.
 *
 *        Two things gate the issue, because a signed-in browser carries its cookies
 *        wherever a third-party page sends it:
 *
 *          - the client must belong to an *internal* provider. Membership in
 *            oauth2.audience under an external provider (google, yandex) is
 *            registration for verifying that provider's tokens, not a client of
 *            ours, and must not yield codes for our users;
 *
 *          - the user must have granted this client consent covering the requested
 *            scopes. Registration is not permission. Without a standing consent the
 *            function refuses with consent_required, and the caller shows the consent
 *            screen; the answer comes back with pConsent := true.
 *
 *          - the client must be one that can host a user agent — an application of
 *            type 'W' or 'N'. A service client has no browser to sign a user in to,
 *            and the elevation below, running under the system client, says nothing
 *            about who asked.
 *
 *          - the user must already have a profile in one of the requested scopes.
 *            CheckUserProfile would otherwise create one, and for an administrator
 *            it creates an administrative one; a request arriving as a redirect
 *            from another site must not provision access.
 *
 *        Substitution is performed under the *system* OAuth 2.0 client rather than
 *        under the requesting client, so a client registered by an oauth2.audience
 *        row alone — with no matching db.user — is supported. The issued code is
 *        bound to pClientId, pRedirectURI and pScope; daemon.token verifies all
 *        three on exchange.
 *
 *        Note: pRedirectURI is *not* validated against a whitelist here — the
 *        platform keeps no per-client redirect URI list. The caller (AuthServer)
 *        must validate it against its own client registry before calling.
 * @param {varchar} pSession - Session code of the signed-in user
 * @param {text} pClientId - Client identifier the code is issued to (oauth2.audience.code)
 * @param {text} pRedirectURI - Redirect URI the code is bound to; must be replayed on exchange
 * @param {text} pScope - Space-separated scope codes
 * @param {text} pState - OAuth 2.0 state parameter, echoed back on success
 * @param {text} pAccessType - 'online' or 'offline' ('offline' yields a refresh token)
 * @param {text} pAgent - HTTP User-Agent string
 * @param {inet} pHost - Client IP address
 * @param {boolean} pConsent - true when the user has just answered the consent screen; records the consent and proceeds
 * @param {integer} pMaxAge - OpenID Connect max_age: refuse with login_required when the session was authenticated longer ago than this many seconds
 * @param {text} pCodeChallenge - PKCE code challenge (RFC 7636, method S256; the caller refuses any other method); bound to the code, daemon.token then requires the matching code_verifier
 * @return {json} - {"code": ..., "state": ...} on success, or error object on failure
 * @see daemon.token, daemon.authorize, CheckOAuth2Consent, SetOAuth2Consent, GetInternalAudience
 * @since 1.2.11
 */
CREATE OR REPLACE FUNCTION daemon.authorization_code (
  pSession      varchar,
  pClientId     text,
  pRedirectURI  text,
  pScope        text DEFAULT null,
  pState        text DEFAULT null,
  pAccessType   text DEFAULT null,
  pAgent        text DEFAULT null,
  pHost         inet DEFAULT null,
  pConsent      boolean DEFAULT false,
  pMaxAge       integer DEFAULT null,
  pCodeChallenge text DEFAULT null
) RETURNS       json
AS $$
DECLARE
  result        jsonb;

  bPublicClient boolean;

  uUserId       uuid;

  nAudience     integer;
  nOAuth2       bigint;

  vApplicationType char;

  arScopes      text[];

  vSystemId     text;
  vSystemSecret text;
  vSystemSession text;

  vSession      text;
  vCode         text;

  vMessage      text;
  vContext      text;

  ErrorCode     int;
  ErrorMessage  text;
  vErrorId      text;
BEGIN
  PERFORM SetClientHost(pHost);  -- a client request: see CheckIPTable
  IF NULLIF(pClientId, '') IS NULL THEN
  -- The "error" field here is an RFC 6749 §5.2 code, not a catalogue identifier:
  -- this is a protocol response, and the protocol says what belongs in it. The
  -- exception handlers of this file put vErrorId in the same field, which is the
  -- other shape daemon.* answers with — see api.* for the same convention. Where a
  -- handler ends in a response like this one, vErrorId is read from ParseMessage
  -- and deliberately not used.
    RETURN json_build_object('error', json_build_object('code', 400, 'error', 'invalid_request', 'message', 'Missing parameter: client_id'));
  END IF;

  IF NULLIF(pRedirectURI, '') IS NULL THEN
    RETURN json_build_object('error', json_build_object('code', 400, 'error', 'invalid_request', 'message', 'Missing parameter: redirect_uri'));
  END IF;

  -- PKCE (RFC 7636). The only method is S256, and the caller refuses every other
  -- one before it gets here, so the method itself is not passed. An S256 challenge
  -- is the BASE64URL of a SHA-256 digest without padding: 43 characters.
  pCodeChallenge := NULLIF(pCodeChallenge, '');

  IF pCodeChallenge IS NOT NULL AND pCodeChallenge !~ '^[A-Za-z0-9_-]{43}$' THEN
    RETURN json_build_object('error', json_build_object('code', 400, 'error', 'invalid_request', 'message', 'Invalid parameter: code_challenge'));
  END IF;

  pAccessType := coalesce(pAccessType, 'online');

  IF SessionIn(pSession, pAgent, pHost) IS NULL THEN
    SELECT * INTO ErrorCode, ErrorMessage, vErrorId FROM ParseMessage(GetErrorMessage());
    RETURN json_build_object('error', json_build_object('code', 401, 'error', 'access_denied', 'message', ErrorMessage));
  END IF;

  uUserId := current_userid();

  -- OpenID Connect max_age: "Maximum Authentication Age … If the elapsed time is
  -- greater than this value, the OP MUST attempt to actively re-authenticate the
  -- End-User."
  --
  -- Measured from db.session.created, which is when the user actually
  -- authenticated, not from updated, which every request moves. Without this a
  -- relying party had no way to ask for a fresh sign-in: a session left open on a
  -- shared browser answered exactly like one opened a moment ago, and the caller
  -- could only take it or leave it. login_required is the answer the specification
  -- names, and the caller turns it into the sign-in page.
  IF pMaxAge IS NOT NULL THEN
    IF EXISTS (SELECT 1 FROM db.session
                WHERE code = pSession
                  AND created < Now() - make_interval(secs => greatest(pMaxAge, 0))) THEN
      RETURN json_build_object('error', json_build_object('code', 401, 'error', 'login_required', 'message', 'The session is older than the requested max_age.'));
    END IF;
  END IF;

  pConsent := coalesce(pConsent, false);

  -- Internal providers only: an audience row under google or yandex registers that
  -- provider's tokens for verification, and must not be able to collect codes for
  -- our users. Resolving by code alone would also be ambiguous — oauth2.audience is
  -- unique by (provider, code), so SELECT ... INTO would pick an arbitrary row.
  nAudience := GetInternalAudience(pClientId);

  IF nAudience IS NULL THEN
    RETURN json_build_object('error', json_build_object('code', 401, 'error', 'invalid_client', 'message', 'The OAuth 2.0 client was not FOUND.'));
  END IF;

  -- The requesting client's own right to ask, checked apart from the elevation
  -- below. The elevation runs under the system client and therefore proves nothing
  -- about who asked: without this, any audience row at all would do.
  --
  -- What is asked for here is an authorization code for a user who is signed in to
  -- a browser. Only a client that can host a user agent has any use for one, and
  -- oauth2.application already records which those are: 'W' web and 'N' native. A
  -- service client ('S') has no browser and no user — a code issued to one would be
  -- a user's session handed to a machine-to-machine account.
  --
  -- Compare the ticket grant below, which reaches the same conclusion differently:
  -- it signs in as the requesting client with that client's own secret, which is
  -- possible there and not here, because the caller is a browser that cannot hold
  -- one.
  SELECT p.type, a.public_client INTO vApplicationType, bPublicClient
    FROM oauth2.audience a
         INNER JOIN oauth2.application p ON p.id = a.application
   WHERE a.id = nAudience;

  IF coalesce(vApplicationType, 'S') NOT IN ('W', 'N') THEN
    RETURN json_build_object('error', json_build_object('code', 401, 'error', 'unauthorized_client', 'message', 'The client is not authorized to obtain an authorization code.'));
  END IF;

  -- A public client redeems the code without a secret, so the code alone must not
  -- be enough: daemon.token asks it for the verifier. Refused here as well, so that
  -- no code is issued that the client could never redeem.
  IF coalesce(bPublicClient, false) AND pCodeChallenge IS NULL THEN
    RETURN json_build_object('error', json_build_object('code', 400, 'error', 'invalid_request', 'reason', 'pkce_required',
                                                'message', 'PKCE is required for this client: missing parameter code_challenge.'));
  END IF;

  -- The consent gate needs its table. Without this check a database updated with
  -- routines but not patches (runme.sh --update, no --patch) fails inside
  -- CheckOAuth2Consent and surfaces as an anonymous 500 from the handler below,
  -- with nothing in the log to say which step is missing.
  IF to_regclass('db.oauth2_consent') IS NULL THEN
    PERFORM WriteToEventLog('E', 5000, 'exception', 'error', 'db.oauth2_consent is missing: apply patch P00000011 before serving authorization codes.');
    RETURN json_build_object('error', json_build_object('code', 500, 'error', 'server_error', 'message', 'The authorization server is not fully migrated.'));
  END IF;

  -- Normalised the same way CreateOAuth2 will normalise it below, so that what the
  -- user consented to and what the code actually carries cannot drift apart.
  arScopes := ScopeToArray(pScope);

  -- The user must already have a profile in one of the scopes asked for.
  --
  -- GetSession calls CheckUserProfile, which creates one when there is none — and
  -- for a member of the administrator group it creates it with an administrative
  -- area and the administrator interface. That is reasonable where it was written,
  -- on a login the user initiated. Here the request arrives as a redirect from
  -- somebody else's site naming whichever scope it likes, so provisioning would
  -- mean a third party deciding this user now has access to that scope — and for an
  -- administrator, privileged access. Granting access is not something an
  -- authorization request should do as a side effect.
  --
  -- Scope codes are matched through db.scope_alias as well: ScopeToArray accepts an
  -- alias and returns it unchanged, so comparing against db.scope.code alone would
  -- refuse a request that names a scope by its other name.
  IF NOT EXISTS (
      SELECT 1
        FROM db.profile p
       WHERE p.userid = uUserId
         AND p.scope IN (SELECT s.id FROM db.scope s WHERE s.code = ANY(arScopes)
                          UNION
                         SELECT a.scope FROM db.scope_alias a WHERE a.code = ANY(arScopes)))
  THEN
    PERFORM WriteToEventLog('E', 4003, 'auth', 'error',
      format('No profile for this user in the requested scope; refused to create one from an authorization request (client %s).', pClientId));
    RETURN json_build_object('error', json_build_object('code', 401, 'error', 'access_denied', 'message', 'The user has no profile in the requested scope.'));
  END IF;

  IF pConsent THEN
    -- An empty scope expands to *every* scope in db.scope. Recording that as consent
    -- would turn one click under a short list of permissions into a standing grant
    -- over everything, and every later request by this client would pass silently.
    -- The caller is expected to have resolved the scope to something explicit — the
    -- consent screen shows the user what they are agreeing to, and this is the same
    -- list.
    IF NULLIF(pScope, '') IS NULL THEN
      RETURN json_build_object('error', json_build_object('code', 400, 'error', 'invalid_scope', 'message', 'Consent requires an explicit scope.'));
    END IF;

    PERFORM SetOAuth2Consent(uUserId, nAudience, arScopes);
  ELSIF NOT CheckOAuth2Consent(uUserId, nAudience, arScopes) THEN
    -- Registration is not permission. Ask the user before handing out a code —
    -- refused here, before the elevation below, so that a request that will not be
    -- served costs no system login at all.
    RETURN json_build_object('error', json_build_object('code', 403, 'error', 'consent_required', 'message', 'The user has not granted this client access.'));
  END IF;

  -- Elevate: GetSession requires the "substitute user" ACL bit, which the signed-in
  -- user does not have. The system client does — and it exists in every database.
  vSystemId := oauth2_system_client_id();

  SELECT a.secret INTO vSystemSecret FROM oauth2.audience a WHERE a.code = vSystemId;

  IF NOT FOUND THEN
    RETURN json_build_object('error', json_build_object('code', 500, 'error', 'server_error', 'message', 'The system OAuth 2.0 client was not FOUND.'));
  END IF;

  -- The elevation session is a throwaway: give it the system client's own scope,
  -- not the one the client asked for, which the system user may have no profile in.
  -- Checked before signing in, and this is not belt-and-braces.
  --
  -- A secret rotated in oauth2.audience without re-running CreateUser makes SignIn
  -- record a failed sign-in of the system user on every request that gets this far,
  -- counted by the client address. CheckPassword answers the same question and
  -- records nothing.
  IF NOT CheckPassword(vSystemId, vSystemSecret) THEN
    PERFORM WriteToEventLog('E', 5000, 'exception', 'error',
      format('The system OAuth 2.0 client "%s" cannot sign in: %s. The db.user password and the oauth2.audience secret have diverged; re-run CreateUser for that client.',
             vSystemId, GetErrorMessage()));
    RETURN json_build_object('error', json_build_object('code', 500, 'error', 'server_error', 'message', 'The authorization server is not configured correctly.'));
  END IF;

  vSystemSession := SignIn(CreateSystemOAuth2(), vSystemId, vSystemSecret, pAgent, pHost);

  IF vSystemSession IS NULL THEN
    SELECT * INTO ErrorCode, ErrorMessage, vErrorId FROM ParseMessage(GetErrorMessage());
    PERFORM WriteToEventLog('E', ErrorCode, 'exception', 'error', ErrorMessage);
    RETURN json_build_object('error', json_build_object('code', 500, 'error', 'server_error', 'message', 'The system OAuth 2.0 client is not authorized.'));
  END IF;

  nOAuth2 := CreateOAuth2(nAudience, arScopes, pAccessType, pRedirectURI, pState);

  IF pCodeChallenge IS NOT NULL THEN
    UPDATE db.oauth2 SET code_challenge = pCodeChallenge WHERE id = nOAuth2;
  END IF;

  vSession := GetSession(uUserId, nOAuth2, pAgent, pHost, true, false);

  SELECT * INTO ErrorCode, ErrorMessage, vErrorId FROM ParseMessage(GetErrorMessage());

  PERFORM SignOut(vSystemSession);

  IF vSession IS NULL THEN
    PERFORM WriteToEventLog('E', ErrorCode, 'exception', 'error', ErrorMessage);
    RETURN json_build_object('error', json_build_object('code', 401, 'error', 'access_denied', 'message', 'The user could not be signed in to this client.'));
  END IF;

  vCode := oauth2_current_code(vSession);

  IF vCode IS NULL THEN
    RETURN json_build_object('error', json_build_object('code', 500, 'error', 'server_error', 'message', 'Authorization code was not issued.'));
  END IF;

  result := jsonb_build_object('code', vCode);

  IF pState IS NOT NULL THEN
    result := result || jsonb_build_object('state', pState);
  END IF;

  RETURN result;
EXCEPTION
WHEN others THEN
  GET STACKED DIAGNOSTICS vMessage = MESSAGE_TEXT, vContext = PG_EXCEPTION_CONTEXT;

  PERFORM SetErrorMessage(vMessage);

  SELECT * INTO ErrorCode, ErrorMessage, vErrorId FROM ParseMessage(vMessage);

  PERFORM WriteRequestError(null, ErrorCode, ErrorMessage, vContext);

  -- GetSession refuses by raising, not by returning NULL — AccessDenied,
  -- LoginError, UserLockError, PasswordExpired and LoginIPTableError all land here.
  -- Reporting them as server_error told the client the server had broken when in
  -- fact it had decided, and RFC 6749 §4.1.2.1 asks for access_denied. Worse, the
  -- reason travelled with it: the caller puts error_description into a redirect, so
  -- "the account is locked until 14:20" ended up in the address bar, the Referer
  -- and the browser history.
  --
  -- Mapped by the code ParseMessage already extracted, rather than by matching the
  -- message, which is localised, or the raising function, which the handler cannot
  -- see. 4xx is a decision about this request; anything else is the server failing.
  -- The reason itself stays in the event log, written just above.
  IF ErrorCode BETWEEN 400 AND 499 THEN
    RETURN json_build_object('error', json_build_object('code', 401, 'error', 'access_denied', 'message', 'The user could not be signed in to this client.'));
  END IF;

  RETURN json_build_object('error', json_build_object('code', coalesce(nullif(ErrorCode, -1), 500), 'error', 'server_error', 'message', 'The authorization server could not complete the request.'));
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, public, pg_temp;

--------------------------------------------------------------------------------
-- ChallengeRegistrationPhoneOccupied -----------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Check whether an account holds the canonical registration phone.
 * @param {text} pPhone - Validated ASCII digits from the registration challenge
 * @return {boolean} true when any account holds the number
 * @since 1.2.49
 */
CREATE OR REPLACE FUNCTION kernel.ChallengeRegistrationPhoneOccupied (
  pPhone    text
) RETURNS   boolean
AS $$
  SELECT CASE
    WHEN EXISTS (SELECT FROM db.user WHERE phone = pPhone) THEN true
    -- Keep the same ASCII digits as TrimPhone without validating stored values.
    ELSE EXISTS (
      SELECT FROM db.user
       WHERE phone IS NOT NULL
         AND regexp_replace(phone COLLATE "C", '[^0-9]', '', 'g') = pPhone
    )
  END;
$$ LANGUAGE sql STABLE
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- daemon.authorization_challenge ----------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Sign a user in with a one-time code sent by SMS and issue an authorization code (Authorization Challenge Endpoint of OAuth 2.0 for First-Party Applications).
 *
 * An existing user signs in with two requests. Registration adds a third request.
 *
 * Step 1 — client_id, response_type=code, scope, code_challenge with
 * code_challenge_method=S256 (both required), login_hint (the phone number),
 * hashcode (optional, 11 characters, appended to the SMS). The answer is the same whether the
 * number belongs to a user or not: 403 insufficient_authorization with a fresh
 * auth_session and expires_in. Codes are sent to a verified number in the
 * requested scope, or to a number eligible for SMS registration.
 *
 * Step 2 — client_id, auth_session, otp. The right code: 200 with
 * authorization_code, bound to the client and to the code_challenge of step 1,
 * issued without redirect_uri and exchanged at daemon.token
 * (grant_type=authorization_code with code_verifier). A wrong code: 403
 * insufficient_authorization, the attempt counts. An unknown, expired or spent
 * auth_session, one of another client, or one out of attempts: 400 invalid_session.
 *
 * For registration, the right code returns registration_required and the
 * current consent documents. Step 3 sends the same auth_session and a
 * registration object containing name, optional email and consent codes.
 * The name is a string of 1 to 100 characters after trimming, or an object with
 * a non-empty first name and an optional last name; anything else is 400
 * invalid_request (Invalid parameter: registration). The documents are read
 * again before the registration is completed. A 4xx refusal of the registration
 * hook (for example an e-mail address that belongs to another account) is 400
 * invalid_request with error_code (its ERR-GGG-CCC identifier) and
 * error_description; the verified session stays open and the step can be
 * repeated with other data without another code. Each such refusal counts as an
 * attempt of the session; once the attempts are used up the session is
 * invalid_session and a new code is requested.
 *
 * Only a client marked by SetAudienceAuthorizationChallenge is served; the client
 * is not authenticated by a secret. Code requests are limited per phone number,
 * counted for any number, and per client address; over the limit: 429 slow_down
 * with retry_after. The limits are read from the registry key
 * CONFIG\OAuth2\Challenge; a missing or non-positive value reads the default:
 * Interval 60 (seconds between two codes to one number), PerHour 5, PerDay 10
 * (codes to one number), HostPerHour 20 (codes from one address), Attempts 5
 * (wrong codes and registration refusals per auth_session), Lifetime 300 (seconds), Length 6 (digits, 4 to 9;
 * a value below 4 reads 4, above 9 reads 9). With Length below 6 Attempts is at most 3.
 *
 * RegisterPerHour defaults to 100 queued registration codes across all clients.
 * The registration phone is encrypted with the auth_session until consumed.
 * Only hashes of the auth_session and the one-time code are stored.
 *
 * An optional configuration hook kernel.ChallengeFixedCode(pPhone text, pUserId uuid) RETURNS text
 * may fix the code of an existing user's number: a non-empty answer is that code and no SMS
 * is sent; NULL, an empty string, a wrong-length answer, an error or no hook leaves the random code.
 * Limits and attempts are unchanged. The fixed code is the same in every session, so wrong guesses add up
 * across sessions: use it only for a number that holds no real account.
 *
 * @param {text} pClientId - OAuth 2.0 client identifier (oauth2.audience.code)
 * @param {jsonb} pPayload - Request body
 * @param {text} pAgent - HTTP User-Agent string
 * @param {inet} pHost - Client IP address
 * @return {json} - {"code": <HTTP status>, "body": {...}, "retry_after": <seconds, with 429 only>};
 *                  {"error": {"code", "error", "message"}} when the request could not be completed
 * @see SetAudienceAuthorizationChallenge, daemon.authorization_code, daemon.token
 * @since 1.2.48
 */
CREATE OR REPLACE FUNCTION daemon.authorization_challenge (
  pClientId         text,
  pPayload          jsonb,
  pAgent            text DEFAULT null,
  pHost             inet DEFAULT null
) RETURNS           json
AS $$
DECLARE
  cKey              constant text := 'CONFIG\OAuth2\Challenge';

  r                 db.auth_challenge%rowtype;

  nInterval         integer;
  nPerHour          integer;
  nPerDay           integer;
  nHostPerHour      integer;
  nRegisterPerHour  integer;
  nAttempts         integer;
  nLifetime         integer;
  iRegistrationWindow interval;
  nLength           integer;

  nAudience         integer;
  nOAuth2           bigint;
  nRetry            integer;

  bEnabled          boolean;
  bRegistration     boolean;
  bComplete         boolean;
  bPhoneOccupied    boolean;
  bNameValid        boolean;

  jRegistration     jsonb;
  jDocuments        jsonb;
  arConsents        text[];

  uScope            uuid;
  arScopeIds        uuid[];
  uSms              uuid;
  tsRequest         timestamptz;
  vApplicationType  char;

  uUserId           uuid;
  arUsers           uuid[];
  arScopes          text[];

  vAuthSession      text;
  vSessionHash      text;
  vPhone            text;
  vPhoneHash        text;
  vOtp              text;
  vCodeHash         text;
  vCodeChallenge    text;
  vHashCode         text;
  vLocale           text;
  vProfile          text;
  vMessage          text;

  vSystemId         text;
  vSystemSecret     text;
  vSystemSession    text;
  vSession          text;
  vCode             text;

  vContext          text;
  vConstraint       text;
  vSchema           text;
  vTable            text;

  ErrorCode         int;
  ErrorMessage      text;
  vErrorId          text;
BEGIN
  PERFORM SetClientHost(pHost);  -- a client request: see CheckIPTable

  -- Every answer of a decision is {"code", "body"}: the caller writes body as the
  -- HTTP body under status code. The body is an RFC 6749 §5.2 error object, or
  -- the draft's insufficient_authorization with auth_session, which the error
  -- envelope of the other daemon.* answers could not carry.
  IF NULLIF(pClientId, '') IS NULL THEN
    RETURN json_build_object('code', 400, 'body', json_build_object('error', 'invalid_request', 'error_description', 'Missing parameter: client_id'));
  END IF;

  -- Internal providers only, as for daemon.authorization_code.
  nAudience := GetInternalAudience(pClientId);

  IF nAudience IS NULL THEN
    RETURN json_build_object('code', 401, 'body', json_build_object('error', 'invalid_client', 'error_description', 'The OAuth 2.0 client was not found.'));
  END IF;

  SELECT p.type, a.authorization_challenge, a.challenge_registration
    INTO vApplicationType, bEnabled, bRegistration
    FROM oauth2.audience a
         INNER JOIN oauth2.application p ON p.id = a.application
   WHERE a.id = nAudience;

  -- A client that hosts a user (web or native) and that an administrator has
  -- allowed this sign-in; nobody else.
  IF coalesce(vApplicationType, 'S') NOT IN ('W', 'N') OR NOT coalesce(bEnabled, false) THEN
    RETURN json_build_object('code', 400, 'body', json_build_object('error', 'unauthorized_client', 'error_description', 'The client is not authorized to use this endpoint.'));
  END IF;

  -- The table and the column come with patch P00000048.
  IF to_regclass('db.auth_challenge') IS NULL THEN
    PERFORM WriteToEventLog('E', 5000, 'exception', 'error', 'db.auth_challenge is missing: apply patch P00000048 before serving the authorization challenge.');
    RETURN json_build_object('error', json_build_object('code', 500, 'error', 'server_error', 'message', 'The authorization server is not fully migrated.'));
  END IF;

  -- The limits. A value the registry does not hold, or holds as zero or below,
  -- reads the default: the limit cannot be switched off.
  nInterval := coalesce(NULLIF(greatest(RegGetValueInteger('CURRENT_CONFIG', cKey, 'Interval', null), 0), 0), 60);
  nPerHour := coalesce(NULLIF(greatest(RegGetValueInteger('CURRENT_CONFIG', cKey, 'PerHour', null), 0), 0), 5);
  nPerDay := coalesce(NULLIF(greatest(RegGetValueInteger('CURRENT_CONFIG', cKey, 'PerDay', null), 0), 0), 10);
  nHostPerHour := coalesce(NULLIF(greatest(RegGetValueInteger('CURRENT_CONFIG', cKey, 'HostPerHour', null), 0), 0), 20);
  nAttempts := coalesce(NULLIF(greatest(RegGetValueInteger('CURRENT_CONFIG', cKey, 'Attempts', null), 0), 0), 5);
  nLifetime := coalesce(NULLIF(greatest(RegGetValueInteger('CURRENT_CONFIG', cKey, 'Lifetime', null), 0), 0), 300);
  -- The length of the code: 4 to 9 digits, 6 by default (a missing or non-positive
  -- value). With a code shorter than 6 digits the attempts of a session are capped at 3.
  nLength := least(greatest(coalesce(NULLIF(greatest(RegGetValueInteger('CURRENT_CONFIG', cKey, 'Length', null), 0), 0), 6), 4), 9);

  IF nLength < 6 THEN
    nAttempts := least(nAttempts, 3);
  END IF;

  bRegistration := bRegistration AND ChallengeRegistrationAvailable();
  bComplete := coalesce(pPayload ? 'registration', false);
  vAuthSession := NULLIF(pPayload->>'auth_session', '');

  IF bComplete AND vAuthSession IS NULL THEN
    RETURN json_build_object('code', 400, 'body', json_build_object('error', 'invalid_session', 'error_description', 'The auth_session is not valid.'));
  END IF;

  ------------------------------------------------------------------------------
  -- Steps 2 and 3: verify the code or complete registration
  ------------------------------------------------------------------------------

  IF vAuthSession IS NOT NULL THEN
    vSessionHash := encode(digest(vAuthSession, 'sha256'), 'hex');

    IF bComplete AND bRegistration THEN
      -- Take the phone lock before locking the row, as on code requests.
      SELECT phone_hash INTO vPhoneHash FROM db.auth_challenge
       WHERE session_hash = vSessionHash AND audience = nAudience AND verified IS NOT NULL
         AND spent IS NULL AND expires > clock_timestamp();
      IF FOUND THEN
        PERFORM pg_advisory_xact_lock(hashtext('auth_challenge:phone:' || vPhoneHash));
      END IF;
    END IF;

    SELECT * INTO r FROM db.auth_challenge WHERE session_hash = vSessionHash FOR UPDATE;

    IF NOT FOUND OR r.audience <> nAudience OR r.spent IS NOT NULL OR r.expires <= clock_timestamp() OR r.attempts >= nAttempts
       OR (NOT bComplete AND r.code_expires <= clock_timestamp())
       OR (bComplete AND (vPhoneHash IS NULL OR r.verified IS NULL OR r.registration_phone IS NULL OR r.registration_scope IS NULL))
       OR (r.registration_scope IS NOT NULL AND NOT bRegistration) THEN
      RETURN json_build_object('code', 400, 'body', json_build_object('error', 'invalid_session', 'error_description', 'The auth_session is not valid.'));
    END IF;

    IF bComplete THEN
      jRegistration := pPayload->'registration';

      -- The name is a non-empty string of up to 100 characters after trimming, or
      -- an object with a non-empty first name and an optional last name.
      bNameValid := CASE jsonb_typeof(jRegistration->'name')
          WHEN 'string' THEN
            char_length(coalesce(btrim(jRegistration->>'name', E' \t\r\n'), '')) BETWEEN 1 AND 100
          WHEN 'object' THEN
            jsonb_typeof(jRegistration#>'{name,first}') = 'string'
            AND char_length(coalesce(btrim(jRegistration#>>'{name,first}', E' \t\r\n'), '')) BETWEEN 1 AND 100
            AND (NOT (jRegistration->'name') ? 'last'
                 OR jsonb_typeof(jRegistration#>'{name,last}') = 'null'
                 OR (jsonb_typeof(jRegistration#>'{name,last}') = 'string'
                     AND char_length(btrim(jRegistration#>>'{name,last}', E' \t\r\n')) <= 100))
          ELSE false
          END;

      IF pPayload ? 'otp'
         OR jsonb_typeof(jRegistration) IS DISTINCT FROM 'object'
         OR NOT bNameValid
         OR (jRegistration ? 'email' AND jsonb_typeof(jRegistration->'email') NOT IN ('string', 'null'))
         OR (jRegistration ? 'consents' AND jsonb_typeof(jRegistration->'consents') IS DISTINCT FROM 'array') THEN
        RETURN json_build_object('code', 400, 'body', json_build_object('error', 'invalid_request', 'error_description', 'Invalid parameter: registration'));
      END IF;

      IF EXISTS (SELECT FROM jsonb_array_elements(jRegistration->'consents') AS c WHERE jsonb_typeof(c) <> 'string') THEN
        RETURN json_build_object('code', 400, 'body', json_build_object('error', 'invalid_request', 'error_description', 'Invalid parameter: consents'));
      END IF;

      SELECT coalesce(array_agg(DISTINCT c), ARRAY[]::text[]) INTO arConsents
        FROM jsonb_array_elements_text(jRegistration->'consents') AS c;
    ELSE
      vOtp := NULLIF(pPayload->>'otp', '');

      IF vOtp IS NOT NULL THEN
        vCodeHash := encode(hmac(vOtp || ':' || r.session_hash, GetSecretKey(), 'sha256'), 'hex');
      END IF;

      IF r.code_hash IS NULL OR vCodeHash IS DISTINCT FROM r.code_hash THEN
        UPDATE db.auth_challenge SET attempts = attempts + 1 WHERE id = r.id;

        RETURN json_build_object('code', 403, 'body', json_build_object('error', 'insufficient_authorization', 'error_description', 'The code is not valid.',
                                 'auth_session', vAuthSession, 'expires_in', greatest(ceil(extract(EPOCH FROM r.expires - clock_timestamp()))::integer, 1)));
      END IF;
    END IF;

    uUserId := r.userid;
    uScope := r.registration_scope;

    IF uScope IS NULL THEN
      -- Consume a sign-in code before issuing an authorization code.
      UPDATE db.auth_challenge SET spent = clock_timestamp() WHERE id = r.id;
    END IF;

    -- The code is issued as daemon.authorization_code issues it: the system
    -- client signs in, opens the user's session under a new db.oauth2 row of the
    -- requesting client, and signs out. Offline, so that the exchange yields a
    -- refresh token; no redirect_uri, none is sent at the exchange.
    vSystemId := oauth2_system_client_id();

    SELECT a.secret INTO vSystemSecret FROM oauth2.audience a WHERE a.code = vSystemId;

    IF NOT FOUND THEN
      RETURN json_build_object('error', json_build_object('code', 500, 'error', 'server_error', 'message', 'The system OAuth 2.0 client was not FOUND.'));
    END IF;

    -- CheckPassword, not a failed SignIn: see daemon.authorization_code.
    IF NOT CheckPassword(vSystemId, vSystemSecret) THEN
      PERFORM WriteToEventLog('E', 5000, 'exception', 'error',
        format('The system OAuth 2.0 client "%s" cannot sign in: %s. The db.user password and the oauth2.audience secret have diverged; re-run CreateUser for that client.',
               vSystemId, GetErrorMessage()));
      RETURN json_build_object('error', json_build_object('code', 500, 'error', 'server_error', 'message', 'The authorization server is not configured correctly.'));
    END IF;

    vSystemSession := SignIn(CreateSystemOAuth2(), vSystemId, vSystemSecret, pAgent, pHost);

    IF vSystemSession IS NULL THEN
      SELECT * INTO ErrorCode, ErrorMessage, vErrorId FROM ParseMessage(GetErrorMessage());
      PERFORM WriteToEventLog('E', ErrorCode, 'exception', 'error', ErrorMessage);
      RETURN json_build_object('error', json_build_object('code', 500, 'error', 'server_error', 'message', 'The system OAuth 2.0 client is not authorized.'));
    END IF;

    IF uScope IS NOT NULL THEN
      jDocuments := kernel.ChallengeRegistrationDocuments()::jsonb;
      IF jsonb_typeof(jDocuments) IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'The registration documents must be an array.';
      END IF;

      IF EXISTS (
        SELECT FROM jsonb_array_elements(jDocuments) AS d
         WHERE jsonb_typeof(d->'code') IS DISTINCT FROM 'string' OR nullif(d->>'code', '') IS NULL
            OR jsonb_typeof(d->'required') IS DISTINCT FROM 'boolean'
      ) OR (SELECT count(*) <> count(DISTINCT d->>'code') FROM jsonb_array_elements(jDocuments) AS d) THEN
        RAISE EXCEPTION 'The registration documents must have unique codes and a required flag.';
      END IF;

      IF NOT bComplete OR EXISTS (
        SELECT FROM jsonb_array_elements(jDocuments) AS d
         WHERE (d->'required' = 'true'::jsonb AND NOT (d->>'code' = ANY(arConsents)))
        UNION ALL
        SELECT FROM unnest(arConsents) AS c
         WHERE NOT EXISTS (SELECT FROM jsonb_array_elements(jDocuments) AS d WHERE d->>'code' = c)
      ) THEN
        IF NOT bComplete AND r.verified IS NULL THEN
          iRegistrationWindow := RegGetPositiveInterval(cKey, 'RegistrationWindow', interval '30 minutes');
          tsRequest := clock_timestamp();
          UPDATE db.auth_challenge
             SET verified = tsRequest, code_expires = expires,
                 expires = greatest(expires, least(tsRequest, expires) + iRegistrationWindow)
           WHERE id = r.id
           RETURNING expires INTO r.expires;
        END IF;

        PERFORM SignOut(vSystemSession);
        RETURN json_build_object('code', 403, 'body', json_build_object('error', 'insufficient_authorization',
                                 'auth_session', vAuthSession, 'expires_in', greatest(ceil(extract(EPOCH FROM r.expires - clock_timestamp()))::integer, 1),
                                 'registration_required', true, 'documents', jDocuments));
      END IF;

      vPhone := pgp_sym_decrypt(r.registration_phone, vAuthSession);

      bPhoneOccupied := kernel.ChallengeRegistrationPhoneOccupied(vPhone);
      IF NOT bPhoneOccupied THEN
        BEGIN
          uUserId := kernel.ChallengeRegistration(vPhone, jRegistration->'name', nullif(jRegistration->>'email', ''), arConsents, pHost, pAgent);
        EXCEPTION
          WHEN unique_violation THEN
            GET STACKED DIAGNOSTICS vSchema = SCHEMA_NAME, vTable = TABLE_NAME, vConstraint = CONSTRAINT_NAME;
            -- Another writer can claim the phone without the challenge lock.
            -- Its insert may conflict on another key before the phone index.
            bPhoneOccupied := CASE
              WHEN vSchema = 'db' AND vTable = 'user' AND vConstraint = 'user_phone_idx' THEN true
              ELSE kernel.ChallengeRegistrationPhoneOccupied(vPhone)
            END;
            IF NOT bPhoneOccupied THEN
              RAISE;
            END IF;
          WHEN others THEN
            GET STACKED DIAGNOSTICS ErrorMessage = MESSAGE_TEXT;

            SELECT * INTO ErrorCode, ErrorMessage, vErrorId FROM ParseMessage(ErrorMessage);

            -- The hook refused this registration for a reason the client can correct
            -- (for example an e-mail address that belongs to another account). The
            -- work of the hook is rolled back with this block; the verified session
            -- stays open, so the request can be repeated without another code. Each
            -- refusal is counted in the attempts of the session: once they are used
            -- up the session is not valid and a new code is required.
            IF ErrorCode BETWEEN 400 AND 499 AND vErrorId IS NOT NULL THEN
              UPDATE db.auth_challenge SET attempts = attempts + 1 WHERE id = r.id;
              -- The text names the address the user typed: the log keeps the identifier only.
              PERFORM WriteToEventLog('W', ErrorCode, 'exception', 'warning', format('The registration hook refused the request: %s.', vErrorId));
              PERFORM SignOut(vSystemSession);
              RETURN json_build_object('code', 400, 'body', json_build_object('error', 'invalid_request', 'error_code', vErrorId, 'error_description', ErrorMessage));
            END IF;

            RAISE;
        END;
      END IF;

      IF bPhoneOccupied THEN
        PERFORM SignOut(vSystemSession);
        RETURN json_build_object('code', 403, 'body', json_build_object('error', 'access_denied', 'error_description', 'The user could not be signed in to this client.'));
      END IF;

      -- Lock the account before marking its profile. A changed or absent
      -- number cannot be verified by this challenge.
      PERFORM FROM db.user WHERE id = uUserId AND type = 'U' AND phone = vPhone FOR UPDATE;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'The registration returned no account for the verified phone.';
      END IF;
    END IF;

    nOAuth2 := CreateOAuth2(nAudience, r.scopes, 'offline', null, null);

    UPDATE db.oauth2 SET code_challenge = r.code_challenge WHERE id = nOAuth2;

    vSession := GetSession(uUserId, nOAuth2, pAgent, pHost, true, false);

    SELECT * INTO ErrorCode, ErrorMessage, vErrorId FROM ParseMessage(GetErrorMessage());

    PERFORM SignOut(vSystemSession);

    IF vSession IS NULL THEN
      IF uScope IS NOT NULL THEN
        RAISE EXCEPTION 'ERR-40300: The registration session could not be opened.';
      END IF;
      PERFORM WriteToEventLog('E', ErrorCode, 'exception', 'error', ErrorMessage);
      RETURN json_build_object('code', 403, 'body', json_build_object('error', 'access_denied', 'error_description', 'The user could not be signed in to this client.'));
    END IF;

    vCode := oauth2_current_code(vSession);

    IF vCode IS NULL THEN
      IF uScope IS NOT NULL THEN
        RAISE EXCEPTION 'Authorization code was not issued.';
      END IF;
      RETURN json_build_object('error', json_build_object('code', 500, 'error', 'server_error', 'message', 'Authorization code was not issued.'));
    END IF;

    IF uScope IS NOT NULL THEN
      IF (SELECT scope FROM db.session WHERE code = vSession) IS DISTINCT FROM uScope THEN
        RAISE EXCEPTION 'ERR-40300: The registration scope has changed.';
      END IF;

      UPDATE db.profile SET phone_verified = true WHERE userid = uUserId AND scope = uScope;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'The registration profile was not available.';
      END IF;

      UPDATE db.auth_challenge SET spent = clock_timestamp(), registration_phone = null WHERE id = r.id;
    END IF;

    RETURN json_build_object('code', 200, 'body', json_build_object('authorization_code', vCode));
  END IF;

  ------------------------------------------------------------------------------
  -- Step 1: a code for a phone number
  ------------------------------------------------------------------------------

  IF pPayload->>'response_type' IS DISTINCT FROM 'code' THEN
    RETURN json_build_object('code', 400, 'body', json_build_object('error', 'invalid_request', 'error_description', 'Invalid parameter: response_type'));
  END IF;

  -- PKCE is required of every client here, public or not: the authorization code
  -- is handed to the caller directly, and the verifier is what ties its exchange
  -- to the device that asked. S256 only.
  vCodeChallenge := NULLIF(pPayload->>'code_challenge', '');

  IF vCodeChallenge IS NULL OR pPayload->>'code_challenge_method' IS DISTINCT FROM 'S256' OR vCodeChallenge !~ '^[A-Za-z0-9_-]{43}$' THEN
    RETURN json_build_object('code', 400, 'body', json_build_object('error', 'invalid_request', 'error_description', 'PKCE is required: code_challenge with code_challenge_method S256.'));
  END IF;

  -- Malformed input is answered here, before the limits and the lookup, so that
  -- the answer does not depend on the number. TrimPhone raises outside 10 to 12
  -- digits: checked first.
  IF NULLIF(pPayload->>'login_hint', '') IS NULL THEN
    RETURN json_build_object('code', 400, 'body', json_build_object('error', 'invalid_request', 'error_description', 'Missing parameter: login_hint'));
  END IF;

  IF length(regexp_replace(pPayload->>'login_hint', '[^0-9]', '', 'g')) NOT BETWEEN 10 AND 12 THEN
    RETURN json_build_object('code', 400, 'body', json_build_object('error', 'invalid_request', 'error_description', 'Invalid parameter: login_hint'));
  END IF;

  vPhone := TrimPhone(pPayload->>'login_hint');

  -- The hash of an Android application (SMS Retriever API): 11 characters. The
  -- client is not authenticated, so nothing else of its choosing goes into the SMS.
  vHashCode := NULLIF(pPayload->>'hashcode', '');

  IF vHashCode IS NOT NULL AND vHashCode !~ '^[A-Za-z0-9+/]{11}$' THEN
    RETURN json_build_object('code', 400, 'body', json_build_object('error', 'invalid_request', 'error_description', 'Invalid parameter: hashcode'));
  END IF;

  -- An explicit scope: an empty one would expand to every scope, and the code
  -- would carry all of them on the strength of a profile in any one.
  IF NULLIF(pPayload->>'scope', '') IS NULL THEN
    RETURN json_build_object('code', 400, 'body', json_build_object('error', 'invalid_request', 'error_description', 'Missing parameter: scope'));
  END IF;

  BEGIN
    arScopes := ScopeToArray(pPayload->>'scope');
  EXCEPTION
  WHEN others THEN
    RETURN json_build_object('code', 400, 'body', json_build_object('error', 'invalid_scope', 'error_description', 'Invalid parameter: scope'));
  END;

  vPhoneHash := encode(hmac(vPhone, GetSecretKey(), 'sha256'), 'hex');

  -- Requests from one address, and for one number, are counted one after
  -- another: the address first, always in this order.
  PERFORM pg_advisory_xact_lock(hashtext('auth_challenge:host:' || coalesce(host(pHost), '-')));
  PERFORM pg_advisory_xact_lock(hashtext('auth_challenge:phone:' || vPhoneHash));

  tsRequest := clock_timestamp();

  -- Rows are kept as long as the longest window counts them.
  DELETE FROM db.auth_challenge WHERE created < tsRequest - interval '1 day' AND expires < tsRequest;

  -- Over a limit when the window already holds as many requests as it allows;
  -- the wait ends when the oldest of them leaves the window. Counted for any
  -- number, known or not, so the answer says nothing about the number.
  SELECT max(ceil(extract(EPOCH FROM t.created + make_interval(secs => t.win) - tsRequest))::integer) INTO nRetry
    FROM (
      (SELECT c.created, nInterval AS win FROM db.auth_challenge c
        WHERE c.phone_hash = vPhoneHash AND c.created > tsRequest - make_interval(secs => nInterval)
        ORDER BY c.created DESC OFFSET 0 LIMIT 1)
      UNION ALL
      (SELECT c.created, 3600 FROM db.auth_challenge c
        WHERE c.phone_hash = vPhoneHash AND c.created > tsRequest - interval '1 hour'
        ORDER BY c.created DESC OFFSET nPerHour - 1 LIMIT 1)
      UNION ALL
      (SELECT c.created, 86400 FROM db.auth_challenge c
        WHERE c.phone_hash = vPhoneHash AND c.created > tsRequest - interval '1 day'
        ORDER BY c.created DESC OFFSET nPerDay - 1 LIMIT 1)
      UNION ALL
      (SELECT c.created, 3600 FROM db.auth_challenge c
        WHERE c.host = pHost AND c.created > tsRequest - interval '1 hour'
        ORDER BY c.created DESC OFFSET nHostPerHour - 1 LIMIT 1)
    ) AS t;

  IF nRetry IS NOT NULL THEN
    RETURN json_build_object('code', 429, 'body', json_build_object('error', 'slow_down', 'error_description', 'Too many code requests. Try again later.'), 'retry_after', greatest(nRetry, 1));
  END IF;

  -- Resolve aliases to the same scope for the profile lookup.
  SELECT array_agg(scope) INTO arScopeIds
    FROM (SELECT id AS scope FROM db.scope WHERE code = ANY(arScopes)
          UNION
          SELECT scope FROM db.scope_alias WHERE code = ANY(arScopes)) AS s;

  SELECT array_agg(DISTINCT u.id), min(l.code) INTO arUsers, vLocale
    FROM db.user u
         INNER JOIN db.profile p ON p.userid = u.id AND p.phone_verified
         INNER JOIN db.locale l ON l.id = p.locale
   WHERE u.phone = vPhone
     AND u.type = 'U'
     AND p.scope = ANY(arScopeIds);

  IF cardinality(arUsers) = 1 THEN
    uUserId := arUsers[1];
  ELSIF arUsers IS NULL AND bRegistration AND cardinality(arScopeIds) = 1 THEN
    uScope := arScopeIds[1];

    nRegisterPerHour := coalesce(NULLIF(greatest(RegGetValueInteger('CURRENT_CONFIG', cKey, 'RegisterPerHour', null), 0), 0), 100);
    PERFORM pg_advisory_xact_lock(hashtext('auth_challenge'), hashtext('registration'));

    tsRequest := clock_timestamp();

    -- Count only successfully queued registration codes across this database.
    -- Completed challenges still count until the window elapses.
    IF EXISTS (
      SELECT FROM db.auth_challenge
       WHERE registration_scope IS NOT NULL AND code_hash IS NOT NULL
         AND created > tsRequest - interval '1 hour'
       OFFSET nRegisterPerHour - 1 LIMIT 1
    ) THEN
      uScope := null;
      PERFORM WriteToEventLog('M', 5003, 'notification.sms', 'limit', 'The hourly limit for registration codes was reached.');
    END IF;
  END IF;

  vAuthSession := url_encode(gen_random_bytes(32));
  vSessionHash := encode(digest(vAuthSession, 'sha256'), 'hex');

  -- A configuration may fix the code of an existing user's number: the hook
  -- kernel.ChallengeFixedCode(phone, userid) returns it, or NULL (or is absent)
  -- for the usual random code sent by SMS. Never for a registration.
  IF uUserId IS NOT NULL AND to_regprocedure('kernel.ChallengeFixedCode(text,uuid)') IS NOT NULL THEN
    BEGIN
      EXECUTE 'SELECT kernel.ChallengeFixedCode($1, $2)::text' INTO vOtp USING vPhone, uUserId;
      vOtp := NULLIF(vOtp, '');
      IF vOtp IS NOT NULL AND vOtp !~ ('^[0-9]{' || nLength || '}$') THEN
        PERFORM WriteToEventLog('W', 5000, 'kernel.ChallengeFixedCode: the answer is not a code of the configured length, ignored');
        vOtp := NULL;
      END IF;
    EXCEPTION WHEN others THEN
      PERFORM WriteToEventLog('W', 5000, 'kernel.ChallengeFixedCode failed, the random code is used: ' || SQLSTATE);
      vOtp := NULL;
    END;
  END IF;

  IF vOtp IS NOT NULL THEN
    -- The fixed code: nothing is sent; it is checked, limited and spent as any other.
    vCodeHash := encode(hmac(vOtp || ':' || vSessionHash, GetSecretKey(), 'sha256'), 'hex');
  ELSIF uUserId IS NOT NULL OR uScope IS NOT NULL THEN
    -- 56 random bits: the bias of the modulo stays below 10^-7 for 9 digits.
    vOtp := lpad(((('x' || encode(gen_random_bytes(7), 'hex'))::bit(56)::bigint) % (10::bigint ^ nLength)::bigint)::text, nLength, '0');

    -- A number without a profile has no locale of its own: the language of the
    -- project (CONFIG\System\LocaleCode; English when the key is not set) is
    -- used. Not locale_code(): it reads the locale of the connection's current
    -- session, and a pooled connection may still hold the session of an earlier,
    -- unrelated request.
    IF coalesce(vLocale, NULLIF(lower(RegGetValueString('CURRENT_CONFIG', 'CONFIG\System', 'LocaleCode')), ''), 'en') = 'ru' THEN
      vMessage := format('Код для входа: %s.', vOtp);
    ELSE
      vMessage := format('Sign-in code: %s.', vOtp);
    END IF;

    IF vHashCode IS NOT NULL THEN
      vMessage := concat(vMessage, E'\n\n\n\n', vHashCode);
    END IF;

    -- The SMS is sent in a session of the system client, as the codes of
    -- password recovery are.
    vSystemId := oauth2_system_client_id();

    SELECT a.secret INTO vSystemSecret FROM oauth2.audience a WHERE a.code = vSystemId;

    IF FOUND AND CheckPassword(vSystemId, vSystemSecret) THEN
      vSystemSession := SignIn(CreateSystemOAuth2(), vSystemId, vSystemSecret, pAgent, pHost);
    END IF;

    IF vSystemSession IS NULL THEN
      PERFORM WriteToEventLog('E', 5000, 'exception', 'error', 'The system OAuth 2.0 client cannot sign in: no sign-in code was sent.');
    ELSE
      IF uUserId IS NOT NULL THEN
        vProfile := RegGetValueString('CURRENT_CONFIG', 'CONFIG\CurrentProject\SMS', 'Address', uUserId);
        uSms := SendSMS(null, vProfile, vMessage, uUserId);
      ELSE
        vProfile := RegGetValueString('CURRENT_CONFIG', 'CONFIG\CurrentProject\SMS', 'Address');
        uSms := SendSMSToPhone(null, vProfile, vMessage, vPhone);
      END IF;

      IF uSms IS NOT NULL THEN
        vCodeHash := encode(hmac(vOtp || ':' || vSessionHash, GetSecretKey(), 'sha256'), 'hex');
      END IF;

      PERFORM SignOut(vSystemSession);
    END IF;
  END IF;

  INSERT INTO db.auth_challenge (session_hash, audience, phone_hash, userid, code_hash, code_challenge, scopes, host, created, expires, registration_phone, registration_scope)
  VALUES (vSessionHash, nAudience, vPhoneHash, CASE WHEN vCodeHash IS NOT NULL THEN uUserId END,
          vCodeHash, vCodeChallenge, arScopes, pHost, tsRequest, tsRequest + make_interval(secs => nLifetime),
          CASE WHEN uScope IS NOT NULL AND vCodeHash IS NOT NULL THEN pgp_sym_encrypt(vPhone, vAuthSession) END,
          CASE WHEN vCodeHash IS NOT NULL THEN uScope END);

  RETURN json_build_object('code', 403, 'body', json_build_object('error', 'insufficient_authorization', 'error_description', 'Enter the code sent by SMS.',
                           'auth_session', vAuthSession, 'expires_in', nLifetime));
EXCEPTION
WHEN others THEN
  GET STACKED DIAGNOSTICS ErrorMessage = MESSAGE_TEXT, vContext = PG_EXCEPTION_CONTEXT;

  PERFORM SetErrorMessage(ErrorMessage);

  SELECT * INTO ErrorCode, ErrorMessage, vErrorId FROM ParseMessage(ErrorMessage);

  PERFORM WriteRequestError(null, ErrorCode, ErrorMessage, vContext);

  -- GetSession refuses a locked or disabled user by raising: a decision about
  -- this request, not a failure of the server. The reason stays in the event log.
  IF ErrorCode BETWEEN 400 AND 499 THEN
    RETURN json_build_object('error', json_build_object('code', 403, 'error', 'access_denied', 'message', 'The user could not be signed in to this client.'));
  END IF;

  RETURN json_build_object('error', json_build_object('code', coalesce(nullif(ErrorCode, -1), 500), 'error', 'server_error', 'message', 'The authorization server could not complete the request.'));
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, public, pg_temp;

--------------------------------------------------------------------------------
-- daemon.token ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Exchange an authorization code, credentials, or refresh token for an access token (OAuth 2.0 token endpoint).
 * @param {text} pClientId - OAuth 2.0 client identifier (oauth2.audience.code)
 * @param {text} pSecret - OAuth 2.0 client secret; may be empty for a public client (oauth2.audience.public_client), which is then limited to authorization_code with PKCE and refresh_token
 * @param {jsonb} pPayload - Grant-specific payload (grant_type, code, code_verifier, username/password, refresh_token, etc.)
 * @param {text} pAgent - HTTP User-Agent string
 * @param {inet} pHost - Client IP address
 * @return {json} - Token response on success, or error object on failure
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION daemon.token (
  pClientId             text,
  pSecret               text,
  pPayload              jsonb,
  pAgent                text DEFAULT null,
  pHost                 inet DEFAULT null
) RETURNS               json
AS $$
DECLARE
  result                jsonb;

  uUserId               uuid;
  uTicket               uuid;

  nAudience             integer;
  nCodeAudience         integer;
  nOauth2               bigint;

  bPublicClient         boolean;

  code_verifier         text;
  vCodeChallenge        text;

  grant_type            text;
  response_type         text;
  access_type           text;
  redirect_uri          text;
  refresh_token         text;
  auth_code             text;
  scope                 text;
  state                 text;

  assertion             text;
  subject_token         text;
  subject_token_type    text;

  vAssertionIssuer      text;

  vType                 char;

  vUsername             text;
  vPassword             text;

  vCode                 text;

  vOAuthSession         text;
  vSession              text;
  vSecret               text;
  vHash                 text;

  vRedirectURI          text;

  arResponses           text[];

  vMessage              text;
  vContext              text;

  ErrorCode             int;
  ErrorMessage          text;
  vErrorId              text;
  passed                boolean;
BEGIN
  PERFORM SetClientHost(pHost);  -- a client request: see CheckIPTable
  grant_type := pPayload->>'grant_type';

  IF grant_type IS NULL THEN
    RETURN json_build_object('error', json_build_object('code', 400, 'error', 'unsupported_grant_type', 'message', 'Missing parameter: grant_type'));
  END IF;

  IF grant_type = 'urn:ietf:params:oauth:grant-type:jwt-bearer' THEN
    -- The grant does not rest on the client, but a public client is limited to
    -- the code exchange and the refresh below, whatever grant it names.
    IF EXISTS (SELECT FROM oauth2.audience a WHERE a.code = pClientId AND a.public_client) THEN
      RETURN json_build_object('error', json_build_object('code', 400, 'error', 'unauthorized_client', 'message', 'The grant type is not allowed for this client.'));
    END IF;

    assertion := pPayload->>'assertion';
    scope := pPayload->>'scope';

    -- An assertion of an external provider is accepted only through that
    -- provider's sign-in callback, which calls daemon.login directly. This
    -- grant serves internal providers; an issuer code shared with an external
    -- provider is refused too, and a malformed assertion is left to
    -- daemon.login, which reports it.
    BEGIN
      SELECT convert_from(url_decode(r[2]), 'utf8')::jsonb->>'iss' INTO vAssertionIssuer FROM regexp_split_to_array(assertion, '\.') r;
    EXCEPTION WHEN others THEN
      vAssertionIssuer := null;
    END;

    IF EXISTS (SELECT FROM oauth2.issuer i INNER JOIN oauth2.provider p ON p.id = i.provider WHERE i.code = coalesce(vAssertionIssuer, 'null') AND p.type = 'E') THEN
      RETURN json_build_object('error', json_build_object('code', 400, 'error', 'invalid_grant', 'message', 'The assertion issuer is not accepted for this grant.'));
    END IF;

    RETURN daemon.login(assertion, pAgent, pHost, scope);
  END IF;

  SELECT a.id, a.public_client INTO nAudience, bPublicClient FROM oauth2.audience a WHERE a.code = pClientId;

  IF NOT FOUND THEN
    RETURN json_build_object('error', json_build_object('code', 401, 'error', 'invalid_client', 'message', 'The OAuth 2.0 client was not FOUND.'));
  END IF;

  bPublicClient := coalesce(bPublicClient, false);

  -- A public client (RFC 6749 §2.1) is not authenticated by a secret: it runs on
  -- the user's device and cannot keep one. The audience secret, which also signs
  -- the client's tokens, stays on the server and is never given to it. It is
  -- therefore limited to the grants that do not rest on the secret — exchanging a
  -- code it proves with PKCE, and refreshing the tokens that exchange gave it. A
  -- secret it does send is still checked, but does not widen that list.
  IF bPublicClient AND grant_type NOT IN ('authorization_code', 'refresh_token') THEN
    RETURN json_build_object('error', json_build_object('code', 400, 'error', 'unauthorized_client', 'message', 'The grant type is not allowed for this client.'));
  END IF;

  IF NULLIF(pSecret, '') IS NULL AND NOT bPublicClient THEN
    -- The answer the HTTP front gives a confidential client that sent no secret.
    RETURN json_build_object('error', json_build_object('code', 400, 'error', 'invalid_request', 'message', 'Parameter value client_secret cannot be empty.'));
  END IF;

  IF NULLIF(pSecret, '') IS NOT NULL THEN
    SELECT (hash = crypt(pSecret, hash)) INTO passed
      FROM oauth2.audience
     WHERE id = nAudience;

    IF NOT coalesce(passed, false) THEN
      RETURN json_build_object('error', json_build_object('code', 401, 'error', 'unauthorized_client', 'message', 'The client is not authorized.'));
    END IF;
  END IF;

  PERFORM SetOAuth2ClientId(pClientId);

  access_type := coalesce(pPayload->>'access_type', 'online');

  IF grant_type = 'authorization_code' THEN

    auth_code := pPayload->>'code';

    IF auth_code IS NULL THEN
      RETURN json_build_object('error', json_build_object('code', 400, 'error', 'invalid_request', 'message', 'Missing parameter: code'));
    END IF;

    redirect_uri := pPayload->>'redirect_uri';

    vHash := GetTokenHash(auth_code, GetSecretKey());

    SELECT h.oauth2 INTO nOauth2
      FROM db.token t INNER JOIN db.token_header h ON h.id = t.header AND t.type = 'C'
     WHERE t.hash = vHash
       AND t.validFromDate <= Now()
       AND t.validtoDate > Now();

    IF NOT FOUND THEN
      RETURN json_build_object('error', json_build_object('code', 400, 'error', 'invalid_grant', 'message', 'Malformed auth code.'));
    END IF;

    SELECT a.audience, a.redirect_uri, a.code_challenge INTO nCodeAudience, vRedirectURI, vCodeChallenge FROM db.oauth2 a WHERE id = nOauth2;

    IF NOT FOUND THEN
      RETURN json_build_object('error', json_build_object('code', 400, 'error', 'invalid_request', 'message', 'The OAuth 2.0 params was not FOUND.'));
    END IF;

    -- The code belongs to the client it was issued to and to no one else.
    IF nCodeAudience IS DISTINCT FROM nAudience THEN
      RETURN json_build_object('error', json_build_object('code', 400, 'error', 'invalid_grant', 'message', 'Malformed auth code.'));
    END IF;

    -- RFC 6749 §4.1.3: redirect_uri is required when the authorization request
    -- carried one, and must then be identical. A code issued without one (by
    -- daemon.authorization_challenge, or by the password and ticket grants when
    -- the request named none) needs none, and a value sent for it is not compared.
    IF vRedirectURI IS NOT NULL THEN
      IF redirect_uri IS NULL THEN
        RETURN json_build_object('error', json_build_object('code', 400, 'error', 'invalid_request', 'message', 'Missing parameter: redirect_uri'));
      END IF;

      IF vRedirectURI <> redirect_uri THEN
        RETURN json_build_object('error', json_build_object('code', 400, 'error', 'invalid_grant', 'message', 'Redirect URI mismatch.'));
      END IF;
    END IF;

    -- PKCE (RFC 7636 §4.6). A code issued with a challenge is redeemed only with the
    -- verifier that produced it. A verifier sent for a code issued without one is
    -- refused too: accepting it would let a request that lost its challenge on the
    -- way pass as protected. A public client has no other proof, so its code must
    -- carry a challenge.
    code_verifier := NULLIF(pPayload->>'code_verifier', '');

    IF vCodeChallenge IS NULL THEN
      IF code_verifier IS NOT NULL OR bPublicClient THEN
        RETURN json_build_object('error', json_build_object('code', 400, 'error', 'invalid_grant', 'message', 'PKCE verification failed.'));
      END IF;
    ELSE
      -- §4.1: 43 to 128 characters of [A-Z] [a-z] [0-9] "-" "." "_" "~".
      IF code_verifier IS NULL OR code_verifier !~ '^[A-Za-z0-9._~-]{43,128}$' THEN
        RETURN json_build_object('error', json_build_object('code', 400, 'error', 'invalid_grant', 'message', 'PKCE verification failed.'));
      END IF;

      -- §4.2, S256: BASE64URL-ENCODE(SHA256(ASCII(code_verifier))).
      IF url_encode(digest(convert_to(code_verifier, 'UTF8'), 'sha256')) IS DISTINCT FROM vCodeChallenge THEN
        RETURN json_build_object('error', json_build_object('code', 400, 'error', 'invalid_grant', 'message', 'PKCE verification failed.'));
      END IF;
    END IF;

    RETURN CreateToken(nAudience, auth_code);

  ELSIF grant_type = 'refresh_token' THEN

    refresh_token := pPayload->>'refresh_token';

    IF refresh_token IS NULL THEN
      RETURN json_build_object('error', json_build_object('code', 400, 'error', 'invalid_request', 'message', 'Missing parameter: refresh_token'));
    END IF;

    RETURN UpdateToken(nAudience, refresh_token);

  ELSIF grant_type = 'password' THEN

    vSecret := pPayload->>'secret';

    IF vSecret IS NOT NULL THEN
      SELECT username, encode(hmac(secret::text, GetSecretKey(), 'sha1'), 'hex') INTO vUsername, vPassword
        FROM db.user
       WHERE hash = encode(digest(vSecret, 'sha1'), 'hex');
    ELSE
      vUsername := pPayload->>'username';
      vPassword := pPayload->>'password';
    END IF;

    response_type := pPayload->>'response_type';
    redirect_uri := pPayload->>'redirect_uri';

    scope := pPayload->>'scope';
    state := pPayload->>'state';

    arResponses := string_to_array(coalesce(response_type, 'token'), ' ');

    nOAuth2 := CreateOAuth2(nAudience, scope, access_type, redirect_uri, state);

    vSession := SignIn(nOAuth2, vUsername, vPassword, pAgent, pHost);

    IF vSession IS NULL THEN
      SELECT * INTO ErrorCode, ErrorMessage, vErrorId FROM ParseMessage(GetErrorMessage());
      PERFORM WriteToEventLog('E', ErrorCode, 'exception', 'error', ErrorMessage);
      RETURN json_build_object('error', json_build_object('code', 401, 'error', 'access_denied', 'message', ErrorMessage));
    END IF;

    auth_code := oauth2_current_code(vSession);

    result := '{}'::jsonb;

    IF arResponses && ARRAY['code'] THEN
      result := result || jsonb_build_object('session', vSession, 'secret', session_secret(vSession), 'code', auth_code);
    END IF;

    IF arResponses && ARRAY['token'] THEN
      result := result || CreateToken(nAudience, auth_code);
    END IF;

    IF state IS NOT NULL THEN
      result := result || jsonb_build_object('state', state);
    END IF;

    RETURN result;

  ELSIF grant_type = 'ticket' THEN

    uTicket := pPayload->>'ticket';
    vCode := pPayload->>'code';

    uUserId := CheckRecoveryTicket(uTicket, vCode, 'R');

    IF uUserId IS NULL THEN
      SELECT * INTO ErrorCode, ErrorMessage, vErrorId FROM ParseMessage(GetErrorMessage());
      RETURN json_build_object('error', json_build_object('code', 401, 'error', 'access_denied', 'message', ErrorMessage));
    END IF;

    response_type := pPayload->>'response_type';
    redirect_uri := pPayload->>'redirect_uri';

    scope := pPayload->>'scope';
    state := pPayload->>'state';

    arResponses := string_to_array(coalesce(response_type, 'token'), ' ');

    nOAuth2 := CreateOAuth2(nAudience, scope, 'offline');

    vOAuthSession := SignIn(nOAuth2, pClientId, pSecret, pAgent, pHost);

    IF vOAuthSession IS NULL THEN
      RETURN json_build_object('error', json_build_object('code', 401, 'error', 'unauthorized_client', 'message', 'The client is not authorized.'));
    END IF;

    nOAuth2 := CreateOAuth2(nAudience, scope, access_type, redirect_uri, state);

    vSession := GetSession(uUserId, nOAuth2, pAgent, pHost, true, true);

    SELECT * INTO ErrorCode, ErrorMessage, vErrorId FROM ParseMessage(GetErrorMessage());

    PERFORM SignOut(vOAuthSession);

    IF vSession IS NULL THEN
      PERFORM WriteToEventLog('E', ErrorCode, 'exception', 'error', ErrorMessage);
      RETURN json_build_object('error', json_build_object('code', 401, 'error', 'access_denied', 'message', ErrorMessage));
    END IF;

    auth_code := oauth2_current_code(vSession);

    result := '{}'::jsonb;

    IF arResponses && ARRAY['code'] THEN
      result := result || jsonb_build_object('session', vSession, 'secret', session_secret(vSession), 'code', auth_code);
    END IF;

    IF arResponses && ARRAY['token'] THEN
      result := result || CreateToken(nAudience, auth_code);
    END IF;

    IF state IS NOT NULL THEN
      result := result || jsonb_build_object('state', state);
    END IF;

    RETURN result;

  ELSIF grant_type = 'client_credentials' THEN

    scope := pPayload->>'scope';

    nOAuth2 := CreateOAuth2(nAudience, scope, 'offline');

    vSession := SignIn(nOAuth2, pClientId, pSecret, pAgent, pHost);

    IF vSession IS NULL THEN
      RETURN json_build_object('error', json_build_object('code', 401, 'error', 'unauthorized_client', 'message', 'The client is not authorized.'));
    END IF;

    RETURN CreateToken(nAudience, oauth2_current_code(vSession), INTERVAL '1 day');

  ELSIF grant_type = 'urn:ietf:params:oauth:grant-type:token-exchange' THEN

    subject_token := pPayload->>'subject_token';
    subject_token_type := coalesce(pPayload->>'subject_token_type', 'urn:ietf:params:oauth:token-type:jwt');

    CASE subject_token_type
    WHEN 'urn:ietf:params:oauth:token-type:jwt' THEN
      vType := 'A';
    WHEN 'urn:ietf:params:oauth:token-type:access_token' THEN
      vType := 'A';
    WHEN 'urn:ietf:params:oauth:token-type:refresh_token' THEN
      vType := 'R';
    WHEN 'urn:ietf:params:oauth:token-type:id_token' THEN
      vType := 'I';
    ELSE
      RETURN json_build_object('error', json_build_object('code', 400, 'error', 'unsupported_token_type', 'message', format('Invalid parameter "subject_token_type": %s.', subject_token_type)));
    END CASE;

    RETURN ExchangeToken(nAudience, subject_token, INTERVAL '1 hour', vType);

  ELSE
    RETURN json_build_object('error', json_build_object('code', 400, 'error', 'unsupported_grant_type', 'message', format('Invalid parameter "grant_type": %s.', grant_type)));
  END IF;
EXCEPTION
WHEN others THEN
  GET STACKED DIAGNOSTICS vMessage = MESSAGE_TEXT, vContext = PG_EXCEPTION_CONTEXT;

  PERFORM SetErrorMessage(vMessage);

  SELECT * INTO ErrorCode, ErrorMessage, vErrorId FROM ParseMessage(vMessage);

  PERFORM WriteRequestError(null, ErrorCode, ErrorMessage, vContext);

  RETURN json_build_object('error', json_build_object('code', coalesce(nullif(ErrorCode, -1), 500), 'error', 'server_error', 'message', ErrorMessage));
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, public, pg_temp;

--------------------------------------------------------------------------------
-- daemon.session_open ---------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Open (resume) a session by validating a JWT token and entering the session context.
 * @param {text} pToken - JWT access token
 * @param {text} pAgent - HTTP User-Agent string
 * @param {inet} pHost - Client IP address
 * @return {SETOF json} - Token claims on success, or error object on failure
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION daemon.session_open (
  pToken        text,
  pAgent        text DEFAULT null,
  pHost         inet DEFAULT null
) RETURNS       SETOF json
AS $$
DECLARE
  vRequestSession text;     -- the session this request entered, once it has

  token         jsonb;

  vMessage      text;
  vContext      text;

  ErrorCode     int;
  ErrorMessage  text;
  vErrorId      text;
BEGIN
  PERFORM SetClientHost(pHost);  -- a client request: see CheckIPTable
  -- nothing a previous request left on the connection speaks for this one
  PERFORM SetCurrentSession(null);
  PERFORM SetCurrentUserId(null);
  token := TokenValidation(pToken);

  IF SessionIn(token->>'sub', pAgent, pHost) IS NULL THEN
    PERFORM AuthenticateError(GetErrorMessage());
  END IF;

  vRequestSession := token->>'sub';

  RETURN NEXT token;

  RETURN;
EXCEPTION
WHEN others THEN
  GET STACKED DIAGNOSTICS vMessage = MESSAGE_TEXT, vContext = PG_EXCEPTION_CONTEXT;

  PERFORM SetErrorMessage(vMessage);

  SELECT * INTO ErrorCode, ErrorMessage, vErrorId FROM ParseMessage(vMessage);

  PERFORM WriteRequestError(vRequestSession, ErrorCode, ErrorMessage, vContext);

  RETURN NEXT json_build_object('error', json_build_object('code', coalesce(nullif(ErrorCode, -1), 500), 'error', vErrorId, 'message', ErrorMessage));

  RETURN;
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- daemon.session_close --------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Close (sign out) a session, optionally closing all sessions for the user.
 * @param {text} pToken - JWT access token identifying the session
 * @param {boolean} pCloseAll - TRUE to close all sessions for this user
 * @param {text} pMessage - Optional sign-out reason message
 * @return {SETOF json} - Token claims on success, or error object on failure
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION daemon.session_close (
  pToken        text,
  pCloseAll     boolean DEFAULT false,
  pMessage      text DEFAULT null
) RETURNS       SETOF json
AS $$
DECLARE
  token         jsonb;

  vMessage      text;
  vContext      text;

  ErrorCode     int;
  ErrorMessage  text;
  vErrorId      text;
BEGIN
  token := TokenValidation(pToken);

  PERFORM SessionOut(token->>'sub', pCloseAll, pMessage);

  RETURN NEXT token;

  RETURN;
EXCEPTION
WHEN others THEN
  GET STACKED DIAGNOSTICS vMessage = MESSAGE_TEXT, vContext = PG_EXCEPTION_CONTEXT;

  PERFORM SetErrorMessage(vMessage);

  SELECT * INTO ErrorCode, ErrorMessage, vErrorId FROM ParseMessage(vMessage);

  PERFORM WriteRequestError(null, ErrorCode, ErrorMessage, vContext);

  RETURN NEXT json_build_object('error', json_build_object('code', coalesce(nullif(ErrorCode, -1), 500), 'error', vErrorId, 'message', ErrorMessage));

  RETURN;
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- daemon.session_revoke -------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Token revocation (RFC 7009): closes the session an access, a
 *        refresh or an id token belongs to, whichever it is.
 *
 *        The token is looked up by its hash among the live tokens of the three
 *        types — the same rows TokenValidation, the refresh grant (a rotated
 *        refresh token inside RefreshTokenReuseWindow included) and the token
 *        exchange of an id token accept —
 *        so the hint is accepted and not used: one search covers both types
 *        (§2.1 lets the server search beyond the hint). A token found closes its session
 *        through SessionClose — the workhorse SessionOut calls after its ACL
 *        check — and with it every token of the header: the refresh token and
 *        the access tokens issued from the same grant (§2.1 SHOULD). A token
 *        not found — unknown, expired,
 *        rotated longer ago than the reuse window, or a code — changes nothing
 *        and is no error (§2.2): {"revoked": false}. A live token whose session
 *        SessionClose does not close is a failure, answered as an error
 *        object (§2.2.1) — never {"revoked": true} with the token alive.
 *
 *        The right to revoke is holding the token; the client is not
 *        authenticated here, and the logout ACL bit does not gate this door:
 *        it guards the session against a request riding on it (/sign/out),
 *        while the token holder can already do anything the session can.
 *        Reuse detection beyond the window belongs to the
 *        refresh grant, not to this door. The header is locked before the
 *        session row, as the refresh grant does; SessionClose takes them the
 *        other way round, and the two on one session at once can end in 40P01.
 * @param {text} pToken - The token to revoke
 * @param {text} pTokenTypeHint - access_token | refresh_token | NULL; not used for the search
 * @return {SETOF json} - {"revoked": true|false}, or an error object on failure
 * @since 1.2.32
 */
CREATE OR REPLACE FUNCTION daemon.session_revoke (
  pToken            text,
  pTokenTypeHint    text DEFAULT null
) RETURNS           SETOF json
AS $$
DECLARE
  nHeader           bigint;
  nToken            bigint;

  vHash             text;
  vSession          text;

  vMessage          text;
  vContext          text;

  ErrorCode         int;
  ErrorMessage      text;
  vErrorId          text;
BEGIN
  vHash := GetTokenHash(coalesce(pToken, ''), GetSecretKey());

  SELECT t.header, t.id INTO nHeader, nToken
    FROM db.token t
   WHERE t.hash = vHash
     AND t.type IN ('A', 'R', 'I')
     AND t.validFromDate <= Now()
     AND (t.validToDate > Now() OR (t.type = 'R' AND t.used > Now() - RefreshTokenReuseWindow()));

  IF NOT FOUND THEN
    RETURN NEXT json_build_object('revoked', false);
    RETURN;
  END IF;

  -- Serialised with the refresh grant, which rotates under the same lock: a
  -- rotation committed while we waited has closed the token, and a fresh
  -- statement sees it.
  SELECT session INTO vSession FROM db.token_header WHERE id = nHeader FOR UPDATE;

  IF NOT FOUND THEN
    RETURN NEXT json_build_object('revoked', false);
    RETURN;
  END IF;

  PERFORM FROM db.token
    WHERE id = nToken
      AND (validToDate > clock_timestamp() OR (type = 'R' AND clock_timestamp() - used <= RefreshTokenReuseWindow()));

  IF NOT FOUND THEN
    RETURN NEXT json_build_object('revoked', false);
    RETURN;
  END IF;

  IF NOT SessionClose(vSession, false, 'Token revoked (RFC 7009).') THEN
    PERFORM FROM db.session WHERE code = vSession;

    -- SessionClose closes nothing when the session does not validate, and the
    -- token stays live; answering "revoked" then would tell the client the
    -- token is dead while it still works. A failure is reported (§2.2.1) with
    -- the reason the session check gave.
    IF FOUND THEN
      RAISE EXCEPTION 'The token is not revoked: %', GetErrorMessage();
    END IF;

    -- a header whose session is already gone: its tokens die with it
    DELETE FROM db.token_header WHERE id = nHeader;
  END IF;

  RETURN NEXT json_build_object('revoked', true);

  RETURN;
EXCEPTION
WHEN others THEN
  GET STACKED DIAGNOSTICS vMessage = MESSAGE_TEXT, vContext = PG_EXCEPTION_CONTEXT;

  PERFORM SetErrorMessage(vMessage);

  SELECT * INTO ErrorCode, ErrorMessage, vErrorId FROM ParseMessage(vMessage);

  PERFORM WriteRequestError(null, ErrorCode, ErrorMessage, vContext);

  RETURN NEXT json_build_object('error', json_build_object('code', coalesce(nullif(ErrorCode, -1), 500), 'error', vErrorId, 'message', ErrorMessage));

  RETURN;
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- daemon.unauthorized_fetch ---------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Execute an unauthenticated REST JSON API request (public endpoints only).
 *
 *        The request runs as nobody: the session, the user, the client and
 *        the access mode a previous request left on the pool connection are
 *        cleared before dispatch, so the access checks are on whatever the
 *        previous request was. The access mode belongs to the identity
 *        (Login and SessionIn set it for the user they enter) and is cleared
 *        with it.
 * @param {text} pMethod - HTTP method (GET, POST, etc.)
 * @param {text} pPath - REST route path
 * @param {jsonb} pPayload - Request payload
 * @param {text} pAgent - HTTP User-Agent string
 * @param {inet} pHost - Client IP address
 * @return {SETOF json} - JSON response rows
 * @throws RouteIsEmpty - When pPath is empty or NULL
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION daemon.unauthorized_fetch (
  pMethod       text,
  pPath         text,
  pPayload      jsonb DEFAULT null,
  pAgent        text DEFAULT null,
  pHost         inet DEFAULT null
) RETURNS       SETOF json
AS $$
DECLARE
  r             record;

  vMessage      text;
  vContext      text;

  ErrorCode     int;
  ErrorMessage  text;
  vErrorId      text;
BEGIN
  PERFORM SetClientHost(pHost);  -- a client request: see CheckIPTable
  IF NULLIF(pPath, '') IS NULL THEN
    PERFORM RouteIsEmpty();
  END IF;

  pPath := lower(pPath);

  IF pPath = ANY (string_to_array(RegGetValueString('CURRENT_CONFIG', 'CONFIG\CurrentProject\API\Route', 'Blacklist'), ',')) THEN
    -- Identified like every other error object this file returns. Without it this
    -- was the one 401 from daemon.* a caller could not name, and so could not tell
    -- from an expired token — which is the distinction the identifier exists for.
    -- ERR-401-001 is the catalogue's "Login failed": the route is closed to an
    -- unauthenticated caller, which is what happened.
    RETURN NEXT json_build_object('error', json_build_object('code', 401, 'error', 'ERR-401-001', 'message', 'Unauthorized'));
    RETURN;
  END IF;

  PERFORM SetCurrentSession(null);
  PERFORM SetCurrentUserId(null);
  PERFORM SetOAuth2ClientId(null);
  PERFORM SetAccessMode(true);

  IF ApiRoute(pPath) IN ('/sign/in', '/authenticate') THEN
    pPayload := pPayload - 'agent';
    pPayload := pPayload - 'host';
    pPayload := pPayload || jsonb_build_object('agent', pAgent, 'host', pHost);
  END IF;

  FOR r IN SELECT * FROM api.run(pMethod, pPath, pPayload)
  LOOP
    RETURN NEXT r.run;
  END LOOP;

  RETURN;
EXCEPTION
WHEN others THEN
  GET STACKED DIAGNOSTICS vMessage = MESSAGE_TEXT, vContext = PG_EXCEPTION_CONTEXT;

  PERFORM SetErrorMessage(vMessage);

  SELECT * INTO ErrorCode, ErrorMessage, vErrorId FROM ParseMessage(vMessage);

  PERFORM WriteRequestError(null, ErrorCode, ErrorMessage, vContext);

  RETURN NEXT json_build_object('error', json_build_object('code', coalesce(nullif(ErrorCode, -1), 500), 'error', vErrorId, 'message', ErrorMessage));

  RETURN;
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- daemon.authorized_fetch -----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Execute an authenticated REST JSON API request using username/password credentials.
 * @param {text} pUsername - Login username
 * @param {text} pPassword - Login password
 * @param {text} pMethod - HTTP method (GET, POST, etc.)
 * @param {text} pPath - REST route path
 * @param {jsonb} pPayload - Request payload
 * @param {text} pAgent - HTTP User-Agent string
 * @param {inet} pHost - Client IP address
 * @return {SETOF json} - JSON response rows
 * @throws RouteIsEmpty - When pPath is empty or NULL
 * @throws AuthenticateError - When authentication fails
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION daemon.authorized_fetch (
  pUsername     text,
  pPassword     text,
  pMethod       text,
  pPath         text,
  pPayload      jsonb DEFAULT null,
  pAgent        text DEFAULT null,
  pHost         inet DEFAULT null
) RETURNS       SETOF json
AS $$
DECLARE
  r             record;

  vSession      text;
  vFailure      text;     -- why the credentials were refused, once they have been

  vMessage      text;
  vDetail       text;
  vContext      text;

  ErrorCode     int;
  ErrorMessage  text;
  vErrorId      text;
BEGIN
  PERFORM SetClientHost(pHost);  -- a client request: see CheckIPTable
  IF NULLIF(pPath, '') IS NULL THEN
    PERFORM RouteIsEmpty();
  END IF;

  pPath := lower(pPath);

  IF ApiRoute(pPath) IN ('/sign/in', '/authenticate') THEN
    pPayload := pPayload - 'agent';
    pPayload := pPayload - 'host';
    pPayload := pPayload || jsonb_build_object('agent', pAgent, 'host', pHost);
  END IF;

  vSession := SignIn(CreateSystemOAuth2(), pUsername, pPassword, pAgent, pHost);

  IF vSession IS NULL THEN
    vFailure := GetErrorMessage();
    PERFORM AuthenticateError(vFailure, GetErrorReason());
  END IF;

  FOR r IN SELECT * FROM api.run(pMethod, pPath, pPayload)
  LOOP
    RETURN NEXT r.run;
  END LOOP;

  PERFORM SessionOut(vSession, false);

  RETURN;
EXCEPTION
WHEN others THEN
  GET STACKED DIAGNOSTICS vMessage = MESSAGE_TEXT, vDetail = PG_EXCEPTION_DETAIL, vContext = PG_EXCEPTION_CONTEXT;

  PERFORM SetErrorMessage(vMessage);

  SELECT * INTO ErrorCode, ErrorMessage, vErrorId FROM ParseMessage(vMessage);

  PERFORM WriteRequestError(null, ErrorCode, ErrorMessage, vContext);

  -- what SignIn recorded of a failure was rolled back with the request: record it again,
  -- with the reason the error carries
  IF vFailure IS NOT NULL THEN
    PERFORM SetErrorReason(CASE WHEN vDetail = 'wrong_password' THEN vDetail END);
    PERFORM SignInFailed(pUsername, pHost, vFailure);
  END IF;

  RETURN NEXT json_build_object('error', json_build_object('code', coalesce(nullif(ErrorCode, -1), 500), 'error', vErrorId, 'message', ErrorMessage));

  RETURN;
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- daemon.session_fetch --------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Execute an authenticated REST JSON API request using session code and secret.
 * @param {varchar} pSession - Session code
 * @param {text} pSecret - Session secret for authentication
 * @param {text} pMethod - HTTP method (GET, POST, etc.)
 * @param {text} pPath - REST route path
 * @param {jsonb} pPayload - Request payload
 * @param {text} pAgent - HTTP User-Agent string
 * @param {inet} pHost - Client IP address
 * @return {SETOF json} - JSON response rows
 * @throws RouteIsEmpty - When pPath is empty or NULL
 * @throws AuthenticateError - When session authentication fails
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION daemon.session_fetch (
  pSession      varchar,
  pSecret       text,
  pMethod       text,
  pPath         text,
  pPayload      jsonb DEFAULT null,
  pAgent        text DEFAULT null,
  pHost         inet DEFAULT null
) RETURNS       SETOF json
AS $$
DECLARE
  vRequestSession text;     -- the session this request entered, once it has

  r             record;

  vCode         text;

  vMessage      text;
  vContext      text;

  ErrorCode     int;
  ErrorMessage  text;
  vErrorId      text;
BEGIN
  PERFORM SetClientHost(pHost);  -- a client request: see CheckIPTable
  -- nothing a previous request left on the connection speaks for this one
  PERFORM SetCurrentSession(null);
  PERFORM SetCurrentUserId(null);
  PERFORM SetAccessMode(true);
  IF NULLIF(pPath, '') IS NULL THEN
    PERFORM RouteIsEmpty();
  END IF;

  pPath := lower(pPath);

  IF ApiRoute(pPath) IN ('/sign/in', '/authenticate') THEN
    pPayload := pPayload - 'agent';
    pPayload := pPayload - 'host';
    pPayload := pPayload || jsonb_build_object('agent', pAgent, 'host', pHost);
  END IF;

  vCode := Authenticate(pSession, pSecret, pAgent, pHost);

  IF vCode IS NULL THEN
    PERFORM AuthenticateError(GetErrorMessage());
  END IF;

  vRequestSession := pSession;

  FOR r IN SELECT * FROM api.run(pMethod, pPath, pPayload)
  LOOP
    RETURN NEXT r.run;
  END LOOP;

  RETURN;
EXCEPTION
WHEN others THEN
  GET STACKED DIAGNOSTICS vMessage = MESSAGE_TEXT, vContext = PG_EXCEPTION_CONTEXT;

  PERFORM SetErrorMessage(vMessage);

  SELECT * INTO ErrorCode, ErrorMessage, vErrorId FROM ParseMessage(vMessage);

  PERFORM WriteRequestError(vRequestSession, ErrorCode, ErrorMessage, vContext);

  RETURN NEXT json_build_object('error', json_build_object('code', coalesce(nullif(ErrorCode, -1), 500), 'error', vErrorId, 'message', ErrorMessage));

  RETURN;
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- daemon.signed_fetch ---------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Execute an HMAC-SHA256 signed REST JSON API request with replay protection.
 * @param {text} pMethod - HTTP method (GET, POST, etc.)
 * @param {text} pPath - REST route path
 * @param {json} pJson - Request payload as JSON
 * @param {varchar} pSession - Session code
 * @param {double precision} pNonce - Request timestamp in microseconds for replay protection
 * @param {text} pSignature - HMAC-SHA256 signature of the request
 * @param {text} pAgent - HTTP User-Agent string
 * @param {inet} pHost - Client IP address
 * @param {interval} pTimeWindow - Maximum age of the nonce (capped at 1 minute)
 * @return {SETOF json} - JSON response rows
 * @throws RouteIsEmpty - When pPath is empty or NULL
 * @throws SignatureError - When HMAC signature verification fails
 * @throws NonceExpired - When the nonce is outside the allowed time window
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION daemon.signed_fetch (
  pMethod       text,
  pPath         text,
  pJson         json DEFAULT null,
  pSession      varchar DEFAULT null,
  pNonce        double precision DEFAULT null,
  pSignature    text DEFAULT null,
  pAgent        text DEFAULT null,
  pHost         inet DEFAULT null,
  pTimeWindow   INTERVAL DEFAULT '1 min'
) RETURNS       SETOF json
AS $$
DECLARE
  vRequestSession text;     -- the session this request entered, once it has

  r             record;

  Payload       jsonb;

  dtTimeStamp   timestamptz;

  vMessage      text;
  vContext      text;

  ErrorCode     int;
  ErrorMessage  text;
  vErrorId      text;
  passed        boolean;
BEGIN
  PERFORM SetClientHost(pHost);  -- a client request: see CheckIPTable
  -- nothing a previous request left on the connection speaks for this one
  PERFORM SetCurrentSession(null);
  PERFORM SetCurrentUserId(null);
  PERFORM SetAccessMode(true);
  IF NULLIF(pPath, '') IS NULL THEN
    PERFORM RouteIsEmpty();
  END IF;

  pPath := lower(pPath);
  pJson := NULLIF(pJson::text, '{}');

  Payload := pJson::jsonb;

  IF pTimeWindow > INTERVAL '1 min' THEN
    pTimeWindow := INTERVAL '1 min';
  END IF;

  IF ApiRoute(pPath) IN ('/sign/in', '/authenticate') THEN
    Payload := Payload - 'agent';
    Payload := Payload - 'host';
    Payload := Payload || jsonb_build_object('agent', pAgent, 'host', pHost);
  END IF;

  dtTimeStamp := coalesce(to_timestamp(pNonce / 1000000), Now());

  IF (dtTimeStamp < (Now() + INTERVAL '15 sec') AND (Now() - dtTimeStamp) <= pTimeWindow) THEN

    SELECT (pSignature = GetSignature(pPath, pNonce, pJson, secret)) INTO passed
      FROM db.session
     WHERE code = pSession;

    IF NOT coalesce(passed, false) THEN
      PERFORM SignatureError();
    END IF;

    IF SessionIn(pSession, pAgent, pHost) IS NULL THEN
      PERFORM AuthenticateError(GetErrorMessage());
    END IF;

    vRequestSession := pSession;

    FOR r IN SELECT * FROM api.run(pMethod, pPath, Payload)
    LOOP
      RETURN NEXT r.run;
    END LOOP;

    PERFORM UpdateSessionStats(pSession, pAgent, pHost);
  ELSE
    PERFORM NonceExpired();
  END IF;

  RETURN;
EXCEPTION
WHEN others THEN
  GET STACKED DIAGNOSTICS vMessage = MESSAGE_TEXT, vContext = PG_EXCEPTION_CONTEXT;

  PERFORM SetErrorMessage(vMessage);

  SELECT * INTO ErrorCode, ErrorMessage, vErrorId FROM ParseMessage(vMessage);

  PERFORM WriteRequestError(vRequestSession, ErrorCode, ErrorMessage, vContext);

  RETURN NEXT json_build_object('error', json_build_object('code', coalesce(nullif(ErrorCode, -1), 500), 'error', vErrorId, 'message', ErrorMessage));

  RETURN;
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- daemon.fetch ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Execute an authenticated REST JSON API request using a JWT access token.
 * @param {text} pToken - JWT access token
 * @param {text} pMethod - HTTP method (GET, POST, etc.)
 * @param {text} pPath - REST route path
 * @param {jsonb} pPayload - Request payload
 * @param {text} pAgent - HTTP User-Agent string
 * @param {inet} pHost - Client IP address
 * @return {SETOF json} - JSON response rows
 * @throws RouteIsEmpty - When pPath is empty or NULL
 * @throws AuthenticateError - When session authentication fails
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION daemon.fetch (
  pToken        text,
  pMethod       text,
  pPath         text,
  pPayload      jsonb DEFAULT null,
  pAgent        text DEFAULT null,
  pHost         inet DEFAULT null
) RETURNS       SETOF json
AS $$
DECLARE
  vRequestSession text;     -- the session this request entered, once it has

  r             record;

  token         jsonb;

  vSession      text;
  vMessage      text;
  vContext      text;

  ErrorCode     int;
  ErrorMessage  text;
  vErrorId      text;
BEGIN
  PERFORM SetClientHost(pHost);  -- a client request: see CheckIPTable
  -- nothing a previous request left on the connection speaks for this one
  PERFORM SetCurrentSession(null);
  PERFORM SetCurrentUserId(null);
  PERFORM SetAccessMode(true);
  IF NULLIF(pPath, '') IS NULL THEN
    PERFORM RouteIsEmpty();
  END IF;

  pPath := lower(pPath);

  IF ApiRoute(pPath) IN ('/sign/in', '/authenticate') THEN
    pPayload := pPayload - 'agent';
    pPayload := pPayload - 'host';
    pPayload := pPayload || jsonb_build_object('agent', pAgent, 'host', pHost);
  END IF;

  token := TokenValidation(pToken);

  vSession := token->>'sub';

  IF SessionIn(vSession, pAgent, pHost) IS NULL THEN
    PERFORM AuthenticateError(GetErrorMessage());
  END IF;

  vRequestSession := vSession;

  FOR r IN SELECT * FROM api.run(pMethod, pPath, pPayload)
  LOOP
    RETURN NEXT r.run;
  END LOOP;

  PERFORM UpdateSessionStats(vSession, pAgent, pHost);

  RETURN;
EXCEPTION
WHEN others THEN
  GET STACKED DIAGNOSTICS vMessage = MESSAGE_TEXT, vContext = PG_EXCEPTION_CONTEXT;

  PERFORM SetErrorMessage(vMessage);

  SELECT * INTO ErrorCode, ErrorMessage, vErrorId FROM ParseMessage(vMessage);

  PERFORM WriteRequestError(vRequestSession, ErrorCode, ErrorMessage, vContext);

  RETURN NEXT json_build_object('error', json_build_object('code', coalesce(nullif(ErrorCode, -1), 500), 'error', vErrorId, 'message', ErrorMessage));

  RETURN;
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- /api/v2 — daemon.begin / daemon.call / daemon.end ---------------------------
--------------------------------------------------------------------------------
-- The road of the Go modules behind GatewayAPI. One
-- request is one transaction:
--
--   BEGIN
--     SELECT * FROM daemon.begin(token, agent, host, method, path, payload, request_id);
--     SAVEPOINT request;
--     SELECT * FROM daemon.call(function, args);   -- as many as the request needs
--     [ROLLBACK TO SAVEPOINT request;]             -- on a refusal
--     SELECT * FROM daemon.end(status, message);
--   COMMIT
--
-- begin verifies the token once, opens the session context at the transaction
-- level and runs the guard of the route; call reaches only the functions of
-- schema api registered with RegisterGatewayFunction; end completes the
-- journal line. The verified identity lives in gateway.request, which only
-- kernel writes — never in the current.* GUCs, which the daemon connection can
-- set itself.
--------------------------------------------------------------------------------

--------------------------------------------------------------------------------
-- daemon.begin ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Opens one /api/v2 request: TokenValidation → SessionIn → the guard of
 *        the route. Never raises: a refusal comes back as authorized = false
 *        with the status and the catalogue code, and its journal line is
 *        already written — the caller commits and does not call daemon.end.
 *
 *        The path must lie under /api/v2/; the route is the deepest registered
 *        node of the path (QueryPath) and its endpoint for the method
 *        (GetEndpoint) is the guard, executed with the path after /api/v2, the
 *        payload and the method. No route, no guard, or a guard that says no —
 *        ERR-403-010: the gateway is closed by default. A token the database
 *        does not accept is always 401: a code of group 401 as raised,
 *        anything else as ERR-401-002 carrying the original text.
 * @param {text} pToken - Bearer token
 * @param {text} pAgent - User-Agent
 * @param {inet} pHost - Client address (X-Forwarded-For)
 * @param {text} pMethod - HTTP method (HEAD comes as GET)
 * @param {text} pPath - Full request path, /api/v2/…
 * @param {jsonb} pPayload - Request body
 * @param {uuid} pRequestId - X-Request-Id
 * @return {record} - authorized, userid; on a refusal status, error, message
 * @since 1.2.31
 */
CREATE OR REPLACE FUNCTION daemon.begin (
  pToken        text,
  pAgent        text,
  pHost         inet,
  pMethod       text,
  pPath         text,
  pPayload      jsonb DEFAULT null,
  pRequestId    uuid DEFAULT null,
  OUT authorized boolean,
  OUT userid    uuid,
  OUT status    integer,
  OUT error     text,
  OUT message   text
) RETURNS       record
AS $$
DECLARE
  token         jsonb;

  uPath         uuid;
  uEndpoint     uuid;

  bGranted      boolean;

  nLog          bigint;
  nCode         integer;

  vSession      text;
  vRest         text;
  vMessage      text;

  dtStarted     timestamptz := clock_timestamp();
BEGIN
  authorized := false;
  pMethod := upper(pMethod);

  -- nothing the connection set before the request is taken as verified
  PERFORM ResetGatewayVars();

  -- requests of this backend, or of any, left open by a transaction that
  -- committed without daemon.end: drop them (a row is keyed by a live xid)
  -- SKIP LOCKED: a row another request is dropping at this moment is left to
  -- it — begin never waits on a lock (a wait could end in lock_timeout and
  -- a raise, which begin does not do)
  DELETE FROM gateway.request
   WHERE ctid IN (SELECT r.ctid FROM gateway.request r
                   WHERE r.xid <> txid_current() AND txid_status(r.xid) IS DISTINCT FROM 'in progress'
                     FOR UPDATE SKIP LOCKED);

  -- identity: a refusal here leaves no session context behind
  BEGIN
    PERFORM SetClientHost(pHost);  -- a client request: see CheckIPTable

    token := TokenValidation(pToken);
    vSession := token->>'sub';

    IF SessionIn(vSession, pAgent, pHost) IS NULL THEN
      PERFORM AuthenticateError(GetErrorMessage());
    END IF;

    PERFORM SetGatewayContext(GatewayContext());
  EXCEPTION
  WHEN others THEN
    GET STACKED DIAGNOSTICS vMessage = MESSAGE_TEXT;

    -- a token the database does not accept is 401 whatever raised it (RFC 6750
    -- §3.1, invalid_token): an unknown issuer or a revoked session is "present
    -- credentials again", not a client error. A code of group 401 is kept;
    -- anything else is reported as ERR-401-002 with the original text.
    SELECT p.code INTO nCode FROM ParseMessage(vMessage) p;
    IF nCode IS DISTINCT FROM 401 THEN
      vMessage := format(GetExceptionStr(401, 2), vMessage);
    END IF;
  END;

  -- the route and its guard
  IF vMessage IS NULL THEN
    BEGIN
      -- under /api/v2/, and no dot segment or percent-escape: a guard judges
      -- the deepest registered prefix of the path, so the path must be the
      -- one the module routed, not one that reads differently after decoding
      IF pPath IS NULL OR pPath NOT LIKE '/api/v2/%' OR regexp_like(pPath, '(^|/)\.\.?(/|$)|%|//') THEN
        PERFORM RouteNotGranted(pMethod, pPath);
      END IF;

      uPath := QueryPath(pPath);
      uEndpoint := GetEndpoint(uPath, pMethod);

      IF uEndpoint IS NULL THEN
        PERFORM RouteNotGranted(pMethod, pPath);
      END IF;

      SELECT '/' || array_to_string(a[3:], '/') INTO vRest FROM path_to_array(pPath) AS a;

      EXECUTE GetEndpointDefinition(uEndpoint) INTO bGranted USING vRest, pPayload, pMethod;

      IF NOT coalesce(bGranted, false) THEN
        PERFORM RouteNotGranted(pMethod, pPath);
      END IF;
    EXCEPTION
    WHEN others THEN
      GET STACKED DIAGNOSTICS vMessage = MESSAGE_TEXT;
    END;
  END IF;

  IF vMessage IS NOT NULL THEN
    SELECT p.code, p.message, p.error INTO nCode, message, error FROM ParseMessage(vMessage) p;
    status := coalesce(nullif(nCode, -1), 500);

    nLog := AddApiLog(pPath, coalesce(pPayload, '{}'::jsonb)
                             || jsonb_build_object('_request', jsonb_strip_nulls(jsonb_build_object(
                                  'method', pMethod, 'id', pRequestId, 'status', status, 'error', error))));
    UPDATE db.api_log SET runtime = clock_timestamp() - dtStarted WHERE id = nLog;

    PERFORM SetGatewayContext('{}');

    RETURN;
  END IF;

  nLog := AddApiLog(pPath, coalesce(pPayload, '{}'::jsonb)
                           || jsonb_build_object('_request', jsonb_strip_nulls(jsonb_build_object('method', pMethod, 'id', pRequestId))));

  INSERT INTO gateway.request (pid, xid, session, context, method, path, agent, host, request_id, started, log)
  VALUES (pg_backend_pid(), txid_current(), vSession, GatewayContext(), pMethod, pPath, pAgent, pHost, pRequestId, dtStarted, nLog)
  ON CONFLICT (pid, xid) DO UPDATE
     SET session = EXCLUDED.session, context = EXCLUDED.context, method = EXCLUDED.method, path = EXCLUDED.path,
         agent = EXCLUDED.agent, host = EXCLUDED.host, request_id = EXCLUDED.request_id, started = EXCLUDED.started,
         log = EXCLUDED.log;

  authorized := true;
  userid := current_userid();
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- daemon.call -----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Calls one function of schema api for the request opened by
 *        daemon.begin in this transaction. Raises on a refusal and on an error
 *        of the function: the caller rolls back to its savepoint and passes
 *        the text to daemon.end.
 *
 *        The session context is put back from gateway.request before the call
 *        — whatever the connection set in between is overwritten — and after
 *        it area, operation date and the debug, log and notification modes
 *        are saved (identity and the access mode stay the request's), moved
 *        to the transaction level (a set_session_* writes the
 *        session level, which would outlive the transaction on a pooled
 *        connection).
 *
 *        The function must be in the allow list (gateway.function); of its
 *        registered forms the one is taken whose keys cover pArgs and whose
 *        parameters without a default are all given. Keys are the parameter
 *        names without the leading p. A key left out takes the default, a
 *        JSON null passes NULL. Values: json/jsonb as the JSON value, an array
 *        from a JSON array, anything else from its text; each is cast to the
 *        parameter's type without a length (bit and character are not cut to
 *        one), a domain keeps its own. Only names and types
 *        from the catalogue enter the query text; values go as a parameter.
 *        A form registered at the administrator level is refused to others.
 *        A call that leaves another session or user in place than the
 *        request's is refused after the fact (ERR-403-012) — the caller's
 *        rollback to its savepoint undoes it. One exception (since 1.2.51):
 *        a form registered with pEndsSession (a user closing their own
 *        account) may end the session of the request — accepted when that
 *        session no longer exists after the call and neither another
 *        session nor another user is in place; the context of the request
 *        is then cleared as daemon.signout clears it: a later daemon.call
 *        refuses (ERR-403-011), daemon.end completes the journal line.
 * @param {text} pFunction - Function name in schema api, without the schema
 * @param {jsonb} pArgs - Object of arguments
 * @return {SETOF json} - One element per row: an object for a row type, the value for a scalar, null for void
 * @since 1.2.31
 */
CREATE OR REPLACE FUNCTION daemon.call (
  pFunction     text,
  pArgs         jsonb DEFAULT null
) RETURNS       SETOF json
AS $$
DECLARE
  r             record;
  f             record;
  e             record;

  uOid          oid;

  bEndsSession  boolean;

  vLevel        text;
  vSignature    text;
  vSQL          text;
  vArgs         text;

  arGiven       text[];
  arKeys        text[];
  arRequired    text[];

  jContext      jsonb;
BEGIN
  SELECT * INTO r FROM gateway.request WHERE pid = pg_backend_pid() AND xid = txid_current();

  -- not found, or its session already closed by daemon.signout
  IF NOT FOUND OR r.context->>'session' IS DISTINCT FROM r.session THEN
    PERFORM GatewayRequestNotOpen();
  END IF;

  PERFORM ResetGatewayVars();
  PERFORM SetGatewayContext(r.context);

  pArgs := coalesce(pArgs, '{}'::jsonb);

  IF jsonb_typeof(pArgs) <> 'object' THEN
    PERFORM GatewayFunctionNotOpen(pFunction);
  END IF;

  SELECT coalesce(array_agg(k), '{}') INTO arGiven FROM jsonb_object_keys(pArgs) AS k;

  FOR f IN
    SELECT g.signature, g.level, to_regprocedure('api.' || g.signature) AS oid
      FROM gateway.function g
     WHERE g.name = pFunction
  LOOP
    CONTINUE WHEN f.oid IS NULL;

    arKeys := GatewayFunctionKeys(f.oid);
    SELECT arKeys[1:(p.pronargs - p.pronargdefaults)] INTO arRequired FROM pg_proc p WHERE p.oid = f.oid;

    IF arGiven <@ arKeys AND coalesce(arRequired, '{}') <@ arGiven THEN
      IF uOid IS NOT NULL THEN
        PERFORM GatewayFunctionNotOpen(pFunction);  -- two forms fit: refuse rather than guess
      END IF;

      uOid := f.oid;
      vLevel := f.level;
      vSignature := f.signature;
    END IF;
  END LOOP;

  IF uOid IS NULL THEN
    PERFORM GatewayFunctionNotOpen(pFunction);
  END IF;

  IF vLevel = 'administrator' AND NOT coalesce(IsAdmin(), false) THEN
    PERFORM GatewayFunctionAdminOnly(pFunction);
  END IF;

  SELECT string_agg(
           format('%I => %s', a.name,
             CASE
             -- a JSON null is SQL NULL here too: $1->key gives 'null'::jsonb, which
             -- a function reads as a value (a filter "null" is not "no filter")
             WHEN a.type IN ('json'::regtype::oid, 'jsonb'::regtype::oid) THEN format('nullif($1->%L, ''null''::jsonb)::%s', a.key, n.cast_to)
             WHEN t.typcategory = 'A' THEN format('(CASE WHEN jsonb_typeof($1->%L) = ''array'' THEN ARRAY(SELECT e FROM jsonb_array_elements_text($1->%L) WITH ORDINALITY AS x(e, o) ORDER BY o) END)::%s', a.key, a.key, n.cast_to)
             ELSE format('($1->>%L)::%s', a.key, n.cast_to)
             END), ', ' ORDER BY a.ord)
    INTO vArgs
    FROM GatewayFunctionArgs(uOid) a
    JOIN pg_type t ON t.oid = a.type
    -- the type is named with typmod -1: without it bit and character (and their
    -- arrays) are named "bit" and "character", which a cast reads as bit(1) and
    -- character(1) and cuts a longer value to without an error; with it they are
    -- named "bit" (quoted) and bpchar, types without a length. Every other type
    -- is named the same either way
    CROSS JOIN LATERAL (SELECT format_type(a.type, -1) AS cast_to) n
   WHERE a.key = ANY (arGiven);

  -- called by name with every argument cast to the chosen form's exact type:
  -- PostgreSQL resolves exactly that form (two forms that would both fit are
  -- refused above, and an exact cast leaves no tie)
  vSQL := format('SELECT to_json(t) AS value FROM api.%I(%s) AS t', pFunction, coalesce(vArgs, ''));

  FOR e IN EXECUTE vSQL USING pArgs
  LOOP
    RETURN NEXT e.value;
  END LOOP;

  -- the function must not have switched the identity it ran under: a check at
  -- run time, whatever the depth or the form of the call that would do it
  -- (RegisterGatewayFunction's look at the body is a hint, not the barrier)
  IF current_session() IS DISTINCT FROM r.session OR current_userid()::text IS DISTINCT FROM r.context->>'user' THEN
    -- a form registered with pEndsSession may end the request's own session
    -- (a user closing their own account): only when that session is gone
    -- (begin verified it in this transaction, so it was closed in it) and
    -- what the connection is left with is no session and no user, or the
    -- request's own — never another identity. A session closed by another
    -- transaction between begin and this check reads the same way: the
    -- call is then accepted with no identity left, as after a sign-out
    -- the flag is read here only: a cold path (CURRENT_CONFIG, no user)
    bEndsSession := GatewayFunctionEndsSession(vSignature);

    IF bEndsSession
       AND NOT EXISTS (SELECT FROM db.session WHERE code = r.session)
       AND coalesce(GetCurrentSession(), r.session) = r.session
       AND coalesce(GetCurrentUserId()::text, r.context->>'user') = r.context->>'user'
    THEN
      -- as daemon.signout: no identity outlives the call, and a later
      -- daemon.call of this request refuses (ERR-403-011)
      PERFORM SetErrorMessage('');
      PERFORM ResetGatewayVars();
      UPDATE gateway.request SET context = '{}' WHERE pid = r.pid AND xid = r.xid;

      RETURN;
    END IF;

    PERFORM GatewayFunctionNotOpen(pFunction);
  END IF;

  -- what a call may change and a later call must see: area, operation date,
  -- debug, log and notification modes (the set_session_* setters). Identity
  -- and the access mode stay the request's: a call that turned access
  -- checking off (SetAccessMode) does not leave it off for the next one
  SELECT r.context || coalesce(jsonb_object_agg(k, v), '{}')
    INTO jContext
    FROM jsonb_each_text(GatewayContext()) AS x(k, v)
   WHERE k IN ('area', 'oper_date', 'debug', 'log', 'notification');

  PERFORM SetGatewayContext(jContext);
  UPDATE gateway.request SET context = jContext WHERE pid = r.pid AND xid = r.xid;

  RETURN;
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- daemon.end ------------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Closes the request opened by daemon.begin: completes its journal line
 *        with the status on the wire, the refusal code and the runtime, and
 *        drops the request. Call it after ROLLBACK TO SAVEPOINT on a refusal —
 *        the request row was written before the savepoint and survives it.
 *
 *        The status is the caller's and is never rewritten; only when it is
 *        NULL is it taken from pMessage (a catalogue code gives its group,
 *        other text 500), or 200 when there is no message. error is filled
 *        only when pMessage carries a catalogue code.
 * @param {integer} pStatus - HTTP status the module answers with
 * @param {text} pMessage - Text of the error caught, NULL on success
 * @return {record} - log_id, status, error, message
 * @since 1.2.31
 */
CREATE OR REPLACE FUNCTION daemon.end (
  pStatus       integer,
  pMessage      text DEFAULT null,
  OUT log_id    bigint,
  OUT status    integer,
  OUT error     text,
  OUT message   text
) RETURNS       record
AS $$
DECLARE
  r             record;
  nCode         integer;
BEGIN
  SELECT * INTO r FROM gateway.request WHERE pid = pg_backend_pid() AND xid = txid_current();

  IF NOT FOUND THEN
    PERFORM GatewayRequestNotOpen();
  END IF;

  PERFORM ResetGatewayVars();
  PERFORM SetGatewayContext(r.context);

  IF pMessage IS NOT NULL THEN
    SELECT p.code, p.message, p.error INTO nCode, message, error FROM ParseMessage(pMessage) p;

    -- The caller rolled daemon.call back to its savepoint. Only the original
    -- exception message, without DETAIL or the call arguments, reaches end.
    IF pMessage = 'ERR-40000: Password verification failed.'
       AND r.method = 'POST'
       AND r.path ~ '^/api/v2/(me|users/[^/]+)/actions/change-password/?$' THEN
      PERFORM SetErrorReason('wrong_password');
      PERFORM SignInFailed(session_username(r.session), r.host, message);
    END IF;
  END IF;

  status := coalesce(pStatus, nullif(nCode, -1), CASE WHEN pMessage IS NULL THEN 200 ELSE 500 END);

  UPDATE db.api_log
     SET json = coalesce(json, '{}'::jsonb)
                || jsonb_build_object('_request', coalesce(json->'_request', '{}'::jsonb)
                                      || jsonb_strip_nulls(jsonb_build_object('status', status, 'error', error))),
         runtime = clock_timestamp() - r.started
   WHERE id = r.log;

  IF status < 400 THEN
    PERFORM UpdateSessionStats(r.session, r.agent, r.host);
  END IF;

  DELETE FROM gateway.request WHERE pid = r.pid AND xid = r.xid;

  log_id := r.log;
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- daemon.signout --------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Signs out of the session of the request opened by daemon.begin in
 *        this transaction: the session the Bearer token was verified for is
 *        closed and its tokens revoked, with the same right check as
 *        api.signout (SessionOut). api.signout cannot be reached through
 *        daemon.call, which refuses a call that ends under another session
 *        than the request's; this is its road on /api/v2:
 *          begin(token, …, 'POST', '/api/v2/…') → signout() → end(200).
 *
 *        Raises on a refusal (no request open, the session already closed,
 *        no right to log out): the caller rolls back to its savepoint and
 *        passes the text to daemon.end. After it the request has no session:
 *        daemon.call refuses (ERR-403-011), daemon.end completes the journal
 *        line as usual.
 * @param {boolean} pCloseAll - Close every session of the user
 * @return {boolean} - true
 * @since 1.2.50
 */
CREATE OR REPLACE FUNCTION daemon.signout (
  pCloseAll     boolean DEFAULT false
) RETURNS       boolean
AS $$
DECLARE
  r             record;
BEGIN
  SELECT * INTO r FROM gateway.request WHERE pid = pg_backend_pid() AND xid = txid_current() FOR UPDATE;

  IF NOT FOUND OR r.context->>'session' IS DISTINCT FROM r.session THEN
    PERFORM GatewayRequestNotOpen();
  END IF;

  PERFORM ResetGatewayVars();
  PERFORM SetGatewayContext(r.context);

  IF NOT SessionOut(r.session, coalesce(pCloseAll, false)) THEN
    PERFORM GatewayRequestNotOpen();
  END IF;

  -- SessionClose leaves its text in the session-level error message: a later
  -- request on a pooled connection must not read it
  PERFORM SetErrorMessage('');
  PERFORM ResetGatewayVars();
  UPDATE gateway.request SET context = '{}' WHERE pid = r.pid AND xid = r.xid;

  RETURN true;
END;
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- daemon.error ----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief A catalogue entry without a session — for a module that needs the
 *        texts of its refusals before any request (Runner.Detect in
 *        go-platform). The catalogue is public (docs/error-codes.md).
 * @param {text} pCode - ERR-GGG-CCC
 * @param {text} pLocale - ISO 639-1 code; the default locale when NULL or unknown, then en
 * @return {SETOF json} - code, http_code, severity, category, message, description, resolution
 * @since 1.2.31
 */
CREATE OR REPLACE FUNCTION daemon.error (
  pCode         text,
  pLocale       text DEFAULT null
) RETURNS       SETOF json
AS $$
BEGIN
  RETURN QUERY
    SELECT json_build_object('code', c.code, 'http_code', c.http_code, 'severity', c.severity, 'category', c.category,
                             'message', t.message, 'description', t.description, 'resolution', t.resolution)
      FROM db.error_catalog c
      JOIN LATERAL (
             SELECT x.message, x.description, x.resolution
               FROM db.error_catalog_text x
              WHERE x.error_id = c.id
                AND x.locale IN (GetLocale(coalesce(pLocale, locale_code())), GetLocale('en'))
              ORDER BY (x.locale = GetLocale('en'))
              LIMIT 1
           ) t ON true
     WHERE c.code = pCode;
END;
$$ LANGUAGE plpgsql STABLE
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- daemon.routes ---------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief The routes of an API version and their methods — what a Go module
 *        checks at start: a prefix it serves with a method that has no route
 *        here would be refused on every request, so it does not announce it.
 * @param {text} pVersion - Version segment
 * @return {SETOF record} - path (/api/v2/…), method
 * @since 1.2.31
 */
CREATE OR REPLACE FUNCTION daemon.routes (
  pVersion      text DEFAULT 'v2',
  OUT path      text,
  OUT method    text
) RETURNS       SETOF record
AS $$
BEGIN
  RETURN QUERY
    SELECT x.path, x.method
      FROM (SELECT CollectPath(r.path) AS path, r.method FROM db.route r) x
     WHERE x.path LIKE '/api/' || pVersion || '/%'
     ORDER BY x.path, x.method;
END;
$$ LANGUAGE plpgsql STABLE
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;
