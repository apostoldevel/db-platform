-- N-1: expand. Existing sessions and account locks retain their state.
BEGIN;
SET LOCAL lock_timeout = '3s';
\ir ../../admin/sign-in.sql
COMMIT;
