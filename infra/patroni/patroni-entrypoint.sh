#!/usr/bin/env bash
set -Eeuo pipefail

pgdata="${PGDATA:-/var/lib/postgresql/data}"
mkdir -p "$pgdata"
chown postgres:postgres "$pgdata"
chmod 700 "$pgdata"

exec gosu postgres "$@"
