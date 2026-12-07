#!/usr/bin/env bash
set -Eeuo pipefail

export MONGO_ROOT_USERNAME="$(cat /run/mongo-bootstrap/root-username)"
export MONGO_ROOT_PASSWORD="$(cat /run/mongo-bootstrap/root-password)"
export MONGO_APP_USERNAME="$(cat /run/mongo-bootstrap/app-username)"
export MONGO_APP_PASSWORD="$(cat /run/mongo-bootstrap/app-password)"

exec mongosh --quiet --host 127.0.0.1 --file /scripts/init-replica-set.js
