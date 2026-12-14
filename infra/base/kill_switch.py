import datetime
import json
import os
import urllib.request

API = os.environ.get("SCW_API_URL", "https://api.scaleway.com")  # set by tests
ZONE = os.environ["ZONE"]
PROJECT = os.environ["PROJECT_ID"]
TAG = os.environ["TAG"]
MAX_AGE = float(os.environ["MAX_AGE_MINUTES"])
LIVE = os.environ.get("LIVE") == "true"
KEY = os.environ["SCW_SECRET_KEY"]


def call(method, path, body=None):
    request = urllib.request.Request(
        API + path,
        method=method,
        headers={"X-Auth-Token": KEY, "Content-Type": "application/json"},
        data=None if body is None else json.dumps(body).encode(),
    )
    with urllib.request.urlopen(request, timeout=30) as response:
        data = response.read()
    return json.loads(data) if data else {}


def act(what, method, path, body=None):
    if not LIVE:
        print(f"SIMULATED: would {what}")
        return
    try:
        call(method, path, body)
        print(f"done: {what}")
    except Exception as error:
        print(f"FAILED: {what}: {error}")


now = datetime.datetime.now(datetime.timezone.utc)
servers = call("GET", f"/instance/v1/zones/{ZONE}/servers?project={PROJECT}&tags={TAG}&per_page=100")["servers"]
for server in servers:
    name, state, sid = server["name"], server["state"], server["id"]
    age = (now - datetime.datetime.fromisoformat(server["creation_date"])).total_seconds() / 60
    if state in ("starting", "running") and age < MAX_AGE:
        print(f"keep {name}: {state}, {age:.0f} min old")
        continue
    if state == "stopping":
        print(f"{name} is stopping, next run")
    elif state == "stopped":
        act(f"delete {name} ({state}, {age:.0f} min)", "DELETE", f"/instance/v1/zones/{ZONE}/servers/{sid}")
    else:  # too old, or "stopped in place", which is still billed
        act(f"terminate {name} ({state}, {age:.0f} min)", "POST",
            f"/instance/v1/zones/{ZONE}/servers/{sid}/action", {"action": "terminate"})

# Terminating a server leaves its volumes behind, and they are billed.
volumes = call("GET", f"/block/v1/zones/{ZONE}/volumes?project_id={PROJECT}&page_size=100")["volumes"]
for volume in volumes:
    if volume["status"] == "available" and not volume.get("references"):
        act(f"delete volume {volume['name']} ({volume['id']})", "DELETE", f"/block/v1/zones/{ZONE}/volumes/{volume['id']}")

print(f"checked {len(servers)} VM(s), {len(volumes)} volume(s)")
