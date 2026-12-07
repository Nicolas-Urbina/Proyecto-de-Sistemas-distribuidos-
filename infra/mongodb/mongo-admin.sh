#!/usr/bin/env bash
set -Eeuo pipefail

uri="$(cat /run/mongo-bootstrap/admin-uri)"
if [[ "${1:-}" == "--member" ]]; then
  member="${2:-}"
  [[ "$member" =~ ^mongodb[123]$ ]] || { echo "Invalid MongoDB member name." >&2; exit 2; }
  auth="${uri#mongodb://}"
  auth="${auth%%@*}"
  uri="mongodb://${auth}@${member}:27017/admin?authSource=admin&directConnection=true&serverSelectionTimeoutMS=3000"
  shift 2
fi
exec mongosh "$uri" --quiet "$@"
