-- Run against the installed HTTP module.
\set ON_ERROR_STOP on
DO $$
DECLARE
  padding text;
  field text;
  sample jsonb;
BEGIN
  FOREACH padding IN ARRAY ARRAY['', ' ', chr(9), chr(13), chr(10), E' \t\r\n'] LOOP
    FOREACH field IN ARRAY ARRAY[padding || 'Session', 'Session' || padding,
                                 padding || 'NUMBER' || padding] LOOP
      sample := jsonb_build_array(jsonb_build_object(field, '1234567890123'));
      IF http.mask_json(sample) IS DISTINCT FROM jsonb_build_array(jsonb_build_object(field, '***')) THEN
        RAISE EXCEPTION 'Expected the value of field % to be masked', to_json(field);
      END IF;
    END LOOP;
  END LOOP;

  field := 'X-Token' || chr(92) || '"suffix';
  sample := jsonb_build_object(field, 'sample');
  IF http.mask_json(sample) IS DISTINCT FROM jsonb_build_object(field, '***') THEN
    RAISE EXCEPTION 'Expected the value of a field with an escaped suffix to be masked';
  END IF;

  sample := jsonb_build_object(E'\tNumber\n', 'order-123', 'session_id', 'row-1', 'serial_number', '1234567890123');
  IF http.mask_json(sample) IS DISTINCT FROM sample THEN
    RAISE EXCEPTION 'Expected ordinary field values to be preserved';
  END IF;
END;
$$;

DO $$
DECLARE
  payload jsonb := '{"ordinary":"keep"}';
  description text;
  field text;
  document jsonb;
BEGIN
  FOR depth IN 1..34 LOOP
    payload := jsonb_build_array(payload);
  END LOOP;

  FOREACH description IN ARRAY ARRAY['item', E'\tsession', E'number\r', 'token', '"password": "label"'] LOOP
    document := jsonb_build_object('description', description, 'payload', payload);
    IF http.mask_json(document) IS DISTINCT FROM document THEN
      RAISE EXCEPTION 'Expected the whole document to be preserved for description %', to_json(description);
    END IF;
  END LOOP;

  FOREACH field IN ARRAY ARRAY['label"' || chr(9) || 'session', 'label"session',
                               'label"' || chr(13) || 'NUMBER', 'label' || chr(92) || '"number'] LOOP
    document := jsonb_build_object(field, 'item', 'payload', payload);
    IF http.mask_json(document) IS DISTINCT FROM document THEN
      RAISE EXCEPTION 'Expected the whole document to be preserved for field %', to_json(field);
    END IF;
  END LOOP;
END;
$$;
