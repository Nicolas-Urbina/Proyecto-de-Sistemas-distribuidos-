#!/usr/bin/env bash
set -Eeuo pipefail

gateway=${GATEWAY_URL:-http://127.0.0.1:8080}
workers=${FAILOVER_WORKERS:-2}
requests_per_worker=${FAILOVER_REQUESTS_PER_WORKER:-6}
timeout_seconds=${FAILOVER_TIMEOUT_SECONDS:-90}
leader=
observer=
leader_stopped=0
results_dir=${FAILOVER_RESULTS_DIR:-test-results}

for value in "$workers" "$requests_per_worker" "$timeout_seconds"; do
    if [[ ! "$value" =~ ^[1-9][0-9]*$ ]]; then
        printf 'Worker, request, and timeout settings must be positive integers.\n' >&2
        exit 2
    fi
done

mkdir -p "$results_dir"
report="$results_dir/postgres-failover-$(date -u +%Y%m%dT%H%M%SZ).log"
exec > >(tee "$report") 2>&1
printf 'Saving PostgreSQL failover evidence to %s\n' "$report"

workdir=$(mktemp -d)

cleanup() {
    if [[ $leader_stopped -eq 1 ]]; then
        docker compose start "$leader" >/dev/null || true
    fi
    rm -rf -- "$workdir"
}
trap cleanup EXIT

topology=$(docker compose exec -T patroni1 python3 -c '
import json
import subprocess

members = json.loads(subprocess.check_output([
    "patronictl", "-c", "/etc/patroni.yml", "list", "--format=json"
]))
leaders = [m for m in members if m.get("Role") == "Leader" and m.get("State") == "running"]
replicas = [m for m in members if m.get("Role") in ("Replica", "Sync Standby") and m.get("State") == "streaming"]
if len(leaders) != 1 or len(replicas) != 2:
    raise SystemExit(f"Expected one leader and two streaming replicas; got {members}")
print(leaders[0]["Member"], replicas[0]["Member"])
')
read -r leader observer <<< "$topology"

curl --fail --silent --show-error --max-time 5 "$gateway/health" >/dev/null
initial_transaction_count=$(docker compose exec -T patroni1 sh -c '
    PGPASSWORD="$PATRONI_SUPERUSER_PASSWORD" psql \
        --host=haproxy-postgres1 \
        --username="$PATRONI_SUPERUSER_USERNAME" \
        --dbname="$DB_NAME" --quiet --no-align --tuples-only \
        --command="SELECT count(*) FROM transacciones;"
')
printf 'Failover test: stopping %s while requests are sent through %s\n' "$leader" "$gateway"

send_requests() {
    local worker=$1
    touch "$workdir/started-$worker"
    for request in $(seq 1 "$requests_per_worker"); do
        local id="${worker}-${request}-$(date +%s)"
        local body status
        body=$(printf '{"monto":1,"moneda":"HA","cuenta_origen":"failover-%s","cuenta_destino":"prueba","descripcion":"Prueba failover %s"}' "$id" "$id")
        status=$(curl --silent --show-error --max-time 30 \
            --output "$workdir/response-$id.json" \
            --write-out '%{http_code}' \
            --header 'Content-Type: application/json' \
            --data-binary "$body" \
            "$gateway/api/transacciones/" 2>/dev/null || printf '000')
        printf 'worker=%s request=%s http=%s\n' "$worker" "$request" "$status" >> "$workdir/results"
        if [[ ! "$status" =~ ^2[0-9][0-9]$ ]]; then
            printf 'worker=%s request=%s http=%s body=%s\n' "$worker" "$request" "$status" \
                "$(cat "$workdir/response-$id.json" 2>/dev/null || true)" >> "$workdir/errors"
        else
            transaction_id=$(python3 -c '
import json
import sys

try:
    with open(sys.argv[1], encoding="utf-8") as response:
        print(json.load(response).get("transaccion", {}).get("transaccion_id", ""))
except (OSError, ValueError, AttributeError):
    print("")
' "$workdir/response-$id.json")
            if [[ "$transaction_id" =~ ^[0-9a-fA-F-]{36}$ ]]; then
                printf '%s\n' "$transaction_id" >> "$workdir/confirmed_ids"
            else
                printf 'worker=%s request=%s returned 2xx without a transaction ID\n' "$worker" "$request" >> "$workdir/errors"
            fi
        fi
        sleep 0.25
    done
}

for worker in $(seq 1 "$workers"); do
    send_requests "$worker" &
done

for _ in $(seq 1 50); do
    [[ $(find "$workdir" -name 'started-*' | wc -l | tr -d ' ') -eq $workers ]] && break
    sleep 0.1
done
sleep 0.5

started_at=$(python3 -c 'import time; print(time.time_ns())')
docker compose stop -t 1 "$leader"
leader_stopped=1

new_leader=
for _ in $(seq 1 "$timeout_seconds"); do
    new_leader=$(docker compose exec -T "$observer" python3 -c '
import json
import subprocess

members = json.loads(subprocess.check_output([
    "patronictl", "-c", "/etc/patroni.yml", "list", "--format=json"
]))
leaders = [m for m in members if m.get("Role") == "Leader" and m.get("State") == "running"]
print(leaders[0]["Member"] if len(leaders) == 1 else "")
' 2>/dev/null || true)
    if [[ -n "$new_leader" && "$new_leader" != "$leader" ]]; then
        break
    fi
    sleep 1
done

if [[ -z "$new_leader" || "$new_leader" == "$leader" ]]; then
    printf 'No replacement leader elected within %s seconds.\n' "$timeout_seconds" >&2
    exit 1
fi

for proxy in haproxy-postgres1 haproxy-postgres2; do
    proxy_ready=0
    for _ in $(seq 1 30); do
        if docker compose exec -T \
            -e FAILOVER_PROXY="$proxy" \
            "$observer" sh -c '
                PGPASSWORD="$PATRONI_SUPERUSER_PASSWORD" psql \
                    --host="$FAILOVER_PROXY" \
                    --username="$PATRONI_SUPERUSER_USERNAME" \
                    --dbname=postgres --quiet --no-align --tuples-only \
                    --command="BEGIN; CREATE TEMP TABLE failover_probe(id integer); ROLLBACK; SELECT pg_is_in_recovery();"
            ' 2>/dev/null | grep -qx f; then
            proxy_ready=1
            break
        fi
        sleep 1
    done
    if [[ $proxy_ready -ne 1 ]]; then
        printf '%s did not route a writable connection to the promoted leader.\n' "$proxy" >&2
        exit 1
    fi
done

proxy_recovered_at=$(python3 -c 'import time; print(time.time_ns())')
proxy_recovery_seconds=$(python3 -c 'import sys; print(f"{(int(sys.argv[2]) - int(sys.argv[1])) / 1_000_000_000:.3f}")' "$started_at" "$proxy_recovered_at")

application_ready=0
for _ in $(seq 1 30); do
    if curl --fail --silent --show-error --max-time 5 "$gateway/api/salud" >/dev/null 2>&1; then
        application_ready=1
        break
    fi
    sleep 1
done
if [[ $application_ready -ne 1 ]]; then
    printf 'Module B did not recover through the gateway after promotion.\n' >&2
    exit 1
fi

application_recovered_at=$(python3 -c 'import time; print(time.time_ns())')
application_recovery_seconds=$(python3 -c 'import sys; print(f"{(int(sys.argv[2]) - int(sys.argv[1])) / 1_000_000_000:.3f}")' "$started_at" "$application_recovered_at")
printf 'Promoted leader: %s; HAProxy write routing recovered in %s seconds, gateway/B health in %s seconds.\n' \
    "$new_leader" "$proxy_recovery_seconds" "$application_recovery_seconds"

docker compose start "$leader"
leader_stopped=0

wait || true

cluster_ready=0
for _ in $(seq 1 "$timeout_seconds"); do
    if docker compose exec -T patroni1 python3 -c '
import json
import subprocess

members = json.loads(subprocess.check_output([
    "patronictl", "-c", "/etc/patroni.yml", "list", "--format=json"
]))
leaders = [m for m in members if m.get("Role") == "Leader" and m.get("State") == "running"]
replicas = [m for m in members if m.get("Role") in ("Replica", "Sync Standby") and m.get("State") == "streaming"]
raise SystemExit(0 if len(leaders) == 1 and len(replicas) == 2 else 1)
' >/dev/null 2>&1; then
        cluster_ready=1
        break
    fi
    sleep 1
done

if [[ $cluster_ready -ne 1 ]]; then
    printf 'The former primary did not rejoin as a replica within %s seconds.\n' "$timeout_seconds" >&2
    exit 1
fi

if [[ -f "$workdir/results" ]]; then
    cat "$workdir/results"
    printf 'HTTP 2xx requests: '
    awk '$3 ~ /^http=2/ {count++} END {print count+0}' "$workdir/results"
    printf 'Non-2xx or disconnected requests: '
    awk '$3 !~ /^http=2/ {count++} END {print count+0}' "$workdir/results"
fi

if [[ -f "$workdir/errors" ]]; then
    printf 'Non-2xx response details:\n'
    cat "$workdir/errors"
fi

final_transaction_count=$(docker compose exec -T patroni1 sh -c '
    PGPASSWORD="$PATRONI_SUPERUSER_PASSWORD" psql \
        --host=haproxy-postgres1 \
        --username="$PATRONI_SUPERUSER_USERNAME" \
        --dbname="$DB_NAME" --quiet --no-align --tuples-only \
        --command="SELECT count(*) FROM transacciones;"
')
successful_requests=$(awk '$3 ~ /^http=2/ {count++} END {print count+0}' "$workdir/results")
transaction_delta=$((final_transaction_count - initial_transaction_count))
printf 'Transaction rows before/after: %s/%s (delta %s); successful HTTP requests: %s.\n' \
    "$initial_transaction_count" "$final_transaction_count" "$transaction_delta" "$successful_requests"

confirmed_ids=()
if [[ -f "$workdir/confirmed_ids" ]]; then
    mapfile -t confirmed_ids < "$workdir/confirmed_ids"
fi
confirmed_ids_count=${#confirmed_ids[@]}
if [[ $confirmed_ids_count -ne $successful_requests ]]; then
    printf 'Could identify %s transaction IDs for %s acknowledged requests; RPO cannot be verified.\n' \
        "$confirmed_ids_count" "$successful_requests" >&2
    exit 1
fi

if [[ $confirmed_ids_count -gt 0 ]]; then
    confirmed_ids_sql=$(printf "'%s'::uuid," "${confirmed_ids[@]}")
    confirmed_ids_sql=${confirmed_ids_sql%,}
    confirmed_survivors=$(docker compose exec -T \
        -e FAILOVER_CONFIRMED_IDS="$confirmed_ids_sql" \
        patroni1 sh -c '
            PGPASSWORD="$PATRONI_SUPERUSER_PASSWORD" psql \
                --host=haproxy-postgres1 \
                --username="$PATRONI_SUPERUSER_USERNAME" \
                --dbname="$DB_NAME" --quiet --no-align --tuples-only \
                --command="SELECT count(*) FROM transacciones WHERE transaccion_id = ANY(ARRAY[$FAILOVER_CONFIRMED_IDS]::uuid[]);"
        ')
else
    confirmed_survivors=0
fi

missing_confirmed=$((successful_requests - confirmed_survivors))
printf 'RPO check: %s/%s acknowledged transactions survived; missing=%s.\n' \
    "$confirmed_survivors" "$successful_requests" "$missing_confirmed"
if [[ $missing_confirmed -ne 0 ]]; then
    printf 'At least one acknowledged transaction is missing after failover.\n' >&2
    exit 1
fi

if [[ $transaction_delta -ne $successful_requests ]]; then
    printf 'Row-count delta differs from successful responses; check concurrent traffic and reconcile uncertain requests before retrying.\n'
    exit 1
fi

printf 'New requests may fail with 502/503 or have an unknown client outcome during promotion; do not blindly retry them.\n'
printf 'Final cluster has one leader and two streaming replicas; verify with: docker compose exec -T patroni1 patronictl -c /etc/patroni.yml list\n'
