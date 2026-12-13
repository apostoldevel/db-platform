-- Run as kernel on an initialized database.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL search_path = kernel, public, pg_temp;
SET LOCAL plpgsql.check_asserts = on;

DO $$
DECLARE
  client text := oauth2_system_client_id();
  path text := 'DisplayTest' || gen_random_uuid();
  id_value uuid;
  item record;
  payload jsonb;
  expected text;
BEGIN
  ASSERT SignIn(CreateSystemOAuth2(), client,
                (SELECT secret FROM oauth2.audience WHERE code = client)) IS NOT NULL;
  FOR item IN SELECT * FROM (VALUES ('SecretKey', true), ('Key', true), ('ClientSecret', true),
                                    ('AccessToken', true), ('Endpoint', false)) AS t(name, masked)
  LOOP
    id_value := api.registry_write(NULL, 'CURRENT_USER', path, item.name, 3, 'sample'::text);
    expected := CASE WHEN item.masked THEN '********' ELSE 'sample' END;
    ASSERT (api.registry_read('CURRENT_USER', path, item.name)).vstring = expected;
    ASSERT (SELECT (value).vstring FROM api.registry(id_value, NULL, NULL)) = expected;
    ASSERT (SELECT vstring FROM api.registry_ex(id_value, NULL, NULL)) = expected;
    ASSERT (SELECT (value).vstring FROM api.registry_value(id_value, NULL)) = expected;
    ASSERT (SELECT vstring FROM api.registry_value_ex(id_value, NULL)) = expected;
    ASSERT (SELECT (value).vstring FROM api.registry_enum_value('CURRENT_USER', path) WHERE id = id_value) = expected;
    ASSERT (SELECT vstring FROM api.registry_enum_value_ex('CURRENT_USER', path) WHERE id = id_value) = expected;
    payload := jsonb_build_object('key', 'CURRENT_USER', 'subkey', path, 'name', item.name);
    ASSERT (SELECT row::jsonb->>'value' FROM rest.registry('/registry/read/string', payload) row) = expected;
    IF item.masked THEN
      ASSERT api.registry_write(NULL, 'CURRENT_USER', path, item.name, 3, expected) = id_value;
      ASSERT api.registry_write(id_value, NULL, NULL, item.name, 3, expected) = id_value;
    END IF;
    ASSERT RegGetValueString('CURRENT_USER', path, item.name) = 'sample';
  END LOOP;
  ASSERT api.registry_write(id_value, NULL, NULL, 'Endpoint', 3, '********'::text) = id_value;
  ASSERT RegGetValueString('CURRENT_USER', path, 'Endpoint') = '********';
  ASSERT api.registry_write(NULL, 'CURRENT_USER', path, 'SecretKey', 3, 'replacement'::text) IS NOT NULL;
  ASSERT RegGetValueString('CURRENT_USER', path, 'SecretKey') = 'replacement';
  id_value := api.registry_write(NULL, 'CURRENT_USER', path, 'ClientSecret', 3, 'original'::text);
  BEGIN
    PERFORM api.registry_write(id_value, NULL, NULL, 'Endpoint', 3, '********'::text);
    RAISE EXCEPTION 'Expected a duplicate name to be rejected';
  EXCEPTION WHEN unique_violation THEN NULL;
  END;
  ASSERT api.registry_write(id_value, NULL, NULL, 'Renamed', 3, '********'::text) = id_value;
  ASSERT (api.registry_read('CURRENT_USER', path, 'Renamed')).vstring = '********';
  ASSERT RegGetValueString('CURRENT_USER', path, 'Renamed') = 'original';
  ASSERT api.registry_write(id_value, NULL, NULL, 'Renamed', 0, 7) = id_value;
  ASSERT (api.registry_read('CURRENT_USER', path, 'Renamed')).vinteger = 7;
  ASSERT (api.registry_read('CURRENT_USER', path, 'Renamed')).vstring = '********';
  ASSERT RegGetValueString('CURRENT_USER', path, 'Renamed') = 'original';
END;
$$;
ROLLBACK;
