-- Store notice creation and modification times as instants.
-- N-1: expand; old binary: notice fields are still JSON strings, now with a UTC offset.
-- For installations that historically wrote local time, set notice_legacy_timezone
-- to the historical writer zone before running this patch. The default is UTC.
\set ON_ERROR_STOP on
\if :{?notice_legacy_timezone}
\else
  \set notice_legacy_timezone UTC
\endif

BEGIN;
SET LOCAL lock_timeout = '3s';
SELECT atttypid = 'timestamp'::regtype AS convert_notice_times
  FROM pg_attribute
 WHERE attrelid = 'db.notice'::regclass AND attname = 'created' \gset
\if :convert_notice_times
  DROP FUNCTION api.notice(), api.notice(text), api.get_notice(uuid),
                api.list_notice(jsonb,jsonb,integer,integer,jsonb),
                api.set_notice(uuid,uuid,uuid,text,text,integer,jsonb);
  DROP VIEW api.notice;
  DROP VIEW kernel.notice;

  ALTER TABLE db.notice
    ALTER COLUMN created TYPE timestamptz USING created AT TIME ZONE :'notice_legacy_timezone',
    ALTER COLUMN updated TYPE timestamptz USING updated AT TIME ZONE :'notice_legacy_timezone';

  \ir ../../notice/view.sql
  \ir ../../notice/api.sql
\endif
COMMIT;
