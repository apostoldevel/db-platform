-- N-1: expand; existing readers and writers retain their typed columns.
BEGIN;
SET LOCAL lock_timeout = '10s';
\ir ../../registry/value-display.sql
COMMIT;
