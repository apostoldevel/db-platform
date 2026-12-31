-- Run as kernel on a disposable database. Reuse the same PL/pgSQL plans
-- across area and scope changes within one transaction.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL search_path = kernel, public, pg_temp;
SET LOCAL plpgsql.check_asserts = on;
SET LOCAL plan_cache_mode = force_generic_plan;

DO $$
DECLARE
  uFirst     uuid := gen_random_uuid();
  uSecond    uuid := gen_random_uuid();
  uOther     uuid := gen_random_uuid();
  uDefault   uuid := gen_random_uuid();
  uChild     uuid := gen_random_uuid();
  uArea      uuid;
  aAreas     uuid[];
  aIds       uuid[];
  bUsers     boolean;
BEGIN
  PERFORM SessionIn(GetSession(GetUser('admin')));
  PERFORM SetCurrentArea(NULL);

  INSERT INTO db.scope (id, code, name) VALUES (uOther, uOther::text, 'Other');
  INSERT INTO db.area (id, type, scope, code, name, level, sequence) VALUES
    (uFirst, GetAreaType('main'), current_scope(), uFirst::text, 'First', 0, 1),
    (uSecond, GetAreaType('main'), uOther, uSecond::text, 'Second', 0, 1),
    (uDefault, GetAreaType('default'), uOther, uDefault::text, 'Default', 0, 2);

  INSERT INTO db.area (id, parent, type, scope, code, name, level, sequence)
  VALUES (uChild, uFirst, GetAreaType('subsidiary'), current_scope(), uChild::text, 'Child', 1, 1);

  PERFORM AddMemberToArea(current_userid(), uFirst);
  PERFORM AddMemberToArea(current_userid(), uSecond);

  FOREACH uArea IN ARRAY ARRAY[uFirst, uSecond, uFirst] LOOP
    UPDATE db.session SET area = uArea WHERE code = current_session();
    ASSERT current_area() = uArea;

    SELECT array_agg(id ORDER BY id) INTO aAreas FROM DocumentAreaTree;
    SELECT array_agg(id ORDER BY id) INTO aIds FROM DocumentAreaTreeId;
    SELECT EXISTS (SELECT FROM api.user) INTO bUsers;

    ASSERT aAreas = aIds;
    ASSERT uArea = ANY(aAreas);
    ASSERT NOT (CASE WHEN uArea = uFirst THEN uSecond ELSE uFirst END = ANY(aAreas));
    ASSERT (uDefault = ANY(aAreas)) = (uArea = uSecond);
    ASSERT (uChild = ANY(aAreas)) = (uArea = uFirst);
    ASSERT bUsers = (uArea = uFirst);
  END LOOP;
END;
$$;
ROLLBACK;
