#!/usr/bin/env bash
set -Eeuo pipefail

uri_rs0="$(cat /run/mongo-bootstrap/admin-uri-rs0)"
uri_rs1="$(cat /run/mongo-bootstrap/admin-uri-rs1)"
export MONGO_URI_RS0="$uri_rs0"
export MONGO_URI_RS1="$uri_rs1"
uri="$uri_rs0"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --replica-set)
      case "${2:-}" in
        rs0) uri="$uri_rs0" ;;
        rs1) uri="$uri_rs1" ;;
        *) echo "Invalid MongoDB replica set name." >&2; exit 2 ;;
      esac
      shift 2
      ;;
    --member)
      member="${2:-}"
      [[ "$member" =~ ^mongodb[1-6]$ ]] || { echo "Invalid MongoDB member name." >&2; exit 2; }
      if [[ "$member" =~ ^mongodb[123]$ ]]; then
        auth_uri="$uri_rs0"
      else
        auth_uri="$uri_rs1"
      fi
      auth="${auth_uri#mongodb://}"
      auth="${auth%%@*}"
      uri="mongodb://${auth}@${member}:27017/admin?authSource=admin&directConnection=true&serverSelectionTimeoutMS=3000"
      shift 2
      ;;
    *)
      break
      ;;
  esac
done

exec mongosh "$uri" --quiet "$@"
