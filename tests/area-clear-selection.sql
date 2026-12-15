-- Run as kernel on a disposable, initialized database.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL search_path = kernel, public, pg_temp;
SET LOCAL plpgsql.check_asserts = on;

DO $$
DECLARE
  client text := oauth2_system_client_id();
  current_area uuid;
  expired_area uuid;
  removed integer;
  before_total integer;
BEGIN
  ASSERT SignIn(CreateSystemOAuth2(), client,
                (SELECT secret FROM oauth2.audience WHERE code = client)) IS NOT NULL;

  current_area  := api.add_area(NULL, NULL, current_scope(), 'clear-current-' || gen_random_uuid(), 'Current');
  expired_area  := api.add_area(NULL, NULL, current_scope(), 'clear-expired-' || gen_random_uuid(), 'Expired');
  UPDATE db.area SET validtodate = Now() - interval '1 day' WHERE id = expired_area;
  UPDATE db.area SET validtodate = Now() + interval '1 day' WHERE id = current_area;

  -- Areas that are valid and have no documents are many on a fresh base: all of them must stay.
  SELECT count(*) INTO before_total FROM db.area WHERE validtodate > Now();
  ASSERT before_total >= 1;

  removed := api.clear_area();

  ASSERT EXISTS (SELECT 1 FROM db.area WHERE id = current_area), 'a current area must stay';
  ASSERT (SELECT count(*) FROM db.area WHERE validtodate > Now()) = before_total, 'no current area may be removed';
  ASSERT NOT EXISTS (SELECT 1 FROM db.area WHERE id = expired_area), 'an expired area without documents must go';
  ASSERT removed >= 1;
END;
$$;

ROLLBACK;
