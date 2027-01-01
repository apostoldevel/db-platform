-- Run as kernel on a disposable database with a web audience.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL plpgsql.check_asserts = on;
DO $$
DECLARE
  audience_id integer;
  admin_session text;
  actor uuid;
  target uuid;
  sid text;
  token text;
  route text;
  client_host inet;
  args jsonb;
  response jsonb;
  verdict record;
  failure text;
  expected text := 'ERR-40000: Password verification failed.';
  is_admin boolean;
  is_gateway boolean;
  batch jsonb;
  attempt integer;
  road integer;
BEGIN
  SELECT id INTO STRICT audience_id FROM oauth2.audience WHERE application = GetApplication('web')
    AND code LIKE 'web-%' ORDER BY id LIMIT 1;
  admin_session := GetSession(GetUser('admin'), CreateOAuth2(audience_id, ARRAY[current_scope_code()], 'online', null, null),
                              'password test', '127.0.0.1', true, false);
  ASSERT SessionIn(admin_session) IS NOT NULL;
  PERFORM RegSetValueInteger('CURRENT_CONFIG', 'CONFIG\Security\SignIn', 'NetworkFailures', 2);
  PERFORM RegSetValueInteger('CURRENT_CONFIG', 'CONFIG\Security\SignIn', 'Failures', 10);

  FOR road IN 1..4 LOOP
    PERFORM set_config('daemon.client_host', '', true);
    ASSERT SessionIn(admin_session) IS NOT NULL;
    actor := CreateUser('password_actor_' || road, 'initial', 'actor', pPasswordChange => false);
    is_admin := road IN (2, 4);
    is_gateway := road > 2;
    IF is_admin THEN
      PERFORM AddMemberToGroup(actor, GetGroup('administrator'));
      target := CreateUser('password_target_' || road, 'initial', 'target', pPasswordChange => false);
    ELSE
      target := actor;
    END IF;
    route := (ARRAY['/api/v1/user/password', '/api/v1/admin/user/password',
                    '/api/v2/me/actions/change-password', '/api/v2/users/' || target || '/actions/change-password'])[road];
    client_host := ('192.0.2.' || road)::inet;
    sid := GetSession(actor, CreateOAuth2(audience_id, ARRAY[current_scope_code()], 'online', null, null),
                      'password test', client_host, true, false);
    ASSERT SessionIn(sid) IS NOT NULL;
    SELECT NewToken(audience_id, id)->>'access_token' INTO STRICT token
      FROM db.token_header WHERE session = sid ORDER BY id DESC LIMIT 1;

    FOR attempt IN 1..5 LOOP
      args := jsonb_build_object('oldpass', CASE attempt WHEN 2 THEN 'initial' WHEN 5 THEN 'changed' ELSE 'wrong' END,
                                 'newpass', CASE attempt WHEN 2 THEN 'changed' ELSE 'unused' END);
      IF is_admin THEN
        args := args || jsonb_build_object('id', target);
      END IF;
      failure := null;
      IF is_gateway THEN
        SELECT * INTO STRICT verdict FROM daemon.begin(token, 'password test', client_host, 'POST', route);
        ASSERT verdict.authorized, format('begin %s: %s', route, verdict.message);
        -- The handler runs under a savepoint. Only the message reaches end.
        BEGIN
          PERFORM daemon.call(CASE WHEN is_admin THEN 'change_password' ELSE 'change_my_password' END, args);
        EXCEPTION WHEN raise_exception THEN
          failure := SQLERRM;
        END;
        PERFORM daemon.end(CASE WHEN failure IS NULL THEN 204 ELSE 400 END, failure);
      ELSE
        SELECT x INTO STRICT response FROM daemon.session_fetch(sid, session_secret(sid), 'POST', route,
                                      args, 'password test', client_host) x;
        IF attempt IN (1, 3, 4) THEN
          ASSERT response->'error'->>'error' = 'ERR-400-000' AND response->'error'->>'code' = '400', response::text;
          failure := 'ERR-40000: ' || (response->'error'->>'message');
        ELSIF attempt = 2 THEN
          ASSERT response->>'success' = 'true', response::text;
        ELSE
          ASSERT response->'error'->>'code' = '401', response::text;
          failure := response->'error'->>'message';
        END IF;
      END IF;
      IF attempt IN (1, 3, 4) THEN
        ASSERT failure = expected, format('%s: %s', route, failure);
      ELSIF attempt = 2 THEN
        ASSERT failure IS NULL AND CheckPassword(target, 'changed'), format('%s: %s', route, failure);
      ELSE
        ASSERT failure IS NOT NULL AND failure <> expected AND CheckPassword(target, 'changed'), route;
      END IF;
      ASSERT (SELECT coalesce(sum(failures), 0) FROM db.signin_failure
               WHERE userid = actor AND network = SignInNetwork(client_host)) = (ARRAY[1,0,1,2,2])[attempt],
             format('%s attempt %s: network count', route, attempt);
      ASSERT (SELECT max(input_error) FROM db.profile WHERE userid = actor) = (ARRAY[1,0,1,2,2])[attempt], route;
      ASSERT NOT is_admin OR NOT EXISTS (SELECT FROM db.signin_failure WHERE userid = target), route;
    END LOOP;
    SELECT x INTO STRICT response FROM daemon.session_fetch(sid, session_secret(sid), 'GET', '/api/v1/whoami',
                                   null, 'password test', client_host) x;
    ASSERT response->>'userid' = actor::text, format('%s session: %s', route, response);
    RAISE NOTICE '% passed', route;
  END LOOP;

  PERFORM set_config('daemon.client_host', '', true);
  client_host := '198.51.100.1';
  batch := jsonb_build_array(jsonb_build_object('id', target, 'oldpass', 'wrong', 'newpass', 'unused'));
  SELECT jsonb_agg(x) INTO response FROM daemon.session_fetch(sid, session_secret(sid), 'POST', '/api/v1/run',
         jsonb_build_array(jsonb_build_object('path', '/api/v1/admin/user/password', 'payload', batch),
                           jsonb_build_object('path', '/api/v1/user/password', 'payload', (batch->0) - 'id')),
         'password test', client_host) x;
  FOR attempt IN 0..1 LOOP
    ASSERT response->attempt->'payload'->0->'error'->>'error' = 'ERR-400-001', response::text;
  END LOOP;
  ASSERT NOT EXISTS (SELECT FROM db.signin_failure WHERE userid = actor AND network = client_host);
  SELECT jsonb_agg(x) INTO response FROM daemon.session_fetch(sid, session_secret(sid), 'POST', '/api/v1/admin/user/password',
         batch || batch || jsonb_build_array(jsonb_set(batch->0, '{oldpass}', '"changed"')), 'password test', client_host) x;
  ASSERT response->0->'error'->>'code' = '400' AND response->1->'error'->>'code' = '400'
     AND response->2->'error'->>'code' = '401', response::text;
  ASSERT (SELECT failures FROM db.signin_failure WHERE userid = actor AND network = client_host) = 2;
  ASSERT CheckPassword(target, 'changed');

  -- A successful change in a third network leaves both locks in place.
  PERFORM set_config('daemon.client_host', '', true);
  client_host := '198.51.100.2';
  SELECT jsonb_agg(x) INTO response FROM daemon.session_fetch(sid, session_secret(sid), 'POST', '/api/v1/admin/user/password',
         batch || jsonb_build_array(jsonb_set(batch->0, '{oldpass}', '"changed"')), 'password test', client_host) x;
  ASSERT response->0->'error'->>'code' = '400' AND response->1->>'success' = 'true', response::text;
  ASSERT (SELECT count(*) FROM db.signin_failure WHERE userid = actor AND locked_until > now()) = 2;
  ASSERT (SELECT max(input_error) FROM db.profile WHERE userid = actor) = 4;
  ASSERT CheckPassword(target, 'unused');

  -- The next mismatch reaches the account and address limits together.
  PERFORM set_config('daemon.client_host', '', true);
  ASSERT SessionIn(admin_session) IS NOT NULL;
  PERFORM RegSetValueInteger('CURRENT_CONFIG', 'CONFIG\Security\SignIn', 'AccountFailures', 5);
  PERFORM RegSetValueInteger('CURRENT_CONFIG', 'CONFIG\Security\SignIn', 'Failures', 1);
  client_host := '198.51.100.3';
  PERFORM daemon.session_fetch(sid, session_secret(sid), 'POST', '/api/v1/admin/user/password',
                               batch->0, 'password test', client_host);
  ASSERT (SELECT lock_date FROM db.user WHERE id = actor) > now();
  ASSERT CheckIPTable(actor, 'D', client_host);
  ASSERT NOT EXISTS (SELECT FROM db.iptable WHERE userid = target);
  PERFORM set_config('daemon.client_host', '', true);
  SELECT x INTO STRICT response FROM daemon.session_fetch(sid, session_secret(sid), 'POST', '/api/v1/user/password',
                                   '{"oldpass":"initial","newpass":"other"}', 'password test', '198.51.100.4') x;
  ASSERT response->'error'->>'code' = '401' AND CheckPassword(actor, 'initial'), response::text;
END;
$$;
ROLLBACK;
