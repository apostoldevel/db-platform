-- N-1: expand; old binary: existing ticket and challenge requests keep their signatures.
BEGIN;
SET LOCAL lock_timeout = '3s';

ALTER TABLE db.auth_challenge ADD COLUMN IF NOT EXISTS code_expires timestamptz;
ALTER TABLE db.recovery_ticket
  ADD COLUMN IF NOT EXISTS code_expires timestamptz,
  ADD COLUMN IF NOT EXISTS issued_expires timestamptz;

COMMENT ON COLUMN db.auth_challenge.code_expires IS 'Original code deadline, recorded on the first successful registration check.';
COMMENT ON COLUMN db.recovery_ticket.issued_expires IS 'Deadline at phone registration ticket issue. An earlier closing time releases the resend interval.';
COMMENT ON COLUMN db.recovery_ticket.code_expires IS 'Original code deadline, recorded on the first successful registration check.';
COMMENT ON COLUMN db.auth_challenge.expires IS 'When the auth_session stops being accepted.';

COMMIT;
