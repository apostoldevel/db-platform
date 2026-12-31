-- Run as kernel on a disposable database. Each case has its own account.
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL plpgsql.check_asserts = on;
DO $$
DECLARE
  vCase text;
  vName text;
  uId uuid;
  uOffice uuid;
  vHost inet;
  nErrors integer := 0;
  vKey text := 'CONFIG\Security\SignIn';
BEGIN
  FOREACH vCase IN ARRAY ARRAY['IPv4','IPv6','mapped','distinct','reset','office','missing','global','whitelist','window','limits','steps'] LOOP
    BEGIN
      vName := 'network_' || lower(vCase);
      uId := CreateUser(vName, 'right-password', 'network test', pPasswordChange => false);
      vHost := CASE vCase WHEN 'IPv6' THEN '2001:db8:1::1'::inet
                          WHEN 'office' THEN '198.51.100.50'::inet
                          WHEN 'mapped' THEN '::ffff:192.0.2.1'::inet
                          WHEN 'distinct' THEN '::ffff:192.0.2.1'::inet
                          WHEN 'missing' THEN null ELSE '192.0.2.1'::inet END;
      PERFORM RegSetValueInteger('CURRENT_CONFIG', vKey, 'Failures', CASE WHEN vCase = 'office' THEN 20 ELSE 0 END);
      IF vCase = 'office' THEN
        FOR i IN 1..5 LOOP
          uOffice := CreateUser(vName || i, 'right-password', 'office', pPasswordChange => false);
          PERFORM SignIn(CreateSystemOAuth2(), vName || i, 'wrong', 'test', vHost);
          ASSERT (SELECT failures FROM db.signin_failure WHERE userid = uOffice) = 1;
        END LOOP;
        FOR i IN 1..5 LOOP
          ASSERT SignIn(CreateSystemOAuth2(), vName || i, 'right-password', 'test', vHost) IS NOT NULL;
        END LOOP;
        ASSERT SignIn(CreateSystemOAuth2(), vName, 'right-password', 'test', vHost) IS NOT NULL;
      ELSIF vCase IN ('global','window','whitelist') THEN
        IF vCase = 'whitelist' THEN
          PERFORM RegSetValueInteger('CURRENT_CONFIG', vKey, 'Failures', 20);
          PERFORM RegSetValueString('CURRENT_CONFIG', vKey, 'Whitelist', '192.0.2.0/24');
        END IF;
        FOR i IN 1..100 LOOP
          PERFORM SignIn(CreateSystemOAuth2(), vName, 'wrong', 'test', CASE WHEN vCase = 'whitelist' THEN vHost ELSE vHost + i END);
          ASSERT GetErrorReason() = 'wrong_password', format('expected check %s', i);
          IF i = 99 AND vCase = 'window' THEN
            UPDATE db.signin_failure SET attempts = ARRAY[now() - interval '61 minutes'] WHERE userid = uId;
          END IF;
        END LOOP;
        IF vCase = 'window' THEN
          ASSERT SignIn(CreateSystemOAuth2(), vName, 'right-password', 'test', '198.51.100.1') IS NOT NULL;
        ELSE
          ASSERT (SELECT lock_date FROM db.user WHERE id = uId) = now() + interval '1 hour';
          ASSERT SignIn(CreateSystemOAuth2(), vName, 'right-password', 'test', '198.51.100.1') IS NULL;
        END IF;
        PERFORM RegSetValueString('CURRENT_CONFIG', vKey, 'Whitelist', '');
      ELSIF vCase = 'limits' THEN
        PERFORM RegSetValueInteger('CURRENT_CONFIG', vKey, 'AccountFailures', 3);
        PERFORM RegSetValueInteger('CURRENT_CONFIG', vKey, 'AccountBlockMinutes', 7);
        PERFORM RegSetValueInteger('CURRENT_CONFIG', vKey, 'AccountWindowMinutes', 10);
        PERFORM SignIn(CreateSystemOAuth2(), vName, 'wrong', 'test', vHost);
        UPDATE db.signin_failure SET attempts = ARRAY[now() - interval '11 minutes'] WHERE userid = uId;
        PERFORM SignIn(CreateSystemOAuth2(), vName, 'wrong', 'test', null);
        PERFORM SignIn(CreateSystemOAuth2(), vName, 'wrong', 'test', vHost + 1);
        ASSERT SignIn(CreateSystemOAuth2(), vName, 'right-password', 'test', vHost + 2) IS NOT NULL;
        PERFORM SignIn(CreateSystemOAuth2(), vName, 'wrong', 'test', null);
        ASSERT (SELECT lock_date FROM db.user WHERE id = uId) = now() + interval '7 minutes';
        ASSERT SignIn(CreateSystemOAuth2(), vName, 'right-password', 'test', null) IS NULL;
        PERFORM RegSetValueInteger('CURRENT_CONFIG', vKey, 'AccountFailures', 100);
      ELSIF vCase = 'steps' THEN
        PERFORM RegSetValueInteger('CURRENT_CONFIG', vKey, 'NetworkFailures', 2);
        FOR i IN 1..10 LOOP
          PERFORM SetErrorReason('wrong_password');
          PERFORM SignInFailed(vName, vHost, 'checked');
          IF i % 2 = 0 THEN
            ASSERT (SELECT locked_until FROM db.signin_failure WHERE userid = uId) =
                   now() + (ARRAY[1,5,25,120,600])[i/2] * interval '1 minute';
          END IF;
        END LOOP;
      ELSE
        FOR i IN 1..5 LOOP
          PERFORM SignIn(CreateSystemOAuth2(), vName, 'wrong', 'test', vHost);
        END LOOP;
        IF vCase = 'missing' THEN
          ASSERT SignIn(CreateSystemOAuth2(), vName, 'right-password', 'test', null) IS NOT NULL;
          ASSERT NOT EXISTS (SELECT FROM db.signin_failure WHERE userid = uId AND network IS NOT NULL);
        ELSE
          ASSERT SignIn(CreateSystemOAuth2(), vName, 'right-password', 'test',
                        CASE WHEN vCase = 'IPv6' THEN '2001:db8:1::2'::inet ELSE '192.0.2.1'::inet END) IS NULL;
          ASSERT SignIn(CreateSystemOAuth2(), vName, 'right-password', 'test',
                        CASE vCase WHEN 'IPv6' THEN '2001:db8:1:1::1'::inet WHEN 'distinct' THEN '::ffff:192.0.2.2'::inet
                        ELSE '192.0.2.2'::inet END) IS NOT NULL, 'second network';
          ASSERT SignIn(CreateSystemOAuth2(), vName, 'right-password', 'test', vHost) IS NULL;
          IF vCase = 'reset' THEN
            UPDATE db.signin_failure SET locked_until = null WHERE userid = uId;
            ASSERT SignIn(CreateSystemOAuth2(), vName, 'right-password', 'test', vHost) IS NOT NULL;
            ASSERT NOT EXISTS (SELECT FROM db.signin_failure WHERE userid = uId);
          END IF;
        END IF;
      END IF;
      RAISE NOTICE 'ok %', vCase;
    EXCEPTION WHEN assert_failure OR undefined_table THEN
      RAISE NOTICE 'FAIL % %', vCase, SQLERRM;
      nErrors := nErrors + 1;
    END;
  END LOOP;
  ASSERT nErrors = 0, format('%s cases failed', nErrors);
END;
$$;
ROLLBACK;
