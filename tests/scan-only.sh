#!/usr/bin/env bash
# INSTALL.md's "Scan only, before granting eBPF": scan-only.yml with the
# pinned published images. Checks that no container started holds BPF,
# PERFMON or SYS_ADMIN, that RailDash gets the demo agent's ASP, and that the
# lists only the sensors fill read BLIND, not "none", while what the scan
# reads itself is ANSWERED.
#
# Run only on a disposable host: railmon-scan still runs in the host's PID
# namespace with SYS_PTRACE and mounts the Docker socket.
set -euo pipefail
cd "$(dirname "$0")/.."
for tool in docker jq python3; do
  command -v "$tool" > /dev/null || { echo "needs $tool on PATH" >&2; exit 2; }
done
: "${COMPOSE_PROJECT_NAME:?set a unique compose project name}"
: "${EVIDENCE_DIR:?set an evidence directory outside the checkout}"
mkdir -p "$EVIDENCE_DIR"
export SCAN_INTERVAL="${SCAN_INTERVAL:-10}" DEMO_INTERVAL="${DEMO_INTERVAL:-5}"
compose=(docker compose -f docker-compose.yml -f scan-only.yml)
services=(raildash railmon-scan demo-agent)

[[ -z "$(docker ps -aq --filter "name=^datrail-demo-agent$")" ]] \
  || { echo "a container named datrail-demo-agent exists: stop your stack first (docker compose down)" >&2; exit 1; }

cleanup() {
  status=$?
  for service in "${services[@]}"; do
    "${compose[@]}" logs --no-color "$service" > "$EVIDENCE_DIR/$service.log" 2>&1 || true
  done
  "${compose[@]}" ps -a > "$EVIDENCE_DIR/services.txt" 2>&1 || true
  "${compose[@]}" down -v --remove-orphans > /dev/null 2>&1 || true
  exit "$status"
}
trap cleanup EXIT

# INSTALL's command, word for word.
"${compose[@]}" up -d --no-deps "${services[@]}" 2>&1 | tee "$EVIDENCE_DIR/up.log"

# Only the three services named run, and none of them holds a capability
# the sensors need for eBPF.
started=$("${compose[@]}" ps -a --format '{{.Service}}' | sort | tr '\n' ' ')
[[ $started == "demo-agent raildash railmon-scan " ]] \
  || { echo "scan only started other services: $started" >&2; exit 1; }
for id in $("${compose[@]}" ps -q); do
  docker inspect --format '{{index .Config.Labels "com.docker.compose.service"}} privileged={{.HostConfig.Privileged}} cap_add={{json .HostConfig.CapAdd}}' "$id"
done | sort | tee "$EVIDENCE_DIR/privileges.txt"
! grep -q 'privileged=true' "$EVIDENCE_DIR/privileges.txt" \
  || { echo "a container runs privileged" >&2; exit 1; }
! grep -Eq '"(CAP_)?(BPF|PERFMON|SYS_ADMIN)"' "$EVIDENCE_DIR/privileges.txt" \
  || { echo "a container holds BPF, PERFMON or SYS_ADMIN" >&2; exit 1; }
echo "ok    only raildash, railmon-scan and demo-agent run; none holds BPF, PERFMON or SYS_ADMIN, none is privileged" \
  | tee "$EVIDENCE_DIR/acceptance.txt"

token=""
for _ in $(seq 120); do
  token=$("${compose[@]}" exec -T raildash cat /data/raildash.db.token 2>/dev/null || true)
  [[ -n "$token" ]] && break
  sleep 1
done
[[ -n "$token" ]] || { echo "RailDash never wrote its token file" >&2; exit 1; }

RAILDASH_TOKEN_VALUE="$token" python3 - "http://127.0.0.1:${RAILDASH_PORT:-8000}" "$COMPOSE_PROJECT_NAME" <<'PY' \
  | tee -a "$EVIDENCE_DIR/acceptance.txt"
import json, os, sys, time
from urllib.error import URLError
from urllib.request import Request, urlopen

base, project = sys.argv[1], sys.argv[2]
token = os.environ["RAILDASH_TOKEN_VALUE"]

def api(path, token=None):
    headers = {"X-RailDash-Token": token} if token else {}
    with urlopen(Request(base + path, headers=headers), timeout=30) as response:
        return json.load(response)

def ours(identity):
    value = identity.get("value")
    return (identity.get("kind") == "deployment_compose" and isinstance(value, dict)
            and value.get("project") == project and value.get("service") == "demo-agent")

bundle, deadline = None, time.monotonic() + 300
while bundle is None and time.monotonic() < deadline:
    try:
        asps = [a for a in api("/api/asps?limit=50")["items"] if ours(a.get("agent_identity") or {})]
        if asps:
            bundle = api(f"/api/asps/{asps[0]['asp_id']}/bundle", token)
    except (URLError, OSError, KeyError, ValueError):
        pass
    if bundle is None:
        time.sleep(3)
if bundle is None:
    sys.exit("FAIL  RailDash has no ASP of the demo agent within 300 s")
attributes = bundle["attributes"]
status = {name: (attributes.get(name) or {}).get("status") for name in attributes}
print("      statuses: " + json.dumps(status, sort_keys=True))
sensors = ("observed_destinations", "observed_listeners", "observed_file_access")
wrong = [f"{name} {status.get(name)}" for name in sensors if status.get(name) != "BLIND"]
if wrong:
    sys.exit("FAIL  without the sensors these must read BLIND, never an answer: " + ", ".join(wrong))
# From rule pack 26 the source is listed with the setting off too, as not attempted (DR-367).
if ((bundle.get("inputs_attempted") or {}).get("file_content") or {}).get("attempted"):
    sys.exit("FAIL  scan-only.yml turns RAIL_FILE_CONTENT off, yet the bundle says file content was read")
if status.get("system_info") != "ANSWERED":
    sys.exit(f"FAIL  the scan itself didn't answer system_info: {status.get('system_info')}")
answered = sorted(name for name, s in status.items() if s == "ANSWERED")
print(f"ok    the demo agent's ASP is in RailDash: {len(answered)} attributes answered by the scan, "
      f"and {', '.join(sensors)} read BLIND")
PY
