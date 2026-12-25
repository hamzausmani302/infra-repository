#!/bin/bash
# Creates one database and one owner role per service, so that no service can
# read another one's data. PostgreSQL runs this only when its data directory is
# empty; to add a database later, run the same statements by hand.
#
# DATABASES is a space-separated list of database:role:PASSWORD_VARIABLE.
set -e

for entry in $DATABASES; do
  IFS=: read -r db_name db_role password_var <<< "$entry"

  if [ -z "${!password_var}" ]; then
    echo "$password_var is empty, cannot create $db_role" >&2
    exit 1
  fi

  psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname postgres \
    -v db_name="$db_name" -v db_role="$db_role" -v db_password="${!password_var}" <<'SQL'
CREATE ROLE :"db_role" LOGIN PASSWORD :'db_password';
CREATE DATABASE :"db_name" OWNER :"db_role";
REVOKE CONNECT ON DATABASE :"db_name" FROM PUBLIC;
SQL
done
