-- Run as kernel on a disposable, initialized database.
-- A refused code check answers with a machine reason beside the message:
-- /user/registration/check, /user/password/reset, /user/security/answer.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL search_path = kernel, public, pg_temp;
SET LOCAL plpgsql.check_asserts = on;

DO $$
DECLARE
  client text := oauth2_system_client_id();
  owner_id uuid;
  v uuid;                 -- registration (V) ticket
  rt uuid;                -- recovery (R) ticket
  ans jsonb;
  path text;
  payload jsonb;
  i integer;
BEGIN
  ASSERT SignIn(CreateSystemOAuth2(), client,
                (SELECT secret FROM oauth2.audience WHERE code = client)) IS NOT NULL;
  owner_id := session_userid();
  PERFORM RegSetValueInteger('CURRENT_CONFIG', 'CONFIG\CurrentProject\Ticket', 'Attempts', 5, null);

  -- Registration check: the whole ladder.
  v := NewRecoveryTicket(owner_id, '456789', 'reason test', Now(), clock_timestamp() + interval '10 minutes');
  UPDATE db.recovery_ticket SET type = 'V' WHERE ticket = v;
  FOR i IN 1..5 LOOP
    SELECT j::jsonb INTO ans FROM rest.user('/user/registration/check', jsonb_build_object('ticket', v, 'code', '000000')) j;
    ASSERT ans->>'reason' = 'wrong_code' AND (ans->'result') = 'false'::jsonb, format('wrong code #%s: %s', i, ans);
    ASSERT ans ? 'message', 'message stays';
  END LOOP;
  SELECT j::jsonb INTO ans FROM rest.user('/user/registration/check', jsonb_build_object('ticket', v, 'code', '000000')) j;
  ASSERT ans->>'reason' = 'attempts_exhausted', format('exhausted: %s', ans);
  SELECT j::jsonb INTO ans FROM rest.user('/user/registration/check', jsonb_build_object('ticket', v, 'code', '456789')) j;
  ASSERT ans->>'reason' = 'attempts_exhausted', 'a right code does not revive an exhausted ticket';

  -- Missing ticket.
  SELECT j::jsonb INTO ans FROM rest.user('/user/registration/check', jsonb_build_object('ticket', gen_random_uuid(), 'code', '1')) j;
  ASSERT ans->>'reason' = 'not_found' AND ans->'result' = 'false'::jsonb, format('missing: %s', ans);

  -- A ticket of another type is a missing one and costs no attempt (both directions).
  rt := NewRecoveryTicket(owner_id, '456789', 'reason test', Now(), clock_timestamp() + interval '10 minutes');
  SELECT j::jsonb INTO ans FROM rest.user('/user/registration/check', jsonb_build_object('ticket', rt, 'code', '000000')) j;
  ASSERT ans->>'reason' = 'not_found', format('R ticket on the V door: %s', ans);
  ASSERT (SELECT attempts = 0 FROM db.recovery_ticket WHERE ticket = rt), 'R ticket: attempt not spent';
  v := NewRecoveryTicket(owner_id, '456789', 'reason test', Now(), clock_timestamp() + interval '10 minutes');
  UPDATE db.recovery_ticket SET type = 'V' WHERE ticket = v;
  SELECT j::jsonb INTO ans FROM rest.user('/user/security/answer', jsonb_build_object('ticket', v, 'securityanswer', '000000')) j;
  ASSERT ans->>'reason' = 'not_found', format('V ticket on the R door: %s', ans);
  SELECT j::jsonb INTO ans FROM rest.user('/user/password/reset', jsonb_build_object('ticket', v, 'securityanswer', '000000', 'password', 'Aa1!aaaaaaaa')) j;
  ASSERT ans->>'reason' = 'not_found', format('V ticket on the reset door: %s', ans);
  ASSERT (SELECT attempts = 0 FROM db.recovery_ticket WHERE ticket = v), 'V ticket: attempt not spent';

  -- Expired ticket is not named separately.
  UPDATE db.recovery_ticket SET validToDate = Now() - interval '1 second' WHERE ticket = rt;
  SELECT j::jsonb INTO ans FROM rest.user('/user/security/answer', jsonb_build_object('ticket', rt, 'securityanswer', '456789')) j;
  ASSERT ans->>'reason' = 'not_found', format('expired: %s', ans);

  -- Recovery doors: wrong, exhausted, used, success.
  FOREACH path IN ARRAY ARRAY['/user/security/answer', '/user/password/reset'] LOOP
    rt := NewRecoveryTicket(CASE path WHEN '/user/password/reset' THEN GetUser('admin') ELSE owner_id END, '456789', 'reason test', Now(), clock_timestamp() + interval '10 minutes');
    payload := jsonb_build_object('ticket', rt, 'securityanswer', '000000');
    IF path = '/user/password/reset' THEN payload := payload || '{"password":"Aa1!aaaaaaaa"}'; END IF;
    SELECT j::jsonb INTO ans FROM rest.user(path, payload) j;
    ASSERT ans->>'reason' = 'wrong_code', format('%s wrong: %s', path, ans);
    UPDATE db.recovery_ticket SET attempts = 5 WHERE ticket = rt;
    SELECT j::jsonb INTO ans FROM rest.user(path, payload) j;
    ASSERT ans->>'reason' = 'attempts_exhausted', format('%s exhausted: %s', path, ans);
    UPDATE db.recovery_ticket SET attempts = 0, used = Now() WHERE ticket = rt;
    SELECT j::jsonb INTO ans FROM rest.user(path, payload) j;
    ASSERT ans->>'reason' = 'already_used', format('%s used: %s', path, ans);
    UPDATE db.recovery_ticket SET used = null WHERE ticket = rt;
    -- Verify that success clears the reason. Use a separate ticket owner for password reset.
    payload := jsonb_set(payload, '{securityanswer}', '"456789"');
    SELECT j::jsonb INTO ans FROM rest.user(path, payload) j;
    ASSERT ans->'result' = 'true'::jsonb AND ans ? 'reason' AND ans->'reason' = 'null'::jsonb, format('%s success: %s', path, ans);
  END LOOP;

  -- A ticket that is both out of time and out of attempts is named by the attempts, as the order of the checks has it.
  rt := NewRecoveryTicket(owner_id, '456789', 'reason test', Now(), clock_timestamp() + interval '10 minutes');
  UPDATE db.recovery_ticket SET attempts = 5, validToDate = Now() - interval '2 seconds' WHERE ticket = rt;
  SELECT j::jsonb INTO ans FROM rest.user('/user/security/answer', jsonb_build_object('ticket', rt, 'securityanswer', '456789')) j;
  ASSERT ans->>'reason' = 'attempts_exhausted' AND ans->'result' = 'false'::jsonb, format('expired and exhausted: %s', ans);
  ASSERT (SELECT attempts = 5 FROM db.recovery_ticket WHERE ticket = rt), 'attempts do not grow past the limit';

  -- Used registration ticket and success on the registration door.
  v := NewRecoveryTicket(owner_id, '456789', 'reason test', Now(), clock_timestamp() + interval '10 minutes');
  UPDATE db.recovery_ticket SET type = 'V', used = Now() WHERE ticket = v;
  SELECT j::jsonb INTO ans FROM rest.user('/user/registration/check', jsonb_build_object('ticket', v, 'code', '456789')) j;
  ASSERT ans->>'reason' = 'already_used', format('V used: %s', ans);
  UPDATE db.recovery_ticket SET used = null WHERE ticket = v;
  SELECT j::jsonb INTO ans FROM rest.user('/user/registration/check', jsonb_build_object('ticket', v, 'code', '000000')) j;
  ASSERT ans->>'reason' = 'wrong_code';
  SELECT j::jsonb INTO ans FROM rest.user('/user/registration/check', jsonb_build_object('ticket', v, 'code', '456789')) j;
  ASSERT ans->'result' = 'true'::jsonb AND ans->'reason' = 'null'::jsonb, format('V success: %s', ans);

  -- The routine itself: a success leaves no reason behind a refusal, a refusal leaves the right one.
  rt := NewRecoveryTicket(owner_id, '456789', 'reason test', Now(), clock_timestamp() + interval '10 minutes');
  ASSERT CheckRecoveryTicket(rt, '000000', 'R') IS NULL AND GetErrorReason() = 'wrong_code';
  ASSERT CheckRecoveryTicket(rt, '456789', 'R') = owner_id AND GetErrorReason() IS NULL, 'success clears the reason';

  -- A project override that never calls CheckRecoveryTicket does not hand out the reason of an earlier request.
  SELECT j::jsonb INTO ans FROM rest.user('/user/registration/check', jsonb_build_object('ticket', gen_random_uuid(), 'code', '1')) j;
  ASSERT ans->>'reason' = 'not_found';
  CREATE OR REPLACE FUNCTION api.check_registration_code (pTicket uuid, vCode text, OUT result bool, OUT message text)
  RETURNS record LANGUAGE plpgsql AS $f$ BEGIN result := false; message := 'stub'; END; $f$;
  SELECT j::jsonb INTO ans FROM rest.user('/user/registration/check', jsonb_build_object('ticket', gen_random_uuid(), 'code', '1')) j;
  ASSERT ans->>'message' = 'stub' AND ans ? 'reason' AND ans->'reason' = 'null'::jsonb, format('override without a call: %s', ans);
END;
$$;

ROLLBACK;
