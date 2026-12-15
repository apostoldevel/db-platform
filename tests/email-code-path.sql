-- Run as kernel on a disposable, initialized database.
-- The whole road of an email code: the confirmation event builds the letter, the code of the letter
-- is typed back in capitals, the address becomes verified. The text builders of the letter belong to a
-- configuration: stand-ins here hand over the code they were given.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL search_path = kernel, public, pg_temp;
SET LOCAL plpgsql.check_asserts = on;

DO $$
DECLARE
  client text := oauth2_system_client_id();
  uClient uuid;
  uUser uuid;
  vLetterCode text;
  vWrong text;
  nCodes integer;
BEGIN
  ASSERT SignIn(CreateSystemOAuth2(), client,
                (SELECT secret FROM oauth2.audience WHERE code = client)) IS NOT NULL;
  PERFORM SubstituteUser(GetUser('admin'), (SELECT secret FROM oauth2.audience WHERE code = client));
  SELECT id, userid INTO STRICT uClient, uUser FROM db.client WHERE userid = GetUser('admin');
  UPDATE db.user SET email = 'letter-path@example.test' WHERE id = uUser;
  UPDATE db.profile SET email_verified = false WHERE userid = uUser AND scope = current_scope();
  DELETE FROM db.verification_code WHERE userid = uUser;

  CREATE FUNCTION public.GetConfirmEmailText(text, text, text, text, text, text) RETURNS text LANGUAGE plpgsql AS
  $f$ BEGIN PERFORM set_config('letter.code', $3, true); RETURN 'code ' || $3; END $f$;
  CREATE FUNCTION public.GetConfirmEmailHTML(text, text, text, text, text, text) RETURNS text LANGUAGE sql AS
  $f$ SELECT '<p>' || $3 || '</p>' $f$;

  -- The letter.
  PERFORM EventMessageConfirmEmail(uClient, '{}'::jsonb);
  vLetterCode := current_setting('letter.code', true);
  ASSERT vLetterCode IS NOT NULL AND vLetterCode <> '', 'the letter was built with a code (the test must be able to fail)';
  ASSERT (SELECT count(*) FROM db.verification_code WHERE userid = uUser AND code = vLetterCode AND used IS NULL) = 1,
         'the code of the letter is the one stored';
  ASSERT NOT (SELECT email_verified FROM db.profile WHERE userid = uUser AND scope = current_scope()), 'not verified yet';

  -- A wrong code changes nothing and does not spend the right one.
  vWrong := upper(gen_random_uuid()::text);
  ASSERT NOT (SELECT result FROM api.confirm_verification_code('M', vWrong)), 'wrong code';
  ASSERT NOT (SELECT email_verified FROM db.profile WHERE userid = uUser AND scope = current_scope()), 'still not verified';

  -- The code as the person types it: in capitals.
  ASSERT (SELECT result FROM api.confirm_verification_code('M', upper(vLetterCode))), 'the code of the letter in capitals';
  ASSERT (SELECT email_verified FROM db.profile WHERE userid = uUser AND scope = current_scope()), 'the address is verified';
  ASSERT (SELECT used IS NOT NULL FROM db.verification_code WHERE userid = uUser AND code = vLetterCode), 'the code is used';
END;
$$;

ROLLBACK;
