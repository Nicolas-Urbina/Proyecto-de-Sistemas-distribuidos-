#!/usr/bin/env bash
set -Eeuo pipefail

if [[ $# -lt 1 || $# -gt 2 ]]; then
    printf 'Usage: %s /path/to/backup.dump [database-name]\n' "$0" >&2
    exit 2
fi

backup=$(cd -- "$(dirname -- "$1")" && pwd -P)/$(basename -- "$1")
if [[ ! -s "$backup" ]]; then
    printf 'Backup does not exist or is empty: %s\n' "$backup" >&2
    exit 1
fi

if [[ ! -s "$backup.sha256" ]]; then
    printf 'Backup checksum is missing: %s\n' "$backup.sha256" >&2
    exit 1
fi
(
    cd -- "$(dirname -- "$backup")"
    shasum -a 256 -c "$(basename -- "$backup").sha256"
)

if [[ $# -eq 2 ]]; then
    database_name=$2
else
    database_name=$(docker compose --profile legacy-migration exec -T db-relacional \
        sh -c 'printf "%s" "$POSTGRES_DB"')
fi

container="postgres-backup-verify-$$"
trap 'docker rm -f "$container" >/dev/null 2>&1 || true' EXIT

docker run --detach --rm \
    --name "$container" \
    --env POSTGRES_USER=postgres \
    --env POSTGRES_PASSWORD=verify-only \
    --env POSTGRES_DB="$database_name" \
    postgres:17 >/dev/null

ready=0
for _ in $(seq 1 60); do
    if docker exec "$container" pg_isready -U postgres -d "$database_name" >/dev/null 2>&1; then
        ready=1
        break
    fi
    sleep 1
done

if [[ $ready -ne 1 ]]; then
    docker logs "$container" >&2
    printf 'Temporary PostgreSQL did not become ready.\n' >&2
    exit 1
fi

docker cp "$backup" "$container:/tmp/postgres-backup.dump" >/dev/null
docker exec "$container" pg_restore \
    --exit-on-error \
    --single-transaction \
    --no-owner \
    --username=postgres \
    --dbname="$database_name" \
    /tmp/postgres-backup.dump
docker exec "$container" psql \
    --username=postgres \
    --dbname="$database_name" \
    --no-align \
    --tuples-only \
    --command='SELECT
        (SELECT count(*) FROM transacciones),
        (SELECT count(*) FROM pedidos),
        (SELECT count(*) FROM seguimiento);'

printf 'Backup restored successfully into an isolated PostgreSQL 17 instance.\n'
