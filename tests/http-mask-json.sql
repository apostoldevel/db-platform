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

  sample := jsonb_build_object(E'\tNumber\n', 'order-123', 'session_id', 'row-1', 'serial_number', '1234567890123');
  IF http.mask_json(sample) IS DISTINCT FROM sample THEN
    RAISE EXCEPTION 'Expected ordinary field values to be preserved';
  END IF;
END;
$$;
