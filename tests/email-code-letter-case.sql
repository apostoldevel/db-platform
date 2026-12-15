-- Run as kernel on a disposable, initialized database.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL search_path = kernel, public, pg_temp;
SET LOCAL plpgsql.check_asserts = on;

DO $$
DECLARE
  client text := oauth2_system_client_id();
  uUser uuid;
  uCode uuid;
  vCode text;
  r record;
BEGIN
  ASSERT SignIn(CreateSystemOAuth2(), client,
                (SELECT secret FROM oauth2.audience WHERE code = client)) IS NOT NULL;
  uUser := session_userid();

  -- A letter code in capitals is accepted, in the text road and in the uuid road.
  DELETE FROM db.verification_code WHERE userid = uUser; -- Now() is fixed inside a transaction: a new code would reuse the row
  uCode := NewVerificationCode(uUser, 'M');
  vCode := GetVerificationCode(uCode);
  ASSERT vCode = lower(vCode), 'a generated code is kept in lower case';
  ASSERT (SELECT result FROM api.confirm_verification_code('M', upper(vCode))), 'upper case, text road';
  ASSERT (SELECT used IS NOT NULL FROM db.verification_code WHERE id = uCode), 'the code is used';

  -- A used code is refused in any case.
  ASSERT NOT (SELECT result FROM api.confirm_verification_code('M', upper(vCode))), 'used code, upper case';
  ASSERT NOT (SELECT result FROM api.confirm_verification_code('M', vCode)), 'used code, lower case';

  -- Mixed case.
  DELETE FROM db.verification_code WHERE userid = uUser; -- Now() is fixed inside a transaction: a new code would reuse the row
  uCode := NewVerificationCode(uUser, 'M');
  vCode := GetVerificationCode(uCode);
  ASSERT (SELECT result FROM api.confirm_verification_code('M', substr(upper(vCode), 1, 18) || substr(vCode, 19))), 'mixed case';

  -- A wrong code is refused and nothing is used.
  DELETE FROM db.verification_code WHERE userid = uUser; -- Now() is fixed inside a transaction: a new code would reuse the row
  uCode := NewVerificationCode(uUser, 'M');
  vCode := GetVerificationCode(uCode);
  ASSERT NOT (SELECT result FROM api.confirm_verification_code('M', upper(gen_random_uuid()::text))), 'wrong code';
  ASSERT (SELECT used IS NULL FROM db.verification_code WHERE id = uCode), 'a wrong code uses nothing';
  ASSERT (SELECT result FROM api.confirm_verification_code('M', vCode)), 'the right code still works';

  -- The uuid road (the page a letter links to).
  DELETE FROM db.verification_code WHERE userid = uUser; -- Now() is fixed inside a transaction: a new code would reuse the row
  uCode := NewVerificationCode(uUser, 'M');
  vCode := GetVerificationCode(uCode);
  ASSERT (SELECT result FROM api.confirm_email_code(upper(vCode)::uuid)), 'upper case, uuid road';

  -- A phone code is digits and is compared as is.
  DELETE FROM db.verification_code WHERE userid = uUser;
  uCode := NewVerificationCode(uUser, 'P');
  vCode := GetVerificationCode(uCode);
  ASSERT NOT (SELECT result FROM api.confirm_verification_code('P', vCode || '0')), 'wrong phone code';
  ASSERT (SELECT result FROM api.confirm_verification_code('P', vCode)), 'phone code';
END;
$$;

ROLLBACK;
