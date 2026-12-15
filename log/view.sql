--------------------------------------------------------------------------------
-- VIEW EventLog ---------------------------------------------------------------
--------------------------------------------------------------------------------

CREATE OR REPLACE VIEW EventLog (Id, Type, TypeName, DateTime, TimeStamp, UserName,
  Session, Code, Scope, Event, Text, Category, Object
)
AS
  SELECT id, type,
         CASE
         WHEN type = 'M' THEN 'Message'
         WHEN type = 'W' THEN 'Warning'
         WHEN type = 'E' THEN 'Error'
         WHEN type = 'D' THEN 'Debug'
         END,
         datetime, timestamp, username, NULL::char(40), code, scope, event, text, category, object
    FROM db.log;

COMMENT ON COLUMN EventLog.Session IS 'Always empty: the session code is not a readable property of a log entry. The column stays so that the row shape of the dependent views does not change.';

GRANT SELECT ON EventLog TO administrator;
