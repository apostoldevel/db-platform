--------------------------------------------------------------------------------
-- P00000060 -------------------------------------------------------------------
--------------------------------------------------------------------------------
-- N-1: expand; old binary: unchanged, no transport module reads the journal, http.fetch or api.session.
--
-- The API journal shows a digest of the session code instead of the code;
-- http.fetch and the rows of api.session are granted to administrator only.
--
-- The grants are the text of http/view.sql and admin/api.sql, which update.psql
-- re-runs; they are repeated here so that the patch alone is complete.
--
-- The view apiLog keeps its columns and their types; only the expression of
-- Session changes: the first 40 hex digits of sha256(code). The text is the text
-- of api/log.sql (update.psql does not reload log.sql -- hence this patch).
-- Kernel phase, no \connect, no session, repeatable.
--------------------------------------------------------------------------------

CREATE OR REPLACE VIEW apiLog (Id, DateTime, su, Session, UserName,
  Path, JSON, Nonce, NonceTime, Signature, RunTime, EventId, Error)
AS
  SELECT id, datetime, su, left(encode(sha256(convert_to(session, 'utf8')), 'hex'), 40)::char(40), username,
         path, json, nonce, to_timestamp(nonce / 1000000), signature,
         round(extract(second from runtime)::numeric, 3), eventid, null
    FROM db.api_log;

GRANT SELECT ON apiLog TO administrator;

REVOKE ALL ON http.fetch FROM public, daemon, apibot;
GRANT SELECT ON http.fetch TO administrator;
GRANT SELECT (state, status, error, dateStart, resource) ON http.fetch TO daemon;

REVOKE ALL ON api.session FROM apibot;

REVOKE ALL ON FUNCTION api.session(uuid, text) FROM public;
REVOKE ALL ON FUNCTION api.get_session(varchar) FROM public;
REVOKE ALL ON FUNCTION api.count_session(jsonb, jsonb) FROM public;
REVOKE ALL ON FUNCTION api.list_session(jsonb, jsonb, integer, integer, jsonb) FROM public;
GRANT EXECUTE ON FUNCTION api.session(uuid, text) TO administrator;
GRANT EXECUTE ON FUNCTION api.get_session(varchar) TO administrator;
GRANT EXECUTE ON FUNCTION api.count_session(jsonb, jsonb) TO administrator;
GRANT EXECUTE ON FUNCTION api.list_session(jsonb, jsonb, integer, integer, jsonb) TO administrator;
