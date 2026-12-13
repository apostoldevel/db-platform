-- api.sql(): conditions on a code field (typecode, statetypecode, classcode,
-- entitycode). Equality and null tests are answered by the id column when the
-- view has it; every other operator compares the code text itself.
-- Run as kernel on a disposable, initialized database. Everything is rolled back.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL plpgsql.check_asserts = on;

CREATE VIEW api.code_filter_probe AS
  SELECT t.id AS type, t.code AS typecode,
         c.id AS class, c.code AS classcode,
         e.id AS entity, e.code AS entitycode,
         s.id AS statetype, s.code AS statetypecode
    FROM db.type t
   INNER JOIN db.class_tree c ON c.id = t.class
   INNER JOIN db.entity e ON e.id = c.entity
   CROSS JOIN db.state_type s;

CREATE FUNCTION pg_temp.rows_of(pSearch jsonb, pFilter jsonb DEFAULT null) RETURNS bigint AS $$
DECLARE
  n bigint;
BEGIN
  EXECUTE api.sql('api', 'code_filter_probe', pSearch, pFilter, null, null, null, '["count(*)"]') INTO n;
  RETURN n;
END;
$$ LANGUAGE plpgsql;

CREATE FUNCTION pg_temp.expected(pWhere text) RETURNS bigint AS $$
DECLARE
  n bigint;
BEGIN
  EXECUTE 'SELECT count(*) FROM api.code_filter_probe WHERE ' || pWhere INTO n;
  RETURN n;
END;
$$ LANGUAGE plpgsql;

-- A view that returns the codes without their id columns.
CREATE VIEW api.code_only_probe AS
  SELECT typecode, statetypecode, classcode, entitycode FROM api.code_filter_probe;

DO $$
DECLARE
  f       text;
  v       text;
  n       bigint;
  expect  bigint;
BEGIN
  FOREACH f IN ARRAY ARRAY['typecode', 'statetypecode', 'classcode', 'entitycode']
  LOOP
    EXECUTE format('SELECT min(%I) FROM api.code_only_probe', f) INTO v;
    EXECUTE format('SELECT count(*) FROM api.code_only_probe WHERE %I = %L', f, v) INTO expect;
    EXECUTE api.sql('api', 'code_only_probe', jsonb_build_array(jsonb_build_object('field', f, 'value', v)),
      null, null, null, null, '["count(*)"]') INTO n;
    ASSERT n = expect, f || ': equality on a view without the id column';
  END LOOP;
END;
$$;

DO $$
DECLARE
  f       text;
  v       text;
  prefix  text;
  op      record;
  n       bigint;
  total   bigint;
BEGIN
  total := pg_temp.expected('true');
  ASSERT total > 0, 'The probe view is empty';

  FOREACH f IN ARRAY ARRAY['typecode', 'statetypecode', 'classcode', 'entitycode']
  LOOP
    EXECUTE format('SELECT min(%I) FROM api.code_filter_probe', f) INTO v;
    prefix := left(v, 3) || '%';

    FOR op IN
      SELECT * FROM (VALUES ('LKE', 'LIKE', prefix), ('IKE', 'ILIKE', upper(prefix)),
                            ('SIM', 'SIMILAR TO', prefix), ('PSX', '~', '^' || left(v, 3)),
                            ('PSI', '~*', '^' || upper(left(v, 3))), ('PSN', '!~', '^' || left(v, 3)),
                            ('PIN', '!~*', '^' || upper(left(v, 3))), ('LSS', '<', v), ('LEQ', '<=', v),
                            ('GTR', '>', v), ('GEQ', '>=', v), ('EQL', '=', v), ('NEQ', '<>', v))
          AS x(compare, sign, value)
    LOOP
      n := pg_temp.rows_of(jsonb_build_array(jsonb_build_object('field', f, 'compare', op.compare, 'value', op.value)));
      ASSERT n = pg_temp.expected(format('%I %s %L', f, op.sign, op.value)),
        format('%s %s %s: wrong number of rows (%s)', f, op.compare, op.value, n);
    END LOOP;

    -- A pattern that matches nothing is an empty answer, not an error.
    n := pg_temp.rows_of(jsonb_build_array(jsonb_build_object('field', f, 'compare', 'LKE', 'value', 'no-such-code%')));
    ASSERT n = 0, format('%s: an unmatched pattern returned %s rows', f, n);

    -- Null tests.
    ASSERT pg_temp.rows_of(jsonb_build_array(jsonb_build_object('field', f, 'compare', 'ISN'))) = 0, f || ' ISN';
    ASSERT pg_temp.rows_of(jsonb_build_array(jsonb_build_object('field', f, 'compare', 'INN'))) = total, f || ' INN';

    -- A null test with an empty value still runs.
    ASSERT pg_temp.rows_of(jsonb_build_array(jsonb_build_object('field', f, 'compare', 'ISN', 'value', ''))) = 0,
      f || ' ISN with an empty value';

    -- A list of codes, in the search and in the filter.
    ASSERT pg_temp.rows_of(jsonb_build_array(jsonb_build_object('field', f, 'valarr', jsonb_build_array(v, 'no-such-code'))))
         = pg_temp.expected(format('%I = %L', f, v)), f || ' IN (search)';
    ASSERT pg_temp.rows_of(jsonb_build_array(jsonb_build_object('field', f, 'compare', 'NOT IN', 'valarr', jsonb_build_array(v))))
         = pg_temp.expected(format('%I <> %L', f, v)), f || ' NOT IN (search)';
    ASSERT pg_temp.rows_of(null, jsonb_build_object(f, jsonb_build_array(v))) = pg_temp.expected(format('%I = %L', f, v)),
      f || ' IN (filter)';

    -- Equality: from the filter too, and still through the id column.
    ASSERT pg_temp.rows_of(null, jsonb_build_object(f, v)) = pg_temp.expected(format('%I = %L', f, v)), f || ' filter';

    ASSERT position(format('%I %s', f, '=') IN
             api.sql('api', 'code_filter_probe', jsonb_build_array(jsonb_build_object('field', f, 'value', v)))) = 0
           AND position(left(f, -4) || ' = ''' IN
             api.sql('api', 'code_filter_probe', jsonb_build_array(jsonb_build_object('field', f, 'value', v)))) > 0,
      f || ': equality no longer uses the id column';
  END LOOP;
END;
$$;

ROLLBACK;
