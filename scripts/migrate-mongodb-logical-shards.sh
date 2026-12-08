#!/usr/bin/env bash
set -Eeuo pipefail

if [[ $# -ne 1 ]]; then
    printf 'Usage: %s /absolute/path/to/verified-backup.archive.gz\n' "$0" >&2
    exit 2
fi

backup=$1
[[ -f "$backup" && -s "$backup" ]] || { echo "MongoDB backup is missing or empty." >&2; exit 1; }
checksum="$backup.sha256"
[[ -f "$checksum" ]] || { echo "MongoDB backup checksum is missing." >&2; exit 1; }
backup_dir=$(cd -- "$(dirname -- "$backup")" && pwd -P)
(
    cd "$backup_dir"
    shasum -a 256 -c "$(basename -- "$checksum")"
)

for service in modulo-c1 modulo-c2 modulo-c3; do
    if [[ -n "$(docker compose ps --status running -q "$service")" ]]; then
        printf 'Stop %s before migrating the MongoDB documents.\n' "$service" >&2
        exit 1
    fi
done

if docker inspect db-nosql >/dev/null 2>&1 &&
    [[ "$(docker inspect --format '{{.State.Running}}' db-nosql)" == true ]]; then
    printf 'Stop the standalone db-nosql container before migrating the documents.\n' >&2
    exit 1
fi

docker compose --profile mongo-tools run --rm mongodb-admin \
    --replica-set rs0 \
    --file /scripts/migrate-logical-shards.js

echo "Logical MongoDB shard migration completed and verified."
