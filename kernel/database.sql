SELECT pg_terminate_backend(pg_stat_activity.pid) FROM pg_stat_activity WHERE pg_stat_activity.datname = :'dbname' AND pid <> pg_backend_pid();

SELECT format('DROP DATABASE %I', datname) FROM pg_database WHERE datname = :'dbname' \gexec

CREATE DATABASE :dbname
  WITH TEMPLATE = template0
       ENCODING = 'UTF8';

ALTER DATABASE :dbname OWNER TO kernel;
GRANT ALL PRIVILEGES ON DATABASE :dbname TO kernel;

GRANT CONNECT ON DATABASE :dbname TO administrator;
