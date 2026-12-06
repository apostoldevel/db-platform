--------------------------------------------------------------------------------
-- REPORT ----------------------------------------------------------------------
--------------------------------------------------------------------------------

--------------------------------------------------------------------------------
-- rfc_session_list ------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Build the session-list report filter form with group, user, and status selectors.
 * @param {uuid} pForm - Report form identifier
 * @param {json} pParams - Optional preset filters (groupid, status)
 * @return {json} - Form descriptor with group, user, and status select fields
 * @see rpc_session_list
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION report.rfc_session_list (
  pForm         uuid,
  pParams       json default null
) RETURNS       json
AS $$
DECLARE
  r             record;
  l             record;
  g             record;
  u             record;

  fields        jsonb;

  arGroups      json[];
  arUsers       json[];
BEGIN
  fields := json_build_array();

  FOR r IN SELECT * FROM json_to_record(pParams) AS x(groupid uuid, status int)
  LOOP
    r.status := coalesce(r.status, 3);

    FOR g IN
      SELECT id AS value, name AS label
        FROM db.user
       WHERE type = 'G'
       ORDER BY name
    LOOP
      arGroups := array_append(arGroups, row_to_json(g));
    END LOOP;

    IF r.groupId IS NULL THEN
      FOR u IN
        SELECT id AS value, name AS label
          FROM db.user
         WHERE type = 'U'
         ORDER BY name
      LOOP
        arUsers := array_append(arUsers, row_to_json(u));
      END LOOP;
    ELSE
      FOR u IN
        SELECT t.id AS value, t.name AS label
          FROM db.user t INNER JOIN db.member_group mg ON t.id = mg.member
         WHERE t.type = 'U'
           AND mg.userid = r.groupId
         ORDER BY t.name
      LOOP
        arUsers := array_append(arUsers, row_to_json(u));
      END LOOP;
    END IF;

    FOR l IN SELECT code FROM db.locale WHERE id = current_locale()
    LOOP
      IF l.code = 'ru' THEN
        IF array_length(arGroups, 1) = 1 THEN
          fields := fields || jsonb_build_object('type', 'select', 'format', 'uuid', 'key', 'groupid', 'label', 'Группа', 'value', (arGroups[1]::json)->>'value', 'data', arGroups);
        ELSE
          fields := fields || jsonb_build_object('type', 'select', 'format', 'uuid', 'key', 'groupid', 'label', 'Группа', 'data', arGroups, 'mutable', true);
        END IF;

        IF array_length(arUsers, 1) = 1 THEN
          fields := fields || jsonb_build_object('type', 'select', 'format', 'uuid', 'key', 'userid', 'label', 'Пользователь', 'value', (arUsers[1]::json)->>'value', 'data', arUsers);
        ELSE
          fields := fields || jsonb_build_object('type', 'select', 'format', 'uuid', 'key', 'userid', 'label', 'Пользователь', 'data', arUsers, 'mutable', false);
        END IF;

        fields := fields || jsonb_build_object('type', 'select', 'format', 'text', 'key', 'status', 'label', 'Статус', 'value', r.status, 'data', jsonb_build_array(jsonb_build_object('value', 15, 'label', 'Все'), jsonb_build_object('value', 3, 'label', 'Действующие'), jsonb_build_object('value', 1, 'label', 'Открыт'), jsonb_build_object('value', 2, 'label', 'Активен'), jsonb_build_object('value', 4, 'label', 'Заблокирован'), jsonb_build_object('value', 8, 'label', 'Просрочен')));
      ELSE
        IF array_length(arGroups, 1) = 1 THEN
          fields := fields || jsonb_build_object('type', 'select', 'format', 'uuid', 'key', 'groupid', 'label', 'Group', 'value', (arGroups[1]::json)->>'value', 'data', arGroups);
        ELSE
          fields := fields || jsonb_build_object('type', 'select', 'format', 'uuid', 'key', 'groupid', 'label', 'Group', 'data', arGroups, 'mutable', true);
        END IF;

        IF array_length(arUsers, 1) = 1 THEN
          fields := fields || jsonb_build_object('type', 'select', 'format', 'uuid', 'key', 'userid', 'label', 'User', 'value', (arUsers[1]::json)->>'value', 'data', arUsers);
        ELSE
          fields := fields || jsonb_build_object('type', 'select', 'format', 'uuid', 'key', 'userid', 'label', 'User', 'data', arUsers, 'mutable', false);
        END IF;

        fields := fields || jsonb_build_object('type', 'select', 'format', 'text', 'key', 'status', 'label', 'Status', 'value', r.status, 'data', jsonb_build_array(jsonb_build_object('value', 15, 'label', 'All'), jsonb_build_object('value', 3, 'label', 'Enable'), jsonb_build_object('value', 1, 'label', 'Open'), jsonb_build_object('value', 2, 'label', 'Active'), jsonb_build_object('value', 4, 'label', 'Locked'), jsonb_build_object('value', 8, 'label', 'Expired')));
      END IF;
    END LOOP;
  END LOOP;

  RETURN json_build_object('form', pForm, 'fields', fields);
END
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, pg_temp;

--------------------------------------------------------------------------------
-- rpc_session_list ------------------------------------------------------------
--------------------------------------------------------------------------------
/**
 * @brief Generate an HTML and CSV session-list report filtered by group, user, and status.
 * @param {uuid} pReady - Ready-report identifier (receives the output files)
 * @param {jsonb} pForm - Form data with optional groupid, userid, and status bitmask
 * @return {void}
 * @see rfc_session_list
 * @since 1.0.0
 */
CREATE OR REPLACE FUNCTION report.rpc_session_list (
  pReady        uuid,
  pForm         jsonb default null
) RETURNS       void
AS $$
DECLARE
  html_file     bytea;
  csv_file      bytea;

  l             record;
  t             record;

  uGroupId      uuid;
  uUserId       uuid;

  nStatus       int;
  bEmpty        boolean;

  Lines         text[];

  vFormat       text;
  vEmpty        text;
  vHTML         text;
  vCSV          text;

  vMessage      text;
  vContext      text;

  ErrorCode     int;
  ErrorMessage  text;
BEGIN
  uGroupId := pForm->>'groupid';
  uUserId := pForm->>'userid';
  nStatus := pForm->>'status';

  FOR l IN SELECT code FROM db.locale WHERE id = current_locale()
  LOOP
    IF l.code = 'ru' THEN
      vFormat := 'DD.MM.YYYY HH24:MI:SS';
      vEmpty := 'Нет данных';

      Lines[1] := 'Список пользователей';

      IF uGroupId IS NULL THEN
        Lines[2] := 'По всем группам';
      ELSE
        Lines[2] := 'Группа: ' || GetGroupName(uGroupId);
      END IF;

      IF uUserId IS NULL THEN
        Lines[3] := 'Все пользователи';
      ELSE
        Lines[3] := 'Пользователь: ' || GetUserFullName(uUserId);
      END IF;
    ELSE
      vFormat := 'YYYY-MM-YY HH24:MI:SS';
      vEmpty := 'There is no data';

      Lines[1] := 'User list ';

      IF uGroupId IS NULL THEN
        Lines[2] := 'For all groups';
      ELSE
        Lines[2] := 'Group: ' || GetGroupName(uGroupId);
      END IF;

      IF uUserId IS NULL THEN
        Lines[3] := 'For all users';
      ELSE
        Lines[3] := 'User: ' || GetUserFullName(uUserId);
      END IF;
    END IF;

    vCSV := E'session;username;name;email;phone;description;created;updated;host;status\r\n';

    vHTML := E'<!DOCTYPE html>\n';

    vHTML := vHTML || format(E'<html lang="%s">\n', l.code);
    vHTML := vHTML || ReportHeadHTML(Lines[1]);

    vHTML := vHTML || E'<body>\n';
    vHTML := vHTML || E'<div class="report-header report-font-size">\n';

    vHTML := vHTML || E'  <div class="text-center">\n';

    vHTML := vHTML || E'    <h2 class="mb-3">' || ReportEscapeHTML(Lines[1]) || E'</h2>\n';
    vHTML := vHTML || E'    <h4 class="mb-3">' || ReportEscapeHTML(Lines[2]) || E'</h4>\n';
    vHTML := vHTML || E'    <h4 class="mb-3">' || ReportEscapeHTML(Lines[3]) || E'</h4>\n';

    vHTML := vHTML || E'  </div>\n';

    vHTML := vHTML || E'  <div class="table-responsive">\n';

    vHTML := vHTML || E'  <table class="table table-bordered">\n';
    vHTML := vHTML || E'    <thead class="thead-light">\n';

    IF l.code = 'ru' THEN
      vHTML := vHTML || E'      <tr class="text-center">\n';
      vHTML := vHTML || E'        <th style="width: 10%!important;">Сессия</th>\n';
      vHTML := vHTML || E'        <th style="width: 10%!important;">Пользователь</th>\n';
      vHTML := vHTML || E'        <th style="width: 10%!important;">Имя</th>\n';
      vHTML := vHTML || E'        <th style="width: 10%!important;">Почтовый адрес</th>\n';
      vHTML := vHTML || E'        <th style="width: 10%!important;">Телефон</th>\n';
      vHTML := vHTML || E'        <th style="width: 10%!important;">Описание</th>\n';
      vHTML := vHTML || E'        <th style="width: 10%!important;">Дата создания</th>\n';
      vHTML := vHTML || E'        <th style="width: 10%!important;">Дата обновления</th>\n';
      vHTML := vHTML || E'        <th style="width: 10%!important;">Хост</th>\n';
      vHTML := vHTML || E'        <th style="width: 10%!important;">Статус</th>\n';
      vHTML := vHTML || E'      </tr>\n';
    ELSE
      vHTML := vHTML || E'      <tr class="text-center">\n';
      vHTML := vHTML || E'        <th style="width: 10%!important;">Session</th>\n';
      vHTML := vHTML || E'        <th style="width: 10%!important;">Username</th>\n';
      vHTML := vHTML || E'        <th style="width: 10%!important;">Name</th>\n';
      vHTML := vHTML || E'        <th style="width: 10%!important;">Email</th>\n';
      vHTML := vHTML || E'        <th style="width: 10%!important;">Phone</th>\n';
      vHTML := vHTML || E'        <th style="width: 10%!important;">Description</th>\n';
      vHTML := vHTML || E'        <th style="width: 10%!important;">Created</th>\n';
      vHTML := vHTML || E'        <th style="width: 10%!important;">Updated</th>\n';
      vHTML := vHTML || E'        <th style="width: 10%!important;">Host</th>\n';
      vHTML := vHTML || E'        <th style="width: 10%!important;">Status</th>\n';
      vHTML := vHTML || E'      </tr>\n';
    END IF;

    vHTML := vHTML || E'    </thead>\n';
    vHTML := vHTML || E'    </tbody>\n';

    bEmpty := true;

    IF uGroupId IS NULL THEN
      FOR t IN
        SELECT SubStr(s.code, 1, 8) || '...' || SubStr(s.code, 32, 8) AS code, s.host, s.created, s.updated, u.status, u.username, u.name, u.email, u.email_verified, u.phone, u.phone_verified, u.statustext, u,description
          FROM db.session s INNER JOIN users u ON s.userid = u.id AND u.scope = current_scope()
         WHERE u.id = coalesce(uUserId, u.id)
           AND u.status & nStatus != 0
         ORDER BY u.name
         LIMIT 500
      LOOP
        bEmpty := false;

        vHTML := vHTML || E'        <tr class="text-center">\n';

        vHTML := vHTML || format(E'          <td style="width: 10%%!important;">%s</td>\n', ReportEscapeHTML(t.code::text));
        vHTML := vHTML || format(E'          <td style="width: 10%%!important;">%s</td>\n', ReportEscapeHTML(t.username::text));
        vHTML := vHTML || format(E'          <td style="width: 10%%!important;">%s</td>\n', ReportEscapeHTML(t.name::text));

        IF t.email_verified THEN
          vHTML := vHTML || format(E'          <td style="width: 10%%!important; color: green;">%s</td>\n', ReportEscapeHTML(t.email::text));
        ELSE
          vHTML := vHTML || format(E'          <td style="width: 10%%!important; color: red;">%s</td>\n', ReportEscapeHTML(t.email::text));
        END IF;

        IF t.phone_verified THEN
          vHTML := vHTML || format(E'          <td style="width: 10%%!important; color: green;">%s</td>\n', ReportEscapeHTML(t.phone::text));
        ELSE
          vHTML := vHTML || format(E'          <td style="width: 10%%!important; color: red;">%s</td>\n', ReportEscapeHTML(t.phone::text));
        END IF;

        vHTML := vHTML || format(E'          <td style="width: 10%%!important;">%s</td>\n', ReportEscapeHTML(t.description::text));
        vHTML := vHTML || format(E'          <td style="width: 10%%!important;">%s</td>\n', ReportEscapeHTML(DateToStr(t.created, vFormat)::text));
        vHTML := vHTML || format(E'          <td style="width: 10%%!important;">%s</td>\n', ReportEscapeHTML(DateToStr(t.updated, vFormat)::text));
        vHTML := vHTML || format(E'          <td style="width: 10%%!important;">%s</td>\n', ReportEscapeHTML(t.host::text));
        vHTML := vHTML || format(E'          <td style="width: 10%%!important;">%s</td>\n', ReportEscapeHTML(t.statustext::text));

        vHTML := vHTML || E'        </tr>\n';

        vCSV := vCSV || format(E'%s;', t.code);
        vCSV := vCSV || format(E'%s;', t.username);
        vCSV := vCSV || format(E'"%s";', replace(t.name, '\', '\\'));
        vCSV := vCSV || format(E'%s;', t.email);
        vCSV := vCSV || format(E'%s;', t.phone);
        vCSV := vCSV || format('"%s";', coalesce(replace(t.description, '\', '\\'), ''));
        vCSV := vCSV || format(E'%s;', DateToStr(t.created, vFormat));
        vCSV := vCSV || format(E'%s;', DateToStr(t.updated, vFormat));
        vCSV := vCSV || format(E'%s;', t.host);
        vCSV := vCSV || format(E'%s\r\n', t.statustext);
      END LOOP;
    ELSE
      FOR t IN
        SELECT SubStr(s.code, 1, 8) || '...' || SubStr(s.code, 32, 8) AS code, s.host, s.created, s.updated, u.status, u.username, u.name, u.email, u.email_verified, u.phone, u.phone_verified, u.statustext, u,description
          FROM db.session s INNER JOIN users u ON s.userid = u.id AND u.scope = current_scope()
                            INNER JOIN db.member_group mg ON u.id = mg.member AND mg.userid = coalesce(uGroupId, mg.userid)
         WHERE u.id = coalesce(uUserId, u.id)
           AND u.status & nStatus != 0
         ORDER BY u.name
         LIMIT 500
      LOOP
        bEmpty := false;

        vHTML := vHTML || E'        <tr class="text-center">\n';

        vHTML := vHTML || format(E'          <td style="width: 10%%!important;">%s</td>\n', ReportEscapeHTML(t.code::text));
        vHTML := vHTML || format(E'          <td style="width: 10%%!important;">%s</td>\n', ReportEscapeHTML(t.username::text));
        vHTML := vHTML || format(E'          <td style="width: 10%%!important;">%s</td>\n', ReportEscapeHTML(t.name::text));

        IF t.email_verified THEN
          vHTML := vHTML || format(E'          <td style="width: 10%%!important; color: green;">%s</td>\n', ReportEscapeHTML(t.email::text));
        ELSE
          vHTML := vHTML || format(E'          <td style="width: 10%%!important; color: red;">%s</td>\n', ReportEscapeHTML(t.email::text));
        END IF;

        IF t.phone_verified THEN
          vHTML := vHTML || format(E'          <td style="width: 10%%!important; color: green;">%s</td>\n', ReportEscapeHTML(t.phone::text));
        ELSE
          vHTML := vHTML || format(E'          <td style="width: 10%%!important; color: red;">%s</td>\n', ReportEscapeHTML(t.phone::text));
        END IF;

        vHTML := vHTML || format(E'          <td style="width: 10%%!important;">%s</td>\n', ReportEscapeHTML(t.description::text));
        vHTML := vHTML || format(E'          <td style="width: 10%%!important;">%s</td>\n', ReportEscapeHTML(DateToStr(t.created, vFormat)::text));
        vHTML := vHTML || format(E'          <td style="width: 10%%!important;">%s</td>\n', ReportEscapeHTML(DateToStr(t.updated, vFormat)::text));
        vHTML := vHTML || format(E'          <td style="width: 10%%!important;">%s</td>\n', ReportEscapeHTML(t.host::text));
        vHTML := vHTML || format(E'          <td style="width: 10%%!important;">%s</td>\n', ReportEscapeHTML(t.statustext::text));

        vHTML := vHTML || E'        </tr>\n';

        vCSV := vCSV || format(E'%s;', t.code);
        vCSV := vCSV || format(E'%s;', t.username);
        vCSV := vCSV || format(E'"%s";', replace(t.name, '\', '\\'));
        vCSV := vCSV || format(E'%s;', t.email);
        vCSV := vCSV || format(E'%s;', t.phone);
        vCSV := vCSV || format('"%s";', coalesce(replace(t.description, '\', '\\'), ''));
        vCSV := vCSV || format(E'%s;', DateToStr(t.created, vFormat));
        vCSV := vCSV || format(E'%s;', DateToStr(t.updated, vFormat));
        vCSV := vCSV || format(E'%s;', t.host);
        vCSV := vCSV || format(E'%s\r\n', t.statustext);
      END LOOP;
    END IF;

    IF bEmpty THEN
      IF l.code = 'ru' THEN
        vHTML := vHTML || E'        <tr class="text-center">\n';
        vHTML := vHTML || E'          <th colspan="11" scope="col">Нет данных</th>\n';
        vHTML := vHTML || E'        </tr>\n';
      ELSE
        vHTML := vHTML || E'        <tr class="text-center">\n';
        vHTML := vHTML || E'          <th colspan="11" scope="col">No data</th>\n';
        vHTML := vHTML || E'        </tr>\n';
      END IF;
    END IF;

    vHTML := vHTML || E'      </tbody>\n';
    vHTML := vHTML || E'    </table>\n';
    vHTML := vHTML || E'  </div>\n';

    vHTML := vHTML || E'</div>\n';
    vHTML := vHTML || E'</body>\n';
    vHTML := vHTML || E'</html>\n';
  END LOOP;

  html_file := convert_to(vHTML, 'utf8');
  csv_file := convert_to(vCSV, 'utf8');

  PERFORM SetObjectFile(pReady, null, 'index.html', null, length(html_file), localtimestamp, html_file, encode(digest(html_file, 'md5'), 'hex'), Lines[1], 'data:text/html;base64,');
  PERFORM SetObjectFile(pReady, null, format('session_%s.csv', DateToStr(Now(), 'YYYYMMDD_HH24MISS')), null, length(csv_file), localtimestamp, csv_file, encode(digest(csv_file, 'md5'), 'hex'), Lines[1], 'data:text/plain;base64,');

  PERFORM DoAction(pReady, 'complete');
EXCEPTION
WHEN others THEN
  GET STACKED DIAGNOSTICS vMessage = MESSAGE_TEXT, vContext = PG_EXCEPTION_CONTEXT;

  PERFORM SetErrorMessage(vMessage);

  SELECT * INTO ErrorCode, ErrorMessage FROM ParseMessage(vMessage);

  PERFORM WriteToEventLog('E', ErrorCode, 'exception', 'error', ErrorMessage, pReady);
  PERFORM WriteToEventLog('D', ErrorCode, 'exception', 'context', vContext, pReady);

  PERFORM DoAction(pReady, 'fail');

  vHTML := ReportErrorHTML(ErrorCode, ReportEscapeHTML(ErrorMessage), ReportEscapeHTML(vContext));

  PERFORM SetObjectFile(pReady, null, 'index.html', null, length(vHTML), localtimestamp, convert_to(vHTML, getdatabaseencoding()), encode(digest(vHTML, 'md5'), 'hex'), 'exception', 'data:text/html;base64,');
END
$$ LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path = kernel, public, pg_temp;
