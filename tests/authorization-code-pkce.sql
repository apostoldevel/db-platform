-- Run as kernel on a disposable initialized database with an internal browser client.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL plpgsql.check_asserts = on;

DO $$
DECLARE
  audience_id integer;
  client text;
  scope_code text := current_scope_code();
  session_code text;
  challenge text;
  answer jsonb;
BEGIN
  SELECT a.id, a.code INTO STRICT audience_id, client
    FROM oauth2.audience a JOIN oauth2.application p ON p.id = a.application
   WHERE p.type IN ('W', 'N') AND a.id = GetInternalAudience(a.code)
   ORDER BY a.id LIMIT 1;
  session_code := GetSession(GetUser('admin'), CreateOAuth2(audience_id, ARRAY[scope_code], 'online', null, null),
                             'pkce test', '127.0.0.1', true, false);
  ASSERT session_code IS NOT NULL;

  UPDATE oauth2.audience SET public_client = true WHERE id = audience_id;
  FOREACH challenge IN ARRAY ARRAY[NULL, '']::text[] LOOP
    answer := daemon.authorization_code(session_code, client, 'https://example.test/callback', scope_code,
                                        pCodeChallenge => challenge);
    ASSERT answer @> '{"error":{"code":400,"error":"invalid_request","reason":"pkce_required"}}'
           AND NOT (answer ? 'code'), 'Expected the missing challenge reason';
  END LOOP;

  answer := daemon.authorization_code(session_code, client, 'https://example.test/callback', scope_code,
                                      pCodeChallenge => 'short');
  ASSERT answer @> '{"error":{"code":400,"error":"invalid_request"}}'
         AND NOT ((answer->'error') ? 'reason'), 'Malformed challenges keep the generic error';
END;
$$;
ROLLBACK;
