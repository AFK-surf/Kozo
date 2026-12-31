from contextlib import ExitStack
import hashlib
import io
import json
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import prepare

OLD = "00000000-0000-0000-0000-000000000001"
NEW = "00000000-0000-0000-0000-000000000002"
SCOPE = {
    "projectId": "00000000-0000-0000-0000-000000000003",
    "environmentId": "00000000-0000-0000-0000-000000000004",
    "serviceId": "00000000-0000-0000-0000-000000000005",
}
OPENAPI_URL = "https://kozo.example.com/api/v1/openapi.json"
SYNC = "/api/v1/sync/workspaces"
ORDINARY = "/api/v1/workspaces"


def connection(*nodes, more=False, cursor=None):
    return {"edges": [{"node": node} for node in nodes],
            "pageInfo": {"hasNextPage": more, "endCursor": cursor}}


def token(*names):
    return {"projectToken": {
        "project": {"id": SCOPE["projectId"], "name": "kozo"},
        "environment": {"id": SCOPE["environmentId"], "name": "production",
                        "serviceInstances": connection(*(
                            {"serviceId": SCOPE["serviceId"], "serviceName": name} for name in names
                        ))},
    }}


def deployment(deployment_id=OLD, status="SUCCESS", stopped=False, **scope):
    return {**SCOPE, **scope, "id": deployment_id, "status": status, "deploymentStopped": stopped}


def state(*deployments, active=(), more=False):
    return {
        "live": connection(*deployments, more=more),
        "serviceInstance": {"activeDeployments": [{"id": item} for item in active]},
    }


def startup_logs(*messages):
    return {"deploymentLogs": [{"message": message} for message in messages]}


def verified_legacy_storage(message="INFO kozo listening on 0.0.0.0:8080, storage s3://fixture, sign-in: github"):
    running = state(deployment(), active=[OLD])
    return [("State", running), ("StartupLogs", startup_logs(message)), ("State", running)]


class OpenApi(io.BytesIO):
    status = 200

    def geturl(self):
        return OPENAPI_URL


class CutoverTest(unittest.TestCase):
    def setUp(self):
        patches = ExitStack()
        self.addCleanup(patches.close)
        patches.enter_context(patch.object(prepare, "LEGACY_ID_SHA256", hashlib.sha256(OLD.encode()).hexdigest()))
        patches.enter_context(patch.dict(prepare.os.environ, {"KOZO_URL": "https://kozo.example.com"}, clear=True))
        self.http = patches.enter_context(patch.object(prepare, "urlopen"))
        self.stderr = patches.enter_context(patch("sys.stderr", new_callable=io.StringIO))
        self.sleep = patches.enter_context(patch.object(prepare.time, "sleep"))
        self.clock = patches.enter_context(patch.object(prepare.time, "monotonic", return_value=0))
        patches.enter_context(patch.object(prepare.subprocess, "run", side_effect=self.request))
        self.responses = [("Target", token("kozo"))]
        self.mutations = []

    def request(self, command, **kwargs):
        self.assertEqual(command[:2], ["railway", "api"])
        self.assertEqual(command[3], "--variables")
        self.assertTrue(kwargs["capture_output"])
        operation = command[2].split()[1].split("(")[0]
        variables = json.loads(command[4])
        if operation in {"Stop", "ById"}:
            self.assertEqual(variables, {"id": OLD})
        if operation == "StartupLogs":
            self.assertEqual(variables, {"id": OLD, "filter": '"kozo listening on"'})
            self.assertIn("filter: $filter, limit: 10) { message }", command[2])
        if operation in {"State", "History"}:
            query_scope = variables["live" if operation == "State" else "input"]
            self.assertEqual({key: query_scope[key] for key in SCOPE}, SCOPE)
        if operation == "Stop":
            self.mutations.append(variables["id"])
        expected, response = self.responses.pop(0)
        self.assertEqual(operation, expected)
        if isinstance(response, int):
            return SimpleNamespace(returncode=response, stdout=b"unexpected private payload")
        envelope = response if "errors" in response else {"data": response}
        return SimpleNamespace(returncode=0, stdout=json.dumps(envelope).encode())

    def assert_prepared(self):
        self.assertEqual(prepare.prepare(), SCOPE["serviceId"])
        self.assertEqual(self.responses, [])

    def assert_blocked(self, message, mutations=()):
        with self.assertRaisesRegex(RuntimeError, message):
            prepare.prepare()
        self.assertEqual(self.mutations, list(mutations))
        self.assertEqual(self.responses, [])

    def test_cross_generation_waits_for_every_replica(self):
        self.responses.extend([
            *verified_legacy_storage(),
            ("Stop", {"deploymentStop": True}),
            ("ById", {"deployment": deployment()}),
            ("ById", {"deployment": deployment()}),
            ("ById", {"deployment": deployment(stopped=True)}),
            ("State", state(deployment(stopped=True), active=[OLD])),
        ])
        self.assert_prepared()
        self.assertEqual(self.mutations, [OLD])
        self.assertEqual(self.sleep.call_count, 2)
        self.http.assert_not_called()
        self.assertEqual(
            [line for line in self.stderr.getvalue().splitlines()
             if line.startswith("Legacy deployment status=")],
            ["Legacy deployment status=SUCCESS deploymentStopped=false",
             "Legacy deployment status=SUCCESS deploymentStopped=true"],
        )

    def test_local_storage_from_colored_startup_can_cut_over(self):
        self.responses.extend([
            *verified_legacy_storage(
                "\x1b[1;34mINFO\x1b[0m kozo listening on ::1:8080, storage local:///fixture, sign-in: github"
            ),
            ("Stop", {"deploymentStop": True}),
            ("ById", {"deployment": deployment(status="REMOVED", stopped=True)}),
            ("State", state()),
        ])
        self.assert_prepared()
        self.assertEqual(self.mutations, [OLD])

    def test_unverified_storage_blocks_before_stop(self):
        local = "kozo listening on 0.0.0.0:8080, storage local:///fixture"
        s3 = "kozo listening on 0.0.0.0:8080, storage s3://fixture"
        for response, error in [
            (startup_logs(), "No legacy Kozo startup storage evidence"),
            (startup_logs("other log mentions " + s3), "Could not read legacy Kozo startup storage evidence"),
            (startup_logs("kozo listening on 0.0.0.0:8080, storage s3://, sign-in: github"),
             "Could not read legacy Kozo startup storage evidence"),
            (startup_logs("kozo listening on 0.0.0.0:8080, storage ssh://fixture.invalid/folder"),
             "Legacy Kozo storage is unsupported or ambiguous"),
            (startup_logs(local, s3), "Legacy Kozo storage is unsupported or ambiguous"),
            ({"errors": [{"message": "Not Authorized: fixture-private.invalid"}]},
             "Railway GraphQL request failed"),
            (1, "Railway API request failed"),
        ]:
            with self.subTest(error=error):
                self.responses = [
                    ("Target", token("kozo")),
                    ("State", state(deployment(), active=[OLD])),
                    ("StartupLogs", response),
                ]
                self.assert_blocked(f"^{error}$")

    def test_deployment_change_during_storage_verification_blocks_stop(self):
        self.responses.extend([
            ("State", state(deployment(), active=[OLD])),
            ("StartupLogs", startup_logs("kozo listening on 0.0.0.0:8080, storage s3://fixture")),
            ("State", state(deployment(NEW), active=[NEW])),
        ])
        self.assert_blocked("Legacy Kozo deployment changed during storage verification")

    def test_single_engine_has_no_stop_and_rechecks_the_running_id(self):
        current = state(deployment(NEW), active=[NEW])
        self.responses.extend([("State", current), ("State", current)])
        self.http.return_value = OpenApi(json.dumps({"paths": {
            ORDINARY: {"get": {"operationId": "workspace.list"}},
            SYNC: {"post": {"operationId": "workspace.create"}},
        }}).encode())
        self.assert_prepared()
        self.assertEqual(self.mutations, [])
        request = self.http.call_args.args[0]
        self.assertEqual(request.full_url, OPENAPI_URL)
        self.assertEqual(request.header_items(), [("Cache-control", "no-cache")])

    def test_unknown_running_deployment_cannot_authorize_a_stop_or_upload(self):
        for paths in [
            {SYNC: {"post": {"operationId": "workspace.create_sync"}}},
            {SYNC: {"post": {"operationId": "workspace.create"}}, ORDINARY: {"post": {}}},
            {SYNC: {"post": {"operationId": "workspace.create"}},
             "/second": {"post": {"operationId": "workspace.create_sync"}}},
        ]:
            with self.subTest(paths=paths):
                # A healthy unpinned ID has to prove the generation through OpenAPI.
                self.responses = [("Target", token("kozo")), ("State", state(deployment(NEW), active=[NEW]))]
                self.http.return_value = OpenApi(json.dumps({"paths": paths}).encode())
                self.assert_blocked("does not confirm a single workspace engine")

    def test_retry_after_stop_response_is_lost(self):
        self.responses.extend([
            *verified_legacy_storage(),
            ("Stop", 1),
        ])
        self.assert_blocked("Railway API request failed", mutations=[OLD])

        self.responses.extend([
            ("Target", token("kozo")),
            ("State", state(deployment(status="REMOVING"), active=[OLD])),
            ("ById", {"deployment": deployment(status="REMOVED", stopped=True)}),
            ("State", state()),
        ])
        self.assert_prepared()
        self.assertEqual(self.mutations, [OLD])

    def test_retry_with_stopped_success_never_stops_again(self):
        stopped = deployment(stopped=True)
        for active in ([], [OLD]):
            with self.subTest(active=active):
                snapshot = state(stopped, active=active)
                self.responses = [
                    ("Target", token("kozo")),
                    ("State", snapshot),
                    ("ById", {"deployment": stopped}),
                    ("State", snapshot),
                ]
                self.assert_prepared()
                self.assertEqual(self.mutations, [])
                self.sleep.assert_not_called()

    def test_stopped_success_with_another_active_or_pending_deployment_blocks_upload(self):
        stopped = deployment(stopped=True)
        conflicts = [
            state(stopped, active=[OLD, NEW]),
            state(stopped, deployment(NEW, "QUEUED"), active=[OLD]),
            state(active=[OLD, NEW]),
            state(deployment(NEW, "DEPLOYING")),
            state(deployment(), active=[OLD]),
        ]
        for snapshot in conflicts:
            with self.subTest(snapshot=snapshot):
                self.responses = [
                    ("Target", token("kozo")),
                    ("State", state(stopped, active=[OLD])),
                    ("ById", {"deployment": stopped}),
                    ("State", snapshot),
                ]
                self.assert_blocked("Multiple|additional|active or pending after")

    def test_stopped_flag_cannot_authorize_a_pending_legacy_or_nonlegacy_deployment(self):
        for current, active, error in [
            (deployment(status="QUEUED", stopped=True), [], "not in a stoppable or stopping state"),
            (deployment(NEW, stopped=True), [NEW], "inconsistent state"),
        ]:
            with self.subTest(current=current):
                self.responses = [("Target", token("kozo")), ("State", state(current, active=active))]
                self.assert_blocked(error)

    def test_retry_after_a_failed_upload_can_find_the_stopped_legacy_id(self):
        self.responses.extend([
            ("State", state()),
            ("History", {"deployments": connection({"id": NEW}, more=True, cursor="next")}),
            ("History", {"deployments": connection({"id": OLD})}),
            ("ById", {"deployment": deployment(status="REMOVED", stopped=True)}),
            ("State", state(active=[OLD])),
        ])
        self.assert_prepared()
        self.assertEqual(self.mutations, [])

    def test_multiple_or_untracked_deployments_block_before_stop(self):
        cases = [
            state(deployment(), deployment(NEW, "QUEUED"), active=[OLD]),
            state(deployment(), active=[OLD, NEW]),
            state(deployment(), active=[OLD], more=True),
        ]
        for snapshot in cases:
            with self.subTest(snapshot=snapshot):
                self.responses = [("Target", token("kozo")), ("State", snapshot)]
                self.assert_blocked("Multiple|additional")

    def test_parallel_deployment_during_drain_blocks_upload(self):
        self.responses.extend([
            *verified_legacy_storage(),
            ("Stop", {"deploymentStop": True}),
            ("ById", {"deployment": deployment(status="REMOVED", stopped=True)}),
            ("State", state(deployment(NEW, "DEPLOYING"))),
        ])
        self.assert_blocked("active or pending after", mutations=[OLD])

    def test_unknown_status_and_permission_error_block_before_stop(self):
        for snapshot, message in [
            (state(deployment(status="UNFAMILIAR")), "stoppable or stopping state"),
            ({"data": state(), "errors": [{"message": "Not Authorized"}]}, "GraphQL request failed"),
        ]:
            with self.subTest(snapshot=snapshot):
                self.responses = [("Target", token("kozo")), ("State", snapshot)]
                self.assert_blocked(message)

    def test_permission_denied_on_stop_blocks_upload(self):
        self.responses.extend([
            *verified_legacy_storage(),
            ("Stop", {"data": {"deploymentStop": False}, "errors": [{"message": "Not Authorized"}]}),
        ])
        self.assert_blocked("GraphQL request failed", mutations=[OLD])

    def test_old_deployment_must_belong_to_the_unique_target_service(self):
        self.responses = [("Target", token("kozo", "Kozo"))]
        self.assert_blocked("exactly one Railway service")
        self.responses.extend([
            ("Target", token("kozo")),
            ("State", state(deployment(serviceId=NEW), active=[OLD])),
        ])
        self.assert_blocked("outside the selected service")

    def test_absent_instance_confirmation_blocks_upload(self):
        for status in ("SUCCESS", "REMOVED"):
            with self.subTest(status=status):
                self.clock.side_effect = [0, 61]
                self.mutations = []
                self.responses = [
                    ("Target", token("kozo")),
                    *verified_legacy_storage(),
                    ("Stop", {"deploymentStop": True}),
                    ("ById", {"deployment": deployment(status=status)}),
                ]
                self.assert_blocked("did not confirm all legacy instances stopped", mutations=[OLD])
