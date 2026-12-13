CREATE TABLE IF NOT EXISTS db.file_prepared (
    file uuid PRIMARY KEY REFERENCES db.file ON DELETE CASCADE,
    relative_path text NOT NULL,
    sha256 text NOT NULL CHECK (sha256 ~ '^[0-9a-f]{64}$')
);

CREATE TABLE IF NOT EXISTS db.file_s3_attachment (
    request uuid PRIMARY KEY REFERENCES http.request ON DELETE CASCADE,
    file uuid NOT NULL REFERENCES db.file ON DELETE CASCADE,
    relative_path text,
    region text NOT NULL,
    resource text NOT NULL,
    headers jsonb NOT NULL,
    sha256 text NOT NULL
);
CREATE INDEX IF NOT EXISTS file_s3_attachment_file_idx ON db.file_s3_attachment(file);

CREATE OR REPLACE FUNCTION db.ft_file_clear_prepared() RETURNS trigger
AS $$
BEGIN
  DELETE FROM db.file_prepared WHERE file = OLD.id;
  RETURN NULL;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp;

CREATE OR REPLACE TRIGGER t_file_clear_prepared
  AFTER UPDATE ON db.file FOR EACH ROW
  WHEN ((OLD.type, OLD.path, OLD.name, OLD.data, OLD.owner)
        IS DISTINCT FROM (NEW.type, NEW.path, NEW.name, NEW.data, NEW.owner))
  EXECUTE FUNCTION db.ft_file_clear_prepared();

-- Keep the last acknowledged upload of each object after queue maintenance.
CREATE TABLE IF NOT EXISTS db.file_s3_object (
    resource_hash bytea PRIMARY KEY,
    resource text NOT NULL,
    file uuid NOT NULL REFERENCES db.file ON DELETE CASCADE,
    region text NOT NULL
);
CREATE INDEX IF NOT EXISTS file_s3_object_file_idx ON db.file_s3_object(file);

CREATE OR REPLACE FUNCTION db.ft_file_s3_response() RETURNS trigger
AS $$
BEGIN
  INSERT INTO db.file_s3_object(resource_hash, resource, file, region)
    SELECT sha256(convert_to(a.resource, 'UTF8')), a.resource, a.file, a.region
      FROM db.file_s3_attachment a JOIN db.file f ON f.id = a.file
     WHERE a.request = NEW.request FOR KEY SHARE OF f
    ON CONFLICT (resource_hash) DO UPDATE
       SET resource = excluded.resource, file = excluded.file, region = excluded.region;
  RETURN NULL;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp;

CREATE OR REPLACE TRIGGER t_file_s3_response
  AFTER INSERT ON http.response FOR EACH ROW
  WHEN (NEW.status BETWEEN 200 AND 299 AND session_user IN ('apibot', 'kernel'))
  EXECUTE FUNCTION db.ft_file_s3_response();
