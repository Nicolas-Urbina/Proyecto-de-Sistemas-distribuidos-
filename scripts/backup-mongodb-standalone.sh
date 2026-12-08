#!/usr/bin/env bash
set -Eeuo pipefail

if [[ $# -ne 1 ]]; then
    printf 'Usage: %s /absolute/path/to/backup.archive.gz\n' "$0" >&2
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

source_count=$(docker exec db-nosql mongosh --quiet --eval \
    'print(db.getSiblingDB("auditoria_db").historial_transacciones.countDocuments({}))')
[[ "$source_count" =~ ^[0-9]+$ ]] || { echo "Could not read the standalone audit count." >&2; exit 1; }

docker exec db-nosql mongodump \
    --db auditoria_db \
    --archive \
    --gzip \
    > "$temporary"

docker run --rm \
    --network none \
    --volume "$parent:/backup:ro" \
    --env "MONGO_EXPECTED_COUNT=$source_count" \
    --entrypoint bash \
    mongo:7 \
    -ceu '
        mkdir -p /tmp/mongo-restore-check
        mongod --dbpath /tmp/mongo-restore-check --bind_ip 127.0.0.1 \
            --port 27017 --fork --logpath /tmp/mongo-restore-check.log
        mongorestore --host 127.0.0.1 --gzip --archive="/backup/'"$temporary_name"'"
        restored_count=$(mongosh --host 127.0.0.1 --quiet --eval \
            '\''print(db.getSiblingDB("auditoria_db").historial_transacciones.countDocuments({}))'\'')
        [[ "$restored_count" == "$MONGO_EXPECTED_COUNT" ]]
    '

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

printf 'MongoDB archive restored and verified (%s audit documents): %s\n' "$source_count" "$target"
