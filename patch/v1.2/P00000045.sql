--------------------------------------------------------------------------------
-- P00000045 -------------------------------------------------------------------
--------------------------------------------------------------------------------
-- N-1: data; old binary: none affected.
--
-- Empties db.oma, the per-user cache of object method rights.
--
-- Since 1.2.44 every change of group membership drops the cached rights of the
-- members it touches (ClearMethodAccessCache). Rows cached before that may
-- still reflect groups a user has since joined or left. The cache is filled
-- again on demand by CheckObjectMethodAccess from the current groups, so the
-- whole table is dropped once. The first method checks after the patch compute
-- their rows anew.
--
-- Kernel phase, no \connect, no session, repeatable.
--------------------------------------------------------------------------------

DO $$
BEGIN
  IF to_regclass('db.oma') IS NOT NULL THEN
    DELETE FROM db.oma;
  END IF;
END
$$;
