#!/usr/bin/env bash
set -Eeuo pipefail

if [[ $# -ne 2 ]]; then
    printf 'Usage: MIGRATION_MAINTENANCE=1 %s /path/to/verified-backup.dump database-name\n' "$0" >&2
    exit 2
fi

if [[ ${MIGRATION_MAINTENANCE:-} != 1 ]]; then
    printf 'Stop application traffic first, then set MIGRATION_MAINTENANCE=1.\n' >&2
    exit 1
fi

backup=$(cd -- "$(dirname -- "$1")" && pwd -P)/$(basename -- "$1")
database_name=$2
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

if docker compose --profile legacy-migration ps --status running -q db-relacional | grep -q .; then
    printf 'Stop the legacy db-relacional service before restoring the final backup.\n' >&2
    exit 1
fi

container_id=$(docker compose ps -q patroni1)
if [[ -z "$container_id" ]]; then
    printf 'Patroni service patroni1 is not running.\n' >&2
    exit 1
fi

docker compose exec -T patroni1 python3 -c '
import json
import subprocess

members = json.loads(subprocess.check_output([
    "patronictl", "-c", "/etc/patroni.yml", "list", "--format=json"
]))
leaders = [m for m in members if m.get("Role") == "Leader" and m.get("State") == "running"]
replicas = [m for m in members if m.get("Role") in ("Replica", "Sync Standby") and m.get("State") == "streaming"]
if len(leaders) != 1 or len(replicas) != 2:
    raise SystemExit(f"Expected one running leader and two streaming replicas; got {members}")
leader_name = leaders[0]["Member"]
print("Patroni topology verified: leader=" + leader_name + ", streaming_replicas=" + str(len(replicas)))
'

archive="/tmp/patroni-migration-$$.dump"
docker cp "$backup" "$container_id:$archive" >/dev/null
cleanup_archive() {
    docker exec "$container_id" rm -f "$archive" >/dev/null 2>&1 || true
}
trap cleanup_archive EXIT

docker compose exec -T \
    -e MIGRATION_DB_NAME="$database_name" \
    -e MIGRATION_ARCHIVE="$archive" \
    patroni1 sh -c '
        set -eu
        export PGPASSWORD="$PATRONI_SUPERUSER_PASSWORD"

        databases=$(psql -h haproxy-postgres1 -U "$PATRONI_SUPERUSER_USERNAME" \
            -d postgres --list --quiet --tuples-only)
        if printf "%s\n" "$databases" | awk -F "|" -v wanted="$MIGRATION_DB_NAME" \
            "{ name = \$1; sub(/^[[:space:]]+/, \"\", name); sub(/[[:space:]]+$/, \"\", name); if (name == wanted) found = 1 } END { exit !found }"; then
            echo "Target database already exists; refusing to overwrite it." >&2
            exit 1
        fi

        createdb -h haproxy-postgres1 -U "$PATRONI_SUPERUSER_USERNAME" "$MIGRATION_DB_NAME"
        pg_restore --exit-on-error --single-transaction --no-owner \
            --host=haproxy-postgres1 \
            --username="$PATRONI_SUPERUSER_USERNAME" \
            --dbname="$MIGRATION_DB_NAME" \
            "$MIGRATION_ARCHIVE"
    '

primary_counts=$(docker compose exec -T \
    -e MIGRATION_DB_NAME="$database_name" \
    patroni1 sh -c '
        PGPASSWORD="$PATRONI_SUPERUSER_PASSWORD" psql \
            --host=haproxy-postgres1 \
            --username="$PATRONI_SUPERUSER_USERNAME" \
            --dbname="$MIGRATION_DB_NAME" \
            --no-align --tuples-only \
            --command="SELECT
                (SELECT count(*) FROM transacciones),
                (SELECT count(*) FROM pedidos),
                (SELECT count(*) FROM seguimiento);"
    ')

for node in patroni1 patroni2 patroni3; do
    counts=
    for _ in $(seq 1 60); do
        counts=$(docker compose exec -T \
            -e MIGRATION_DB_NAME="$database_name" \
            "$node" sh -c '
                PGPASSWORD="$PATRONI_SUPERUSER_PASSWORD" psql \
                    --host=127.0.0.1 \
                    --username="$PATRONI_SUPERUSER_USERNAME" \
                    --dbname="$MIGRATION_DB_NAME" \
                    --no-align --tuples-only \
                    --command="SELECT
                        (SELECT count(*) FROM transacciones),
                        (SELECT count(*) FROM pedidos),
                        (SELECT count(*) FROM seguimiento);"
            ')
        [[ "$counts" == "$primary_counts" ]] && break
        sleep 1
    done
    if [[ "$counts" != "$primary_counts" ]]; then
        printf '%s did not replicate the restored table counts within 60 seconds.\n' "$node" >&2
        exit 1
    fi
    printf '%s replicated table counts: %s\n' "$node" "$counts"
done

printf 'Restore completed through HAProxy. Keep pg-data and its backup until rollback is no longer needed.\n'
