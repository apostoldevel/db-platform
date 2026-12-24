--------------------------------------------------------------------------------
-- FILE ------------------------------------------------------------------------
--------------------------------------------------------------------------------

--------------------------------------------------------------------------------
-- NormalizeFileName -----------------------------------------------------------
--------------------------------------------------------------------------------

/**
 * @brief Validate and optionally URL-encode a file name.
 * @param {text} pName - File name to normalise (must not contain "/")
 * @param {boolean} pLink - When true, return the URL-encoded form
 * @return {text} - Normalised (or URL-encoded) file name
 * @throws ERR-40000 - When the name contains a slash character
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION NormalizeFileName (
  pName     text,
  pLink     boolean DEFAULT false
) RETURNS   text
AS $$
BEGIN
  IF StrPos(pName, '/') != 0 THEN
    RAISE EXCEPTION 'ERR-40000: Invalid file name: %', pName;
  END IF;

  IF pLink THEN
    RETURN URLEncode(pName);
  END IF;

  RETURN pName;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- NormalizeFilePath -----------------------------------------------------------
--------------------------------------------------------------------------------

/**
 * @brief Validate and optionally URL-encode a file path.
 * @param {text} pPath - File path to normalise (must not start with "." or contain "..")
 * @param {boolean} pLink - When true, URL-encode each path segment
 * @return {text} - Normalised absolute path ending with "/"
 * @throws ERR-40000 - When the path is relative or contains ".."
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION NormalizeFilePath (
  pPath     text,
  pLink     boolean DEFAULT false
) RETURNS   text
AS $$
DECLARE
  i         int;
  arPath    text[];
BEGIN
  IF SubStr(pPath, 1, 1) = '.' OR StrPos(pPath, '..') != 0 THEN
    RAISE EXCEPTION 'ERR-40000: Invalid file path: %', pPath;
  END IF;

  IF pPath = '~/' THEN
    RETURN '/';
  END IF;

  arPath := path_to_array(pPath);
  IF arPath IS NULL THEN
    RETURN '/';
  END IF;

  pPath := '/';

  FOR i IN 1..array_length(arPath, 1)
  LOOP
    IF pLink THEN
      pPath := concat(pPath, URLEncode(arPath[i]), '/');
    ELSE
      pPath := concat(pPath, arPath[i], '/');
    END IF;
  END LOOP;

  RETURN pPath;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION CollectFilePath ----------------------------------------------------
--------------------------------------------------------------------------------

/**
 * @brief Build the full path for a node by walking the parent chain recursively.
 * @param {uuid} pId - File or directory identifier to start from
 * @return {text} - Absolute path assembled from ancestor names (e.g. "/root/sub/")
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION CollectFilePath (
  pId        uuid
) RETURNS    text
AS $$
DECLARE
  r          record;
  vPath      text;
BEGIN
  FOR r IN
    WITH RECURSIVE tree(id, parent, name) AS (
      SELECT id, parent, name FROM db.file WHERE id = pId
    UNION ALL
      SELECT p.id, p.parent, p.name
        FROM db.file p INNER JOIN tree t ON p.id = t.parent
    )
    SELECT name FROM tree
  LOOP
    IF vPath IS NULL THEN
      vPath := r.name;
    ELSE
     vPath := r.name || '/' || vPath;
    END IF;
  END LOOP;

  RETURN coalesce('/' || vPath, '/');
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CheckFilePublish ------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Check whether the current session may write an entry under the "public" root.
 *
 * Everything under /public is served without a session — by the path, not by
 * the mask (CheckFileAccess grants the read bit under that root, PutFileToS3
 * uploads it with a public-read ACL). Writing there is therefore publishing to
 * the world, and until 1.2.24 any session could: api.set_file with a path
 * under /public created the directories and the file, and a missing /public
 * root was created under the caller, who then owned it. One call, and a tenant
 * publishes what it likes.
 *
 * The right to publish is the platform's own notion, not a special case: the
 * w bit of the DIRECTORY the entry lands in, as CheckFileAccess reads it —
 * the kernel, an administrator and the bot apibot pass by its bypasses,
 * everyone else by the directory's mask. Delegation goes by directories: an
 * administrator creates /public/<tenant>/ and hands it over (owner, or the
 * group bit for the tenant's branch), and that tenant publishes there and
 * nowhere else; opening the root itself (other:w) would hand publishing to
 * every valid session, which is what this gate stops. The root — an entry
 * named "public" with no parent — is created and changed by the bypasses
 * alone, so that it is never owned by whoever asked first. Anything outside
 * that root passes: this is a gate on one name, the rest of the tree is
 * governed by the masks as before.
 *
 * The root is read from the parent: the one passed in may name another tree.
 *
 * @param {uuid} pRoot - Not used, the root comes from pParent
 * @param {uuid} pParent - Parent directory (NULL for a root)
 * @param {text} pName - Name of the entry
 * @return {boolean} - TRUE if the write is allowed
 * @see CheckFileAccess, NewFile, EditFile
 * @since 1.2.24
 */
CREATE OR REPLACE FUNCTION CheckFilePublish (
  pRoot     uuid,
  pParent   uuid,
  pName     text
) RETURNS   boolean
AS $$
DECLARE
  uRoot     uuid;
BEGIN
  IF pParent IS NULL THEN
    IF pName IS DISTINCT FROM 'public' THEN
      RETURN true;
    END IF;

    -- An administrator or the bot apibot (IsAdminOrBot), not the group system.
    RETURN session_user = 'kernel' OR IsAdminOrBot();
  END IF;

  SELECT root INTO uRoot FROM db.file WHERE id = pParent;

  PERFORM FROM db.file WHERE id = uRoot AND parent IS NULL AND name = 'public';
  IF NOT FOUND THEN
    RETURN true;
  END IF;

  RETURN CheckFileAccess(pParent, B'010');
END;
$$ LANGUAGE plpgsql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- NewFile ---------------------------------------------------------------------
--------------------------------------------------------------------------------

/**
 * @brief Insert a new file record into the virtual file system.
 * @param {uuid} pId - Explicit identifier (NULL to auto-generate)
 * @param {uuid} pRoot - Parent directory when pParent is NULL; the root stored is always that of the parent
 * @param {uuid} pParent - Parent directory identifier
 * @param {text} pName - File or directory name
 * @param {char} pType - Entry type: "-" file, "d" directory, "l" link, "s" storage
 * @param {uuid} pOwner - Owner user identifier (defaults to current user)
 * @param {bit(9)} pMask - UNIX-style permission bitmask
 * @param {uuid} pLink - Target file identifier for link entries
 * @param {integer} pSize - Content size in bytes
 * @param {timestamptz} pDate - Modification timestamp
 * @param {bytea} pData - Binary content
 * @param {text} pMime - MIME type
 * @param {text} pText - Free-text description
 * @param {text} pHash - Content hash (SHA-256)
 * @param {text} pDone - Success callback function name (schema.func)
 * @param {text} pFail - Failure callback function name (schema.func)
 * @return {uuid} - Identifier of the newly created file record
 * @throws AccessDenied - When the entry lands under the "public" root and the session may not publish (CheckFilePublish)
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION NewFile (
  pId       uuid,
  pRoot     uuid,
  pParent   uuid,
  pName     text,
  pType     char DEFAULT null,
  pOwner    uuid DEFAULT null,
  pMask     bit(9) DEFAULT null,
  pLink     uuid DEFAULT null,
  pSize     integer DEFAULT null,
  pDate     timestamptz DEFAULT null,
  pData     bytea DEFAULT null,
  pMime     text DEFAULT null,
  pText     text DEFAULT null,
  pHash     text DEFAULT null,
  pDone     text DEFAULT null,
  pFail     text DEFAULT null
) RETURNS   uuid
AS $$
DECLARE
  uId       uuid;
  uRoot     uuid;
  nLevel    integer;
BEGIN
  nLevel := 0;
  pParent := coalesce(pParent, pRoot);

  IF pParent IS NOT NULL THEN
    SELECT level + 1, root INTO nLevel, uRoot FROM db.file WHERE id = pParent;
    pRoot := coalesce(uRoot, pRoot);
  END IF;

  IF NOT CheckFilePublish(pRoot, pParent, pName) THEN
    PERFORM AccessDenied();
  END IF;

  INSERT INTO db.file (id, type, mask, owner, root, parent, link, level, path, name, size, date, data, mime, text, hash, done, fail)
  VALUES (coalesce(pId, gen_kernel_uuid('8')), coalesce(pType, '-'), coalesce(pMask, B'111110000'), coalesce(pOwner, current_userid()), pRoot, pParent, pLink, nLevel, CollectFilePath(pParent), pName, coalesce(pSize, 0), coalesce(pDate, Now()), pData, pMime, pText, pHash, pDone, pFail)
  RETURNING id INTO uId;

  RETURN uId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- AddFile ---------------------------------------------------------------------
--------------------------------------------------------------------------------

/**
 * @brief Add a file after validating callback function references.
 * @param {uuid} pRoot - Root node of the file tree
 * @param {uuid} pParent - Parent directory identifier
 * @param {text} pName - File or directory name
 * @param {char} pType - Entry type: "-" file, "d" directory, "l" link, "s" storage
 * @param {uuid} pOwner - Owner user identifier
 * @param {bit(9)} pMask - UNIX-style permission bitmask
 * @param {uuid} pLink - Target file identifier for link entries
 * @param {integer} pSize - Content size in bytes
 * @param {timestamptz} pDate - Modification timestamp
 * @param {bytea} pData - Binary content
 * @param {text} pMime - MIME type
 * @param {text} pText - Free-text description
 * @param {text} pHash - Content hash (SHA-256)
 * @param {text} pDone - Success callback function name (schema.func)
 * @param {text} pFail - Failure callback function name (schema.func)
 * @return {uuid} - Identifier of the newly created file record
 * @throws EXCEPTION - When a specified callback function does not exist
 * @see NewFile
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION AddFile (
  pRoot     uuid,
  pParent   uuid,
  pName     text,
  pType     char DEFAULT null,
  pOwner    uuid DEFAULT null,
  pMask     bit(9) DEFAULT null,
  pLink     uuid DEFAULT null,
  pSize     integer DEFAULT null,
  pDate     timestamptz DEFAULT null,
  pData     bytea DEFAULT null,
  pMime     text DEFAULT null,
  pText     text DEFAULT null,
  pHash     text DEFAULT null,
  pDone     text DEFAULT null,
  pFail     text DEFAULT null
) RETURNS   uuid
AS $$
BEGIN
  IF pDone IS NOT NULL THEN
    PERFORM FROM pg_namespace n INNER JOIN pg_proc p ON n.oid = p.pronamespace WHERE n.nspname = split_part(pDone, '.', 1) AND p.proname = split_part(pDone, '.', 2);
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Not found function: %', pDone;
    END IF;
  END IF;

  IF pFail IS NOT NULL THEN
    PERFORM FROM pg_namespace n INNER JOIN pg_proc p ON n.oid = p.pronamespace WHERE n.nspname = split_part(pFail, '.', 1) AND p.proname = split_part(pFail, '.', 2);
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Not found function: %', pFail;
    END IF;
  END IF;

  RETURN NewFile(null, pRoot, pParent, pName, pType, pOwner, pMask, pLink, pSize, pDate, pData, pMime, pText, pHash, pDone, pFail);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- EditFile --------------------------------------------------------------------
--------------------------------------------------------------------------------

/**
 * @brief Update an existing file record (NULL parameters keep current values).
 * @param {uuid} pId - File identifier to update
 * @param {uuid} pRoot - When given (or pParent is), the root is set to that of the parent directory
 * @param {uuid} pParent - New parent directory
 * @param {text} pName - New file name
 * @param {uuid} pOwner - New owner
 * @param {bit(9)} pMask - New permission bitmask
 * @param {uuid} pLink - New link target
 * @param {integer} pSize - New content size
 * @param {timestamptz} pDate - New modification timestamp
 * @param {bytea} pData - New binary content
 * @param {text} pMime - New MIME type
 * @param {text} pText - New description
 * @param {text} pHash - New content hash
 * @param {text} pDone - New success callback
 * @param {text} pFail - New failure callback
 * @return {bool} - TRUE if a row was updated
 * @throws AccessDenied - When the entry would land under the "public" root and the session may not publish (CheckFilePublish)
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION EditFile (
  pId       uuid,
  pRoot     uuid,
  pParent   uuid,
  pName     text,
  pOwner    uuid DEFAULT null,
  pMask     bit(9) DEFAULT null,
  pLink     uuid DEFAULT null,
  pSize     integer DEFAULT null,
  pDate     timestamptz DEFAULT null,
  pData     bytea DEFAULT null,
  pMime     text DEFAULT null,
  pText     text DEFAULT null,
  pHash     text DEFAULT null,
  pDone     text DEFAULT null,
  pFail     text DEFAULT null
) RETURNS   bool
AS $$
DECLARE
  r         record;
BEGIN
  -- An update is a write at the destination: the entry's root, parent and
  -- name after it decide whether the content lands under /public — a move
  -- into the root as much as new bytes for a file already there.
  SELECT root, parent, name INTO r FROM db.file WHERE id = pId;
  IF FOUND AND NOT CheckFilePublish(r.root, coalesce(pParent, r.parent), coalesce(pName, r.name)) THEN
    PERFORM AccessDenied();
  END IF;

  IF coalesce(pRoot, pParent) IS NOT NULL THEN
    pRoot := (SELECT root FROM db.file WHERE id = coalesce(pParent, r.parent));
  END IF;

  UPDATE db.file
    SET root = coalesce(pRoot, root),
        parent = coalesce(pParent, parent),
        name = coalesce(pName, name),
        owner = coalesce(pOwner, owner),
        mask = coalesce(pMask, mask),
        link = coalesce(pLink, link),
        size = coalesce(pSize, size),
        date = coalesce(pDate, date),
        data = coalesce(pData, data),
        mime = CheckNull(coalesce(pMime, mime, '')),
        text = CheckNull(coalesce(pText, text, '')),
        hash = CheckNull(coalesce(pHash, hash, '')),
        done = CheckNull(coalesce(pDone, done, '')),
        fail = CheckNull(coalesce(pFail, fail, ''))
  WHERE id = pId;

  RETURN FOUND;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- SetFile ---------------------------------------------------------------------
--------------------------------------------------------------------------------

/**
 * @brief Create or update a file record (upsert by identifier).
 * @param {uuid} pId - File identifier (NULL to create, non-NULL to update)
 * @param {char} pType - Entry type
 * @param {bit(9)} pMask - Permission bitmask
 * @param {uuid} pOwner - Owner user identifier
 * @param {uuid} pRoot - Root node
 * @param {uuid} pParent - Parent directory
 * @param {uuid} pLink - Link target
 * @param {text} pName - File name
 * @param {integer} pSize - Content size in bytes
 * @param {timestamptz} pDate - Modification timestamp
 * @param {bytea} pData - Binary content
 * @param {text} pMime - MIME type
 * @param {text} pText - Free-text description
 * @param {text} pHash - Content hash
 * @param {text} pDone - Success callback
 * @param {text} pFail - Failure callback
 * @return {uuid} - File identifier (newly created or existing)
 * @see AddFile, EditFile
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION SetFile (
  pId       uuid,
  pType     char,
  pMask     bit(9),
  pOwner    uuid,
  pRoot     uuid,
  pParent   uuid,
  pLink     uuid,
  pName     text,
  pSize     integer DEFAULT null,
  pDate     timestamptz DEFAULT null,
  pData     bytea DEFAULT null,
  pMime     text DEFAULT null,
  pText     text DEFAULT null,
  pHash     text DEFAULT null,
  pDone     text DEFAULT null,
  pFail     text DEFAULT null
) RETURNS   uuid
AS $$
BEGIN
  IF pId IS NULL THEN
    pId := AddFile(pRoot, pParent, pName, pType, pOwner, pMask, pLink, pSize, pDate, pData, pMime, pText, pHash, pDone, pFail);
  ELSE
    PERFORM EditFile(pId, pRoot, pParent, pName, pOwner, pMask, pLink, pSize, pDate, pData, pMime, pText, pHash, pDone, pFail);
  END IF;

  RETURN pId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

/**
 * @brief Permanently seal a file. A repeated call succeeds for an existing file.
 * @param {uuid} pId - File identifier
 * @return {boolean} - False when the file does not exist
 */
CREATE OR REPLACE FUNCTION SealFile(pId uuid) RETURNS boolean
AS $$
BEGIN
  UPDATE db.file SET sealed = true WHERE id = pId AND NOT sealed;
  IF FOUND THEN
    RETURN true;
  END IF;
  RETURN EXISTS (SELECT FROM db.file WHERE id = pId AND sealed);
END;
$$ LANGUAGE plpgsql
   SECURITY INVOKER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- DeleteFile ------------------------------------------------------------------
--------------------------------------------------------------------------------

/**
 * @brief Delete a single file record by identifier.
 * @param {uuid} pId - File identifier to delete
 * @return {boolean} - TRUE if a row was deleted
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION DeleteFile (
  pId       uuid
) RETURNS   boolean
AS $$
BEGIN
  DELETE FROM db.file WHERE id = pId;
  RETURN FOUND;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION DeleteFiles --------------------------------------------------------
--------------------------------------------------------------------------------

/**
 * @brief Recursively delete a directory and all its descendants.
 * @param {uuid} pId - Root directory identifier to remove
 * @return {void}
 * @see DeleteFile
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION DeleteFiles (
  pId        uuid
) RETURNS    void
AS $$
DECLARE
  r          record;
BEGIN
  FOR r IN SELECT id FROM db.file WHERE parent = pId
  LOOP
    PERFORM DeleteFiles(r.id);
  END LOOP;

  PERFORM DeleteFile(pId);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION GetFile ------------------------------------------------------------
--------------------------------------------------------------------------------

/**
 * @brief Look up a file identifier by parent directory and name.
 * @param {uuid} pParent - Parent directory identifier (NULL for root-level lookup)
 * @param {text} pName - File or directory name
 * @return {uuid} - Matching file identifier, or NULL if not found
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetFile (
  pParent        uuid,
  pName          text
) RETURNS        uuid
AS $$
DECLARE
  uId            uuid;
BEGIN
  IF pParent IS NULL THEN
    SELECT id INTO uId FROM db.file WHERE parent IS NULL AND name = pName;
  ELSE
    SELECT id INTO uId FROM db.file WHERE parent = pParent AND name = pName;
  END IF;

  RETURN uId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetFile ---------------------------------------------------------------------
--------------------------------------------------------------------------------

/**
 * @brief Look up a file identifier by name and absolute path.
 * @param {text} pName - File name
 * @param {text} pPath - Absolute directory path
 * @return {uuid} - Matching file identifier, or NULL if not found
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION GetFile (
  pName     text,
  pPath     text
) RETURNS   uuid
AS $$
  SELECT id FROM db.file WHERE path = pPath AND name = pName;
$$ LANGUAGE sql STABLE STRICT
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetFileLobbyArea ------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief The areas a project declared as lobbies for file access.
 *
 * A lobby is an area every account of a project passes through, so being a
 * member of it says nothing about which tenant one belongs to. root, system
 * and guest are such areas by type, and GetFileMask leaves them out of the
 * owner's memberships in code. A project may have one of its own: an area
 * that is the working area of every end user and the parent of every
 * tenant's area (a brand area). Membership in it must not make a group
 * either — otherwise every end user takes the group bits of every tenant's
 * files. The project names such areas in the registry: CONFIG\File
 * LobbyArea, area codes, comma-separated. Codes are matched in every scope;
 * a code that names no area is ignored.
 *
 * The platform never writes this key: a project's patch writes it only when
 * it is absent, and a value seeded here would make that patch skip the
 * project's own area. Absent or empty — no declared lobby, the rule is the
 * one before the key existed.
 *
 * @return {uuid[]} - Declared lobby area ids; an empty array, never NULL
 * @see GetFileMask, IsFileGroupMember, FileAccess
 * @since 1.2.34
 */
CREATE OR REPLACE FUNCTION GetFileLobbyArea (
) RETURNS    uuid[]
AS $$
  SELECT coalesce(array_agg(a.id), '{}')
    FROM db.area a
   WHERE a.code IN (SELECT trim(c)
                      FROM unnest(string_to_array(RegGetValueString('CURRENT_CONFIG', 'CONFIG\File', 'LobbyArea'), ',')) AS c
                     WHERE trim(c) <> '');
$$ LANGUAGE sql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- IsFileGroupMember -----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief IsMemberArea for the file "group": the walk up skips lobby areas.
 *
 * Answers whether the user (directly or through one of their groups) is a
 * member of the area or of an area above it — as IsMemberArea does — except
 * that membership in an area listed in pLobby does not count, while the walk
 * still passes through it to the areas above. With an empty pLobby the answer
 * is IsMemberArea's. IsMemberArea itself stays as it is: sessions and the
 * user's profile rely on membership in the lobby being real.
 *
 * @param {uuid} pArea - Area to start the walk from
 * @param {uuid} pMember - User identifier
 * @param {uuid[]} pLobby - Areas whose membership does not count (GetFileLobbyArea)
 * @return {boolean} - TRUE if the user is a member of a non-lobby area on the way up
 * @see IsMemberArea, GetFileLobbyArea, GetFileMask
 * @since 1.2.34
 */
CREATE OR REPLACE FUNCTION IsFileGroupMember (
  pArea      uuid,
  pMember    uuid,
  pLobby     uuid[]
) RETURNS    boolean
AS $$
  -- UNION, not UNION ALL: nothing in db.area forbids a parent cycle, and a
  -- walk that cannot end would hang every file read
  WITH RECURSIVE area_tree(id, parent) AS (
    SELECT id, parent FROM db.area WHERE id = pArea
     UNION
    SELECT a.id, a.parent
      FROM db.area a INNER JOIN area_tree t ON a.id = t.parent
  )
  SELECT EXISTS (
    SELECT 1
      FROM area_tree a INNER JOIN db.member_area m ON m.area = a.id
     WHERE a.id <> ALL (coalesce(pLobby, '{}'))
       AND m.member IN (SELECT pMember UNION ALL SELECT userid FROM db.member_group WHERE member = pMember)
  );
$$ LANGUAGE sql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- IsFileOwnerMember -----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Whether the user is a member of an area the owner of a file belongs to, or of one above it.
 *
 * root, system, guest and the declared lobby areas do not count as areas of
 * the owner (see GetFileMask).
 *
 * @param {uuid} pOwner - Owner of the file
 * @param {uuid} pUserId - User identifier
 * @param {uuid[]} pLobby - Areas whose membership does not count (GetFileLobbyArea)
 * @return {boolean} - TRUE if the user is in the group the owner's areas make
 * @see GetFileMask, IsFileGroupMember
 * @since 1.2.72
 */
CREATE OR REPLACE FUNCTION IsFileOwnerMember (
  pOwner     uuid,
  pUserId    uuid,
  pLobby     uuid[]
) RETURNS    boolean
AS $$
  SELECT EXISTS (
    SELECT 1
      FROM db.member_area m INNER JOIN db.area a ON a.id = m.area
     WHERE m.member = pOwner
       AND a.type NOT IN (GetAreaType('root'), GetAreaType('system'), GetAreaType('guest'))
       AND a.id <> ALL (coalesce(pLobby, '{}'))
       AND IsFileGroupMember(m.area, pUserId, pLobby)
  );
$$ LANGUAGE sql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- IsObjectOwnFile -------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Whether a file attached to an object is the object's own.
 *
 * It is when it has the owner of the object (NewObjectFile creates it so), or
 * lies in the object's folder, /<class>/<object>/, whose files keep their
 * owner when the object changes its own. A file of somebody else, attached by
 * whoever could read it, is not.
 *
 * It is kept here, before GetFileMask, so that an update never leaves the mask
 * without it; the body reads tables of the entity module at run time only.
 *
 * @param {uuid} pObject - Object identifier
 * @param {uuid} pFile - File identifier
 * @return {boolean} - TRUE if the file is attached to the object and is its own
 * @see CheckObjectFileWrite, GetFileMask, FileAccess
 * @since 1.2.72
 */
CREATE OR REPLACE FUNCTION IsObjectOwnFile (
  pObject   uuid,
  pFile     uuid
) RETURNS   boolean
AS $$
DECLARE
  r         record;
  uFolder   uuid;
BEGIN
  SELECT f.parent, f.owner INTO r
    FROM db.file f INNER JOIN db.object_file o ON o.file = f.id AND o.object = pObject
   WHERE f.id = pFile;
  IF NOT FOUND THEN
    RETURN false;
  END IF;

  IF r.owner = GetObjectOwner(pObject) THEN
    RETURN true;
  END IF;

  uFolder := FindFile(concat('/', GetClassCode(GetObjectClass(pObject)), '/', pObject));

  RETURN uFolder IS NOT NULL AND EXISTS (
    WITH RECURSIVE tree(id, parent) AS (
      SELECT id, parent FROM db.file WHERE id = r.parent
       UNION
      SELECT f.id, f.parent FROM db.file f INNER JOIN tree t ON f.id = t.parent
    )
    SELECT FROM tree WHERE id = uFolder);
END;
$$ LANGUAGE plpgsql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- GetFileMask -----------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Fetch the 3-bit segment of a file's POSIX-style mask that applies to a user.
 *
 * The mirror of GetObjectMask for db.file: {owner:rwx}{group:rwx}{other:rwx}.
 * The owner takes the first segment. Who the "group" is depends on whether the
 * file is an object's own (db.object_file, IsObjectOwnFile).
 *
 * A file that is no object's own, attached to nothing or by somebody else to
 * an object of theirs: such an attachment neither opens the file nor takes it
 * from anyone, as reading a file is enough to attach it. The group is the
 * subtree of the area tree under the owner. The user takes the second segment
 * when the user is a member of an area the owner belongs to, or of one above
 * it (IsFileOwnerMember).
 *
 * An object's own file: the group is whoever may read the object. The user
 * takes the second segment when, for at least one object whose own it is,
 *   - the user, or a group of theirs, holds the select bit on the object in
 *     db.aou;
 *   - the object is a document and the user is a member of its area or of one
 *     above it (IsFileGroupMember). An object that is not a document has no
 *     area, and the areas of the file's owner are asked instead.
 * The segment is then cut to the rights on those objects, bit by bit: a user
 * who may read the object and not update it reads the file and does not write
 * it. The areas of the owner by themselves open nothing here: the owner may
 * belong to several tenants, the object belongs to one.
 *
 * Everyone else takes the third segment.
 *
 * db.aou is read directly, not through CheckObjectAccess: a configuration may
 * redefine that function, with a different answer for the roles that read
 * files, and FileAccess must give the same verdict for a set of files.
 *
 * Area membership is the platform's own notion of a tenant: users of one
 * tenant sit under one area, and tenants never share a branch below the
 * areas every account passes through. Those shared areas — root, system,
 * guest — are left out of the owner's memberships on purpose: the service
 * accounts live in root, and a project may park a self-registered user in
 * guest before it assigns a tenant; neither makes two tenants one group.
 * The walk goes one way for the same reason: "the owner is above the user"
 * would make a file re-owned to the platform administrator (DeleteUser does
 * that) readable by every tenant. So a valid session of another tenant lands
 * on the "other" segment, which NewFile leaves empty.
 *
 * A project may have a shared area of its own — a brand area every end user
 * is a direct member of, above every tenant's area. It declares it in
 * CONFIG\File LobbyArea (GetFileLobbyArea), and a declared lobby counts on
 * neither side: not as an area of the owner, and not as the area the walk up
 * finds the user in (IsFileGroupMember, which passes through it). root,
 * system and guest keep their old place — left out on the owner's side only;
 * without the key the rule is the one before it.
 *
 * @param {uuid} pId - File identifier
 * @param {uuid} pUserId - User identifier (defaults to current)
 * @return {bit} - 3-bit mask segment, NULL when the file does not exist
 * @see GetObjectMask, GetFileLobbyArea, IsFileGroupMember, IsFileOwnerMember, IsObjectOwnFile, FileAccess
 * @since 1.2.22
 */
CREATE OR REPLACE FUNCTION GetFileMask (
  pId        uuid,
  pUserId    uuid DEFAULT current_userid()
) RETURNS    bit
AS $$
DECLARE
  r          record;
  uLobby     uuid[];
  bRight     bit(3);
BEGIN
  SELECT owner, mask INTO r FROM db.file WHERE id = pId;
  IF NOT FOUND THEN
    RETURN null;
  END IF;

  IF pUserId = r.owner THEN
    RETURN SubString(r.mask FROM 1 FOR 3);
  END IF;

  uLobby := GetFileLobbyArea();

  -- plpgsql, not SQL, and not for style: a SQL function's body is checked when
  -- it is created, and db.object_file / db.document belong to the entity
  -- module, which create.psql loads AFTER this one. As a SQL function this
  -- installed on every existing base (the tables were there) and failed on
  -- every fresh one (1.2.22, found by the first --init after it).
  IF EXISTS (SELECT 1 FROM db.object_file t WHERE t.file = pId AND IsObjectOwnFile(t.object, t.file)) THEN
    SELECT bit_or(o.allow) INTO bRight
      FROM (
        SELECT t.object, d.id AS document, d.area, bit_or(a.allow) & ~bit_or(a.deny) AS allow
          FROM db.object_file t INNER JOIN db.aou      a ON a.object = t.object
                                 LEFT JOIN db.document d ON d.id = t.object
         WHERE t.file = pId
           AND a.userid IN (SELECT pUserId UNION ALL SELECT userid FROM db.member_group WHERE member = pUserId)
         GROUP BY t.object, d.id, d.area
      ) o
     WHERE o.allow & B'100' = B'100'
       AND CASE
           WHEN o.document IS NULL THEN IsFileOwnerMember(r.owner, pUserId, uLobby)
           ELSE IsFileGroupMember(o.area, pUserId, uLobby)
           END
       AND IsObjectOwnFile(o.object, pId);
  ELSIF IsFileOwnerMember(r.owner, pUserId, uLobby) THEN
    bRight := B'111';
  END IF;

  IF bRight IS NOT NULL THEN
    RETURN SubString(r.mask FROM 4 FOR 3) & bRight;
  END IF;

  RETURN SubString(r.mask FROM 7 FOR 3);
END;
$$ LANGUAGE plpgsql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CheckFileAccess -------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Check whether a user has a specific access permission on a file.
 *
 * The mirror of CheckObjectAccess for db.file. Answers false — never NULL —
 * when there is no user or no such file: a permission check must refuse when
 * it cannot tell who is asking (see IsAdmin).
 *
 * Bypasses, each with a precedent in the platform: the kernel connection
 * (installation and DDL, as in chmodo); administrators and the bot apibot
 * (IsAdminOrBot — the bot sessions of FileServer and PGFile read files on
 * behalf of the platform, not of a user); and read access to anything
 * under the "public" root, which PutFileToS3 already publishes with a
 * public-read ACL.
 *
 * @param {uuid} pId - File identifier
 * @param {bit} pMask - Required permission bits (B'100' for read)
 * @param {uuid} pUserId - User identifier (defaults to current)
 * @return {boolean} - TRUE if the user has the required permission
 * @see CheckObjectAccess, GetFileMask
 * @since 1.2.22
 */
CREATE OR REPLACE FUNCTION CheckFileAccess (
  pId        uuid,
  pMask      bit,
  pUserId    uuid DEFAULT current_userid()
) RETURNS    boolean
AS $$
DECLARE
  bMask      bit(3);
BEGIN
  IF pId IS NULL OR pMask IS NULL THEN
    RETURN false;
  END IF;

  IF session_user = 'kernel' THEN
    RETURN true;
  END IF;

  IF pUserId IS NULL THEN
    RETURN false;
  END IF;

  IF IsAdminOrBot(pUserId) THEN
    RETURN true;
  END IF;

  bMask := GetFileMask(pId, pUserId);

  IF bMask IS NULL THEN
    RETURN false;
  END IF;

  IF EXISTS (SELECT 1 FROM db.file f INNER JOIN db.file r ON r.id = f.root WHERE f.id = pId AND r.parent IS NULL AND r.name = 'public') THEN
    bMask := bMask | B'100';
  END IF;

  RETURN coalesce(bMask & pMask = pMask, false);
END;
$$ LANGUAGE plpgsql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CheckObjectFolder -----------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Check whether the current session may write into the object folder a path lies in.
 *
 * The folder of an object is /<class>/<object>/: the folder itself, whatever
 * the type of the entry, and everything below it. It belongs to the object, so
 * the right to the object is the only one that counts: neither the mask nor
 * the owner of the folder or of the class directory, nor the fact that one of
 * them does not exist yet. The kernel, an administrator and the bot apibot pass.
 *
 * @param {text} pPath - Full path of an entry, its name included
 * @param {uuid} pObject - Object the entry is being attached to: the caller has checked the right to it
 * @return {boolean} - TRUE if the session may write there, FALSE if not, NULL when the path lies in no object folder
 * @see CheckFilePath, CheckFileMove, CheckObjectAccess
 * @since 1.2.61
 */
CREATE OR REPLACE FUNCTION CheckObjectFolder (
  pPath      text,
  pObject    uuid DEFAULT null
) RETURNS    boolean
AS $$
DECLARE
  arPath     text[];
  uObject    uuid;
BEGIN
  arPath := path_to_array(pPath);

  IF arPath[2] ~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' THEN
    uObject := arPath[2]::uuid;
    IF arPath[1] = GetClassCode(GetObjectClass(uObject)) THEN
      RETURN session_user = 'kernel' OR IsAdminOrBot()
          OR coalesce(uObject = pObject, false)
          OR coalesce(CheckObjectAccess(uObject, B'010') AND CheckObjectArea(uObject), false);
    END IF;
  END IF;

  RETURN null;
END;
$$ LANGUAGE plpgsql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CheckFilePath ---------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Check whether the current session may place the entry pName in the directory pPath.
 *
 * In the folder of an object, the folder itself included, the right to the
 * object decides alone (CheckObjectFolder). Elsewhere the deepest directory of
 * the path that exists decides: a top-level one is open to every session, for
 * a file and for a new directory in it, and so is a tree that does not exist
 * yet; any other must carry the write bit for the session (CheckFileAccess,
 * its bypasses included). The "public" root is governed by CheckFilePublish on
 * top of this.
 *
 * @param {text} pPath - Directory path; its missing segments would be created
 * @param {text} pName - Name the entry would have in the directory
 * @param {uuid} pObject - Object the entry is being attached to: its folder is open, the caller has checked the object
 * @return {boolean} - TRUE if the entry may be placed there
 * @see CheckObjectFolder, CheckFileMove, CheckFileAccess, CheckFilePublish, NewFilePath
 * @since 1.2.61
 */
CREATE OR REPLACE FUNCTION CheckFilePath (
  pPath      text,
  pName      text,
  pObject    uuid DEFAULT null
) RETURNS    boolean
AS $$
DECLARE
  arPath     text[];
  uId        uuid;
  uNext      uuid;
  bFolder    boolean;
  nDepth     integer := 0;
BEGIN
  bFolder := CheckObjectFolder(concat(pPath, '/', pName), pObject);
  IF bFolder IS NOT NULL THEN
    RETURN bFolder;
  END IF;

  arPath := path_to_array(pPath);

  FOR i IN 1..coalesce(array_length(arPath, 1), 0)
  LOOP
    uNext := GetFile(uId, arPath[i]);
    EXIT WHEN uNext IS NULL;
    uId := uNext;
    nDepth := i;
  END LOOP;

  RETURN nDepth < 2 OR CheckFileAccess(uId, B'010');
END;
$$ LANGUAGE plpgsql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- CheckFileMove ---------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Check whether the current session may give an entry another directory or another name.
 *
 * An entry that keeps both is not moved and passes. Otherwise the new place is
 * asked as for a new entry (CheckFilePath), and an object folder, or an entry
 * in it, leaves its place only by the right to the object. A directory carries
 * its entries along: an object folder directly in it is asked the same way,
 * where it lies and where it would lie. The right to write the entry itself is
 * the caller's to check.
 *
 * @param {uuid} pId - Entry to move or rename
 * @param {text} pPath - New directory path (NULL keeps the current one)
 * @param {text} pName - New name (NULL keeps the current one)
 * @param {uuid} pObject - Object the entry is attached to: its folder is open, the caller has checked the object
 * @return {boolean} - TRUE if the entry may be moved
 * @see CheckFilePath, CheckObjectFolder
 * @since 1.2.61
 */
CREATE OR REPLACE FUNCTION CheckFileMove (
  pId        uuid,
  pPath      text,
  pName      text,
  pObject    uuid DEFAULT null
) RETURNS    boolean
AS $$
DECLARE
  vName      text;
  vPath      text;
  vSource    text;
  vTarget    text;
BEGIN
  SELECT name, CollectFilePath(parent) INTO vName, vPath FROM db.file WHERE id = pId;
  IF NOT FOUND THEN
    RETURN CheckFilePath(pPath, pName, pObject);
  END IF;

  IF pPath IS NULL THEN
    pPath := vPath;
  ELSE
    pPath := concat('/', array_to_string(path_to_array(pPath), '/'));
  END IF;
  pName := coalesce(pName, vName);

  IF pPath = vPath AND pName = vName THEN
    RETURN true;
  END IF;

  vSource := concat(vPath, '/', vName);
  vTarget := concat(pPath, '/', pName);

  RETURN CheckFilePath(pPath, pName, pObject)
     AND coalesce(CheckObjectFolder(vSource, pObject), true)
     AND NOT EXISTS (
       SELECT FROM db.file
        WHERE parent = pId
          AND NOT (coalesce(CheckObjectFolder(concat(vSource, '/', name), pObject), true)
               AND coalesce(CheckObjectFolder(concat(vTarget, '/', name), pObject), true)));
END;
$$ LANGUAGE plpgsql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- DecodeFileAccess ------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Decode the effective access of a user to a file into boolean flags.
 *
 * Unlike DecodeObjectAccess this is the effective answer, not the raw mask
 * segment: each flag is CheckFileAccess for that bit, bypasses and the
 * "public" root included. It exists for a caller that already holds the
 * bytes and only needs the verdict — FileServer serving a cached copy from
 * disk must ask exactly this, or the cache becomes a way around the barrier.
 *
 * @param {uuid} pId - File identifier
 * @param {uuid} pUserId - User identifier (defaults to current)
 * @return {record} - (r: read, w: write, x: execute) booleans
 * @see CheckFileAccess
 * @since 1.2.22
 */
CREATE OR REPLACE FUNCTION DecodeFileAccess (
  pId        uuid,
  pUserId    uuid DEFAULT current_userid(),
  OUT r      boolean,
  OUT w      boolean,
  OUT x      boolean
) RETURNS    record
AS $$
BEGIN
  r := CheckFileAccess(pId, B'100', pUserId);
  w := CheckFileAccess(pId, B'010', pUserId);
  x := CheckFileAccess(pId, B'001', pUserId);
END;
$$ LANGUAGE plpgsql STABLE
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION NewFilePath --------------------------------------------------------
--------------------------------------------------------------------------------

/**
 * @brief Ensure all directories along a path exist, creating missing ones.
 * @param {text} pPath - Desired directory path (e.g. "/images/avatars/")
 * @param {uuid} pRoot - Root node to start from (auto-detected if NULL)
 * @param {uuid} pOwner - Owner for newly created directories
 * @return {uuid} - Identifier of the deepest (leaf) directory
 * @see AddFile
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION NewFilePath (
  pPath         text,
  pRoot         uuid DEFAULT null,
  pOwner        uuid DEFAULT null
) RETURNS       uuid
AS $$
DECLARE
  uId			uuid;
  uParent		uuid;

  arPath		text[];
  i				integer;
BEGIN
  IF pPath IS NOT NULL THEN
    arPath := path_to_array(pPath);

    IF arPath IS NULL THEN
      RETURN uId;
    END IF;

    FOR i IN 1..array_length(arPath, 1)
    LOOP
      uParent := coalesce(uId, pRoot);
      uId := GetFile(uParent, arPath[i]);

      IF uId IS NULL THEN
        uId := AddFile(pRoot, uParent, arPath[i], 'd', coalesce(pOwner, current_userid()));
      END IF;

      IF pRoot IS NULL THEN
        pRoot := uId;
      END IF;
    END LOOP;
  END IF;

  RETURN uId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION FindFile -----------------------------------------------------------
--------------------------------------------------------------------------------

/**
 * @brief Resolve a full file path to its identifier by traversing each segment.
 * @param {text} pName - Full path including file name (e.g. "/docs/readme.txt")
 * @return {uuid} - File identifier, or NULL if any segment is missing
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION FindFile (
  pName			text
) RETURNS		uuid
AS $$
DECLARE
  uId			uuid;
  arPath		text[];
  i				integer;
BEGIN
  IF pName IS NOT NULL THEN
    arPath := path_to_array(pName);
    FOR i IN 1..array_length(arPath, 1)
    LOOP
      uId := GetFile(uId, arPath[i]);
      EXIT WHEN uId IS NULL;
    END LOOP;
  END IF;

  RETURN uId;
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- FUNCTION QueryFile ----------------------------------------------------------
--------------------------------------------------------------------------------

/**
 * @brief Resolve a path as far as possible, returning the deepest existing node.
 * @param {text} pFile - Full path to query (e.g. "/docs/missing/file.txt")
 * @return {uuid} - Identifier of the deepest node found along the path
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION QueryFile (
  pFile			text
) RETURNS		uuid
AS $$
DECLARE
  uId			uuid;
  uParent		uuid;
  arPath		text[];
  Index			integer;
BEGIN
  IF pFile IS NOT NULL THEN
    arPath := path_to_array(pFile);
    IF array_length(arPath, 1) > 0 THEN
      Index := 1;
      uId := GetFile(uParent, arPath[Index]);
	  WHILE uId IS NOT NULL
	  LOOP
	    uParent := uId;
        Index := Index + 1;
        uId := GetFile(uParent, arPath[Index]);
	  END LOOP;
	END IF;
  END IF;

  RETURN coalesce(uId, uParent);
END;
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- Encode UTF-8 bytes for a SigV4 URI component.
CREATE OR REPLACE FUNCTION FileS3Encode(pValue text)
RETURNS text
AS $$
  SELECT coalesce(string_agg(CASE WHEN (b BETWEEN 65 AND 90 OR b BETWEEN 97 AND 122
                                   OR b BETWEEN 48 AND 57 OR b IN (45, 46, 95, 126))
                                  THEN chr(b) ELSE '%' || upper(lpad(to_hex(b), 2, '0')) END,
                             '' ORDER BY i), '')
    FROM (SELECT convert_to(pValue, 'UTF8') AS bytes) v
    CROSS JOIN LATERAL generate_series(0, length(bytes) - 1) i
    CROSS JOIN LATERAL (SELECT get_byte(bytes, i) AS b) c;
$$ LANGUAGE sql IMMUTABLE STRICT SET search_path = pg_catalog, pg_temp;

CREATE OR REPLACE FUNCTION FileS3Target(pEndpoint text, pPath text, pName text)
RETURNS TABLE(host text, uri text, resource text)
AS $$
DECLARE
  parts text[];
  prefix text;
BEGIN
  parts := regexp_match(rtrim(pEndpoint, '/'),
      '^(https?://)([A-Za-z0-9.-]+(?::[0-9]+)?|\[[0-9a-fA-F:]+\](?::[0-9]+)?)((?:/(?:%[a-fA-F0-9]{2}|[A-Za-z0-9._~!$&''()*+,;=:@-])+)*)$');
  IF parts IS NULL OR pPath IS NULL OR pPath !~ '^/.*/$|^/$' OR nullif(pName, '') IS NULL
     OR pName LIKE '%/%' THEN
    RETURN;
  END IF;
  -- The endpoint is a URL. The file path and name are raw object key text.
  SELECT convert_from(string_agg(CASE WHEN left(token[1], 1) = '%'
                   THEN decode(substr(token[1], 2), 'hex') ELSE convert_to(token[1], 'UTF8') END,
                   ''::bytea ORDER BY pos), 'UTF8') INTO prefix
    FROM regexp_matches(parts[3], '%[a-fA-F0-9]{2}|[^%]+', 'g') WITH ORDINALITY AS segment(token, pos);
  prefix := coalesce(prefix, '');
  IF (prefix || pPath || pName) ~ '(^|/)\.{1,2}(/|$)|//' THEN RETURN; END IF;
  host := lower(parts[2]);
  uri := replace(FileS3Encode(prefix || pPath || pName), '%2F', '/');
  resource := parts[1] || host || uri;
  RETURN NEXT;
EXCEPTION WHEN character_not_in_repertoire OR untranslatable_character THEN
  RETURN;
END;
$$ LANGUAGE plpgsql IMMUTABLE SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- PutFileToS3 -----------------------------------------------------------------
--------------------------------------------------------------------------------

/**
 * @brief Upload a file to an S3-compatible storage bucket using AWS Signature V4.
 * @param {uuid} pId - File identifier to upload
 * @param {text} pRegion - AWS region override (defaults to registry value)
 * @param {text} pDone - HTTP callback on successful upload
 * @param {text} pFail - HTTP callback on failed upload
 * @param {text} pType - Request type label for the HTTP fetch subsystem
 * @param {text} pMessage - Optional message payload for the HTTP fetch subsystem
 * @return {uuid} - HTTP request identifier returned by http.fetch
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION PutFileToS3 (
  pId               uuid,
  pRegion           text DEFAULT null,
  pDone             text DEFAULT null,
  pFail             text DEFAULT null,
  pType             text DEFAULT null,
  pMessage          text DEFAULT null
) RETURNS           uuid
AS $$
DECLARE
  f                 record;
  target            record;
  prepared          db.file_prepared%ROWTYPE;
  currentDate       timestamp := clock_timestamp() AT TIME ZONE 'UTC';
  vEndpoint         text;
  vAccessKey        text;
  vSecretKey        text;
  vDate             text;
  vHash             text;
  vCanonicalHeaders text;
  vSignedHeaders    text;
  vSignature        text;
  headers           jsonb;
  queueHeaders      jsonb;
  content           bytea;
  job               uuid;
BEGIN
  SELECT type, root, path, name, data, mime INTO f FROM db.file WHERE id = pId FOR SHARE;
  IF NOT FOUND OR f.type NOT IN ('-', 'l') OR CheckFileAccess(pId, B'100') IS NOT TRUE THEN
    RETURN NULL;
  END IF;

  IF f.type = 'l' THEN
    SELECT * INTO prepared FROM db.file_prepared WHERE file = pId;
    IF NOT FOUND THEN RETURN NULL; END IF;
    vHash := prepared.sha256;
  ELSE
    content := coalesce(f.data, ''::bytea);
    vHash := encode(sha256(content), 'hex');
  END IF;

  vEndpoint := RegGetValueString('CURRENT_CONFIG', 'CONFIG\S3', 'Endpoint');
  SELECT * INTO target FROM FileS3Target(vEndpoint, f.path, f.name);
  IF NOT FOUND THEN RETURN NULL; END IF;
  pRegion := coalesce(pRegion, RegGetValueString('CURRENT_CONFIG', 'CONFIG\S3', 'Region'));
  vAccessKey := RegGetValueString('CURRENT_CONFIG', 'CONFIG\S3', 'AccessKey');
  vSecretKey := RegGetValueString('CURRENT_CONFIG', 'CONFIG\S3', 'SecretKey');
  IF pRegion IS NULL OR pRegion !~ '^[a-z0-9-]+$' OR nullif(vAccessKey, '') IS NULL
     OR nullif(vSecretKey, '') IS NULL OR f.mime ~ '[[:cntrl:]]' THEN
    RETURN NULL;
  END IF;

  vDate := to_char(currentDate, 'YYYYMMDD"T"HH24MISS"Z"');
  headers := jsonb_build_object('content-type', regexp_replace(trim(coalesce(f.mime, 'image/png')), ' +', ' ', 'g'),
                                'host', target.host, 'x-amz-content-sha256', vHash,
                                'x-amz-date', vDate, 'x-amz-storage-class', 'STANDARD');
  IF EXISTS (SELECT FROM db.file WHERE id = f.root AND parent IS NULL AND name = 'public') THEN
    headers := headers || jsonb_build_object('x-amz-acl', 'public-read');
  END IF;
  SELECT string_agg(key || ':' || value || E'\n', '' ORDER BY key COLLATE "C"),
         string_agg(key, ';' ORDER BY key COLLATE "C")
    INTO vCanonicalHeaders, vSignedHeaders FROM jsonb_each_text(headers);
  vSignature := generate_aws_signature('PUT', target.uri, NULL, vCanonicalHeaders, vSignedHeaders,
                                       vHash, vSecretKey, pRegion, currentDate);
  headers := headers || jsonb_build_object('Authorization',
    format('AWS4-HMAC-SHA256 Credential=%s/%s/%s/s3/aws4_request, SignedHeaders=%s, Signature=%s',
           vAccessKey, to_char(currentDate, 'YYYYMMDD'), pRegion, vSignedHeaders, vSignature));
  queueHeaders := headers;
  IF f.type = 'l' THEN
    queueHeaders := headers || jsonb_build_object('x-attache-file', '1');
  END IF;
  job := http.fetch(target.resource, 'PUT', queueHeaders, content, pDone, pFail, target.host,
                    pRegion, 'put', pMessage, pType,
                    jsonb_build_object('id', pId, 'endpoint', vEndpoint, 'region', pRegion));
  INSERT INTO db.file_s3_attachment(request, file, relative_path, region, resource, headers, sha256)
    VALUES (job, pId, prepared.relative_path, pRegion, target.resource, headers, vHash);
  RETURN job;
END
$$ LANGUAGE plpgsql
   SECURITY DEFINER
   SET search_path = kernel, pg_temp;
