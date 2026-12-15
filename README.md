# DatRail

**Runtime guardrails for AI agents, learned from what the agent actually does.**

DatRail watches an AI agent while it runs: the APIs it calls, the files and
data it touches, the ports it opens. It turns those observations into an
**Agent Security Profile (ASP)**. Once you lock an ASP as the agent's baseline,
every later observation is compared with it, and anything new is reported as
drift. A **Data Guardrail** adopted from that baseline then checks every ASP
and every captured request against the rules you approve: allowed uploads,
saved-file kinds, no service ports, no out-of-spec calls, what each MCP
tool call may do with data (read, upload, update, delete, execute), read
from the schema the agent was given, and, if you require it, egress
containment.

This repository is the starting point. It runs the open-source DatRail stack
on your own machine with one command, and links to every component.

## Quick start

DatRail runs on Linux, on Windows with WSL2, and on a Mac with Docker Desktop:

| Your computer | Does DatRail work? | What it can watch |
| --- | --- | --- |
| Linux, Intel/AMD (x86_64) or ARM (arm64) | Yes | Agents in containers; for an agent outside one, its calls only (with `COLLECT_TARGET`) |
| Windows (Intel/AMD), WSL2 with Docker Engine installed in the distro | Yes | Agents in containers; for an agent directly in your WSL distro, its calls only (with `COLLECT_TARGET`) |
| Windows (Intel/AMD), WSL2 with Docker Desktop | Yes, for agents in containers | Agents running in Docker containers |
| Mac with an Intel chip, Docker Desktop | Yes, for agents in containers (CI runs it weekly with Colima) | Agents running in Docker containers |
| Mac with Apple Silicon, Docker Desktop | Yes, for agents in containers | Agents running in Docker containers |

Run your agent in a container to watch it fully: outside one, DatRail sees
its calls but not the ports it listens on or the files it opens. An agent in
an NVIDIA OpenShell sandbox needs native Linux (x86_64). Every setup needs
Docker with Compose v2 and a Linux kernel with BTF (`/sys/kernel/btf/vmlinux`
exists); on Windows and on a Mac, that kernel is the one inside WSL2 or Docker
Desktop. [INSTALL.md](INSTALL.md#platform-support) has the details.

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
- **Agent Security Profile alignment.** RailMon scans the agent every
  60 seconds. A scan that finds something new arrives as a new ASP; one that
  finds nothing new adds nothing. **Inspect evidence** shows what it saw: the
  ports the agent listens on, the files it opened, the hosts it called.
- **Drift.** Once the agent has made a few calls and the second ASP is in
  (a couple of minutes after start), lock the newest one as the baseline: it
  reads **aligned**. Then make the agent open a port it did not have:

  ```bash
  docker exec -d datrail-demo-agent python3 -m http.server 9000 --bind 127.0.0.1
  ```

  Within a minute the next ASP shows **drift detected**: the new port under
  `observed_listeners`, the files the new server read under
  `observed_file_access`, and the old and new values side by side.
- **Data Guardrail.** With a baseline locked, the panel proposes a guardrail
  from it, every line shown before you **Adopt** it. From then on each ASP
  and each captured request is checked, and anything the baseline never
  allowed is a row you allow or acknowledge.

[The demo runbook](docs/demo/DEMO_RUNBOOK.md) walks the rest step by step:
breaking each guardrail rule, MCP data actions, egress containment, your own
agent, and an agent in an OpenShell sandbox. To watch your own agent instead
of the demo, see [INSTALL.md](INSTALL.md#watch-your-own-agent).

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
- [docs/demo/DEMO_RUNBOOK.md](docs/demo/DEMO_RUNBOOK.md): the hands-on demo,
  step by step, with what RailDash shows and how long each step takes.
- [The DatRail organization](https://github.com/datrail): every repository,
  and the project's background.

## License

Apache-2.0. See [LICENSE.txt](LICENSE.txt) and [NOTICE.txt](NOTICE.txt).
