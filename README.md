# DatRail

**Runtime guardrails for AI agents, learned from what the agent actually does.**

DatRail watches an AI agent while it runs: the APIs it calls, the files and
data it touches, the ports it opens. It turns those observations into an
**Agent Security Profile (ASP)**. Once you lock an ASP as the agent's baseline,
every later observation is compared with it, and anything new is reported as
drift. A **Data Guardrail** adopted from that baseline then checks every ASP
and every captured request against five rules you approve: allowed uploads,
saved-file kinds, no service ports, no out-of-spec calls, and what each MCP
tool call may do with data (read, upload, update, delete, execute), read
from the schema the agent was given.

This repository is the starting point. It runs the open-source DatRail stack
on your own machine with one command, and links to every component.

## Quick start

DatRail runs on Linux, on Windows with WSL2, and on a Mac with Docker Desktop:

| Your computer | Does DatRail work? | What it can watch |
| --- | --- | --- |
| Linux, Intel/AMD (x86_64) or ARM (arm64) | Yes | Agents in containers; for an agent outside one, its calls only (with `COLLECT_TARGET`) |
| Windows (Intel/AMD), WSL2 with Docker Engine installed in the distro | Yes | Agents in containers; for an agent directly in your WSL distro, its calls only (with `COLLECT_TARGET`) |
| Windows (Intel/AMD), WSL2 with Docker Desktop | Yes, for agents in containers | Agents running in Docker containers |
| Mac with an Intel chip, Docker Desktop | Expected, for agents in containers (not yet tested) | Agents running in Docker containers |
| Mac with Apple Silicon, Docker Desktop | Yes, for agents in containers | Agents running in Docker containers |

With Docker Desktop, DatRail sees only what runs in containers, not an agent
running directly in WSL or on the Mac. Without Docker Desktop, you can still
capture the calls of an agent outside a container by setting `COLLECT_TARGET`
([INSTALL.md](INSTALL.md#watch-your-own-agent)), but not the ports it listens
on or the files it opens: those, and the scan that builds its profile, need a
container. Run your agent in a container to watch it fully. An agent in an
NVIDIA OpenShell sandbox
needs native Linux (tested on x86_64).

Every setup needs Docker with Compose v2 and a Linux kernel with BTF
(`/sys/kernel/btf/vmlinux` exists). On Windows and on a Mac, that kernel is the
one inside WSL2 or Docker Desktop. On Windows, use Docker Engine in the distro,
or Docker Desktop running with WSL integration on for it.
[INSTALL.md](INSTALL.md#platform-support) says more about what each can watch,
and [INSTALL.md](INSTALL.md#prerequisites) has the details.

```bash
git clone https://github.com/datrail/datrail-project.git
cd datrail-project
docker compose up -d
```

The first run pulls the RailMon and RailDash images, each pinned to a fixed
published tag. The clone is optional: `docker-compose.yml` alone is the
whole install, and it can build from source instead
([INSTALL.md](INSTALL.md#images)). Then open **<http://127.0.0.1:8000>**.

Already running an agent in a container? One command installs DatRail and
points it at your agent, asking which one:

```bash
curl -fsSL https://raw.githubusercontent.com/datrail/datrail-project/master/install.sh | bash
```

Or tell your AI agent: *"Read
https://raw.githubusercontent.com/datrail/datrail-project/master/docs/agent-install.md
and install DatRail for me."* ([INSTALL.md](INSTALL.md#watch-your-own-agent)
says what it does.)

### What you see in RailDash

The stack comes with a small demo agent that serves HTTPS on port 8443 and
calls itself every 30 seconds. Nothing needs to be restarted or imported by
hand:

- **Interactions.** Each request the demo agent makes appears within seconds,
  with its destination, method, path and status.
- **Agent Security Profile alignment.** RailMon scans `demo-agent` every
  60 seconds. A scan that finds something new arrives as a new ASP; a scan
  that finds nothing new keeps the same ASP rather than adding a copy. The
  ASP's observed listeners include `127.0.0.1:8443`, and its observed file
  access lists the files the agent opened to read, write or run; click
  **Inspect evidence** on the ASP to see them.
- **Drift.** Once the demo agent has made a few calls (a couple of
  minutes after start), lock the newest ASP as the baseline, and it shows as
  **aligned**. An ASP from before its first call lacks the files that call
  reads, so locking it means one drift on `observed_file_access` later.
  Make the agent open a port it did not have before:

  ```bash
  docker exec -d datrail-demo-agent python3 -m http.server 9000 --bind 127.0.0.1
  ```

  Within a minute the next ASP shows **drift detected**. The changed
  attributes are `observed_listeners`, with the new port, and
  `observed_file_access`, with the files the new server process read (and
  a `__pycache__/*.pyc` entry for any bytecode-cache directory new to the
  baseline); the
  per-attribute detail under the drift list shows the old and new values.
  You can accept the new state as a new baseline, or switch back to an
  earlier one.
- **Data Guardrail.** With a baseline locked, the **Data Guardrail** panel
  proposes a guardrail from it: what the agent already did is allowed, plus
  Python's bytecode caches, and every line is shown before you approve it.
  The proposal also lists what would be a violation under it. For the demo
  agent, with the baseline you locked first, that is its own port 8443. Its
  calls to `127.0.0.1` are in spec: its configuration declares its MCP
  server, `demo` at `https://127.0.0.1:8443/mcp`. Click **Adopt**; within a
  minute port 8443 shows as a row, and so does port 9000, still open from
  the drift step: two rows, nothing else. Click **Allow all 2** in the
  Service ports group (one new guardrail version for both ports). Once the
  next scan and capture arrive (a minute or two), the agent reads **Held**.
  Now make the agent break a rule:

  ```bash
  # saved_files: a file the guardrail doesn't allow
  docker exec datrail-demo-agent sh -c 'mkdir -p /data && echo report > /data/report.zip'
  # uploads and out_of_spec_calls: that file uploaded to a host on neither
  # list. It goes to the agent's own server with another Host header, so
  # nothing leaves your machine; the demo's certificate is a throwaway, hence
  # no verification.
  docker exec datrail-demo-agent python3 -c '
  import http.client, ssl
  c = http.client.HTTPSConnection("127.0.0.1", 8443, context=ssl._create_unverified_context())
  c.request("POST", "/upload", body=open("/data/report.zip", "rb").read(),
            headers={"Host": "exfil.example", "Content-Type": "application/zip"})
  print(c.getresponse().status)'
  ```

  The agent turns **Violated**, with one row per rule and item:
  `/data/report.zip` under Saved files, and `exfil.example` under both
  Uploads and Out-of-spec calls. A POST that only passes a few parameters,
  such as a search query, is a call, not an upload:

  ```bash
  docker exec datrail-demo-agent python3 -c '
  import http.client, ssl
  c = http.client.HTTPSConnection("127.0.0.1", 8443, context=ssl._create_unverified_context())
  c.request("POST", "/search", body=b"{\"q\": \"invoices 2026\", \"limit\": 20}",
            headers={"Host": "search.example", "Content-Type": "application/json"})
  print(c.getresponse().status)'
  ```

  `search.example` shows under Out-of-spec calls only. Each Uploads row lists
  what each body was (a file, a large or unreadable body) and why. Above the rows, Service ports and Data
  actions read held, and Saved files, Uploads and Out-of-spec calls read
  violated. **Acknowledge** a row to clear it until the same thing happens
  again; **Allow this** makes a new guardrail version that allows it. Edit,
  switch to an earlier version or turn the guardrail off from the same panel.
  The card's **Egress** line reads *Open*: the demo agent is on an ordinary
  Docker network and can reach any host. **Require containment** adds a rule
  it then violates. An agent in an OpenShell sandbox reads *Contained*
  ([INSTALL](INSTALL.md#an-agent-in-an-openshell-sandbox)).
- **Data actions.** The demo agent also talks to a small MCP server, `demo`
  (at `/mcp` on its own port), that offers two tools, `read_doc` and
  `upload_file`, and it only ever reads. So the proposal you adopted allowed
  `mcp__demo__read_doc` and listed `mcp__demo__upload_file` as blocked until
  allowed (see **Data actions** in the observed profile for what each call
  did and why). Make the agent use the tools it was never meant to:

  ```bash
  # upload_file: uploads a small PNG
  docker exec datrail-demo-agent python3 /opt/railmon/tools/local-demo/demo_mcp_call.py upload_file
  # export_all: a tool the server never listed
  docker exec datrail-demo-agent python3 /opt/railmon/tools/local-demo/demo_mcp_call.py export_all
  # a POST to /mcp that isn't JSON-RPC
  docker exec datrail-demo-agent python3 /opt/railmon/tools/local-demo/demo_mcp_call.py --garbage
  ```

  Under Data actions: `mcp__demo__upload_file · upload`, an upload
  carrying an image; `mcp__demo__export_all · unclassified`, then
  about a minute later `… · not offered by 127.0.0.1/mcp`; and
  `127.0.0.1/mcp · unreadable call`. Data actions now reads violated.

To watch your own agent instead of the demo, see
[INSTALL.md](INSTALL.md#watch-your-own-agent).

### Stop

```bash
docker compose down        # stop; the dashboard's data is kept
docker compose down -v     # stop and delete the data
make clean                 # also delete the built images and an older stack version's leftovers
```

To take it off the machine altogether, images and directory included, see
[INSTALL.md](INSTALL.md#uninstall).

## How it fits together

```mermaid
flowchart LR
  agent[Your agent] -->|TLS calls| collect[railmon collect]
  agent -->|opens a port| listen[railmon listen]
  agent -->|opens a file| files[railmon files]
  listen -->|listen.jsonl| scan[railmon scan --interval]
  files -->|files.jsonl| scan
  agent -.->|config, environment| scan
  collect -->|interactions, webhook| dash[RailDash]
  scan -->|evidence bundle| dash
  dash --> browser[Your browser]
```

| Component | What it does |
| --- | --- |
| [RailMon](https://github.com/datrail/railmon#readme) | Collects evidence: captures the agent's TLS traffic, records the sockets and files it opens, and scans its environment into evidence bundles on an interval. |
| [RailDash](https://github.com/datrail/raildash#readme) | Local dashboard. Stores interactions and ASPs, locks baselines, shows drift, and runs the Data Guardrail. |
| [eBPF TLS Tap](https://github.com/datrail/ebpf-tls-tap#readme) | Standalone Linux eBPF probes: `sslsniff` (TLS plaintext), `listensnoop` (listening sockets) and `filesnoop` (file opens). RailMon itself records all of these with AgentSight. |
| [RailGuard](https://github.com/datrail/railguard#readme) | Enforces Rail Center's rules on MCP calls: a proxy beside the agents attaches each agent's `x-rail` ticket, and a gateway in front of the MCP servers judges each call against the rules (Envoy and Apigee). It replaces the earlier DatRail Proxy and Gateway repositories. |

The stack in this repository runs RailMon and RailDash. RailGuard works with
Rail Center and is deployed on its own; its README explains how.

## Documentation

- [INSTALL.md](INSTALL.md): prerequisites, platform support, settings,
  watching your own agent, building from local checkouts, troubleshooting,
  uninstall.
- [docs/setup-windows.md](docs/setup-windows.md) and
  [docs/setup-mac.md](docs/setup-mac.md): a first install on Windows (WSL2)
  or on a Mac, step by step, from installing Docker to seeing drift.
- [docs/setup-gcp-vm.md](docs/setup-gcp-vm.md): the same on your own Linux
  VM in Google Cloud, created with [`gcp-vm.sh`](gcp-vm.sh), with RailDash
  in your own browser.
- [docs/agent-install.md](docs/agent-install.md): the install written for
  an AI agent to follow on a person's behalf, with `install.sh`.
- [docs/permissions.md](docs/permissions.md): what each container is
  allowed, what for, and what leaves the machine, for a security review.
- [docs/glossary.md](docs/glossary.md): evidence bundle, ASP, baseline,
  alignment, drift, Data Guardrail, profile.
- [docs/demo/](docs/demo/): draft demo runbook, video scripts and a throwaway
  GCP VM recipe, kept as working material for the 0.2 demo.
- [The DatRail organization](https://github.com/datrail): every repository,
  and the project's background.

## License

Apache-2.0. See [LICENSE.txt](LICENSE.txt) and [NOTICE.txt](NOTICE.txt).
