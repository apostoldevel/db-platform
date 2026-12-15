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
         datetime, timestamp, username, NULL::char(40), code, scope, event,
         -- Normalize the display text of matching platform events.
         CASE WHEN (code IN (6001, 6002) AND scope = 'admin' AND event IN ('phone_mismatch', 'phone_abuse'))
                OR (code IN (5001, 5002, 5003) AND scope IS NULL AND event = 'session' AND text LIKE 'LeaveSystemContext:%')
              THEN regexp_replace(text, '([Ss]ession) "[0-9A-Za-z]{40}"', '\1', 'g')
              ELSE text END,
         category, object
    FROM db.log;

COMMENT ON COLUMN EventLog.Session IS 'Not populated. The column stays so that the row shape of the dependent views does not change.';

GRANT SELECT ON EventLog TO administrator;
