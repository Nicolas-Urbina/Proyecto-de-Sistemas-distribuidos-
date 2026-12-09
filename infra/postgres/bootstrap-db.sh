#!/bin/sh
set -eu

: "${DB_USER:?DB_USER is required}"
: "${DB_PASSWORD:?DB_PASSWORD is required}"
: "${DB_NAME:?DB_NAME is required}"

export PGPASSWORD="$DB_PASSWORD"

database_exists=$(
    psql --host=postgres-proxy --username="$DB_USER" --dbname=postgres \
        --no-psqlrc --set=ON_ERROR_STOP=1 --set=db_name="$DB_NAME" \
        --no-align --tuples-only <<'SQL'
SELECT 1 FROM pg_database WHERE datname = :'db_name';
SQL
)

if [ "$database_exists" = "1" ]; then
    printf 'Database %s already exists; leaving its schema unchanged.\n' "$DB_NAME"
    exit 0
fi

psql --host=postgres-proxy --username="$DB_USER" --dbname=postgres \
    --no-psqlrc --set=ON_ERROR_STOP=1 --set=db_name="$DB_NAME" <<'SQL'
SELECT format('CREATE DATABASE %I', :'db_name')
WHERE NOT EXISTS (
    SELECT 1 FROM pg_database WHERE datname = :'db_name'
)
\gexec
SQL

psql --host=postgres-proxy --username="$DB_USER" --dbname="$DB_NAME" \
    --no-psqlrc --set=ON_ERROR_STOP=1 --file=/scripts/init.sql
psql --host=postgres-proxy --username="$DB_USER" --dbname="$DB_NAME" \
    --no-psqlrc --set=ON_ERROR_STOP=1 --file=/scripts/partition-transacciones.sql

printf 'Created database %s with the application and partition schemas.\n' "$DB_NAME"
