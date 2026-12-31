"""Gate the Railway upload on a safe transition from the last dual-engine release."""
import hashlib
import json
import os
import re
import subprocess
import sys
import time
import uuid
from urllib.request import Request, urlopen

# Deployment printed by the successful 55cb2c3 release:
# https://github.com/AFK-surf/Kozo/actions/runs/52822301285/job/163510837380
LEGACY_ID_SHA256 = "baaf78f3cb332000f3740c1c11a63a7ade1de5c879ed3ad0e3e4512a8a76667a"
STOPPED = {"REMOVED", "STOPPED"}
STOPPING = {"SUCCESS", "REMOVING", *STOPPED}
DEPLOYMENT_STATUSES = {
    "BUILDING", "CRASHED", "DEPLOYING", "FAILED", "INITIALIZING",
    "NEEDS_APPROVAL", "QUEUED", "SKIPPED", "SLEEPING", "WAITING", *STOPPING,
}
DEPLOYMENT_FIELDS = "id projectId environmentId serviceId status deploymentStopped"

TARGET = """
query Target {
  projectToken {
    project { id name }
    environment {
      id name
      serviceInstances(first: 50) {
        edges { node { serviceId serviceName } }
        pageInfo { hasNextPage }
      }
    }
  }
}
"""
STATE = f"""
query State($live: DeploymentListInput!, $serviceId: String!, $environmentId: String!) {{
  serviceInstance(serviceId: $serviceId, environmentId: $environmentId) {{
    activeDeployments {{ id }}
  }}
  live: deployments(input: $live, first: 2) {{
    edges {{ node {{ {DEPLOYMENT_FIELDS} }} }}
    pageInfo {{ hasNextPage }}
  }}
}}
"""
HISTORY = """
query History($input: DeploymentListInput!, $after: String) {
  deployments(input: $input, first: 50, after: $after) {
    edges { node { id } }
    pageInfo { hasNextPage endCursor }
  }
}
"""
STARTUP_LOGS = """
query StartupLogs($id: String!, $filter: String!) {
  deploymentLogs(deploymentId: $id, filter: $filter, limit: 10) { message }
}
"""
# The legacy logger can emit an INFO prefix with or without ANSI coloring.
STARTUP_MESSAGE = re.compile(
    r"^(?:(?:INFO|\x1b\[1;34mINFO\x1b\[0m) )?kozo listening on "
    r"\S+:[0-9]+, storage ([a-z][a-z0-9+.-]*)://(?=[^\s,])"
)
STOP = "mutation Stop($id: String!) { deploymentStop(id: $id) }"
DEPLOYMENT = f"query ById($id: String!) {{ deployment(id: $id) {{ {DEPLOYMENT_FIELDS} }} }}"


def require(condition, message):
    if not condition:
        raise RuntimeError(message)


def graphql(query, **variables):
    result = subprocess.run(
        ["railway", "api", query, "--variables", json.dumps(variables)],
        capture_output=True, check=False, timeout=10,
    )
    require(result.returncode == 0, "Railway API request failed")
    response = json.loads(result.stdout)
    require(not response.get("errors"), "Railway GraphQL request failed")
    return response["data"]


def target():
    token = graphql(TARGET)["projectToken"]
    environment = token["environment"]
    require(token["project"]["name"] == "kozo" and environment["name"] == "production",
            "Railway project token does not target kozo production")
    services = environment["serviceInstances"]
    require(services["pageInfo"]["hasNextPage"] is False, "Railway service list is incomplete")
    candidates = [edge["node"] for edge in services["edges"]
                  if edge["node"]["serviceName"].casefold() == "kozo"]
    require(len(candidates) == 1 and candidates[0]["serviceName"] == "kozo",
            "Expected exactly one Railway service named kozo")
    return {
        "projectId": str(uuid.UUID(token["project"]["id"])),
        "environmentId": str(uuid.UUID(environment["id"])),
        "serviceId": str(uuid.UUID(candidates[0]["serviceId"])),
    }


def check_scope(deployment, scope):
    require(all(deployment[key] == value for key, value in scope.items()),
            "Railway deployment is outside the selected service")


def state(scope):
    result = graphql(
        STATE,
        live={**scope, "status": {"notIn": ["FAILED", "SKIPPED", "REMOVED"]}},
        serviceId=scope["serviceId"],
        environmentId=scope["environmentId"],
    )
    live = result["live"]
    require(live["pageInfo"]["hasNextPage"] is False and len(live["edges"]) <= 1,
            "Multiple Railway deployments are active or pending")
    active = [item["id"] for item in result["serviceInstance"]["activeDeployments"]]
    if not live["edges"]:
        # A stale reference to the old deployment still needs a point read.
        require(not active or (len(active) == 1 and legacy_id(active[0])),
                "Railway reports an additional running deployment")
        return None
    current = live["edges"][0]["node"]
    check_scope(current, scope)
    require(not active or active == [current["id"]],
            "Railway reports an additional running deployment")
    if stopped_legacy(current):
        return current
    if current["status"] == "SUCCESS":
        require(active == [current["id"]] and current["deploymentStopped"] is False,
                "Railway reports inconsistent state for the running deployment")
    if current["status"] in STOPPED and current["deploymentStopped"] is True:
        require(not active, "Railway still reports the stopped deployment as active")
    return current


def legacy_id(deployment_id):
    return hashlib.sha256(deployment_id.encode("ascii")).hexdigest() == LEGACY_ID_SHA256


def find_retired_legacy(scope):
    # A failed first upload can leave newer terminal records ahead of the old one.
    after = None
    cursors = set()
    while True:
        page = graphql(HISTORY, input={**scope, "status": {"in": ["REMOVED"]}}, after=after)
        deployments = page["deployments"]
        for edge in deployments["edges"]:
            deployment_id = edge["node"]["id"]
            if legacy_id(deployment_id):
                return deployment_id
        if deployments["pageInfo"]["hasNextPage"] is False:
            raise RuntimeError("No running Kozo deployment or matching retired legacy deployment")
        after = deployments["pageInfo"]["endCursor"]
        require(after and after not in cursors, "Railway deployment history is incomplete")
        cursors.add(after)


def verify_single_engine():
    url = os.environ["KOZO_URL"] + "/api/v1/openapi.json"
    with urlopen(Request(url, headers={"Cache-Control": "no-cache"}), timeout=10) as response:
        require(response.status == 200 and response.geturl() == url, "Could not verify Kozo OpenAPI")
        paths = json.load(response)["paths"]
    creation_ops = [
        (path, method, operation["operationId"])
        for path, methods in paths.items()
        for method, operation in methods.items()
        if isinstance(operation, dict)
        and operation.get("operationId") in {"workspace.create", "workspace.create_sync"}
    ]
    require(creation_ops == [("/api/v1/sync/workspaces", "post", "workspace.create")]
            and "post" not in paths.get("/api/v1/workspaces", {}),
            "Running Kozo OpenAPI does not confirm a single workspace engine")


def verify_legacy_storage(deployment_id):
    logs = graphql(STARTUP_LOGS, id=deployment_id, filter='"kozo listening on"')["deploymentLogs"]
    require(isinstance(logs, list) and logs, "No legacy Kozo startup storage evidence")
    schemes = set()
    for log in logs:
        message = log.get("message") if isinstance(log, dict) else None
        match = STARTUP_MESSAGE.match(message) if isinstance(message, str) else None
        require(match, "Could not read legacy Kozo startup storage evidence")
        schemes.add(match[1])
    require(schemes in ({"local"}, {"s3"}), "Legacy Kozo storage is unsupported or ambiguous")


def stopped_legacy(deployment):
    return (
        deployment["status"] in STOPPING
        and deployment["deploymentStopped"] is True
        and legacy_id(deployment["id"])
    )


def wait_for_stop(scope, deployment_id):
    # Railway's all-instances-stopped flag can become true while status is SUCCESS.
    deadline = time.monotonic() + 60
    previous = None
    while True:
        deployment = graphql(DEPLOYMENT, id=deployment_id)["deployment"]
        check_scope(deployment, scope)
        require(deployment["id"] == deployment_id, "Railway returned a different deployment")
        status, stopped = deployment["status"], deployment["deploymentStopped"]
        require(type(stopped) is bool, "Railway returned an invalid deploymentStopped flag")
        observation = (status if status in DEPLOYMENT_STATUSES else "UNKNOWN", stopped)
        if observation != previous:
            print(f"Legacy deployment status={observation[0]} deploymentStopped={str(stopped).lower()}",
                  file=sys.stderr)
            previous = observation
        if stopped_legacy(deployment):
            current = state(scope)
            require(current is None or (current["id"] == deployment_id and stopped_legacy(current)),
                    "A Railway deployment is active or pending after stopping legacy Kozo")
            return
        require(status in STOPPING,
                "Unexpected Railway status while checking the legacy deployment stop")
        require(time.monotonic() < deadline, "Railway did not confirm all legacy instances stopped")
        time.sleep(2)


def prepare():
    scope = target()
    current = state(scope)
    if current is None:
        deployment_id = find_retired_legacy(scope)
    else:
        deployment_id = str(uuid.UUID(current["id"]))
        if not legacy_id(deployment_id):
            require(current["status"] == "SUCCESS", "Another Railway deployment is pending")
            verify_single_engine()
            require(state(scope) == current, "The running Kozo deployment changed during verification")
            print("Kozo already runs the single engine", file=sys.stderr)
            return scope["serviceId"]
        if not stopped_legacy(current):
            require(current["status"] in STOPPING,
                    "The legacy Kozo deployment is not in a stoppable or stopping state")
            if current["status"] == "SUCCESS":
                verify_legacy_storage(deployment_id)
                require(state(scope) == current, "Legacy Kozo deployment changed during storage verification")
                print("Stopping the verified legacy Kozo deployment", file=sys.stderr)
                require(graphql(STOP, id=deployment_id)["deploymentStop"] is True,
                        "Railway did not accept the legacy deployment stop")

    wait_for_stop(scope, deployment_id)
    print("Railway confirmed the legacy deployment is stopped", file=sys.stderr)
    return scope["serviceId"]


if __name__ == "__main__":
    try:
        require(os.environ.get("RAILWAY_TOKEN"), "A Railway project token is required")
        print(prepare())
    except RuntimeError as exc:
        sys.exit(str(exc))
    except (KeyError, TypeError, ValueError, AttributeError, OSError, subprocess.TimeoutExpired):
        sys.exit("Could not verify Railway deployment state")
