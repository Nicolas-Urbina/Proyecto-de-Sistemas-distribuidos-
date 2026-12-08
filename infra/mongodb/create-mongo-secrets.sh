#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

keyfile=/run/mongo-keyfile/mongo-keyfile
root_user=/run/mongo-bootstrap/root-username
root_password=/run/mongo-bootstrap/root-password
app_user=/run/mongo-bootstrap/app-username
app_password=/run/mongo-bootstrap/app-password
monitor_user=/run/mongo-bootstrap/monitor-username
monitor_password=/run/mongo-bootstrap/monitor-password
admin_uri=/run/mongo-bootstrap/admin-uri
client_uri=/run/mongo-client/mongo-uri
admin_uri_rs0=/run/mongo-bootstrap/admin-uri-rs0
admin_uri_rs1=/run/mongo-bootstrap/admin-uri-rs1
client_uri_rs0=/run/mongo-client/mongo-uri-rs0
client_uri_rs1=/run/mongo-client/mongo-uri-rs1
client_user=/run/mongo-client/mongo-username
client_password=/run/mongo-client/mongo-password
monitor_uri_rs0=/run/mongo-monitor/mongo-uri-rs0
monitor_uri_rs1=/run/mongo-monitor/mongo-uri-rs1
marker=/run/mongo-bootstrap/initialized

ensure_monitor_credentials() {
  if [[ -s "$monitor_user" && -s "$monitor_password" ]]; then
    return
  fi
  if [[ -e "$monitor_user" || -e "$monitor_password" ]]; then
    echo "Mongo monitoring credentials are incomplete; refusing to replace them." >&2
    exit 1
  fi
  if [[ -e "$monitor_uri_rs0" || -e "$monitor_uri_rs1" ]]; then
    echo "Mongo monitoring URIs exist without credentials; refusing to rotate them implicitly." >&2
    exit 1
  fi

  printf '%s\n' mongo-monitor > "$monitor_user"
  openssl rand -hex 32 > "$monitor_password"
}

create_uris() {
  local root_username_value root_password_value app_username_value app_password_value
  local monitor_username_value monitor_password_value
  root_username_value="$(cat "$root_user")"
  root_password_value="$(cat "$root_password")"
  app_username_value="$(cat "$app_user")"
  app_password_value="$(cat "$app_password")"
  monitor_username_value="$(cat "$monitor_user")"
  monitor_password_value="$(cat "$monitor_password")"

  if [[ ! -e "$admin_uri_rs0" ]]; then
    printf 'mongodb://%s:%s@mongodb1:27017,mongodb2:27017,mongodb3:27017/admin?replicaSet=rs0&authSource=admin&serverSelectionTimeoutMS=3000\n' \
      "$root_username_value" "$root_password_value" > "$admin_uri_rs0"
  fi
  if [[ ! -e "$admin_uri_rs1" ]]; then
    printf 'mongodb://%s:%s@mongodb4:27017,mongodb5:27017,mongodb6:27017/admin?replicaSet=rs1&authSource=admin&serverSelectionTimeoutMS=3000\n' \
      "$root_username_value" "$root_password_value" > "$admin_uri_rs1"
  fi
  if [[ ! -e "$client_uri_rs0" ]]; then
    printf 'mongodb://%s:%s@mongodb1:27017,mongodb2:27017,mongodb3:27017/auditoria_db?replicaSet=rs0&authSource=auditoria_db&retryWrites=true&w=majority&wtimeoutMS=5000&serverSelectionTimeoutMS=15000\n' \
      "$app_username_value" "$app_password_value" > "$client_uri_rs0"
  fi
  if [[ ! -e "$client_uri_rs1" ]]; then
    printf 'mongodb://%s:%s@mongodb4:27017,mongodb5:27017,mongodb6:27017/auditoria_db?replicaSet=rs1&authSource=auditoria_db&retryWrites=true&w=majority&wtimeoutMS=5000&serverSelectionTimeoutMS=15000\n' \
      "$app_username_value" "$app_password_value" > "$client_uri_rs1"
  fi
  if [[ ! -e "$monitor_uri_rs0" ]]; then
    printf 'mongodb://%s:%s@mongodb1:27017,mongodb2:27017,mongodb3:27017/admin?replicaSet=rs0&authSource=admin&serverSelectionTimeoutMS=5000\n' \
      "$monitor_username_value" "$monitor_password_value" > "$monitor_uri_rs0"
  fi
  if [[ ! -e "$monitor_uri_rs1" ]]; then
    printf 'mongodb://%s:%s@mongodb4:27017,mongodb5:27017,mongodb6:27017/admin?replicaSet=rs1&authSource=admin&serverSelectionTimeoutMS=5000\n' \
      "$monitor_username_value" "$monitor_password_value" > "$monitor_uri_rs1"
  fi
  if [[ ! -e "$admin_uri" ]]; then
    cp "$admin_uri_rs0" "$admin_uri"
  fi
  if [[ ! -e "$client_uri" ]]; then
    cp "$client_uri_rs0" "$client_uri"
  fi

  for file in "$admin_uri" "$client_uri" "$admin_uri_rs0" "$admin_uri_rs1" "$client_uri_rs0" "$client_uri_rs1" "$monitor_uri_rs0" "$monitor_uri_rs1"; do
    [[ -s "$file" ]] || { echo "Mongo URI secret is empty; refusing to replace it." >&2; exit 1; }
  done
}

if [[ -f "$marker" ]]; then
  for file in "$keyfile" "$root_user" "$root_password" "$app_user" "$app_password" "$client_user" "$client_password"; do
    [[ -s "$file" ]] || { echo "Mongo secret volume is incomplete; refusing to replace credentials." >&2; exit 1; }
  done
  ensure_monitor_credentials
  create_uris
  exit 0
fi

for file in "$keyfile" "$root_user" "$root_password" "$app_user" "$app_password" "$admin_uri" "$client_uri" "$admin_uri_rs0" "$admin_uri_rs1" "$client_uri_rs0" "$client_uri_rs1" "$client_user" "$client_password" "$monitor_user" "$monitor_password" "$monitor_uri_rs0" "$monitor_uri_rs1"; do
  [[ ! -e "$file" ]] || { echo "Mongo secret volume has partial state; refusing to overwrite it." >&2; exit 1; }
done

root_password_value="$(openssl rand -hex 32)"
app_password_value="$(openssl rand -hex 32)"
root_username_value=mongo-admin
app_username_value=audit-writer
database=auditoria_db
replica_set=rs0

openssl rand -base64 756 | tr -d '\n' > "$keyfile"
printf '%s\n' "$root_username_value" > "$root_user"
printf '%s\n' "$root_password_value" > "$root_password"
printf '%s\n' "$app_username_value" > "$app_user"
printf '%s\n' "$app_password_value" > "$app_password"
printf '%s\n' "$app_username_value" > "$client_user"
printf '%s\n' "$app_password_value" > "$client_password"
ensure_monitor_credentials
create_uris
touch "$marker"

echo "MongoDB replica-set credentials, member key, and private connection URIs initialized in Docker volumes."
