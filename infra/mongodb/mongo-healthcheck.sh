#!/usr/bin/env bash
set -Eeuo pipefail

if mongosh --quiet --host 127.0.0.1 --eval 'if (db.adminCommand({ ping: 1 }).ok !== 1) quit(1)' >/dev/null 2>&1; then
  exit 0
fi

username="$(cat /run/mongo-client/mongo-username)"
password="$(cat /run/mongo-client/mongo-password)"
uri="mongodb://${username}:${password}@127.0.0.1:27017/auditoria_db?authSource=auditoria_db&directConnection=true"
exec mongosh "$uri" --quiet --eval 'if (db.adminCommand({ ping: 1 }).ok !== 1) quit(1)'
