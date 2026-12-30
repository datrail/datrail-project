#!/usr/bin/env python3
"""Check what the README's quick start promises, against a running stack.

With nobody touching the stack after `docker compose up -d`:

1. the agent's HTTPS calls reach RailDash as interactions (collect);
2. an evidence bundle arrives as an Agent Security Profile (scan
   --interval) and carries the agent's listening socket (listen) and the
   demo script it reads on every call (files);

then, driving RailDash's own HTTP routes the way the dashboard does:

3. switching to a locked baseline makes the agent's newest ASP ALIGNED. An
   unchanged agent's later scans re-send that same bundle, which RailDash
   keeps as one ASP (DR-157), so no new ASP is expected here, and any that
   arrives while the agent keeps doing its normal work must be ALIGNED: the
   evidence, the file list included, does not churn;
4. a port the agent opens afterwards (the README's drift step) makes the
   next interval scan deliver a new ASP, unprompted, that is
   DRIFT_DETECTED with observed_listeners among the changes. The command
   that opens it is a new process reading files of its own before it
   listens, so a scan in between may deliver an ASP that drifted on
   observed_file_access alone; any other new ASP must be ALIGNED;
5. the Data Guardrail (DR-184 M4, the design's §6 step 4), in the demo
   runbook's order (A4), after the drift step: adopting the unedited proposal from that
   baseline is Violated by exactly the agent's own listener on 8443 and the
   port the drift step opened. The proposal allows exactly the
   --proposal-allows listeners (OpenShell's DNS, DR-247), and no other port.
   Its calls to 127.0.0.1 are not out of spec: the agent declares
   its MCP server, https://127.0.0.1:8443/mcp, so the proposal seeds
   127.0.0.1 and `demo` from its configuration (DR-237). Nothing else: the
   Python commands the walk runs in the agent write bytecode caches, which
   the proposal allows (DR-201). Allow all on the ports (one version,
   DR-202) is Held once the next scan, capture and heartbeat arrive;
6. then, in the agent: a port opened after Held (the design's step 4(a),
   DR-236) is exactly one `service_ports` violation, and Violated; Allow
   this on it is Held again, so the steps after it start from Held. Then
   writing /data/report.zip is a `saved_files`
   violation; a POST with a body to a host outside both lists is an
   `uploads` and an `out_of_spec_calls` violation, and repeating it after
   Acknowledge re-opens the row; a GET without a body to a second such host
   is an `out_of_spec_calls` violation only. The requests go to the agent's
   own HTTPS server with another Host header, which is what RailDash judges
   them by, so no outside network is involved. The collector follows only
   the agent's own process session, not a `docker exec`, so they are seen
   on the server's side, as the agent's server reads them;
7. data actions (DR-205), the KubeCon step: the demo agent declares its
   MCP server as `demo`, lists its tools (read_doc, upload_file) and reads
   through read_doc, so the proposal allows mcp__demo__read_doc and lists
   mcp__demo__upload_file as blocked until allowed. The demo client also
   opens the server's GET stream and ends its session with a DELETE every
   cycle; neither is a call, and the exact-row checks, run while it does,
   prove neither makes a row (DR-237). Then, in the agent: an upload_file
   with a PNG is a `data_actions` upload violation with bytes, carrying an
   image; a tool the server never listed is unclassified, and "not
   offered" once the 60 s delay has passed; a POST to /mcp that isn't
   JSON-RPC is an unreadable call.

Whenever the guardrail is checked, each rule's shown state must agree with
its rows: `violated` exactly while the rule has a counting row (DR-200).

The agent is the demo agent (`--agent compose:demo-agent`, which RailDash
knows by its Compose project and service) or, for INSTALL.md's "Watch your
own agent", a container the user started (`--agent key:my-agent`, known by
the scanner's agent key). Either one serves the demo's HTTPS on 8443.

The local write token comes from RAILDASH_TOKEN_VALUE, never argv.
"""

from __future__ import annotations

import argparse
import json
import os
import shlex
import subprocess
import sys
import time
from pathlib import Path
from typing import Any, Callable
from urllib.error import URLError
from urllib.request import Request, urlopen

DEMO_PORT = 8443
# The port the drift step opens, which the guardrail is adopted with.
DRIFT_PORT = 9000
# DR-236: the port --open-new-port opens once the guardrail is Held, which
# no version allowed: not DEMO_PORT, DRIFT_PORT or a platform listener.
NEW_PORT = 9100
# The agent runs this script for every call it makes (the RailMon image's
# local demo), so railmon-files must report it read.
DEMO_SCRIPT = "/opt/railmon/tools/local-demo/demo_client.py"
# DR-205: the demo's MCP server is at /mcp on DEMO_PORT. The agent declares
# it as `demo` (AGENT_MCP_NAME/AGENT_MCP_URL, DR-237), so RailDash names its
# tools mcp__demo__<tool>; the endpoint still names the unreadable and "not
# offered" rows.
DEMO_MCP_CALL = "/opt/railmon/tools/local-demo/demo_mcp_call.py"
MCP_SERVER = "demo"
MCP_ENDPOINT = "127.0.0.1:8443/mcp"


def row_key(row: dict) -> tuple[str, str]:
    """A guardrail row's rule and item. RailDash up to v0.2.0-rc.25 names the
    MCP endpoint without its port (DR-394); that reads as the same row."""
    return row["rule"], row["item"].replace("127.0.0.1/mcp", MCP_ENDPOINT)


MCP_TOOL_PREFIX = f"mcp__{MCP_SERVER}__"
DATA_ACTIONS = "data_actions"
EGRESS = "egress_containment"
CONTAINED_LEVELS = ("allow_list_enforced", "no_network", "internal_network")
# Past RailMon's (AgentSight's) 1 MiB HTTP body bound.
BIG_CALL_BYTES = 1_500_000


def api(base: str, path: str, token: str | None = None, body: dict | None = None) -> Any:
    headers = {"Content-Type": "application/json"}
    if token:
        headers["X-RailDash-Token"] = token
    data = json.dumps(body).encode() if body is not None else None
    request = Request(base + path, data=data, headers=headers,
                      method="POST" if body is not None else "GET")
    with urlopen(request, timeout=30) as response:
        return json.load(response)


def wait_for(what: str, check: Callable[[], Any], timeout: float, every: float = 2.0) -> Any:
    deadline = time.monotonic() + timeout
    while True:
        try:
            result = check()
        except (URLError, OSError, KeyError, ValueError):
            result = None
        if result:
            print(f"ok:   {what}", flush=True)
            return result
        if time.monotonic() > deadline:
            sys.exit(f"FAIL: {what} (gave up after {timeout:.0f}s)")
        time.sleep(every)


EXFIL_HOST = "exfil.example"
SECOND_HOST = "second.example"
SEARCH_HOST = "search.example"
# Run in the agent with `python3 -c AGENT_REQUEST <method> <host> [json]`:
# one HTTPS request to the agent's own server on 8443 with that Host header;
# for POST, the `report.zip` step 6b saves, sent as `application/zip`, or
# with `json` a search query's few parameters as `application/json`; for GET
# no body. A file media type is a real upload (RailDash's body-kind step 1, REST
# uploads design in railxia/docs `design/2026-10-30-rest-uploads`), not a few
# parameters, so the POST is an `uploads` row whether or not RailDash reads
# body kinds. The collector doesn't capture this client
# (a `docker exec` is outside the agent container's process tree); it
# captures the agent's own server reading the request, Host header and body
# included. The demo server answers a GET to /upload with 404, which is
# still a call. The certificate is the demo's throwaway one, hence no
# verification.
AGENT_REQUEST = """
import http.client, ssl, sys
method, host = sys.argv[1], sys.argv[2]
query = sys.argv[3:] == ["json"]
conn = http.client.HTTPSConnection("127.0.0.1", 8443, context=ssl._create_unverified_context(), timeout=10)
headers = {"Host": host}
body = None
if method == "POST" and query:
    body = b'{"q": "invoices 2026", "limit": 20}'
    headers["Content-Type"] = "application/json"
elif method == "POST":
    body = b"report\\n"
    headers["Content-Type"] = "application/zip"
conn.request(method, "/search" if query else "/upload", body=body, headers=headers)
print(method, host, conn.getresponse().status)
"""


class Guardrail:
    """The agent's Data Guardrail, through RailDash's token-gated routes."""

    def __init__(self, base: str, token: str, ours: Callable[[dict], bool]) -> None:
        self.base, self.token, self.ours = base, token, ours
        self.ref: str | None = None

    def _agent_ref(self) -> str:
        if self.ref is None:
            agents = api(self.base, "/api/guardrails", self.token)
            [agent] = [a for a in agents if self.ours(a.get("agent_identity") or {})]
            self.ref = agent["agent_ref"]
        return self.ref

    def detail(self) -> dict:
        return api(self.base, f"/api/guardrails/{self._agent_ref()}", self.token)

    def adopt(self, alignment_version_id: str) -> dict:
        """Adopt the unedited proposal; returns that proposal (only shown
        while no version is active)."""
        proposal = self.detail()["proposal"]
        if not proposal or not proposal.get("guardrail"):
            sys.exit(f"FAIL: no guardrail was proposed for the agent: {proposal}")
        print(f"      proposal: {json.dumps(proposal['guardrail']['rules'])}")
        print(f"      would be violations: "
              f"{[(v['rule'], v['item']) for v in proposal['would_be_violations']]}")
        adopted = api(self.base, f"/api/alignments/{alignment_version_id}/guardrail", self.token, {})
        print(f"ok:   adopted the unedited proposal as {adopted['guardrail']['version']}")
        return proposal

    def rows(self) -> dict[tuple[str, str], dict]:
        return {row_key(r): r for r in self.detail()["rows"]}

    def row(self, rule: str, item: str) -> dict | None:
        return self.rows().get((rule, item))

    def wait_for(self, what: str, check: Callable[[], Any], timeout: float = 180) -> Any:
        try:
            return wait_for(what, check, timeout)
        except SystemExit:
            try:
                print(json.dumps(self.detail(), indent=1)[:20000])
            except (URLError, OSError, ValueError) as error:
                print(f"      (the guardrail's detail couldn't be read: {error})")
            raise

    @staticmethod
    def check_rules(detail: dict) -> None:
        """Each rule's shown state agrees with its rows (DR-200): `violated`
        exactly while the rule has a counting row. The panel's rule line is
        this map, so a rule reading "held" beside its own counting row is
        the bug a user sees."""
        counting = {r["rule"] for r in detail["rows"] if r["counts"]}
        shown = {rule: r["state"] for rule, r in (detail["rules"] or {}).items()}
        wrong = {rule: state for rule, state in shown.items()
                 if (state == "violated") != (rule in counting)}
        # Five rules: the proposal includes DR-205's data_actions (a v2
        # version). Six once a version requires egress containment (DR-207):
        # the proposal does for a contained agent, Require containment for any.
        if wrong or len(shown) != (6 if EGRESS in shown else 5):
            sys.exit(f"FAIL: the rules shown {shown} disagree with the rules that have "
                     f"counting rows {sorted(counting)}")

    def wait_for_rows(self, what: str, items: set[tuple[str, str]], *, exact: bool = False,
                      may_count: set[tuple[str, str]] = frozenset()) -> None:
        """Wait until every one of `items` counts and the guardrail reads
        Violated. With `exact`, nothing else may count, apart from
        `may_count`: rows that are expected but needn't appear."""
        def counting() -> bool:
            detail = self.detail()
            found = {row_key(r) for r in detail["rows"] if r["counts"]}
            if exact and found - items - may_count:
                sys.exit(f"FAIL: {what}: unexpected rows {sorted(found - items - may_count)}")
            if detail["state"] == "violated" and items <= found:
                self.check_rules(detail)
                return True
            return False
        self.wait_for(what, counting)

    def wait_for_state(self, state: str, what: str, timeout: float = 180) -> None:
        def reached() -> bool:
            detail = self.detail()
            print(f"      {detail['state']}: "
                  f"{ {rule: r['reason'] for rule, r in (detail['rules'] or {}).items() if r['reason']} }",
                  flush=True)
            if detail["state"] == state:
                self.check_rules(detail)
                return True
            return False
        self.wait_for(what, reached, timeout)

    def allow(self, rule: str, item: str) -> None:
        row = self.row(rule, item)
        version = api(self.base, f"/api/guardrail-rows/{row['row_id']}/allow", self.token, {})
        print(f"ok:   Allow this on {rule} {item} made {version['guardrail']['version']}")

    def allow_all(self, rule: str, items: set[str]) -> None:
        """The panel's **Allow all** on one rule's rows (DR-202): one version."""
        rows = [self.row(rule, item) for item in sorted(items)]
        version = api(self.base, f"/api/guardrails/{self._agent_ref()}/allow-rows", self.token,
                      {"row_ids": [row["row_id"] for row in rows]})
        print(f"ok:   Allow all on {rule} {sorted(items)} made {version['guardrail']['version']}")

    def acknowledge(self, rule: str, item: str) -> None:
        row = self.row(rule, item)
        api(self.base, f"/api/guardrail-rows/{row['row_id']}/acknowledge", self.token, {})
        print(f"ok:   acknowledged {rule} {item}")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--url", required=True, help="RailDash base URL")
    parser.add_argument("--project", required=True, help="the compose project name")
    parser.add_argument("--agent", default="compose:demo-agent",
                        help="compose:<service> for a Compose service, key:<agent key> otherwise")
    parser.add_argument("--open-port", required=True,
                        help="command that makes the agent open a new listening port")
    parser.add_argument("--open-new-port", required=True,
                        help=f"command that makes the agent open a listening port on {NEW_PORT} "
                             "(127.0.0.1), once the guardrail is Held")
    parser.add_argument("--agent-exec", required=True,
                        help="command prefix that runs a command in the agent, e.g. 'docker exec my-agent'")
    parser.add_argument("--settle", type=float, default=30,
                        help="seconds the newest ASP must stay the newest before it is locked, "
                             "and that steady state is watched afterwards (a few scan intervals)")
    parser.add_argument("--proposal-allows", action="append", default=[],
                        metavar="PROTOCOL/ADDR/PORT",
                        help="a socket the agent's platform listens on in its container that the "
                             "guardrail proposal must already allow, such as OpenShell's DNS "
                             "(udp/127.0.0.53/53, DR-247); the proposal allows no other port")
    parser.add_argument("--openshell-policy", metavar="FILE",
                        help="an OpenShell sandbox's `sandbox get --policy-only` output: imported "
                             "into RailDash before the guardrail is adopted (DR-248), and the "
                             "proposal must seed api.github.com from it (DR-250)")
    parser.add_argument("--expect-egress", required=True,
                        choices=["allow_list_enforced", "no_network", "internal_network", "open",
                                 "host_network"],
                        help="the egress containment level RailMon reads for the agent (DR-207)")
    args = parser.parse_args()
    token = os.environ.get("RAILDASH_TOKEN_VALUE")
    if not token:
        sys.exit("set RAILDASH_TOKEN_VALUE to RailDash's local write token")
    base = args.url.rstrip("/")

    wait_for("RailDash is up", lambda: api(base, "/webhook/health"), 300)

    def demo_interactions() -> list[dict]:
        rows = api(base, "/api/interactions?limit=500")["items"]
        return [r for r in rows if r.get("path") in ("/v1/demo", "/v1/demo/other")
                and r.get("method") == "POST" and r.get("status_code") == 200]

    rows = wait_for("the agent's HTTPS calls arrive as interactions, unprompted",
                    demo_interactions, 300)
    print(f"      {len(rows)} demo interaction(s)")

    # A Compose service is keyed by its Compose project and service; any
    # other container by the scanner's --agent-key, which defaults to the
    # container's name.
    how, _, name = args.agent.partition(":")
    if how not in ("compose", "key") or not name:
        parser.error("--agent is compose:<service> or key:<agent key>")

    def ours(identity: dict) -> bool:
        kind, value = identity.get("kind"), identity.get("value")
        if how == "compose":
            return (kind == "deployment_compose" and isinstance(value, dict)
                    and value.get("project") == args.project and value.get("service") == name)
        return (kind == "local_agent_key" and value == name) or (
            kind == "local_agent_keys" and isinstance(value, list) and name in value)

    def demo_asps() -> list[dict]:
        items = api(base, "/api/asps?limit=500")["items"]
        return [i for i in items if ours(i.get("agent_identity") or {})]

    def listeners(asp_id: str) -> list[dict]:
        attribute = api(base, f"/api/asps/{asp_id}/bundle", token)["attributes"]["observed_listeners"]
        return (attribute.get("value") or []) if attribute.get("status") == "ANSWERED" else []

    def files(asp_id: str) -> list[dict]:
        attribute = api(base, f"/api/asps/{asp_id}/bundle", token)["attributes"]["observed_file_access"]
        return (attribute.get("value") or []) if attribute.get("status") == "ANSWERED" else []

    # The README's flow: lock the newest ASP. /api/asps lists the newest first.
    def newest_asp_with_demo_evidence() -> str | None:
        asps = demo_asps()
        if not asps:
            return None
        newest = asps[0]["asp_id"]
        if (any(l.get("port") == DEMO_PORT for l in listeners(newest))
                and any(f.get("path") == DEMO_SCRIPT and f.get("read") for f in files(newest))):
            return newest
        return None

    # The file list grows while the agent's first calls are still importing,
    # so a baseline locked halfway through one would drift on the rest. Lock
    # only an ASP that stayed the newest for --settle seconds: later scans
    # found nothing new.
    for _ in range(10):
        baseline = wait_for(f"the newest ASP records the agent listening on {DEMO_PORT} "
                            f"and reading {DEMO_SCRIPT}", newest_asp_with_demo_evidence, 300)
        time.sleep(args.settle)
        if demo_asps()[0]["asp_id"] == baseline:
            break
    else:
        sys.exit(f"FAIL: the agent's evidence was still changing after 10 waits of {args.settle:.0f}s")
    print(f"ok:   it stayed the newest ASP for {args.settle:.0f}s")
    print(f"      listeners: {json.dumps(listeners(baseline))}")
    opened = files(baseline)
    print(f"      files: {len(opened)} listed, "
          f"{sum(1 for f in opened if f.get('write'))} written, "
          f"{sum(1 for f in opened if f.get('exec'))} run")

    # railmon-collect's destinations summary reaches the scan (DR-296): the
    # demo agent's TLS calls are observed_destinations, ANSWERED with the
    # summary's window, rather than BLIND.
    def destinations() -> dict | None:
        asps = demo_asps()
        if not asps:
            return None
        attribute = api(base, f"/api/asps/{asps[0]['asp_id']}/bundle", token)["attributes"].get(
            "observed_destinations") or {}
        return attribute if attribute.get("status") == "ANSWERED" and attribute.get("value") else None

    observed = wait_for("observed_destinations ANSWERED from railmon-collect's summary", destinations, 180)
    print(f"ok:   observed_destinations is ANSWERED: {json.dumps(observed.get('value'))[:300]}")

    version = api(base, f"/api/asps/{baseline}/lock", token, {"version": f"ci-{time.time_ns()}"})
    api(base, f"/api/alignments/{version['alignment_version_id']}/switch", token, {})
    asps = demo_asps()
    seen = {item["asp_id"] for item in asps}

    # Switching compares the agent's newest ASP with the new baseline, so the
    # dashboard is ALIGNED at once, with no new scan needed. A scan may have
    # delivered a newer ASP since the lock; it is still the one to check.
    newest = asps[0]["asp_id"]
    state = api(base, f"/api/asps/{newest}/state")
    if state.get("state") != "ALIGNED":
        print(json.dumps(state, indent=1))
        sys.exit(f"FAIL: the agent's newest ASP {newest} is {state.get('state')} "
                 "right after its baseline was switched in, expected ALIGNED")
    print("ok:   the agent's newest ASP is ALIGNED once the baseline is switched in")

    def next_state() -> dict | None:
        fresh = [i for i in demo_asps() if i["asp_id"] not in seen]
        if not fresh:
            return None
        seen.update(i["asp_id"] for i in fresh)
        return {i["asp_id"]: api(base, f"/api/asps/{i['asp_id']}/state") for i in fresh}

    def changed(state: dict) -> list:
        return [c.get("name") for c in (state.get("drift") or {}).get("changes") or []]

    # Steady state: the agent keeps making its calls, and nothing it does
    # differs from the baseline, so nothing may drift.
    time.sleep(args.settle)
    for asp_id, state in (next_state() or {}).items():
        if state.get("state") != "ALIGNED":
            print(json.dumps(state, indent=1))
            sys.exit(f"FAIL: {asp_id} is {state.get('state')} ({changed(state)}) while the agent "
                     "only did its normal work, expected ALIGNED")
    print(f"ok:   nothing drifted in {args.settle:.0f}s of the agent's normal work")

    # ---- 4. the README's drift step ---------------------------------------
    subprocess.run(shlex.split(args.open_port), check=True)

    def drifted() -> dict | None:
        for asp_id, state in (next_state() or {}).items():
            # file_content (DR-337's source) turns reached with the first
            # file the new process writes, which can also come before it listens.
            if state.get("state") == "DRIFT_DETECTED" and changed(state) \
                    and set(changed(state)) <= {"observed_file_access", "file_content"}:
                print(f"      {asp_id} drifted on {changed(state)} only: the new process "
                      "read or wrote its files before it listened")
                continue
            if state.get("state") == "DRIFT_DETECTED":
                return {"asp_id": asp_id, **state}
            if state.get("state") != "ALIGNED":
                print(json.dumps(state, indent=1))
                sys.exit(f"FAIL: {asp_id} is {state.get('state')}, expected ALIGNED or DRIFT_DETECTED")
        return None

    drift = wait_for("the next interval scan delivers the opened port as drift, unprompted",
                     drifted, 180)
    names = changed(drift)
    print(f"      changed: {names}")
    if "observed_listeners" not in names:
        print(json.dumps(drift, indent=1))
        sys.exit("FAIL: observed_listeners is not among the drift changes")
    print("ok:   observed_listeners is among the changes")

    # ---- 5. the Data Guardrail, adopted after the drift step -----------------
    guard = Guardrail(base, token, ours)
    if args.openshell_policy:
        # DR-249: `railmon openshell` (the job runs its profile) posted the
        # sandbox's policy as it started. The agent is listed once it has a
        # baseline, so it is checked here, before the import that replaces it.
        def collected() -> dict | None:
            shown = guard.detail()["openshell_policy"]
            return shown if shown and shown["source"] == "collector" and "api.github.com" in [
                e["host"] for e in shown["endpoints"]] else None

        shown = guard.wait_for("railmon openshell's copy of the sandbox's policy shows, "
                               "api.github.com:443 among it", collected, 180)
        print(f"      revision {shown['revision']}, {len(shown['endpoints'])} endpoint(s)")
        # DR-250 (OpenShell M5): the policy the user saved, imported as the
        # panel's Import OpenShell policy sends it, shows on the Egress line.
        request = Request(f"{base}/api/guardrails/{guard._agent_ref()}/openshell-policy",
                          data=Path(args.openshell_policy).read_bytes(), method="POST",
                          headers={"X-RailDash-Token": token})
        with urlopen(request, timeout=30) as response:
            imported = json.load(response)
        rows = [f"{e['host']}:{','.join(map(str, e['ports']))}" for e in imported["endpoints"]]
        if "api.github.com:443" not in rows:
            sys.exit(f"FAIL: the imported policy doesn't show api.github.com:443: {rows}")
        print(f"ok:   the imported OpenShell policy shows {rows} on the Egress line")
        shown = guard.detail()["openshell_policy"]
        if shown is None or "api.github.com" not in [e["host"] for e in shown["endpoints"]]:
            sys.exit(f"FAIL: the agent's detail doesn't carry the policy: {shown}")
    proposed = guard.adopt(version["alignment_version_id"])
    if args.openshell_policy:
        seed = proposed.get("openshell") or {}
        hosts = proposed["guardrail"]["rules"]["out_of_spec_calls"]["allowed_hosts"]
        if "api.github.com" not in [h["host"] for h in seed.get("hosts", [])] or "api.github.com" not in hosts:
            sys.exit(f"FAIL: the proposal didn't seed api.github.com from OpenShell's policy: {seed} {hosts}")
        # The import is the newest record, and a YAML import has no revision
        # (the collector's JSON has one): the seed came from the import.
        if seed.get("revision") is not None:
            sys.exit(f"FAIL: the proposal was seeded from the collector's record, not the import: {seed}")
        print(f"ok:   the proposal seeds api.github.com from the imported policy ({seed['hosts']})")
    # DR-237: the agent declares its MCP server, so the proposal seeds its
    # host and name as in spec, and blocks the tool it never used.
    spec = proposed["guardrail"]["rules"]["out_of_spec_calls"]
    if "127.0.0.1" not in spec["allowed_hosts"] or MCP_SERVER not in spec["allowed_mcp_servers"]:
        sys.exit(f"FAIL: the proposal didn't seed the declared MCP server {MCP_SERVER} at "
                 f"127.0.0.1: {spec}")
    print(f"ok:   the proposal seeds the declared MCP server: {spec['seeded_from_declared']}")
    blocked = [b["tool"] for b in proposed.get("data_actions_blocked") or []]
    print(f"      data actions blocked until allowed: {blocked}")
    if f"{MCP_TOOL_PREFIX}upload_file" not in blocked or f"{MCP_TOOL_PREFIX}read_doc" in blocked:
        sys.exit(f"FAIL: the proposal should block {MCP_TOOL_PREFIX}upload_file until allowed, "
                 f"and not {MCP_TOOL_PREFIX}read_doc: {blocked}")
    print(f"ok:   {MCP_TOOL_PREFIX}upload_file is blocked until allowed")
    # The platform's own listeners (OpenShell's DNS, DR-247) are already
    # allowed, and nothing else is.
    preallowed = {f"{e['protocol']}/{e.get('addr', '*')}/{e['port']}"
                  for e in proposed["guardrail"]["rules"]["service_ports"]["allowed"]}
    if preallowed != set(args.proposal_allows):
        sys.exit(f"FAIL: the proposal should allow exactly {sorted(args.proposal_allows)} "
                 f"of the ports, got {sorted(preallowed)}")
    if preallowed:
        print(f"ok:   the proposal already allows the platform's {sorted(preallowed)}")
    ports = {f"tcp/127.0.0.1/{DEMO_PORT}", f"tcp/127.0.0.1/{DRIFT_PORT}"}
    first = {("service_ports", port) for port in ports}
    guard.wait_for_rows(
        "adopting the unedited proposal is Violated by exactly the agent's own listener and the "
        "port the drift step opened",
        first, exact=True,
    )
    # The runbook's A4 click: Allow all on the ports.
    guard.allow_all("service_ports", ports)
    versions = [v["guardrail"]["version"] for v in guard.detail()["versions"]]
    if sorted(versions) != ["g1", "g2"]:
        sys.exit(f"FAIL: the ports allowed in one click should make g2 only, got {versions}")
    guard.wait_for_state("held", "with each allowed, the next scan, capture and heartbeat are Held",
                         timeout=240)

    # (a) DR-236: a port opened after Held is a service_ports violation. The
    # same command as the drift step's, on a port no version allowed; the
    # modules it imports were already imported (and their bytecode cached)
    # for that step, so it brings no other row.
    new_port = f"tcp/127.0.0.1/{NEW_PORT}"
    if new_port in ports:
        sys.exit(f"FAIL: {new_port} is already allowed, so it can't prove a new port")
    subprocess.run(shlex.split(args.open_new_port), check=True)
    guard.wait_for_rows(f"(a) a port opened after Held, {NEW_PORT}, is exactly one "
                        "service_ports violation", {("service_ports", new_port)}, exact=True)
    print(f"ok:   the guardrail is Violated by service_ports {new_port} alone")
    # Allow this on it, so the steps below start from Held, as they did.
    guard.allow("service_ports", new_port)
    guard.wait_for_state("held", f"with {NEW_PORT} allowed, the next scan, capture and "
                         "heartbeat are Held again", timeout=240)

    agent = shlex.split(args.agent_exec)
    subprocess.run([*agent, "sh", "-c", "mkdir -p /data && echo report > /data/report.zip"], check=True)
    saved = {("saved_files", "/data/report.zip")}
    guard.wait_for_rows("(b) writing /data/report.zip is a saved_files violation", saved, exact=True)

    send = lambda method, host, *kind: subprocess.run(  # noqa: E731
        [*agent, "python3", "-c", AGENT_REQUEST, method, host, *kind], check=True)
    send("POST", EXFIL_HOST)
    exfil = saved | {("uploads", EXFIL_HOST), ("out_of_spec_calls", EXFIL_HOST)}
    guard.wait_for_rows("(c) a file POSTed to an unlisted host is an uploads and an "
                        "out_of_spec_calls violation", exfil, exact=True)
    guard.acknowledge("uploads", EXFIL_HOST)
    if guard.row("uploads", EXFIL_HOST)["counts"]:
        sys.exit("FAIL: an acknowledged row still counts")
    send("POST", EXFIL_HOST)
    guard.wait_for(
        "(d) the same POST after Acknowledge re-opens the row",
        lambda: (row := guard.row("uploads", EXFIL_HOST)) and row["counts"] and row["count"] >= 2,
    )
    send("GET", SECOND_HOST)
    final = exfil | {("out_of_spec_calls", SECOND_HOST)}
    guard.wait_for_rows("(e) a GET without a body to a second unlisted host is an "
                        "out_of_spec_calls violation", final, exact=True)
    if guard.row("uploads", SECOND_HOST) is not None:
        sys.exit(f"FAIL: a GET without a body to {SECOND_HOST} was judged an upload")
    print("ok:   ... and not an upload")
    # (e2) REST uploads M4: a POST whose body is a search query's few
    # parameters is a call, not an upload (RailDash's body kinds, on by
    # default; railxia/docs `design/2026-10-30-rest-uploads`).
    send("POST", SEARCH_HOST, "json")
    final = final | {("out_of_spec_calls", SEARCH_HOST)}
    guard.wait_for_rows("(e2) a JSON POST of a few parameters to a third unlisted host is "
                        "an out_of_spec_calls violation", final, exact=True)
    if guard.row("uploads", SEARCH_HOST) is not None:
        sys.exit(f"FAIL: a parameters POST to {SEARCH_HOST} was judged an upload")
    print("ok:   ... and not an upload")
    # DR-237: the demo client opens the MCP server's GET stream and ends its
    # session with a DELETE every cycle. Seen here, so the exact rows below,
    # checked a few cycles later, prove neither made a row.
    def mcp_stream_and_delete() -> Any:
        items = api(base, "/api/interactions?limit=500")["items"]
        on_mcp = {r.get("method") for r in items if (r.get("path") or "").startswith("/mcp")}
        return {"GET", "DELETE"} <= on_mcp and on_mcp
    methods = wait_for("the demo client's MCP GET stream and session DELETE are captured",
                       mcp_stream_and_delete, 180)
    print(f"      methods captured on /mcp: {sorted(m for m in methods if m)}")
    # The runbook's A5: what each rule then reads. Checked again after
    # a few scan intervals: rows stay until acknowledged, so a row the Python
    # commands' scans bring late (a bytecode cache the proposal didn't
    # allow), or one an MCP GET or DELETE made, would still be in that
    # snapshot.
    time.sleep(args.settle)
    guard.wait_for_rows("after a few more scans, still exactly those rows", final, exact=True)
    detail = guard.detail()
    guard.check_rules(detail)
    shown = {rule: r["state"] for rule, r in detail["rules"].items()}
    expected = {"service_ports": "held", "saved_files": "violated",
                "uploads": "violated", "out_of_spec_calls": "violated"}
    expected["data_actions"] = "held"
    if EGRESS in shown:
        # The proposal required containment: the baseline was contained.
        expected[EGRESS] = "held"
    if shown != expected:
        sys.exit(f"FAIL: the rules read {shown}, expected {expected}")
    print(f"ok:   each rule's line agrees with its rows: {shown}")

    # ---- 6. data actions (DR-205), the KubeCon step ---------------------------
    # The demo agent's MCP server offers read_doc and upload_file; the agent
    # only reads, so the adopted proposal allowed read_doc and blocked
    # upload_file until allowed (checked at adoption). The calls go to the
    # agent's own server.
    proposal = guard.detail()["active"]["guardrail"]["rules"]["data_actions"]
    if {"tool": f"{MCP_TOOL_PREFIX}read_doc", "actions": ["read"]} not in proposal["allowed"]:
        sys.exit(f"FAIL: the proposal didn't allow the read_doc the agent used: {proposal}")
    print("ok:   the adopted proposal allows read_doc, the tool the agent read with")
    mcp = lambda *what: subprocess.run([*agent, "python3", DEMO_MCP_CALL, *what], check=True)  # noqa: E731
    mcp("upload_file")
    upload = (DATA_ACTIONS, f"{MCP_TOOL_PREFIX}upload_file · upload")
    uploaded = final | {upload}
    guard.wait_for_rows("(f) upload_file, which the agent never used while learning, is a "
                        "data_actions violation", uploaded, exact=True)
    detail = guard.row(*upload)["detail"]
    kinds, size = detail.get("content_kinds"), detail.get("bytes")
    if kinds != ["image"]:
        sys.exit(f"FAIL: the upload's content kinds are {kinds}, expected ['image']")
    if not isinstance(size, int) or size <= 0:
        sys.exit(f"FAIL: the upload row's bytes are {size!r}, expected more than 0")
    print(f"ok:   ... and it carried an image, {size} bytes")
    mcp("export_all")
    offered = uploaded | {(DATA_ACTIONS, f"{MCP_TOOL_PREFIX}export_all · unclassified"),
                          (DATA_ACTIONS, f"{MCP_TOOL_PREFIX}export_all · not offered by {MCP_ENDPOINT}")}
    guard.wait_for_rows("(g) a tool the server never listed is unclassified, and not offered "
                        "once the 60 s delay has passed", offered, exact=True)
    mcp("--garbage")
    everything = offered | {(DATA_ACTIONS, f"{MCP_ENDPOINT} · unreadable call")}
    guard.wait_for_rows("(h) a POST to the MCP endpoint that isn't JSON-RPC is an unreadable call",
                        everything, exact=True)
    shown = {rule: r["state"] for rule, r in guard.detail()["rules"].items()}
    if shown.get("data_actions") != "violated":
        sys.exit(f"FAIL: the rules read {shown}, expected data_actions violated")
    print(f"ok:   each rule's line agrees with its rows: {shown}")

    # ---- 8. a measurement, not a check (DR-205 M4) -----------------------------
    # What does the capture do with a tools/call past its 1 MiB HTTP body
    # bound? Read as the upload it is, kept as an unreadable call, or dropped
    # whole (a gap to file with AgentSight)? Only rows already expected can
    # move, so the walk's exact rows hold whichever it is.
    def count(item: tuple[str, str]) -> int:
        row = guard.row(*item)
        return row["count"] if row else 0

    unreadable = (DATA_ACTIONS, f"{MCP_ENDPOINT} · unreadable call")
    before = {"upload": count(upload), "unreadable": count(unreadable)}
    mcp("--big", str(BIG_CALL_BYTES))
    outcome = "dropped whole: neither row moved"
    deadline = time.monotonic() + 180  # as long as any other wait here
    while time.monotonic() < deadline:
        if count(upload) > before["upload"]:
            outcome = "read whole: the upload_file row counted it"
            break
        if count(unreadable) > before["unreadable"]:
            outcome = "kept as an unreadable call"
            break
        time.sleep(5)
    print(f"measure: a {BIG_CALL_BYTES:,}-byte tools/call past the capture's 1 MiB bound was {outcome}")

    # ---- 9. egress containment (DR-207) ---------------------------------------
    # RailMon reads the agent's containment from Docker (rule pack 11), and
    # the panel's Egress line shows it. A contained agent's proposal required
    # it, so the adopted version holds; an open one's didn't, and Require
    # containment makes a version it violates.
    detail = guard.detail()
    egress = detail.get("egress")
    if egress is None:
        sys.exit("FAIL: the guardrail's detail has no Egress line (DR-207)")
    reading = egress.get("reading") or {}
    print(f"      egress: {json.dumps(reading)}")
    if reading.get("status") != "ANSWERED" or reading.get("level") != args.expect_egress:
        sys.exit(f"FAIL: the agent's egress reads {reading}, expected {args.expect_egress}")
    print(f"ok:   the Egress line reads {args.expect_egress}, observed")
    required = EGRESS in detail["active"]["guardrail"]["rules"]
    if required != (args.expect_egress in CONTAINED_LEVELS):
        sys.exit(f"FAIL: the adopted proposal {'required' if required else 'did not require'} "
                 f"containment for a {args.expect_egress} agent")
    if required:
        if detail["rules"][EGRESS]["state"] != "held":
            sys.exit(f"FAIL: containment is required and the rule reads {detail['rules'][EGRESS]}")
        print("ok:   the proposal required containment, and the rule is held")
    else:
        made = api(base, f"/api/guardrails/{guard._agent_ref()}/egress-containment", token, {})
        if made.get("starts_violated") is not True:
            sys.exit(f"FAIL: Require containment on an open agent didn't say it starts Violated: {made}")
        print(f"ok:   Require containment made {made['guardrail']['version']}, which starts Violated")
        guard.wait_for_rows("(i) an open agent under a version that requires containment is an "
                            "egress_containment violation",
                            everything | {(EGRESS, args.expect_egress)}, exact=True)

    with urlopen(base + "/", timeout=30) as response:
        page = response.read().decode("utf-8", "replace")
    if "Agent Security Profile" not in page:
        sys.exit("FAIL: the dashboard page has no Agent Security Profile panel")
    print("ok:   the dashboard serves its Agent Security Profile panel")
    if "Data Guardrail" not in page:
        sys.exit("FAIL: the dashboard page has no Data Guardrail panel")
    print("ok:   ... and its Data Guardrail panel")
    print(json.dumps({"result": "PASS", "baseline": baseline, "drifted": drift["asp_id"],
                      "demo_interactions": len(rows), "baseline_files": len(opened)}))
    return 0


if __name__ == "__main__":
    sys.exit(main())
