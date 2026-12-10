-- N-1: expand; old binary: existing file rows remain editable until sealed.
BEGIN;
SET LOCAL lock_timeout = '3s';
\ir ../../file/seal.sql
COMMIT;
