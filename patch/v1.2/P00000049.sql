--------------------------------------------------------------------------------
-- P00000049 -------------------------------------------------------------------
--------------------------------------------------------------------------------
-- N-1: expand; old binary: existing challenge requests and tokens still work.
--
-- Normalize phone numbers on update and add storage for SMS registration.
-- Kernel phase, no session, repeatable.
--------------------------------------------------------------------------------

BEGIN;

SET LOCAL lock_timeout = '3s';
SET LOCAL search_path = kernel, public, pg_temp;

ALTER TABLE oauth2.audience ADD COLUMN IF NOT EXISTS challenge_registration boolean NOT NULL DEFAULT false;

COMMENT ON COLUMN oauth2.audience.challenge_registration IS 'Allows registration by SMS when authorization challenges and the registration hooks are enabled. Off by default.';

ALTER TABLE db.auth_challenge
  ADD COLUMN IF NOT EXISTS verified timestamptz,
  ADD COLUMN IF NOT EXISTS registration_phone bytea,
  ADD COLUMN IF NOT EXISTS registration_scope uuid;

COMMENT ON TABLE db.auth_challenge IS 'One row per SMS authorization challenge. Rows count requests per phone number and address, and codes queued for registration.';
COMMENT ON COLUMN db.auth_challenge.userid IS 'Existing user the code was sent to; NULL for registration or when no code was sent.';
COMMENT ON COLUMN db.auth_challenge.spent IS 'When the challenge was consumed.';
COMMENT ON COLUMN db.auth_challenge.verified IS 'When the one-time code for registration was verified.';
COMMENT ON COLUMN db.auth_challenge.registration_phone IS 'Normalized registration phone encrypted with the auth_session. Cleared when the challenge is consumed.';
COMMENT ON COLUMN db.auth_challenge.registration_scope IS 'Resolved scope for the registration profile.';

CREATE OR REPLACE FUNCTION db.ft_user_before_update()
RETURNS trigger AS $$
DECLARE
  vPhone        text;
BEGIN
  IF NEW.phone IS NOT NULL AND OLD.phone IS DISTINCT FROM NEW.phone THEN
    vPhone := TrimPhone(NEW.phone);
    IF vPhone IS NULL AND nullif(btrim(NEW.phone), '') IS NOT NULL THEN
      PERFORM InvalidPhoneNumber(NEW.phone);
    END IF;
    NEW.phone := vPhone;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------

DROP TRIGGER IF EXISTS t_user_before_update ON db.user;

CREATE TRIGGER t_user_before_update
  BEFORE UPDATE ON db.user
  FOR EACH ROW
  EXECUTE FUNCTION db.ft_user_before_update();

CREATE OR REPLACE FUNCTION db.ft_user_after_update()
RETURNS trigger AS $$
BEGIN
  IF OLD.email IS DISTINCT FROM NEW.email THEN
    UPDATE db.profile SET email_verified = false WHERE userid = NEW.id;
  END IF;

  IF OLD.phone IS DISTINCT FROM NEW.phone THEN
    UPDATE db.profile SET phone_verified = false WHERE userid = NEW.id;
  END IF;

  RETURN NEW;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

COMMIT;
