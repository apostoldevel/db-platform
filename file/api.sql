--------------------------------------------------------------------------------
-- FILE ------------------------------------------------------------------------
--------------------------------------------------------------------------------

--------------------------------------------------------------------------------
-- api.file --------------------------------------------------------------------
--------------------------------------------------------------------------------

-- Point reads through the view see only what the session may read — the
-- verdict of CheckFileAccess per row, which is right for a lookup by id and
-- wrong for a scan (~85 µs a row). Lists and counts therefore do not go
-- through this view: api.list_file / api.count_file take the set-based pair
-- FileObject / FileAccess through api.sql('kernel', …), as every Object<X>
-- does (1.2.24).

CREATE OR REPLACE VIEW api.file
AS
  SELECT t.* FROM FileTree t WHERE CheckFileAccess(t.id, B'100');

GRANT SELECT ON api.file TO administrator;

--------------------------------------------------------------------------------
-- api.file_data ---------------------------------------------------------------
--------------------------------------------------------------------------------

CREATE OR REPLACE VIEW api.file_data
AS
  SELECT t.* FROM FileData t WHERE CheckFileAccess(t.id, B'100');

GRANT SELECT ON api.file_data TO administrator;

--------------------------------------------------------------------------------
-- api.set_file ----------------------------------------------------------------
--------------------------------------------------------------------------------

/**
 * @brief Create or update a file, auto-creating intermediate directories from pPath.
 *
 * The owner of a file is the session's user, or what the file already has.
 * Naming anyone else writes under another's name, hands a file over, or — with
 * a group write bit — takes one over; since 1.2.36 only the kernel, an
 * administrator may, and since 1.2.39 the bot apibot (IsAdminOrBot), the
 * bypasses of CheckFilePublish,
 * everyone else gets AccessDenied. NULL keeps the default: the session's user
 * on a new file, the current owner on an existing one.
 *
 * @param {uuid} pId - File identifier (NULL to create; looked up by path+name if omitted)
 * @param {char} pType - Entry type: "-" file, "d" directory, "l" link, "s" storage
 * @param {int} pMask - Permission bitmask as integer (cast to bit(9) internally)
 * @param {uuid} pOwner - Owner user identifier (NULL, the session's user or the file's current owner unless the session is privileged)
 * @param {uuid} pRoot - Root node identifier
 * @param {uuid} pParent - Parent directory identifier
 * @param {uuid} pLink - Link target identifier
 * @param {text} pName - File or directory name
 * @param {text} pPath - Directory path; missing segments are created automatically
 * @param {integer} pSize - Content size in bytes
 * @param {timestamptz} pDate - Modification timestamp
 * @param {text} pData - Base64-encoded binary content
 * @param {text} pMime - MIME type
 * @param {text} pText - Free-text description
 * @param {text} pHash - Content hash
 * @param {text} pDone - Success callback function name
 * @param {text} pFail - Failure callback function name
 * @return {SETOF api.file} - The created or updated file record
 * @throws ReadOnlyError - When the session's account is read-only and is not apibot (a read-only administrator is refused too, CanPassReadOnly)
 * @throws AccessDenied - When the file exists and the session holds no write bit on it (CheckFileAccess) or may not write its object folder (CheckObjectFolder), when a new, moved or renamed file goes to a place the session may not write (CheckFileMove), when pOwner names a user other than the session's own (new file) or the current owner (existing file) and the session is not privileged, or the entry lands under /public and the session may not publish (CheckFilePublish)
 * @see SetFile, NewFilePath, CheckFileAccess, CheckObjectFolder, CheckFileMove
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION api.set_file (
  pId       uuid,
  pType     char,
  pMask     int,
  pOwner    uuid,
  pRoot     uuid,
  pParent   uuid,
  pLink     uuid,
  pName     text,
  pPath     text DEFAULT null,
  pSize     integer DEFAULT null,
  pDate     timestamptz DEFAULT null,
  pData     text DEFAULT null,
  pMime     text DEFAULT null,
  pText     text DEFAULT null,
  pHash     text DEFAULT null,
  pDone     text DEFAULT null,
  pFail     text DEFAULT null
) RETURNS   SETOF api.file
AS $$
DECLARE
  vTarget   text;
  uOwner    uuid;
BEGIN
  -- A read-only account stores no file. The bot apibot (itself read-only) is
  -- the database's own writer and keeps the right; an administrator passes
  -- only when it is not read-only itself (CanPassReadOnly).
  IF session_user <> 'kernel'
     AND coalesce((SELECT readonly FROM db.user WHERE id = current_userid() AND type = 'U'), false)
     AND NOT CanPassReadOnly()
     AND NOT EXISTS (SELECT FROM db.user WHERE id = current_userid() AND type = 'U' AND lower(username) = 'apibot') THEN
    PERFORM ReadOnlyError();
  END IF;

  -- A path without a segment names no directory.
  IF path_to_array(pPath) IS NULL THEN
    pPath := null;
  END IF;

  IF pId IS NULL THEN
    SELECT id INTO pId FROM db.file WHERE path = NormalizeFilePath(pPath) AND name = pName;
  END IF;

  -- An existing file requires its write bit and permission to write its object folder.
  IF EXISTS (SELECT FROM db.file WHERE id = pId
              AND (NOT CheckFileAccess(pId, B'010')
                   OR CheckObjectFolder(concat(CollectFilePath(parent), '/', name)) IS FALSE)) THEN
    PERFORM AccessDenied();
  END IF;

  -- The owner is the caller's own, or what the file already has: naming
  -- anyone else is the privileged sessions' right alone. A file made over to
  -- the administrator by an ordinary user is that user's authorship forged,
  -- and one the user cannot read back.
  IF pOwner IS NOT NULL AND session_user <> 'kernel' AND NOT IsAdminOrBot() THEN
    SELECT owner INTO uOwner FROM db.file WHERE id = pId;
    IF pOwner IS DISTINCT FROM coalesce(uOwner, current_userid()) THEN
      PERFORM AccessDenied();
    END IF;
  END IF;

  -- A new file, or one that changes its directory or its name, is a write into
  -- the directory it goes to. A file written where it lies asks nothing more,
  -- and without a path it stays where its parent is, whatever path it was made with.
  IF pPath IS NOT NULL THEN
    vTarget := pPath;
  ELSIF pId IS NOT NULL THEN
    pRoot := null;
    pParent := null;
  ELSE
    vTarget := CollectFilePath(coalesce(pParent, pRoot));
  END IF;

  IF NOT CheckFileMove(pId, vTarget, pName) THEN
    PERFORM AccessDenied();
  END IF;

  -- The root follows from the parent (NewFile, EditFile).
  IF pPath IS NOT NULL THEN
    pRoot := null;
    pParent := NewFilePath(pPath);
  END IF;

  pId := SetFile(pId, pType, pMask::bit(9), pOwner, pRoot, pParent, pLink, pName, pSize, pDate, decode(pData, 'base64'), pMime, pText, pHash, pDone, pFail);

  -- Through the gated view: a write the session may not read back (w without
  -- r) succeeds and answers an empty set.
  RETURN QUERY SELECT * FROM api.file WHERE id = pId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- api.get_file ----------------------------------------------------------------
--------------------------------------------------------------------------------

/**
 * @brief Fetch a single file record with its binary data by identifier.
 *
 * Read access is checked as for an object (CheckFileAccess: owner, area
 * branch, mask). A file the current session may not read is returned as an
 * empty set, indistinguishable from a file that does not exist — the same
 * answer Object<X> views give, and the one FileServer already maps to 404.
 *
 * @param {uuid} pId - File identifier
 * @return {SETOF api.file_data} - File metadata and content; empty when not found or not readable
 * @see CheckFileAccess
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION api.get_file (
  pId       uuid
) RETURNS   SETOF api.file_data
AS $$
  SELECT * FROM api.file_data WHERE id = pId AND CheckFileAccess(pId, B'100');
$$ LANGUAGE sql STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- api.decode_file_access ------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Decode the effective access of a user to a file (read, write, execute).
 *
 * The contract for a module that serves a file it already holds — FileServer
 * with a copy in its disk cache: after api.authorize(session) it asks
 * `SELECT r FROM api.decode_file_access(api.get_file_id(name, path))` and
 * serves only on true. Same verdict api.get_file gives, without the bytes.
 *
 * @param {uuid} pId - File identifier
 * @param {uuid} pUserId - User identifier (defaults to current)
 * @return {record} - (r: read, w: write, x: execute) booleans; all false when the file does not exist
 * @see DecodeFileAccess, api.decode_object_access
 * @since 1.2.22
 */
CREATE OR REPLACE FUNCTION api.decode_file_access (
  pId       uuid,
  pUserId   uuid DEFAULT null,
  OUT r     boolean,
  OUT w     boolean,
  OUT x     boolean
) RETURNS   record
AS $$
  SELECT * FROM DecodeFileAccess(pId, coalesce(pUserId, current_userid()));
$$ LANGUAGE SQL STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- api.get_file_id -------------------------------------------------------------
--------------------------------------------------------------------------------

/**
 * @brief Resolve a file identifier by name and optional path.
 * @param {text} pName - File name (defaults to "index.html" when NULL)
 * @param {text} pPath - Directory path (normalised internally)
 * @return {uuid} - Matching file identifier, or NULL if not found
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION api.get_file_id (
  pName     text,
  pPath     text DEFAULT null
) RETURNS   uuid
AS $$
BEGIN
  RETURN GetFile(coalesce(NormalizeFileName(pName), 'index.html'), NormalizeFilePath(pPath));
END
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- api.delete_file -------------------------------------------------------------
--------------------------------------------------------------------------------

/**
 * @brief Delete a file by identifier.
 *
 * A file that does not exist answers false, as before; one that exists is
 * deleted only with the write bit on it (CheckFileAccess) and permission
 * to write its object folder (CheckObjectFolder).
 *
 * @param {uuid} pId - File identifier to delete
 * @return {boolean} - TRUE if the file was deleted
 * @throws ReadOnlyError - When the session's account is read-only and is not apibot (a read-only administrator is refused too, CanPassReadOnly)
 * @throws AccessDenied - When the file exists and the session holds no write bit on it or may not write its object folder
 * @see DeleteFile, CheckFileAccess, CheckObjectFolder
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION api.delete_file (
  pId       uuid
) RETURNS   boolean
AS $$
BEGIN
  -- A read-only account deletes no file, as it stores none (api.set_file).
  IF session_user <> 'kernel'
     AND coalesce((SELECT readonly FROM db.user WHERE id = current_userid() AND type = 'U'), false)
     AND NOT CanPassReadOnly()
     AND NOT EXISTS (SELECT FROM db.user WHERE id = current_userid() AND type = 'U' AND lower(username) = 'apibot') THEN
    PERFORM ReadOnlyError();
  END IF;

  PERFORM FROM db.file WHERE id = pId;
  IF NOT FOUND THEN
    RETURN false;
  END IF;

  IF NOT CheckFileAccess(pId, B'010') OR EXISTS (
    SELECT FROM db.file WHERE id = pId
      AND CheckObjectFolder(concat(CollectFilePath(parent), '/', name)) IS FALSE) THEN
    PERFORM AccessDenied();
  END IF;

  RETURN DeleteFile(pId);
END
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- api.count_file --------------------------------------------------------------
--------------------------------------------------------------------------------

/**
 * @brief Count file records matching search/filter criteria — those the session may read.
 *
 * Through the pair FileObject / FileAccess (file/view.sql,
 * entity/object/document/view.sql): api.sql('kernel', …) attaches the access
 * set at run time and skips it for the administrator, the dynamic model of
 * every Object<X>. Until 1.2.24 this counted the whole tree for any session.
 *
 * @param {jsonb} pSearch - Search conditions array
 * @param {jsonb} pFilter - Exact-match filter object
 * @return {SETOF bigint} - Record count
 * @since 1.2.1
 */
CREATE OR REPLACE FUNCTION api.count_file (
  pSearch    jsonb default null,
  pFilter    jsonb default null
) RETURNS    SETOF bigint
AS $$
BEGIN
  RETURN QUERY EXECUTE api.sql('kernel', 'FileObject', pSearch, pFilter, 0, null, '{}'::jsonb, '["count(id)"]'::jsonb);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- api.list_file ---------------------------------------------------------------
--------------------------------------------------------------------------------

/**
 * @brief List files with optional search, filtering, pagination, and sorting — those the session may read (see api.count_file).
 * @param {jsonb} pSearch - Search conditions: [{"condition":"AND|OR","field":"<col>","compare":"EQL|NEQ|LSS|LEQ|GTR|GEQ|GIN|LKE|ISN|INN","value":"<val>"},...]
 * @param {jsonb} pFilter - Key-value filter: {"<column>":"<value>"}
 * @param {integer} pLimit - Maximum number of rows to return
 * @param {integer} pOffSet - Number of rows to skip
 * @param {jsonb} pOrderBy - Array of column names to sort by
 * @return {SETOF api.file} - Matching file records
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION api.list_file (
  pSearch   jsonb DEFAULT null,
  pFilter   jsonb DEFAULT null,
  pLimit    integer DEFAULT null,
  pOffSet   integer DEFAULT null,
  pOrderBy  jsonb DEFAULT null
) RETURNS   SETOF api.file
AS $$
BEGIN
  RETURN QUERY EXECUTE api.sql('kernel', 'FileObject', pSearch, pFilter, pLimit, pOffSet, pOrderBy);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

-- PGFile completion callback: the helper supplies its actual output name and digest.
CREATE OR REPLACE FUNCTION api.confirm_file_prepared(
  pId uuid, pActualPath text, pSize bigint, pHash text, pMime text
) RETURNS void
AS $$
DECLARE
  vPath text;
  vRoot text;
BEGIN
  IF session_user NOT IN ('apibot', 'kernel') THEN
    RAISE insufficient_privilege;
  END IF;

  SELECT path || name INTO vPath FROM db.file WHERE id = pId AND type = 'l' FOR UPDATE;
  -- PGFile reports an absolute path to its completion callback. A helper may
  -- also report the actual path relative to its configured storage root.
  IF left(pActualPath, 1) = '/' THEN
    vRoot := kernel.RegGetValueString('CURRENT_CONFIG', 'CONFIG\File', 'PGFileRoot');
    IF vRoot IS NULL OR left(vRoot, 1) <> '/' OR pActualPath IS DISTINCT FROM rtrim(vRoot, '/') || vPath THEN
      RAISE EXCEPTION 'File preparation path does not match the configured root';
    END IF;
  ELSIF pActualPath IS DISTINCT FROM substr(vPath, 2) THEN
    RAISE EXCEPTION 'File preparation path does not match the file';
  END IF;
  IF vPath IS NULL OR vPath !~ '^/[^/]' OR vPath ~ '(^|/)[.]{1,2}(/|$)|//|/$'
     OR pHash IS NULL OR pHash !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'Invalid file preparation';
  END IF;
  INSERT INTO db.file_prepared(file, relative_path, sha256)
    VALUES (pId, substr(vPath, 2), pHash)
    ON CONFLICT (file) DO UPDATE
    SET relative_path = excluded.relative_path, sha256 = excluded.sha256;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp;

REVOKE ALL ON FUNCTION api.confirm_file_prepared(uuid,text,bigint,text,text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION api.confirm_file_prepared(uuid,text,bigint,text,text) TO apibot;

-- PGFetch calls this after recording the response in the same transaction.
CREATE OR REPLACE FUNCTION api.file_s3_done(pRequest uuid)
RETURNS void
AS $$
DECLARE
  upload record;
  vEndpoint text;
BEGIN
  IF session_user NOT IN ('apibot', 'kernel') THEN
    RAISE insufficient_privilege;
  END IF;

  SELECT a.file, a.relative_path, a.sha256, a.resource, r.data->>'endpoint' AS endpoint
    INTO upload
    FROM db.file_s3_attachment a
    JOIN http.request r ON r.id = a.request
    JOIN http.response h ON h.request = r.id
    JOIN db.file_s3_object o ON o.resource_hash = sha256(convert_to(a.resource, 'UTF8'))
                            AND o.resource = a.resource AND o.file = a.file AND o.region = a.region
    JOIN db.file f ON f.id = a.file
   WHERE a.request = pRequest AND r.method = 'PUT' AND r.state = 2
     AND r.done = 'api.file_s3_done' AND h.status BETWEEN 200 AND 299
     -- The response trigger wrote this object confirmation with this response.
     AND o.xmin = h.xmin
   FOR NO KEY UPDATE OF f;
  IF NOT FOUND THEN RETURN; END IF;

  vEndpoint := RegGetValueString('CURRENT_CONFIG', 'CONFIG\S3', 'Endpoint');
  IF vEndpoint IS DISTINCT FROM upload.endpoint THEN RETURN; END IF;

  UPDATE db.file f SET type = 's', data = convert_to(vEndpoint, 'UTF8')
   WHERE f.id = upload.file AND NOT f.sealed
     AND EXISTS (SELECT FROM FileS3Target(vEndpoint, f.path, f.name) t WHERE t.resource = upload.resource)
     AND ((f.type = '-' AND upload.relative_path IS NULL
           AND encode(sha256(coalesce(f.data, ''::bytea)), 'hex') = upload.sha256)
       OR (f.type = 'l' AND EXISTS (
             SELECT FROM db.file_prepared p WHERE p.file = f.id
               AND p.relative_path = upload.relative_path AND p.sha256 = upload.sha256)));
END;
$$ LANGUAGE plpgsql SECURITY DEFINER SET search_path = kernel, pg_temp;

REVOKE ALL ON FUNCTION api.file_s3_done(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION api.file_s3_done(uuid) TO apibot;

CREATE OR REPLACE FUNCTION api.get_file_s3_url(pId uuid, pExpires integer DEFAULT 300)
RETURNS text
AS $$
DECLARE
  f record;
  target record;
  vEndpoint text;
  vRegion text;
  vAccessKey text;
  vSecretKey text;
  vTime timestamp := statement_timestamp() AT TIME ZONE 'UTC';
  vScope text;
  vQuery text;
BEGIN
  SELECT path, name, data INTO f FROM db.file WHERE id = pId AND type = 's';
  IF NOT FOUND OR CheckFileAccess(pId, B'100') IS NOT TRUE THEN
    RETURN NULL;
  END IF;
  IF pExpires IS NULL OR pExpires NOT BETWEEN 1 AND 604800 THEN
    RAISE EXCEPTION 'Invalid S3 URL lifetime' USING ERRCODE = '22023';
  END IF;

  vEndpoint := RegGetValueString('CURRENT_CONFIG', 'CONFIG\S3', 'Endpoint');
  IF f.data IS DISTINCT FROM convert_to(vEndpoint, 'UTF8') THEN
    RETURN NULL;
  END IF;
  SELECT * INTO target FROM FileS3Target(vEndpoint, f.path, f.name);
  IF NOT FOUND THEN RETURN NULL; END IF;
  SELECT o.region INTO vRegion FROM db.file_s3_object o
   WHERE o.resource_hash = sha256(convert_to(target.resource, 'UTF8'))
     AND o.resource = target.resource AND o.file = pId;
  IF NOT FOUND THEN RETURN NULL; END IF;
  vAccessKey := RegGetValueString('CURRENT_CONFIG', 'CONFIG\S3', 'AccessKey');
  vSecretKey := RegGetValueString('CURRENT_CONFIG', 'CONFIG\S3', 'SecretKey');
  IF nullif(vRegion, '') IS NULL OR nullif(vAccessKey, '') IS NULL OR nullif(vSecretKey, '') IS NULL THEN
    RETURN NULL;
  END IF;
  vScope := to_char(vTime, 'YYYYMMDD') || '/' || vRegion || '/s3/aws4_request';
  vQuery := 'X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=' || FileS3Encode(vAccessKey || '/' || vScope)
         || '&X-Amz-Date=' || to_char(vTime, 'YYYYMMDD"T"HH24MISS"Z"')
         || '&X-Amz-Expires=' || pExpires || '&X-Amz-SignedHeaders=host';
  RETURN target.resource || '?' || vQuery || '&X-Amz-Signature=' ||
    generate_aws_signature('GET', target.uri, vQuery, 'host:' || target.host || E'\n', 'host',
                           'UNSIGNED-PAYLOAD', vSecretKey, vRegion, vTime);
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = kernel, pg_temp;
