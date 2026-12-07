#!/usr/bin/env bash
set -Eeuo pipefail

keyfile=/run/mongo-keyfile/mongo-keyfile
[[ -s "$keyfile" ]] || { echo "MongoDB member key is missing." >&2; exit 1; }
install -o mongodb -g mongodb -m 0400 "$keyfile" /tmp/mongo-keyfile

exec docker-entrypoint.sh mongod \
  --replSet rs0 \
  --bind_ip_all \
  --keyFile /tmp/mongo-keyfile
