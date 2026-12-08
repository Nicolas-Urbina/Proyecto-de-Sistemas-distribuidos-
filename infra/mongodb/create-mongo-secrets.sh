#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

keyfile=/run/mongo-keyfile/mongo-keyfile
root_user=/run/mongo-bootstrap/root-username
root_password=/run/mongo-bootstrap/root-password
app_user=/run/mongo-bootstrap/app-username
app_password=/run/mongo-bootstrap/app-password
admin_uri=/run/mongo-bootstrap/admin-uri
client_uri=/run/mongo-client/mongo-uri
admin_uri_rs0=/run/mongo-bootstrap/admin-uri-rs0
admin_uri_rs1=/run/mongo-bootstrap/admin-uri-rs1
client_uri_rs0=/run/mongo-client/mongo-uri-rs0
client_uri_rs1=/run/mongo-client/mongo-uri-rs1
client_user=/run/mongo-client/mongo-username
client_password=/run/mongo-client/mongo-password
marker=/run/mongo-bootstrap/initialized

create_uris() {
  local root_username_value root_password_value app_username_value app_password_value
  root_username_value="$(cat "$root_user")"
  root_password_value="$(cat "$root_password")"
  app_username_value="$(cat "$app_user")"
  app_password_value="$(cat "$app_password")"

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
  if [[ ! -e "$admin_uri" ]]; then
    cp "$admin_uri_rs0" "$admin_uri"
  fi
  if [[ ! -e "$client_uri" ]]; then
    cp "$client_uri_rs0" "$client_uri"
  fi

  for file in "$admin_uri" "$client_uri" "$admin_uri_rs0" "$admin_uri_rs1" "$client_uri_rs0" "$client_uri_rs1"; do
    [[ -s "$file" ]] || { echo "Mongo URI secret is empty; refusing to replace it." >&2; exit 1; }
  done
}

if [[ -f "$marker" ]]; then
  for file in "$keyfile" "$root_user" "$root_password" "$app_user" "$app_password" "$client_user" "$client_password"; do
    [[ -s "$file" ]] || { echo "Mongo secret volume is incomplete; refusing to replace credentials." >&2; exit 1; }
  done
  create_uris
  exit 0
fi

for file in "$keyfile" "$root_user" "$root_password" "$app_user" "$app_password" "$admin_uri" "$client_uri" "$admin_uri_rs0" "$admin_uri_rs1" "$client_uri_rs0" "$client_uri_rs1" "$client_user" "$client_password"; do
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
create_uris
touch "$marker"

echo "MongoDB replica-set credentials, member key, and private connection URIs initialized in Docker volumes."
