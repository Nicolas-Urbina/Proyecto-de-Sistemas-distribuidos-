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
client_user=/run/mongo-client/mongo-username
client_password=/run/mongo-client/mongo-password
marker=/run/mongo-bootstrap/initialized

if [[ -f "$marker" ]]; then
  for file in "$keyfile" "$root_user" "$root_password" "$app_user" "$app_password" "$admin_uri" "$client_uri" "$client_user" "$client_password"; do
    [[ -s "$file" ]] || { echo "Mongo secret volume is incomplete; refusing to replace credentials." >&2; exit 1; }
  done
  exit 0
fi

for file in "$keyfile" "$root_user" "$root_password" "$app_user" "$app_password" "$admin_uri" "$client_uri" "$client_user" "$client_password"; do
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
printf 'mongodb://%s:%s@mongodb1:27017,mongodb2:27017,mongodb3:27017/admin?replicaSet=%s&authSource=admin&serverSelectionTimeoutMS=3000\n' \
  "$root_username_value" "$root_password_value" "$replica_set" > "$admin_uri"
printf 'mongodb://%s:%s@mongodb1:27017,mongodb2:27017,mongodb3:27017/%s?replicaSet=%s&authSource=%s&retryWrites=true&w=majority&wtimeoutMS=5000&serverSelectionTimeoutMS=15000\n' \
  "$app_username_value" "$app_password_value" "$database" "$replica_set" "$database" > "$client_uri"
touch "$marker"

echo "MongoDB replica-set credentials and member key initialized in Docker volumes."
