-- Renewed log subscriptions and on-demand log notifications.
BEGIN;
SET LOCAL lock_timeout = '10s';

ALTER TABLE db.listener ADD COLUMN IF NOT EXISTS renewed timestamptz;
COMMENT ON COLUMN db.listener.renewed IS 'Wall-clock time of the last subscription or renewal.';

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

    RETURN coalesce(n.entitycode = ANY (JsonbToStrArray(f.entities)), true) AND
           coalesce(n.classcode  = ANY (JsonbToStrArray(f.classes)),  true) AND
           coalesce(n.actioncode = ANY (JsonbToStrArray(f.actions)),  true) AND
           coalesce(n.methodcode = ANY (JsonbToStrArray(f.methods)),  true) AND
           coalesce(d.object     = ANY (JsonbToUUIDArray(f.objects)), true) AND
           CheckObjectAccess(d.object, B'100', uUserId);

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

CREATE OR REPLACE FUNCTION db.ft_log_after_insert()
RETURNS trigger AS $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM db.listener l JOIN db.session s ON s.code = l.session
     WHERE l.publisher = 'log' AND CanObserveLog(s.userid, NEW.username, l.renewed)
  ) THEN
    PERFORM notify.send('log', json_build_object('id', NEW.id, 'type', NEW.type, 'code', NEW.code, 'username', NEW.username, 'scope', NEW.scope, 'event', NEW.event, 'category', NEW.category)::text);
  END IF;
  RETURN NEW;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_trigger WHERE tgrelid = 'db.log'::regclass AND tgname = 't_log_after_insert') THEN
    CREATE TRIGGER t_log_after_insert
      AFTER INSERT ON db.log
      FOR EACH ROW
      EXECUTE PROCEDURE db.ft_log_after_insert();
  END IF;
END;
$$;

CREATE OR REPLACE VIEW apiLog (Id, DateTime, su, Session, UserName,
  Path, JSON, Nonce, NonceTime, Signature, RunTime, EventId, Error)
AS
  SELECT id, datetime, su, left(encode(sha256(convert_to(session, 'utf8')), 'hex'), 40)::char(40), username,
         path, json, nonce, to_timestamp(nonce / 1000000), signature,
         round(extract(epoch from runtime)::numeric, 3), eventid, null
    FROM db.api_log;

GRANT SELECT ON apiLog TO administrator;

COMMIT;
