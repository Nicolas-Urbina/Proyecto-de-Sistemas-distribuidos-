#!/usr/bin/env bash
set -Eeuo pipefail

if [[ $# -ne 1 ]]; then
    printf 'Usage: %s /absolute/path/to/backup.dump\n' "$0" >&2
    exit 2
fi

target=$1
parent=$(cd -- "$(dirname -- "$target")" && pwd -P)
filename=$(basename -- "$target")
target="$parent/$filename"
checksum_target="$target.sha256"

if [[ -e "$target" || -e "$checksum_target" ]]; then
    printf 'Refusing to overwrite an existing backup or checksum: %s\n' "$target" >&2
    exit 1
fi

temporary=$(mktemp "$parent/.${filename}.partial.XXXXXX")
temporary_checksum=$(mktemp "$parent/.${filename}.sha256.partial.XXXXXX")
temporary_name=$(basename -- "$temporary")
backup_created=0
checksum_created=0
completed=0
cleanup() {
    rm -f -- "$temporary" "$temporary_checksum"
    if [[ $completed -ne 1 ]]; then
        [[ $checksum_created -ne 1 ]] || rm -f -- "$checksum_target"
        [[ $backup_created -ne 1 ]] || rm -f -- "$target"
    fi
}
trap cleanup EXIT

docker compose exec -T patroni1 \
    sh -c 'PGPASSWORD="$PATRONI_SUPERUSER_PASSWORD" pg_dump --format=custom --host=haproxy-postgres1 --port=5432 --username="$PATRONI_SUPERUSER_USERNAME" --dbname="$DB_NAME"' \
    > "$temporary"

docker run --rm \
    --volume "$parent:/backup:ro" \
    postgres:17 \
    pg_restore --list "/backup/$temporary_name" >/dev/null

digest=$(shasum -a 256 "$temporary" | awk '{print $1}')
printf '%s  %s\n' "$digest" "$filename" > "$temporary_checksum"
ln "$temporary" "$target"
backup_created=1
ln "$temporary_checksum" "$checksum_target"
checksum_created=1
(
    cd -- "$parent"
    shasum -a 256 -c "$filename.sha256"
)
completed=1
trap - EXIT
cleanup

printf 'Patroni backup archive created: %s\n' "$target"
