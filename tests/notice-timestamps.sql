-- Run as kernel on a disposable initialized database with a web audience.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL plpgsql.check_asserts = on;
DO $$
DECLARE
  audience_id integer;
  session_code text;
  token text;
  notice_id uuid;
  payload jsonb;
  v1 jsonb;
  v2 jsonb;
  field text;
  verdict record;
BEGIN
  SELECT id INTO STRICT audience_id FROM oauth2.audience WHERE application = GetApplication('web')
    AND code LIKE 'web-%' ORDER BY id LIMIT 1;
  session_code := GetSession(GetUser('admin'), CreateOAuth2(audience_id, ARRAY[current_scope_code()], 'online', null, null),
                             'notice-test', '127.0.0.1', true, false);
  ASSERT SessionIn(session_code) IS NOT NULL;
  SELECT NewToken(audience_id, id)->>'access_token' INTO STRICT token
    FROM db.token_header WHERE session = session_code ORDER BY id DESC LIMIT 1;

  SET LOCAL TIME ZONE 'Asia/Kathmandu';
  notice_id := api.add_notice(current_userid(), null, 'Time test');
  UPDATE db.notice SET updated = created - interval '1 day' WHERE id = notice_id;
  SET LOCAL TIME ZONE 'America/New_York';
  PERFORM api.update_notice(notice_id, pText => 'Edited');
  payload := jsonb_build_object('filter', jsonb_build_object('id', notice_id));

  SET LOCAL TIME ZONE 'Australia/Adelaide';
  SELECT x INTO STRICT v1 FROM rest.notice('/notice/list', payload) x;
  SELECT * INTO STRICT verdict FROM daemon.begin(token, 'notice-test', '127.0.0.1', 'GET', '/api/v2/notices');
  ASSERT verdict.authorized;
  SELECT x INTO STRICT v2 FROM daemon.call('list_notice', payload) x;
  ASSERT v1 = v2 AND (v1->>'id')::uuid = notice_id;
  FOREACH field IN ARRAY ARRAY['created', 'updated'] LOOP
    ASSERT v1->>field ~ '(Z|[+-][0-9]{2}:[0-9]{2})$', field || ' needs an offset';
    ASSERT (v1->>field)::timestamptz = now(), field || ' changed instant';
  END LOOP;
END;
$$;
ROLLBACK;
