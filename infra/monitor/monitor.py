import json
import logging
import os
import re
import time
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.error import URLError
from urllib.parse import urlencode
from urllib.request import urlopen

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")

DOCKER_API = os.getenv("DOCKER_API", "http://docker-socket-proxy:2375")
PATRONI_NODES = os.getenv("PATRONI_NODES", "patroni1,patroni2,patroni3").split(",")
MONGO_CLUSTER_URL = os.getenv("MONGO_CLUSTER_URL", "http://nginx-c:6001/cluster")
LAST_PRIMARY = {"postgres": None}
LAST_MONGO_PRIMARY = {}
RECENT_EVENTS = []

NODE_GROUPS = [
    ("Balanceadores", "NGINX / HAProxy", ["nginx-a", "nginx-b", "nginx-c", "haproxy-postgres1", "haproxy-postgres2"]),
    ("Módulo A — API Gateway", "Node.js / TypeScript", ["modulo-a1", "modulo-a2", "modulo-a3"]),
    ("Módulo B — Procesamiento", "Python / FastAPI", ["modulo-b1", "modulo-b2", "modulo-b3"]),
    ("Módulo C — Auditoría", "Go", ["modulo-c1", "modulo-c2", "modulo-c3"]),
]
POSTGRES_NODES = ["patroni1", "patroni2", "patroni3"]
MONGO_NODES = ["mongodb1", "mongodb2", "mongodb3", "mongodb4", "mongodb5", "mongodb6"]


def fetch_json(url, timeout=3):
    with urlopen(url, timeout=timeout) as response:
        body = response.read()
        return json.loads(body) if body else {}


def docker_containers():
    url = f"{DOCKER_API}/v1.41/containers/json?all=1"
    return fetch_json(url, timeout=3)


def project_containers(listed):
    monitor_hostname = os.getenv("HOSTNAME", "")
    own_container = next(
        (
            container
            for container in listed
            if monitor_hostname and (
                container.get("Id", "").startswith(monitor_hostname)
                or monitor_hostname in [name.lstrip("/") for name in container.get("Names", [])]
            )
        ),
        None,
    )
    if own_container is None:
        candidates = [
            container
            for container in listed
            if (container.get("Labels") or {}).get("com.docker.compose.service") == "cluster-monitor"
        ]
        own_container = candidates[0] if len(candidates) == 1 else None
    project = (own_container.get("Labels") or {}).get("com.docker.compose.project") if own_container else None
    if not project:
        raise ValueError("No se pudo identificar el proyecto Compose del monitor.")
    return {
        (container.get("Labels") or {}).get("com.docker.compose.service"): container
        for container in listed
        if (container.get("Labels") or {}).get("com.docker.compose.project") == project
        and (container.get("Labels") or {}).get("com.docker.compose.service")
    }


def container_status(container):
    state = container.get("State", "unknown")
    status_text = container.get("Status", "")
    match = re.search(r"\((healthy|unhealthy|starting)\)", status_text)
    health = match.group(1) if match else "not-configured"
    if state == "running" and health == "unhealthy":
        availability = "down"
    elif state == "running" and health == "starting":
        availability = "starting"
    elif state == "running":
        availability = "online"
    elif state in ("created", "restarting"):
        availability = "starting"
    else:
        availability = "down"
    return {
        "state": availability,
        "health": health,
        "detail": status_text or state,
    }


def make_nodes(expected, containers, roles=None):
    roles = roles or {}
    nodes = []
    for service in expected:
        container = containers.get(service) if containers is not None else None
        if containers is None:
            docker_status = {
                "state": "unknown",
                "health": "unavailable",
                "detail": "No se pudo consultar Docker",
            }
        elif container:
            docker_status = container_status(container)
        else:
            docker_status = {
                "state": "down",
                "health": "unknown",
                "detail": "Contenedor no visible en Docker",
            }
        role = roles.get(service, {}).get("role", "Servicio")
        if service in roles:
            docker_status["state"] = roles[service].get("state", docker_status["state"])
            docker_status["health"] = roles[service].get("health", docker_status["health"])
        nodes.append({
            "id": service,
            "tech": container.get("Image", "desconocido") if container else "desconocido",
            "port": "",
            "role": role,
            "replication_lag_bytes": roles.get(service, {}).get("replication_lag_bytes"),
            **docker_status,
        })
    return nodes


def get_postgres_roles(errors):
    for node in PATRONI_NODES:
        try:
            cluster = fetch_json(f"http://{node}:8008/cluster", timeout=2)
            members = {}
            for member in cluster.get("members", []):
                name = member.get("name")
                if not name:
                    continue
                role = member.get("role", "unknown").lower()
                state = member.get("state", "unknown").lower()
                if role in ("leader", "primary"):
                    display_role = "Primary"
                elif role in ("replica", "sync_standby"):
                    display_role = "Replica"
                else:
                    display_role = role
                if state in ("running", "streaming"):
                    availability = "online"
                elif state in ("starting", "initializing"):
                    availability = "starting"
                else:
                    availability = "down"
                members[name] = {
                    "role": display_role,
                    "state": availability,
                    "health": state,
                    "replication_lag_bytes": member.get("lag"),
                }
            primary = next((name for name, value in members.items() if value["role"] == "Primary"), None)
            if not primary:
                errors.append("Patroni no reporta un Primary disponible.")
            previous = LAST_PRIMARY["postgres"]
            if previous and primary and previous != primary:
                RECENT_EVENTS.append({
                    "time": datetime.now(timezone.utc).isoformat(),
                    "type": "FAILOVER",
                    "source": "Patroni",
                    "detail": f"Primary PostgreSQL cambió de {previous} a {primary}",
                    "result": "DETECTADO",
                })
            if primary:
                LAST_PRIMARY["postgres"] = primary
            return members, primary
        except (URLError, TimeoutError, ValueError) as error:
            continue
    errors.append("No se pudo consultar la topología de Patroni.")
    return {}, None


def get_mongo_roles(errors):
    try:
        cluster = fetch_json(MONGO_CLUSTER_URL, timeout=4)
        nodes = {}
        replica_sets = cluster.get("replica_sets", [])
        if not replica_sets:
            raise ValueError("MongoDB no devolvió Replica Sets.")
        for replica_set in replica_sets:
            set_name = replica_set.get("name", "MongoDB")
            primary = None
            for member in replica_set.get("members", []):
                name = member.get("name")
                if not name:
                    continue
                state = member.get("state", "UNKNOWN").upper()
                role = "Primary" if state == "PRIMARY" else "Secondary" if state == "SECONDARY" else state
                nodes[name] = {
                    "role": role,
                    "state": "online" if member.get("health") and state in ("PRIMARY", "SECONDARY") else "down",
                    "health": state,
                }
                if role == "Primary":
                    primary = name
            previous = LAST_MONGO_PRIMARY.get(set_name)
            if previous and primary and previous != primary:
                RECENT_EVENTS.append({
                    "time": datetime.now(timezone.utc).isoformat(),
                    "type": "FAILOVER",
                    "source": set_name,
                    "detail": f"Primary MongoDB cambió de {previous} a {primary}",
                    "result": "DETECTADO",
                })
            if primary:
                LAST_MONGO_PRIMARY[set_name] = primary
            else:
                errors.append(f"MongoDB {set_name} no reporta un Primary disponible.")
        return nodes, replica_sets
    except (URLError, TimeoutError, ValueError) as error:
        errors.append("No se pudo consultar el estado de los Replica Sets de MongoDB.")
        return {}, []


def get_docker_events(errors):
    now = int(time.time())
    filters = json.dumps({"type": ["container"]}, separators=(",", ":"))
    query = urlencode({"since": now - 60, "until": now, "filters": filters})
    try:
        with urlopen(f"{DOCKER_API}/v1.41/events?{query}", timeout=4) as response:
            payload = response.read().decode("utf-8")
        events = []
        for line in payload.splitlines():
            if not line:
                continue
            event = json.loads(line)
            attributes = event.get("Actor", {}).get("Attributes", {})
            service = attributes.get("com.docker.compose.service") or attributes.get("name") or event.get("id", "contenedor")[:12]
            action = event.get("Action", event.get("status", "event"))
            if action not in ("die", "oom", "kill", "health_status: unhealthy", "start", "restart"):
                continue
            moment = event.get("time", now)
            events.append({
                "time": datetime.fromtimestamp(moment, timezone.utc).isoformat(),
                "type": "ERROR" if action in ("die", "oom", "kill", "health_status: unhealthy") else "CONTAINER",
                "source": service,
                "detail": f"Evento Docker: {action}",
                "result": "ERROR" if action in ("die", "oom", "kill", "health_status: unhealthy") else "INFO",
            })
        return events
    except (URLError, TimeoutError, ValueError) as error:
        errors.append("No se pudieron consultar los eventos de Docker.")
        return []


def snapshot():
    errors = []
    try:
        listed = docker_containers()
        if not isinstance(listed, list):
            raise ValueError("Docker devolvió una respuesta inesperada.")
        containers = project_containers(listed)
    except (URLError, TimeoutError, ValueError) as error:
        errors.append("No se pudo consultar el estado de los contenedores.")
        containers = None

    pg_roles, pg_primary = get_postgres_roles(errors)
    mongo_roles, replica_sets = get_mongo_roles(errors)

    groups = []
    for name, tech, expected in NODE_GROUPS:
        groups.append({
            "group": name,
            "tag": tech,
            "nodes": make_nodes(expected, containers),
        })
    groups.append({
        "group": "PostgreSQL — Patroni",
        "tag": f"Primary: {pg_primary or 'no disponible'}",
        "nodes": make_nodes(POSTGRES_NODES, containers, pg_roles),
    })
    groups.append({
        "group": "MongoDB — Replica Sets",
        "tag": "rs0 / rs1",
        "nodes": make_nodes(MONGO_NODES, containers, mongo_roles),
    })

    events = get_docker_events(errors)
    all_events = (RECENT_EVENTS[-40:] + events)[-60:]
    RECENT_EVENTS[:] = RECENT_EVENTS[-40:]
    for group in groups:
        for node in group["nodes"]:
            if node["state"] in ("down", "starting"):
                errors.append(f"{node['id']}: {node['detail']}")

    return {
        "timestamp": datetime.now(timezone.utc).isoformat(),
        "groups": groups,
        "postgres": {"primary": pg_primary, "nodes": list(pg_roles.keys())},
        "mongo": {"replica_sets": replica_sets},
        "events": all_events,
        "errors": list(dict.fromkeys(errors)),
    }


class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/health":
            self.respond(200, {"status": "ok"})
            return
        if self.path != "/snapshot":
            self.respond(404, {"error": "Not found"})
            return
        self.respond(200, snapshot())

    def do_POST(self):
        self.respond(405, {"error": "Method not allowed"})

    def respond(self, status, payload):
        encoded = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(encoded)))
        self.end_headers()
        self.wfile.write(encoded)

    def log_message(self, format_string, *args):
        logging.info("%s %s", self.address_string(), format_string % args)


if __name__ == "__main__":
    ThreadingHTTPServer(("0.0.0.0", 9000), Handler).serve_forever()
