ALTER TABLE registry.value ADD COLUMN IF NOT EXISTS sensitive boolean NOT NULL DEFAULT false;

CREATE OR REPLACE FUNCTION registry.sensitive_name(pName text) RETURNS boolean
AS $$
  SELECT lower(pName) ~ '(secret|token|password|passphrase)$'
      OR lower(pName) IN ('key', 'secretkey', 'privatekey', 'apikey', 'servicekey', 'signingkey')
$$ LANGUAGE SQL IMMUTABLE STRICT;

CREATE OR REPLACE FUNCTION registry.classify_value() RETURNS trigger
AS $$
BEGIN
  NEW.sensitive := NEW.sensitive OR registry.sensitive_name(NEW.vname);
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

DO $$
BEGIN
  IF NOT EXISTS (SELECT FROM pg_trigger WHERE tgrelid = 'registry.value'::regclass AND tgname = 'classify_value') THEN
    CREATE TRIGGER classify_value
      BEFORE INSERT OR UPDATE OF vname, sensitive ON registry.value
      FOR EACH ROW EXECUTE FUNCTION registry.classify_value();
  END IF;
END;
$$;

UPDATE registry.value SET sensitive = true
 WHERE NOT sensitive AND registry.sensitive_name(vname);
