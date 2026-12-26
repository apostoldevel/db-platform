--------------------------------------------------------------------------------
-- FUNCTION CreatePublisher ----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Register a new event publisher (pub/sub channel).
 * @param {text} pCode - Unique publisher code, also used as NOTIFY channel name
 * @param {text} pName - Human-readable display name
 * @param {text} pDescription - Optional description of the events this publisher emits
 * @return {void}
 * @see EditPublisher, DeletePublisher
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CreatePublisher (
  pCode          text,
  pName          text,
  pDescription   text DEFAULT null
) RETURNS        void
AS $$
BEGIN
  INSERT INTO db.publisher (code, name, description)
  VALUES (pCode, pName, pDescription);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION EditPublisher ------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Update an existing publisher's name or description.
 * @param {text} pCode - Publisher code to update
 * @param {text} pName - New display name (NULL = keep current)
 * @param {text} pDescription - New description (NULL = keep current)
 * @return {void}
 * @see CreatePublisher, DeletePublisher
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION EditPublisher (
  pCode          text,
  pName          text DEFAULT null,
  pDescription   text DEFAULT null
) RETURNS        void
AS $$
BEGIN
  UPDATE db.publisher
     SET name = coalesce(pName, name),
         description = coalesce(pDescription, description)
   WHERE code = pCode;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION DeletePublisher ----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Remove a publisher and cascade-delete its listeners.
 * @param {text} pCode - Publisher code to delete
 * @return {void}
 * @see CreatePublisher, EditPublisher
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION DeletePublisher (
  pCode           text
) RETURNS         void
AS $$
BEGIN
  DELETE FROM db.publisher WHERE code = pCode;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION CreateListener -----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Subscribe a session to a publisher with filter criteria and delivery params.
 * @param {text} pPublisher - Publisher code to subscribe to
 * @param {varchar} pSession - Session code that owns this subscription
 * @param {text} pIdentity - Logical subscription name within the session (defaults to 'main')
 * @param {jsonb} pFilter - JSON filter criteria for event matching (NULL = accept all)
 * @param {jsonb} pParams - Delivery parameters, e.g. {"type": "notify"} (NULL = default notify)
 * @return {void}
 * @throws ERR-40000 - When the session is invalid
 * @see EditListener, DeleteListener
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CreateListener (
  pPublisher    text,
  pSession      varchar,
  pIdentity     text,
  pFilter       jsonb,
  pParams       jsonb
) RETURNS       void
AS $$
BEGIN
  pIdentity := coalesce(pIdentity, 'main');

  IF NOT ValidSession(pSession) THEN
    RAISE EXCEPTION 'ERR-40000: %', GetErrorMessage();
  END IF;

  IF pFilter IS NOT NULL THEN
    PERFORM CheckListenerFilter(pPublisher, pFilter);
  ELSE
    pFilter := '{}';
  END IF;

  IF pParams IS NOT NULL THEN
    PERFORM CheckListenerParams(pPublisher, pParams);
  ELSE
    pParams := '{"type": "notify"}';
  END IF;

  INSERT INTO db.listener (publisher, session, identity, filter, params, renewed)
  VALUES (pPublisher, pSession, pIdentity, pFilter, pParams, clock_timestamp())
  ON CONFLICT (publisher, session, identity) DO UPDATE SET filter = pFilter, params = pParams, renewed = clock_timestamp();
END
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION EditListener -------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Update filter and params for an existing listener subscription.
 * @param {text} pPublisher - Publisher code
 * @param {varchar} pSession - Session code
 * @param {text} pIdentity - Subscription identity within the session (defaults to 'main')
 * @param {jsonb} pFilter - New JSON filter criteria (NULL = accept all)
 * @param {jsonb} pParams - New delivery parameters (NULL = default notify)
 * @return {boolean} - true if a matching listener was found and updated
 * @throws ERR-40000 - When the session is invalid
 * @see CreateListener, DeleteListener
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION EditListener (
  pPublisher    text,
  pSession      varchar,
  pIdentity     text,
  pFilter       jsonb,
  pParams       jsonb
) RETURNS       boolean
AS $$
BEGIN
  pIdentity := coalesce(pIdentity, 'main');

  IF pSession IS NOT NULL AND NOT ValidSession(pSession) THEN
    RAISE EXCEPTION 'ERR-40000: %', GetErrorMessage();
  END IF;

  IF pFilter IS NOT NULL THEN
    PERFORM CheckListenerFilter(pPublisher, pFilter);
  ELSE
    pFilter := '{}';
  END IF;

  IF pParams IS NOT NULL THEN
    PERFORM CheckListenerParams(pPublisher, pParams);
  ELSE
    pParams := '{"type": "notify"}';
  END IF;

  UPDATE db.listener
     SET filter = pFilter,
         params = pParams,
         renewed = clock_timestamp()
   WHERE publisher = pPublisher AND session = pSession AND identity = pIdentity;

  RETURN FOUND;
END
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION DeleteListener -----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Remove a listener subscription from a publisher.
 * @param {text} pPublisher - Publisher code
 * @param {varchar} pSession - Session code
 * @param {text} pIdentity - Subscription identity (defaults to 'main')
 * @return {boolean} - true if a matching listener was found and deleted
 * @see CreateListener, EditListener
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION DeleteListener (
  pPublisher    text,
  pSession      varchar,
  pIdentity     text DEFAULT null
) RETURNS       boolean
AS $$
BEGIN
  pIdentity := coalesce(pIdentity, 'main');
  DELETE FROM db.listener WHERE publisher = pPublisher AND session = pSession AND identity = pIdentity;
  RETURN FOUND;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION InitListen ---------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Activate PostgreSQL LISTEN on every registered publisher channel.
 * @return {void}
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION InitListen (
) RETURNS        void
AS $$
DECLARE
  r              record;
BEGIN
  FOR r IN SELECT * FROM db.publisher
  LOOP
    EXECUTE format('LISTEN %I;', r.code);
    PERFORM WriteToEventLog('M', 5010, 'observer', 'listen', format('Listener started: %s.', r.code));
  END LOOP;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION DoCheckListenerFilter ----------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Provide a custom filter validation hook for application-defined publishers.
 * @param {text} pPublisher - Publisher code
 * @param {jsonb} pFilter - Filter JSON to validate
 * @return {void}
 * @see CheckListenerFilter
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION DoCheckListenerFilter (
  pPublisher    text,
  pFilter       jsonb
) RETURNS       void
AS $$
BEGIN
  RETURN;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION CheckListenerFilter ------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Validate a listener's filter JSON against the publisher's allowed keys and values.
 * @param {text} pPublisher - Publisher code (notify, notice, message, replication, log, geo, or custom)
 * @param {jsonb} pFilter - Filter JSON to validate; keys and array element values are checked
 * @return {void}
 * @throws IncorrectJsonType - When a filter field is not a JSON array
 * @throws ERR-40000 - When a referenced method or object does not exist
 * @see DoCheckListenerFilter, CheckListenerParams
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CheckListenerFilter (
  pPublisher    text,
  pFilter       jsonb
) RETURNS       void
AS $$
DECLARE
  r             record;

  uObject       uuid;
  uMethod       uuid;

  arFilter      text[];
  arSource      text[];
BEGIN
  CASE pPublisher
  WHEN 'notify' THEN
    arFilter := array_cat(arFilter, ARRAY['entities', 'classes', 'actions', 'methods', 'objects']);
    PERFORM CheckJsonbKeys('/listener/notify/filter', arFilter, pFilter);

    --

    IF jsonb_typeof(pFilter->'entities') != 'array' THEN
      PERFORM IncorrectJsonType(jsonb_typeof(pFilter->'entities'), 'array');
    END IF;

    FOR r IN SELECT code FROM db.entity
    LOOP
      arSource := array_append(arSource, r.code);
    END LOOP;

    PERFORM CheckCodes(arSource, JsonbToStrArray(pFilter->'entities'));

    --

    IF jsonb_typeof(pFilter->'classes') != 'array' THEN
      PERFORM IncorrectJsonType(jsonb_typeof(pFilter->'classes'), 'array');
    END IF;

    arSource := NULL;

    FOR r IN SELECT code FROM db.class_tree
    LOOP
      arSource := array_append(arSource, r.code);
    END LOOP;

    PERFORM CheckCodes(arSource, JsonbToStrArray(pFilter->'classes'));

    --

    IF jsonb_typeof(pFilter->'actions') != 'array' THEN
      PERFORM IncorrectJsonType(jsonb_typeof(pFilter->'actions'), 'array');
    END IF;

    arSource := NULL;

    FOR r IN SELECT code FROM db.action
    LOOP
      arSource := array_append(arSource, r.code);
    END LOOP;

    PERFORM CheckCodes(arSource, JsonbToStrArray(pFilter->'actions'));

    --

    IF jsonb_typeof(pFilter->'methods') != 'array' THEN
      PERFORM IncorrectJsonType(jsonb_typeof(pFilter->'methods'), 'array');
    END IF;

    FOR r IN SELECT * FROM jsonb_array_elements_text(pFilter->'methods')
    LOOP
      SELECT id INTO uMethod FROM db.method WHERE code = r.value;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'ERR-40000: Не найден метод по коду "%".', r.value;
      END IF;
    END LOOP;

    --

    IF jsonb_typeof(pFilter->'objects') != 'array' THEN
      PERFORM IncorrectJsonType(jsonb_typeof(pFilter->'objects'), 'array');
    END IF;

    FOR r IN SELECT * FROM jsonb_array_elements_text(pFilter->'objects')
    LOOP
      SELECT id INTO uObject FROM db.object WHERE id = r.value::uuid;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'ERR-40000: Не найден объект "%".', r.value;
      END IF;
    END LOOP;

  WHEN 'notice' THEN

    arFilter := array_cat(arFilter, ARRAY['categories']);
    PERFORM CheckJsonbKeys('/listener/notice/filter', arFilter, pFilter);

    IF jsonb_typeof(pFilter->'categories') != 'array' THEN
      PERFORM IncorrectJsonType(jsonb_typeof(pFilter->'categories'), 'array');
    END IF;

  WHEN 'message' THEN

    arFilter := array_cat(arFilter, ARRAY['classes', 'types', 'agents', 'codes', 'profiles', 'addresses', 'subjects']);
    PERFORM CheckJsonbKeys('/listener/message/filter', arFilter, pFilter);

    IF jsonb_typeof(pFilter->'classes') != 'array' THEN
      PERFORM IncorrectJsonType(jsonb_typeof(pFilter->'classes'), 'array');
    END IF;

    arSource := NULL;

    FOR r IN SELECT code FROM db.class_tree WHERE entity = GetEntity('message') AND NOT abstract
    LOOP
      arSource := array_append(arSource, r.code);
    END LOOP;

    PERFORM CheckCodes(arSource, JsonbToStrArray(pFilter->'classes'));

    --

    IF jsonb_typeof(pFilter->'types') != 'array' THEN
      PERFORM IncorrectJsonType(jsonb_typeof(pFilter->'types'), 'array');
    END IF;

    arSource := NULL;

    FOR r IN SELECT code FROM db.type WHERE class = GetClass('agent')
    LOOP
      arSource := array_append(arSource, r.code);
    END LOOP;

    PERFORM CheckCodes(arSource, JsonbToStrArray(pFilter->'types'));

    --

    IF jsonb_typeof(pFilter->'agents') != 'array' THEN
      PERFORM IncorrectJsonType(jsonb_typeof(pFilter->'agents'), 'array');
    END IF;

    arSource := NULL;

    FOR r IN SELECT code FROM db.reference WHERE class = GetClass('agent')
    LOOP
      arSource := array_append(arSource, r.code);
    END LOOP;

    PERFORM CheckCodes(arSource, JsonbToStrArray(pFilter->'agents'));

    --

    IF jsonb_typeof(pFilter->'codes') != 'array' THEN
      PERFORM IncorrectJsonType(jsonb_typeof(pFilter->'codes'), 'array');
    END IF;

    --

    IF jsonb_typeof(pFilter->'profiles') != 'array' THEN
      PERFORM IncorrectJsonType(jsonb_typeof(pFilter->'profiles'), 'array');
    END IF;

    --

    IF jsonb_typeof(pFilter->'addresses') != 'array' THEN
      PERFORM IncorrectJsonType(jsonb_typeof(pFilter->'addresses'), 'array');
    END IF;

    --

    IF jsonb_typeof(pFilter->'subjects') != 'array' THEN
      PERFORM IncorrectJsonType(jsonb_typeof(pFilter->'subjects'), 'array');
    END IF;

  WHEN 'replication' THEN

    arFilter := array_cat(arFilter, ARRAY['actions', 'schemas', 'names', 'sources']);
    PERFORM CheckJsonbKeys('/listener/replication/filter', arFilter, pFilter);

    IF jsonb_typeof(pFilter->'actions') != 'array' THEN
      PERFORM IncorrectJsonType(jsonb_typeof(pFilter->'actions'), 'array');
    END IF;

    PERFORM CheckCodes(ARRAY['I', 'U', 'D'], JsonbToStrArray(pFilter->'actions'));

    IF jsonb_typeof(pFilter->'schemas') != 'array' THEN
      PERFORM IncorrectJsonType(jsonb_typeof(pFilter->'schemas'), 'array');
    END IF;

    IF jsonb_typeof(pFilter->'names') != 'array' THEN
      PERFORM IncorrectJsonType(jsonb_typeof(pFilter->'names'), 'array');
    END IF;

    IF jsonb_typeof(pFilter->'sources') != 'array' THEN
      PERFORM IncorrectJsonType(jsonb_typeof(pFilter->'sources'), 'array');
    END IF;

  WHEN 'log' THEN

    arFilter := array_cat(arFilter, ARRAY['types', 'codes', 'categories']);
    PERFORM CheckJsonbKeys('/listener/log/filter', arFilter, pFilter);

    IF jsonb_typeof(pFilter->'types') != 'array' THEN
      PERFORM IncorrectJsonType(jsonb_typeof(pFilter->'types'), 'array');
    END IF;

    PERFORM CheckCodes(ARRAY['M', 'W', 'E', 'D'], JsonbToStrArray(pFilter->'types'));

    IF jsonb_typeof(pFilter->'codes') != 'array' THEN
      PERFORM IncorrectJsonType(jsonb_typeof(pFilter->'codes'), 'array');
    END IF;

    IF jsonb_typeof(pFilter->'categories') != 'array' THEN
      PERFORM IncorrectJsonType(jsonb_typeof(pFilter->'categories'), 'array');
    END IF;

  WHEN 'geo' THEN

    arFilter := array_cat(arFilter, ARRAY['codes', 'objects']);
    PERFORM CheckJsonbKeys('/listener/geo/filter', arFilter, pFilter);

    IF jsonb_typeof(pFilter->'codes') != 'array' THEN
      PERFORM IncorrectJsonType(jsonb_typeof(pFilter->'codes'), 'array');
    END IF;

    IF jsonb_typeof(pFilter->'objects') != 'array' THEN
      PERFORM IncorrectJsonType(jsonb_typeof(pFilter->'objects'), 'array');
    END IF;

    FOR r IN SELECT * FROM jsonb_array_elements_text(pFilter->'objects')
    LOOP
      SELECT id INTO uObject FROM db.object WHERE id = r.value::uuid;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'ERR-40000: Не найден объект "%".', r.value;
      END IF;
    END LOOP;

  ELSE
    PERFORM DoCheckListenerFilter(pPublisher, pFilter);
  END CASE;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION DoCheckListenerParams ----------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Provide a custom params validation hook for application-defined publishers.
 * @param {text} pPublisher - Publisher code
 * @param {jsonb} pParams - Params JSON to validate
 * @return {void}
 * @see CheckListenerParams
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION DoCheckListenerParams (
  pPublisher    text,
  pParams       jsonb
) RETURNS       void
AS $$
BEGIN
  RETURN;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION CheckListenerParams ------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Validate a listener's delivery params JSON against the publisher's allowed keys and values.
 * @param {text} pPublisher - Publisher code (notify, notice, message, replication, log, geo, or custom)
 * @param {jsonb} pParams - Params JSON to validate; checks type and optional hook configuration
 * @return {void}
 * @throws JsonIsEmpty - When hook config is required but missing
 * @throws RouteIsEmpty - When hook path is NULL
 * @throws RouteNotFound - When hook path does not match a registered route
 * @see DoCheckListenerParams, CheckListenerFilter
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CheckListenerParams (
  pPublisher    text,
  pParams       jsonb
) RETURNS       void
AS $$
DECLARE
  type          text;
  path          text;

  hook          jsonb;

  arParams      text[];
  arValues      text[];
BEGIN
  CASE pPublisher
  WHEN 'notify' THEN
    arParams := array_cat(null, ARRAY['type', 'hook']);
    PERFORM CheckJsonbKeys('/listener/notify/params', arParams, pParams);

    type := pParams->>'type';

    arValues := array_cat(null, ARRAY['notify', 'object', 'mixed', 'hook']);
    IF NOT type = ANY (arValues) THEN
      PERFORM IncorrectValueInArray(coalesce(type, ''), 'type', arValues);
    END IF;

    IF type = 'hook' THEN
      hook := pParams->'hook';

      IF hook IS NULL THEN
        PERFORM JsonIsEmpty();
      END IF;

      arParams := array_cat(null, ARRAY['method', 'path', 'payload']);
      PERFORM CheckJsonbKeys('/listener/notify/params/hook', arParams, hook);

      path := hook->>'path';
      IF path IS NULL THEN
        PERFORM RouteIsEmpty();
      END IF;

      IF QueryPath(path) IS NULL THEN
        PERFORM RouteNotFound(path);
      END IF;
    END IF;

  WHEN 'notice' THEN
    arParams := array_cat(null, ARRAY['type']);
    PERFORM CheckJsonbKeys('/listener/notice/params', arParams, pParams);

    type := pParams->>'type';

    arValues := array_cat(null, ARRAY['notify']);
    IF NOT type = ANY (arValues) THEN
      PERFORM IncorrectValueInArray(coalesce(type, ''), 'type', arValues);
    END IF;

  WHEN 'message' THEN
    arParams := array_cat(null, ARRAY['type']);
    PERFORM CheckJsonbKeys('/listener/message/params', arParams, pParams);

    type := pParams->>'type';

    arValues := array_cat(null, ARRAY['notify']);
    IF NOT type = ANY (arValues) THEN
      PERFORM IncorrectValueInArray(coalesce(type, ''), 'type', arValues);
    END IF;

  WHEN 'replication' THEN

    arParams := array_cat(null, ARRAY['type', 'source']);
    PERFORM CheckJsonbKeys('/listener/replication/params', arParams, pParams);

    type := pParams->>'type';

    arValues := array_cat(null, ARRAY['notify']);
    IF NOT type = ANY (arValues) THEN
      PERFORM IncorrectValueInArray(coalesce(type, ''), 'type', arValues);
    END IF;

  WHEN 'log' THEN
    arParams := array_cat(null, ARRAY['type']);
    PERFORM CheckJsonbKeys('/listener/log/params', arParams, pParams);

    type := pParams->>'type';

    arValues := array_cat(null, ARRAY['notify']);
    IF NOT type = ANY (arValues) THEN
      PERFORM IncorrectValueInArray(coalesce(type, ''), 'type', arValues);
    END IF;

  WHEN 'geo' THEN
    arParams := array_cat(null, ARRAY['type']);
    PERFORM CheckJsonbKeys('/listener/geo/params', arParams, pParams);

    type := pParams->>'type';

    arValues := array_cat(null, ARRAY['notify']);
    IF NOT type = ANY (arValues) THEN
      PERFORM IncorrectValueInArray(coalesce(type, ''), 'type', arValues);
    END IF;

  ELSE
      PERFORM DoCheckListenerParams(pPublisher, pParams);
  END CASE;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION DoFilterListener ---------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Provide a custom event-matching hook for application-defined publishers.
 * @param {text} pPublisher - Publisher code
 * @param {text} pSession - Session code of the listener
 * @param {text} pIdentity - Subscription identity
 * @param {jsonb} pData - Event payload to evaluate
 * @return {boolean} - true if the event matches; default implementation returns false
 * @see FilterListener
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION DoFilterListener (
  pPublisher    text,
  pSession      text,
  pIdentity     text,
  pData         jsonb
) RETURNS       boolean
AS $$
BEGIN
  RETURN false;
END
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION CanObserveLog ------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Match a log row to a subscription owner or a recently renewed administrator.
 * @param {uuid} pUserId - User of the subscribing session
 * @param {text} pUsername - Log row username
 * @param {timestamptz} pRenewed - Last subscription renewal
 * @return {boolean}
 */
CREATE OR REPLACE FUNCTION CanObserveLog (
  pUserId       uuid,
  pUsername     text,
  pRenewed      timestamptz
) RETURNS       boolean
AS $$
  SELECT EXISTS (SELECT 1 FROM db.user WHERE id = pUserId AND username = pUsername)
      OR (coalesce(pRenewed >= clock_timestamp() - interval '3 minutes', false) AND IsAdmin(pUserId));
$$ LANGUAGE sql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION FilterListener -----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Evaluate whether an event matches a listener's filter criteria and access permissions.
 * @param {text} pPublisher - Publisher code (notify, notice, message, replication, log, geo, or custom)
 * @param {text} pSession - Session code of the listener
 * @param {text} pIdentity - Subscription identity
 * @param {jsonb} pData - Event payload containing publisher-specific fields to match against the filter
 * @return {boolean} - true if the event passes filter checks and access control
 * @note A notify event is for the listener who may read the object
 *       (CheckObjectAccess) and is not kept from it by the area: an
 *       administrator, the bot, a user read is granted to personally, or anyone
 *       CheckNotificationArea lets it through to (the session's area tree holds
 *       the object). The session is the listener's: daemon.observer enters it.
 * @see DoFilterListener, EventListener
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION FilterListener (
  pPublisher    text,
  pSession      text,
  pIdentity     text,
  pData         jsonb
) RETURNS       boolean
AS $$
DECLARE
  r             record;
  f             record;
  d             record;
  n             record;

  uUserId       uuid;
BEGIN
  SELECT userid INTO uUserId FROM db.session WHERE code = pSession;

  IF NOT FOUND THEN
    RETURN false;
  END IF;

  SELECT filter, params, renewed INTO r FROM db.listener WHERE publisher = pPublisher AND session = pSession AND identity = pIdentity;

  IF NOT FOUND THEN
    RETURN false;
  END IF;

  IF pData IS NULL THEN
    RETURN false;
  END IF;

  CASE pPublisher
  WHEN 'notify' THEN

    SELECT * INTO f FROM jsonb_to_record(r.filter) AS x(entities jsonb, classes jsonb, actions jsonb, methods jsonb, objects jsonb);
    SELECT * INTO d FROM jsonb_to_record(pData) AS x(id uuid, entity uuid, class uuid, action uuid, method uuid, object uuid);
    SELECT * INTO n FROM Notification WHERE id = d.id;

    IF (coalesce(n.entitycode = ANY (JsonbToStrArray(f.entities)), true) AND
        coalesce(n.classcode  = ANY (JsonbToStrArray(f.classes)),  true) AND
        coalesce(n.actioncode = ANY (JsonbToStrArray(f.actions)),  true) AND
        coalesce(n.methodcode = ANY (JsonbToStrArray(f.methods)),  true) AND
        coalesce(d.object     = ANY (JsonbToUUIDArray(f.objects)), true) AND
        CheckObjectAccess(d.object, B'100', uUserId)) IS NOT TRUE THEN
      RETURN false;
    END IF;

    IF IsAdminOrBot(uUserId) THEN
      RETURN true;
    END IF;

    RETURN EXISTS (SELECT FROM db.aou a WHERE a.object = d.object AND a.userid = uUserId AND a.allow & B'100' = B'100') OR
           CheckNotificationArea(d.object, uUserId);

  WHEN 'notice' THEN

    SELECT * INTO f FROM jsonb_to_record(r.filter) AS x(categories jsonb);
    SELECT * INTO d FROM jsonb_to_record(pData) AS x(userid uuid, object uuid, category text);

    RETURN d.userid = uUserId AND coalesce(d.category = ANY (JsonbToStrArray(f.categories)), true);

  WHEN 'message' THEN

    SELECT * INTO f FROM jsonb_to_record(r.filter) AS x(classes jsonb, types jsonb, agents jsonb, codes jsonb, profiles jsonb, addresses jsonb, subjects jsonb);
    SELECT * INTO d FROM jsonb_to_record(pData) AS x(id uuid, class text, type text, agent text, code text, profile text, address text, subject text);

    RETURN coalesce(d.class   = ANY (JsonbToStrArray(f.classes)),   true) AND
           coalesce(d.type    = ANY (JsonbToStrArray(f.types)),     true) AND
           coalesce(d.agent   = ANY (JsonbToStrArray(f.agents)),    true) AND
           coalesce(d.code    = ANY (JsonbToStrArray(f.codes)),     true) AND
           coalesce(d.profile = ANY (JsonbToStrArray(f.profiles)),  true) AND
           coalesce(d.address = ANY (JsonbToStrArray(f.addresses)), true) AND
           coalesce(d.subject = ANY (JsonbToStrArray(f.subjects)),  true) AND
           CheckObjectAccess(d.id, B'100', uUserId);

  WHEN 'replication' THEN

    SELECT * INTO f FROM jsonb_to_record(r.filter) AS x(actions jsonb, schemas jsonb, names jsonb, sources jsonb);
    SELECT * INTO d FROM jsonb_to_record(pData) AS x(action text, schema text, name text, source text);

    RETURN IsUserRole('00000000-0000-4000-a000-000000000005', uUserId) AND -- replication group
           r.params->>'source' IS DISTINCT FROM d.source AND
           coalesce(d.action = ANY (JsonbToStrArray(f.actions)), true) AND
           coalesce(d.schema = ANY (JsonbToStrArray(f.schemas)), true) AND
           coalesce(d.name   = ANY (JsonbToStrArray(f.names)),   true) AND
           coalesce(d.source = ANY (JsonbToStrArray(f.sources)), true);

  WHEN 'log' THEN

    SELECT * INTO f FROM jsonb_to_record(r.filter) AS x(types jsonb, codes jsonb, categories jsonb);
    SELECT * INTO d FROM jsonb_to_record(pData) AS x(type text, code integer, username text, category text);

    RETURN CanObserveLog(uUserId, d.username, r.renewed) AND
           coalesce(d.type     = ANY (JsonbToStrArray(f.types)),      true) AND
           coalesce(d.code     = ANY (JsonbToIntArray(f.codes)),      true) AND
           coalesce(d.category = ANY (JsonbToStrArray(f.categories)), true);

  WHEN 'geo' THEN

    SELECT * INTO f FROM jsonb_to_record(r.filter) AS x(codes jsonb, objects jsonb);
    SELECT * INTO d FROM jsonb_to_record(pData) AS x(code text, object uuid);

    RETURN coalesce(d.code   = ANY (JsonbToStrArray(f.codes)),    true) AND
           coalesce(d.object = ANY (JsonbToUUIDArray(f.objects)), true) AND
           CheckObjectAccess(d.object, B'100', uUserId);

  ELSE

    RETURN DoFilterListener(pPublisher, pSession, pIdentity, pData);

  END CASE;
END
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION DoEventListener ----------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Provide a custom event-dispatch hook for application-defined publishers.
 * @param {text} pPublisher - Publisher code
 * @param {varchar} pSession - Session code of the listener
 * @param {text} pIdentity - Subscription identity
 * @param {jsonb} pData - Event payload; default implementation returns it as-is
 * @return {SETOF json} - One or more JSON records to deliver to the listener
 * @see EventListener
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION DoEventListener (
  pPublisher    text,
  pSession      varchar,
  pIdentity     text,
  pData         jsonb
) RETURNS       SETOF json
AS $$
BEGIN
  RETURN NEXT pData;
  RETURN;
END
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION EventListener ------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Dispatch an event to a listener, applying filter logic and building the response payload.
 * @param {text} pPublisher - Publisher code (notify, notice, message, replication, log, geo, or custom)
 * @param {varchar} pSession - Session code of the listener
 * @param {text} pIdentity - Subscription identity (defaults to 'main')
 * @param {jsonb} pData - Raw event data containing at minimum an id field
 * @return {SETOF json} - JSON records shaped by the listener's params type (notify/object/mixed/hook)
 * @note The notification of a notify event is read from api.notification: a
 *       configuration that redefines the view gives the listener its columns.
 * @see FilterListener, DoEventListener
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION EventListener (
  pPublisher    text,
  pSession      varchar,
  pIdentity     text,
  pData         jsonb
) RETURNS       SETOF json
AS $$
DECLARE
  r             record;
  e             record;

  uId           uuid;
  nId           bigint;

  vType         text;
  vRoutine      text;

  mixed         jsonb;
  hook          jsonb;
BEGIN
  pIdentity := coalesce(pIdentity, 'main');

  IF FilterListener(pPublisher, pSession, pIdentity, pData) THEN

    CASE pPublisher
    WHEN 'notify' THEN
      SELECT params INTO r FROM db.listener WHERE publisher = pPublisher AND session = pSession AND identity = pIdentity;

      vType := r.params->>'type';

      IF vType = 'object' THEN

        vRoutine := coalesce(GetClassCode((pData->>'class')::uuid), GetEntityCode((pData->>'entity')::uuid), 'object');

        FOR e IN EXECUTE format('SELECT * FROM api.get_%I($1)', vRoutine) USING (pData->>'object')::uuid
        LOOP
          RETURN NEXT row_to_json(e);
        END LOOP;

      ELSIF vType = 'mixed' THEN

        uId := pData->>'id';

        mixed := jsonb_build_object();

        FOR e IN SELECT * FROM api.notification WHERE id = uId
        LOOP
          mixed := jsonb_build_object('notify', row_to_json(e));
        END LOOP;

        vRoutine := coalesce(GetClassCode((pData->>'class')::uuid), GetEntityCode((pData->>'entity')::uuid), 'object');

        FOR e IN EXECUTE format('SELECT * FROM api.get_%I($1)', vRoutine) USING (pData->>'object')::uuid
        LOOP
          mixed := mixed || jsonb_build_object('object', row_to_json(e));
        END LOOP;

        RETURN NEXT mixed;

      ELSIF vType = 'hook' THEN

        hook := r.params->'hook';

        FOR e IN SELECT * FROM api.run(coalesce(hook->>'method', 'POST'), hook->>'path', hook->'payload')
        LOOP
          RETURN NEXT e.run;
        END LOOP;

      ELSE

        uId := pData->>'id';

        FOR e IN SELECT * FROM api.notification WHERE id = uId
        LOOP
          RETURN NEXT row_to_json(e);
        END LOOP;

      END IF;

    WHEN 'notice' THEN

      uId := pData->>'id';

      FOR e IN SELECT * FROM Notice WHERE id = uId
      LOOP
        RETURN NEXT row_to_json(e);
      END LOOP;

    WHEN 'message' THEN

      uId := pData->>'id';

      FOR e IN SELECT * FROM Message WHERE id = uId
      LOOP
        RETURN NEXT row_to_json(e);
      END LOOP;

    WHEN 'replication' THEN

      nId := pData->>'id';

      FOR e IN SELECT * FROM ReplicationLog WHERE id = nId
      LOOP
        RETURN NEXT row_to_json(e);
      END LOOP;

    WHEN 'log' THEN

      nId := pData->>'id';

      FOR e IN SELECT * FROM EventLog WHERE id = nId
      LOOP
        RETURN NEXT row_to_json(e);
      END LOOP;

    WHEN 'geo' THEN

      uId := pData->>'id';

      FOR e IN SELECT * FROM ObjectCoordinates WHERE id = uId
      LOOP
        RETURN NEXT row_to_json(e);
      END LOOP;

    ELSE

      FOR r IN SELECT * FROM DoEventListener(pPublisher, pSession, pIdentity, pData) AS data
      LOOP
        RETURN NEXT r.data;
      END LOOP;

    END CASE;
  END IF;

  RETURN;
END
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;
