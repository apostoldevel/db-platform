ALTER TABLE db.file ADD COLUMN IF NOT EXISTS sealed boolean NOT NULL DEFAULT false;
COMMENT ON COLUMN db.file.sealed IS 'Only the URL may change after the file is sealed.';

-- A single row records the first seal. Locking it on TRUNCATE also checks
-- for a seal committed after a repeatable-read transaction took its snapshot.
CREATE TABLE IF NOT EXISTS db.file_seal_state (
    singleton boolean PRIMARY KEY CHECK (singleton),
    sealed boolean NOT NULL
);
INSERT INTO db.file_seal_state VALUES (true, false) ON CONFLICT DO NOTHING;

CREATE OR REPLACE FUNCTION db.ft_file_mark_sealed() RETURNS trigger
AS $$
BEGIN
  UPDATE db.file_seal_state SET sealed = true WHERE NOT sealed;
  RETURN NULL;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, pg_temp;

DO $$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_trigger WHERE tgrelid = 'db.file'::regclass AND tgname = 't_file_mark_sealed') THEN
    CREATE TRIGGER t_file_mark_sealed
      AFTER INSERT OR UPDATE OF sealed ON db.file
      FOR EACH ROW WHEN (NEW.sealed)
      EXECUTE FUNCTION db.ft_file_mark_sealed();
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION db.ft_file_guard_seal() RETURNS trigger
AS $$
DECLARE
  bSealed boolean;
BEGIN
  IF TG_OP = 'TRUNCATE' THEN
    SELECT sealed INTO STRICT bSealed FROM db.file_seal_state FOR SHARE;
    IF NOT bSealed AND NOT EXISTS (SELECT FROM db.file WHERE sealed) THEN
      RETURN NULL;
    END IF;
  ELSIF TG_OP = 'UPDATE' THEN
    OLD.url := NEW.url;
    IF OLD IS NOT DISTINCT FROM NEW THEN
      RETURN NEW;
    END IF;
  END IF;

  RAISE EXCEPTION '%', GetExceptionStr(400, 94);
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, pg_temp;

DO $$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_trigger WHERE tgrelid = 'db.file'::regclass AND tgname = 't_file_guard_seal') THEN
    CREATE TRIGGER t_file_guard_seal
      BEFORE UPDATE OR DELETE ON db.file
      FOR EACH ROW WHEN (OLD.sealed)
      EXECUTE FUNCTION db.ft_file_guard_seal();
  END IF;
END;
$$;

DO $$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_trigger WHERE tgrelid = 'db.file'::regclass AND tgname = 't_file_guard_truncate') THEN
    CREATE TRIGGER t_file_guard_truncate
      BEFORE TRUNCATE ON db.file
      FOR EACH STATEMENT EXECUTE FUNCTION db.ft_file_guard_seal();
  END IF;
END;
$$;
