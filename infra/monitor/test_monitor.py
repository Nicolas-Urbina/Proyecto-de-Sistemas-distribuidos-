import os
import unittest
from unittest.mock import patch

import monitor


class ContainerStatusTests(unittest.TestCase):
    def test_running_health_state_is_reported_from_docker(self):
        healthy = monitor.container_status({"State": "running", "Status": "Up 2 minutes (healthy)"})
        unhealthy = monitor.container_status({"State": "running", "Status": "Up 2 minutes (unhealthy)"})

        self.assertEqual(healthy["state"], "online")
        self.assertEqual(unhealthy["state"], "down")

    def test_unknown_docker_status_is_not_reported_as_a_failure(self):
        node = monitor.make_nodes(["modulo-a1"], None)[0]

        self.assertEqual(node["state"], "unknown")

    def test_missing_container_is_reported_as_down(self):
        node = monitor.make_nodes(["modulo-a1"], {})[0]

        self.assertEqual(node["state"], "down")

    def test_project_container_lookup_ignores_other_compose_projects(self):
        containers = [
            {"Id": "monitor-id-123", "Labels": {"com.docker.compose.project": "current", "com.docker.compose.service": "cluster-monitor"}},
            {"Id": "a-current", "Labels": {"com.docker.compose.project": "current", "com.docker.compose.service": "modulo-a1"}},
            {"Id": "a-other", "Labels": {"com.docker.compose.project": "other", "com.docker.compose.service": "modulo-a1"}},
        ]
        with patch.dict(os.environ, {"HOSTNAME": "monitor-id"}):
            selected = monitor.project_containers(containers)

        self.assertEqual(selected["modulo-a1"]["Id"], "a-current")

    def test_snapshot_reports_docker_unavailable_as_unknown(self):
        with (
            patch.object(monitor, "docker_containers", side_effect=monitor.URLError("offline")),
            patch.object(monitor, "get_postgres_roles", return_value=({}, None)),
            patch.object(monitor, "get_mongo_roles", return_value=({}, [])),
            patch.object(monitor, "get_docker_events", return_value=[]),
        ):
            result = monitor.snapshot()

        modulo_a = next(group for group in result["groups"] if group["group"] == "Módulo A — API Gateway")
        self.assertEqual(modulo_a["nodes"][0]["state"], "unknown")
        self.assertIn("No se pudo consultar el estado de los contenedores.", result["errors"])


class DatabaseRoleTests(unittest.TestCase):
    def test_patroni_streaming_replicas_are_online(self):
        with patch.object(
            monitor,
            "fetch_json",
            return_value={
                "members": [
                    {"name": "patroni1", "role": "leader", "state": "running", "lag": 0},
                    {"name": "patroni2", "role": "replica", "state": "streaming", "lag": 2048},
                    {"name": "patroni3", "role": "sync_standby", "state": "streaming", "lag": 0},
                ]
            },
        ):
            errors = []
            roles, primary = monitor.get_postgres_roles(errors)

        self.assertEqual(primary, "patroni1")
        self.assertEqual(roles["patroni1"]["role"], "Primary")
        self.assertEqual(roles["patroni2"]["role"], "Replica")
        self.assertEqual(roles["patroni3"]["role"], "Replica")
        self.assertEqual(roles["patroni2"]["replication_lag_bytes"], 2048)
        self.assertTrue(all(node["state"] == "online" for node in roles.values()))
        self.assertEqual(errors, [])

    def test_mongo_monitor_requires_replica_set_data(self):
        with patch.object(monitor, "fetch_json", return_value={"replica_sets": []}):
            errors = []
            roles, replica_sets = monitor.get_mongo_roles(errors)

        self.assertEqual(roles, {})
        self.assertEqual(replica_sets, [])
        self.assertIn("No se pudo consultar el estado de los Replica Sets de MongoDB.", errors)


if __name__ == "__main__":
    unittest.main()
