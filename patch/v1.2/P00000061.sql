-- N-1: expand; old binary: inline uploads retain the HTTP queue interface.
-- Store prepared file digests and the attachment descriptor of each upload.
-- Existing files acquire a preparation record when PGFile confirms the write.
BEGIN;
SET LOCAL lock_timeout = '10s';
\ir ../../file/s3-storage.sql
COMMIT;
