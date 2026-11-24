--------------------------------------------------------------------------------
-- VIEW Object -----------------------------------------------------------------
--------------------------------------------------------------------------------

CREATE OR REPLACE VIEW Object (Id, Parent,
  Entity, EntityCode, EntityName,
  Class, ClassCode, ClassLabel,
  Type, TypeCode, TypeName, TypeDescription,
  Label, Text,
  StateType, StateTypeCode, StateTypeName,
  State, StateCode, StateLabel, LastUpdate,
  Owner, OwnerCode, OwnerName, Created,
  Oper, OperCode, OperName, OperDate,
  Scope, ScopeCode, ScopeName, ScopeDescription
) AS
  SELECT o.id, o.parent,
         o.entity, e.code, et.name,
         o.class, c.code, ct.label,
         o.type, y.code, ty.name, ty.description,
         ot.label, ot.text,
         o.state_type, st.code, stt.name,
         o.state, s.code, sst.label, o.udate,
         o.owner, w.username, w.name, o.pdate,
         o.oper, u.username, u.name, o.ldate,
         o.scope, sc.code, sc.name, sc.description
    FROM db.object o  LEFT JOIN db.object_text      ot ON ot.object = o.id AND ot.locale = current_locale()
                     INNER JOIN db.entity            e ON o.entity = e.id
                      LEFT JOIN db.entity_text      et ON et.entity = e.id AND et.locale = current_locale()
                     INNER JOIN db.class_tree        c ON o.class = c.id
                      LEFT JOIN db.class_text       ct ON ct.class = c.id AND ct.locale = current_locale()
                     INNER JOIN db.type              y ON o.type = y.id
                      LEFT JOIN db.type_text        ty ON ty.type = y.id AND ty.locale = current_locale()
                     INNER JOIN db.state_type       st ON o.state_type = st.id
                      LEFT JOIN db.state_type_text stt ON stt.type = st.id AND stt.locale = current_locale()
                     INNER JOIN db.state             s ON o.state = s.id
                      LEFT JOIN db.state_text      sst ON sst.state = s.id AND sst.locale = current_locale()
                     INNER JOIN db.user              w ON o.owner = w.id
                     INNER JOIN db.user              u ON o.oper = u.id
                     INNER JOIN db.scope            sc ON o.scope = sc.id;

GRANT SELECT ON Object TO administrator;

--------------------------------------------------------------------------------
-- AccessObject ----------------------------------------------------------------
--------------------------------------------------------------------------------
-- The objects the session may read on the generic road (api.object, the
-- object list of api.sql, api.search): the select bit in db.aou, the scope,
-- and, for a document, its area in DocumentAreaTree of the session — the same
-- bound every Document view applies. Class-level masks put an aou row of every
-- role group on every object of the class, so db.aou alone does not separate
-- the areas.
--
-- This is the bootstrap form: db.document and DocumentAreaTree belong to the
-- document module, which create.psql and update.psql load after this file, so
-- the area is asked through CheckObjectArea (plpgsql, resolved when called).
-- entity/object/document/view.sql replaces the view with the set-based form of
-- the same rows. Keep the two forms equal.
--------------------------------------------------------------------------------

CREATE OR REPLACE VIEW AccessObject
AS
WITH _membergroup AS (
  SELECT current_userid() AS userid UNION SELECT userid FROM db.member_group WHERE member = current_userid()
) SELECT a.object
    FROM db.aou a INNER JOIN _membergroup m ON a.userid = m.userid
                  INNER JOIN db.object    o ON a.object = o.id
   WHERE o.scope = current_scope()
   GROUP BY a.object
  HAVING (bit_or(a.allow) & ~bit_or(a.deny)) & B'100' = B'100'
     AND CheckObjectArea(a.object);

GRANT SELECT ON AccessObject TO administrator;

--------------------------------------------------------------------------------
-- VIEW ObjectMembers ----------------------------------------------------------
--------------------------------------------------------------------------------

CREATE OR REPLACE VIEW ObjectMembers
AS
  SELECT object, userid, deny::int, allow::int, mask::int, u.type, username, name, description
    FROM db.aou a INNER JOIN db.user u ON u.id = a.userid;

GRANT SELECT ON ObjectMembers TO administrator;

--------------------------------------------------------------------------------
-- VIEW ObjectState ------------------------------------------------------------
--------------------------------------------------------------------------------

CREATE OR REPLACE VIEW ObjectState (Id, Object, Class,
  State, StateTypeCode, StateTypeName, StateCode, StateLabel,
  ValidFromDate, validToDate
)
AS
  SELECT o.id, o.object, s.class, o.state, s.typecode, s.typename, s.code, s.label,
         o.validFromDate, o.validToDate
    FROM db.object_state o INNER JOIN State s ON s.id = o.state;

GRANT SELECT ON ObjectState TO administrator;

--------------------------------------------------------------------------------
-- ObjectGroup -----------------------------------------------------------------
--------------------------------------------------------------------------------

CREATE OR REPLACE VIEW ObjectGroup
AS
  SELECT *
    FROM db.object_group g INNER JOIN db.profile p ON g.owner = p.userid AND p.scope = current_scope()
   WHERE g.owner = current_userid();

GRANT SELECT ON ObjectGroup TO administrator;

--------------------------------------------------------------------------------
-- ObjectGroupMember -----------------------------------------------------------
--------------------------------------------------------------------------------

CREATE OR REPLACE VIEW ObjectGroupMember (GId, Object, Code, Name, Description)
AS
  SELECT m.gid, m.object, g.code, g.name, g.description
    FROM db.object_group_member m INNER JOIN ObjectGroup g ON g.id = m.gid;

GRANT SELECT ON ObjectGroupMember TO administrator;

--------------------------------------------------------------------------------
-- VIEW ObjectLink -------------------------------------------------------------
--------------------------------------------------------------------------------

CREATE OR REPLACE VIEW ObjectLink
AS
  SELECT * FROM db.object_link;

GRANT SELECT ON ObjectLink TO administrator;

--------------------------------------------------------------------------------
-- VIEW ObjectFile -------------------------------------------------------------
--------------------------------------------------------------------------------

CREATE OR REPLACE VIEW ObjectFile (Object, File, Label, Owner, OwnerCode, OwnerName,
    Name, Path, Size, Date, Link, Hash, Text, Type, Loaded, Picture
)
AS
    SELECT t.object, t.file, ot.label, f.owner, u.username, u.name,
           f.name, f.path, f.size, f.date,
           f.url, f.hash, f.text, f.mime, t.updated, p.picture
      FROM db.object_file t INNER JOIN db.object_text ot ON t.object = ot.object AND ot.locale = current_locale()
                            INNER JOIN db.file         f ON f.id = t.file
                            INNER JOIN db.user         u ON u.id = f.owner
                            INNER JOIN db.profile      p ON u.id = p.userid AND p.scope = current_scope();

GRANT SELECT ON ObjectFile TO administrator;

--------------------------------------------------------------------------------
-- VIEW ObjectFileData ---------------------------------------------------------
--------------------------------------------------------------------------------

CREATE OR REPLACE VIEW ObjectFileData (Object, File, Label, Owner, OwnerCode, OwnerName,
    Name, Path, Size, Date, Data, Link, Hash, Text, Type, Loaded, Picture
)
AS
    SELECT t.object, t.file, ot.label, f.owner, u.username, u.name,
           f.name, f.path, f.size, f.date, encode(f.data, 'base64'),
           f.url, f.hash, f.text, f.mime, t.updated, p.picture
      FROM db.object_file t INNER JOIN db.object_text ot ON t.object = ot.object AND ot.locale = current_locale()
                            INNER JOIN db.file         f ON f.id = t.file
                            INNER JOIN db.user         u ON u.id = f.owner
                            INNER JOIN db.profile      p ON u.id = p.userid AND p.scope = current_scope();

GRANT SELECT ON ObjectFileData TO administrator;

--------------------------------------------------------------------------------
-- VIEW ObjectData -------------------------------------------------------------
--------------------------------------------------------------------------------

CREATE OR REPLACE VIEW ObjectData
AS
  SELECT * FROM db.object_data;

GRANT SELECT ON ObjectData TO administrator;

--------------------------------------------------------------------------------
-- VIEW ObjectCoordinates ------------------------------------------------------
--------------------------------------------------------------------------------

CREATE OR REPLACE VIEW ObjectCoordinates
AS
  SELECT oc.id, oc.object,
         o.entity, o.entitycode, o.entityname,
         o.class, o.classcode, o.classlabel,
         o.type, o.typecode, o.typename, o.typedescription,
         oc.code, oc.latitude, oc.longitude, oc.accuracy,
         oc.label, oc.description, oc.data, oc.validfromdate, oc.validtodate
    FROM db.object_coordinates oc INNER JOIN Object o ON oc.object = o.id;

GRANT SELECT ON ObjectCoordinates TO administrator;

--------------------------------------------------------------------------------
-- VIEW AOU --------------------------------------------------------------------
--------------------------------------------------------------------------------

CREATE OR REPLACE VIEW AOU
AS
  SELECT a.object,
         o.entity, o.entitycode, o.entityname,
         o.class, o.classcode, o.classlabel,
         o.type, o.typecode, o.typename, o.typedescription,
         o.label, o.text,
         o.statetype, o.statetypecode, o.statetypename,
         o.state, o.statecode, o.statelabel, o.lastupdate,
         o.owner, o.ownercode, o.ownername, o.created,
         o.oper, o.opercode, o.opername, o.operdate,
         a.userid, u.type AS role, u.username, u.name, u.description,
         a.deny, a.allow, a.mask
    FROM db.aou a INNER JOIN Object  o ON a.object = o.id
                  INNER JOIN db.user u ON a.userid = u.id;

GRANT SELECT ON AOU TO administrator;