#!/usr/bin/env bash
set -Eeuo pipefail

if [[ $# -ne 1 ]]; then
    printf 'Usage: %s /absolute/path/to/verified-backup.dump\n' "$0" >&2
    exit 2
fi

if [[ ${MIGRATION_MAINTENANCE:-} != 1 ]]; then
    printf 'Stop application writes first, then set MIGRATION_MAINTENANCE=1.\n' >&2
    exit 1
fi

backup=$1
[[ -f "$backup" && -s "$backup" ]] || { echo "Backup archive is missing or empty." >&2; exit 1; }
checksum="$backup.sha256"
[[ -f "$checksum" ]] || { echo "Backup checksum file is missing." >&2; exit 1; }
backup_dir=$(cd -- "$(dirname -- "$backup")" && pwd -P)
backup_name=$(basename -- "$backup")

(
    cd "$backup_dir"
    shasum -a 256 -c "$(basename -- "$checksum")"
)
docker run --rm \
    --volume "$backup_dir:/backup:ro" \
    postgres:17 \
    pg_restore --list "/backup/$backup_name" >/dev/null

role=$(docker compose exec -T patroni1 sh -c \
    'PGPASSWORD="$PATRONI_SUPERUSER_PASSWORD" psql --host=haproxy-postgres1 --username="$PATRONI_SUPERUSER_USERNAME" --dbname="$DB_NAME" --no-psqlrc --tuples-only --no-align --command="SELECT pg_is_in_recovery()"')
[[ "$role" == "f" ]] || { echo "The Patroni write proxy did not reach a primary." >&2; exit 1; }

docker compose exec -T patroni1 \
    sh -c 'PGPASSWORD="$PATRONI_SUPERUSER_PASSWORD" psql --host=haproxy-postgres1 --username="$PATRONI_SUPERUSER_USERNAME" --dbname="$DB_NAME" --no-psqlrc --set=ON_ERROR_STOP=1' \
    < infra/postgres/partition-transacciones.sql

echo "Partition migration committed through the Patroni write proxy."
