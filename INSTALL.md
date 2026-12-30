# Installing DatRail (RailMon + RailDash)

[README.md](README.md) has the short version. This page covers the details:
what the stack needs, running it, watching your own agent, the images it
runs, every setting, and what to do when something looks wrong.

First time with Docker, or on a Mac or Windows? [docs/setup-mac.md](docs/setup-mac.md)
and [docs/setup-windows.md](docs/setup-windows.md) walk a first install step by
step, and [docs/setup-gcp-vm.md](docs/setup-gcp-vm.md) creates a Linux VM in
Google Cloud with [`gcp-vm.sh`](gcp-vm.sh) and installs DatRail on it. This
page is the reference behind them.

Everything runs locally. There is no cloud account and no sign-in, and
RailDash listens on `127.0.0.1` only.

## Prerequisites

- **Docker Engine with Compose v2.** Nothing runs privileged, but three
  RailMon containers (the eBPF probes) run with the capabilities `BPF`,
  `PERFMON` and `SYS_ADMIN` in the host PID namespace, and no limit on locked
  memory (which kernels before 5.11 count BPF maps against), so your Docker
  daemon must allow those (Docker 20.10 or later). `railmon-scan` runs in the host
  PID namespace too, with `SYS_PTRACE`, so that it reads the agent's files
  without running anything in its container (RailMon's rule pack 16). That is
  still root-equivalent on
  the host, and so is the Docker socket `railmon-scan` mounts: run DatRail
  where you would run any root service. The probes also get `SYS_PTRACE`, to
  follow an agent that runs as another user. They ask Docker only through
  `docker-proxy`, which lets them look up the agent's container and nothing
  else; that limits what they ask, not what a compromised probe could do. The
  comments at the top of [docker-compose.yml](docker-compose.yml) say what
  each container is allowed, and [docs/permissions.md](docs/permissions.md)
  puts it on one page for a security review.
- **On Windows, a WSL2 distro with Docker in it.** Either install Docker
  Engine inside the distro, or use Docker Desktop with WSL integration on for
  that distro (Settings → Resources → WSL integration); the
  [platform table](#platform-support) shows what each one can watch. With
  Docker Desktop, the `docker` command exists inside the distro only while
  Desktop is running, and can take a moment to appear after Desktop starts.
  Run every command below inside that distro.
- **`git`, or just `curl`.** `docker-compose.yml` is the whole install, so
  downloading that one file is enough ([Without the
  repository](#without-the-repository)). `make` is optional; the
  [Makefile](Makefile) only wraps `docker compose` commands.
- **Linux on x86_64 or arm64 with a BTF-enabled kernel**
  (`/sys/kernel/btf/vmlinux` exists). On a Mac or with Docker Desktop, that
  is Docker Desktop's own Linux VM. `curl -fsSL
  https://raw.githubusercontent.com/datrail/datrail-project/master/install.sh
  | bash -s -- --check` checks it as RailMon's probes need it, in RailMon's
  own image. See the platform table below.
- **Network access to `ghcr.io`** for the first run, which pulls the
  [published images](#images), or to GitHub if you
  [build from source](#build-from-source).

### Platform support

| Platform | Works | Notes |
| --- | --- | --- |
| **Linux, native (x86_64 or arm64)** | Yes | Real kernel with BTF; the probes see host processes. CI runs the quick start on both architectures. |
| **Windows, WSL2 with Docker Engine installed in the distro (Intel/AMD x86_64)** | Yes | WSL2 runs a real Linux kernel with BTF; the probes see the distro's processes. |
| **Windows, WSL2 with Docker Desktop (Intel/AMD x86_64)** | Agents in containers | Containers run in Docker Desktop's own Linux VM, so the probes see only what runs inside that VM. The demo agent works; an agent running natively in your WSL distro is not visible, so run it in a container. An agent in an [OpenShell sandbox](#an-agent-in-an-openshell-sandbox) needs native Linux. |
| **macOS, Intel or Apple Silicon, with Docker Desktop** | Agents in containers (run on Apple Silicon with Docker Desktop; on Intel in CI, with Colima) | Containers run in Docker Desktop's Linux VM (arm64 on Apple Silicon), so the probes see only what runs inside that VM: the demo agent and your own agent in a container, not an agent running natively on the Mac. An agent in an [OpenShell sandbox](#an-agent-in-an-openshell-sandbox) needs native Linux. The notes below say how a Mac install is checked. |

**On a Mac.** The images are the ones CI runs on x86_64 and arm64 Linux, and
CI's own-agent job uses Docker Desktop's containerd image store; Docker
Desktop's VM kernel needs BTF (the check under Prerequisites). To check a Mac
install, follow the [quick start](README.md#quick-start). `make test` asks
Docker's engine, not the Mac, for the architecture and BTF, and runs under
macOS's own bash and Python 3 with `jq` on `PATH`; CI's `macos-intel` job
runs it weekly on an Intel Mac, with Colima's Linux VM as Docker's engine and
macOS's own bash 3.2 and `/usr/bin/python3`; GitHub's Apple Silicon runners
can't run a VM, so arm64 is proved on Linux arm64 and on a Mac by hand. With
Homebrew's docker CLI (as with Colima), `make test` needs the `docker-buildx`
plugin for its digest check; Docker Desktop ships it.

No Linux machine of your own? [docs/setup-gcp-vm.md](docs/setup-gcp-vm.md)
creates one in Google Cloud, step by step.

## Run it

Three ways start the same stack. The clone below brings the demo agent along;
one downloaded file does the same ([Without the
repository](#without-the-repository)); and for an agent you already run,
[`install.sh`](install.sh) does the whole install in one command ([Watch your
own agent](#watch-your-own-agent)).

```bash
git clone https://github.com/datrail/datrail-project.git
cd datrail-project
docker compose up -d
```

Open <http://127.0.0.1:8000>. Seven services start:

| Service | What it does |
| --- | --- |
| `raildash` | The dashboard and its SQLite database, on `127.0.0.1:8000`. |
| `railmon-collect` | `railmon collect`: captures the agent's TLS traffic and posts each request/response pair to RailDash as it happens. |
| `railmon-listen` | `railmon listen`: records every socket the agent opens to accept traffic, and who connects to it. |
| `railmon-files` | `railmon files`: records each file the agent's processes open, and whether to read, write or run it. With `RAIL_FILE_CONTENT` on it also reads each file the agent writes and keeps only which served fields it holds, never its contents. |
| `railmon-scan` | `railmon scan --interval`: scans the agent every `SCAN_INTERVAL` seconds and posts the evidence bundle to RailDash, where it becomes an ASP. |
| `docker-proxy` | The probes' only way to Docker: a read-only allow-list in front of the Docker socket that lets them look up the agent's container and refuses everything else. |
| `demo-agent` | A stand-in agent (`datrail-demo-agent`) that serves HTTPS on `127.0.0.1:8443` and calls itself. |

Every service restarts on its own and delivers continuously. Nothing has to be
stopped, restarted or imported by hand, before or after you lock a baseline.

### Verify

A minute or two after `docker compose up -d`:

- `docker compose ps` shows all seven services `Up`, and `raildash` `healthy`.
- The dashboard lists interactions: `POST` to `127.0.0.1:8443`, paths
  `/v1/demo` and `/v1/demo/other`, status `200`. Each call is captured twice,
  once as the client sent it and once as the server received it, because
  both ends are the demo agent's processes.
- The **Agent Security Profile alignment** panel has an ASP for
  `demo-agent`, with `observed_listeners` including port 8443 and
  `observed_file_access` listing the files the agent opened, among them its
  own `demo_client.py` (click **Inspect evidence** on the ASP to see them).
  RailMon rescans every minute,
  but a new ASP appears only when a scan finds something new.

The README's [drift step](README.md#what-you-see-in-raildash) and the
[demo runbook](docs/demo/DEMO_RUNBOOK.md) show the rest.

### Scan only, before granting eBPF

The three sensors are the only services with the `BPF`, `PERFMON` and
`SYS_ADMIN` capabilities. To see your agent's ASP before you grant those,
start RailDash and `railmon-scan` alone:

```bash
docker compose -f docker-compose.yml -f scan-only.yml \
  up -d --no-deps raildash railmon-scan demo-agent
```

For your own agent, set `AGENT_CONTAINER` as in [Watch your own
agent](#watch-your-own-agent) and leave `demo-agent` out. Without the
repository, download `scan-only.yml` beside `docker-compose.yml` first:
`curl -fsSLO https://raw.githubusercontent.com/datrail/datrail-project/master/scan-only.yml`. `railmon-scan` still
runs in the host's PID namespace with `SYS_PTRACE` and mounts the Docker
socket, as above. The ASP has everything the scan reads from the agent's
container and configuration. `observed_destinations`, `observed_listeners`
and `observed_file_access` read BLIND (not watched), never "none", and the
dashboard shows no interactions: calls, listeners and file opens need the
sensors. When you're ready, `docker compose up -d` starts the rest. Lock your
baseline after that, since a baseline locked in scan-only mode reads the
sensors' first lists as drift.

### Stop and reset

```bash
docker compose down        # stop; RailDash's database and token are kept
docker compose down -v     # also delete them, for a fresh start
make clean                 # also delete the stack's images and any leftovers
```

`docker compose down -v` removes only what the current `docker-compose.yml`
declares, for the profiles you name: a stack started with
`COMPOSE_PROFILES=openshell` needs the same variable on `down` ([An agent in
an OpenShell sandbox](#an-agent-in-an-openshell-sandbox)); `make clean`
sets it itself. It keeps the stack's two images (the pinned
[published images](#images), or `datrail-railmon:local` and
`datrail-raildash:local` when built, about 540 MB together). It also keeps anything an
older version of this stack created: the version before 3 October 2026 used
the volumes `captures` and `raildash-db` and a `railmon` service, which
survive an upgrade by `git pull`. `make clean` removes all of it: orphaned
containers, every volume labelled with this Compose project, the pinned
published images, and `datrail-railmon:local` and `datrail-raildash:local`
if you built them. Without `make`, run the commands in the [Makefile](Makefile)'s
`clean` target. The older version's images are not this stack's, so `make
clean` leaves them: the published `ghcr.io/datrail/railmon` and
`ghcr.io/datrail/raildash` it ran, unless this stack runs them too, or
`railmon:local` and `raildash:local` if you built with `make stack-local`. Remove those with `docker image rm` if nothing
else uses them. To take the stack off the machine altogether, see
[Uninstall](#uninstall).

### Without the repository

`docker-compose.yml` reads nothing else from this repository: the build
contexts are git URLs and every volume is a named one. So one file is the
whole install:

```bash
mkdir datrail && cd datrail
curl -fsSLO https://raw.githubusercontent.com/datrail/datrail-project/master/docker-compose.yml
docker compose up -d
```

The `docker compose` commands in this page work the same from that
directory, and settings go in your shell or a `.env` file beside the
downloaded file. There is no Makefile there: `make clean` is
`docker compose down -v --remove-orphans --rmi all`, with
`COMPOSE_PROFILES=openshell` in front if you ran the OpenShell collector. Compose names the
project after the directory, so a stack started here doesn't share
RailDash's database with one started from a clone. CI checks that the file
reads nothing from its checkout.

### Uninstall

One command takes a stack off the machine, for a stack that
[`install.sh`](install.sh) set up or one started from a downloaded
`docker-compose.yml`. `~/datrail` stands for the stack's directory: the one
`install.sh` made (`~/datrail` unless `--dir` said otherwise), or the one you
made for the downloaded file. The command ends by deleting that directory,
so first check that it holds only the stack's files: `docker-compose.yml`,
a `docker-compose.yml.old` an update keeps, and the `.env` and
`docker-compose.override.yml` that `install.sh` writes. If it holds
anything else, run the command without its last part, `&& cd ~ && rm -rf
~/datrail`, and delete those four files by hand.

```bash
cd ~/datrail && COMPOSE_PROFILES=openshell docker compose down -v --remove-orphans --rmi all && cd ~ && rm -rf ~/datrail
```

It stops and removes the containers the current `docker-compose.yml`
declares, the OpenShell collector among them if it ran (that is what the
profile is for) and any container only an older `docker-compose.yml`
declared; the seven volumes the current file declares (RailDash's database
and token, the three sensors' state, the file-content state `railmon-collect`
and `railmon-files` share, the OpenShell collector's, and the empty one that
holds the place of a sanitization policy directory); the
images it ran;
and then the whole directory. The `&&` stops the command at the first
failure, so the directory stays if the stack could not be removed. For a clone, run `make clean` ([Stop and
reset](#stop-and-reset)) and delete the clone. `install.sh`'s closing
message prints this command for the directory it used, and leaves off the
`rm -rf` itself when that directory holds other files.

What is left afterwards, and how to remove it:

- **Your agent.** Its container, image and data are not the stack's, and
  nothing above touches them.
- **Volumes of a version before 3 October 2026**, `captures` and
  `raildash-db`, if the stack was upgraded in place from one ([Stop and
  reset](#stop-and-reset)): `docker volume ls --filter
  label=com.docker.compose.project=datrail` lists them (the project is named
  after the directory, so put yours there if it isn't `datrail`), and
  `docker volume rm` removes each whose name ends in `_captures` or
  `_raildash-db`.
- **The empty `sanitize-policy` volume**, if the stack first ran without
  `RAIL_SANITIZE_POLICY_DIR` and you set it later
  ([Sanitization](#sanitization)): with the variable set no service uses
  that volume, so `down -v` passes it by. `docker volume rm
  datrail_sanitize-policy` removes it (the project is named after the
  directory, so put yours there if it isn't `datrail`).
- **Images of DatRail versions this machine ran before**, after an update by
  hand, a skipped release or a stack run from another directory ([Stop and
  reset](#stop-and-reset); `install.sh`'s own update removes the previous
  release's, see [Images](#images)): `--rmi all` removes only the images the
  current `docker-compose.yml` names, and an image first pulled by its tag,
  before the file pinned digests, keeps that tag. `docker image ls
  'ghcr.io/datrail/*'` lists the ones left; `docker image rm` removes each.
- **Docker.** On a Mac or Windows, Docker Desktop or WSL stay installed;
  remove them like any other app if nothing else needs them.
- **On a VM made with [`gcp-vm.sh`](gcp-vm.sh)**, your membership of the
  `docker` group, which `gcp-vm.sh ssh` added: `sudo gpasswd -d $USER
  docker`, then connect again. Deleting the VM (`gcp-vm.sh delete`) removes
  all of it at once.

## Watch your own agent

For an agent you already run, [`install.sh`](install.sh) does all of this
section in one command: it checks Docker, downloads `docker-compose.yml`
into `~/datrail`, checks that RailMon's probes can run (in RailMon's own
image), lists the running containers to pick your agent from, writes your
choice into a `.env` file there, starts the stack and waits until RailDash
answers:

```bash
curl -fsSL https://raw.githubusercontent.com/datrail/datrail-project/master/install.sh | bash
```

With `--agent <container> --yes` (or `--demo --yes`) it asks nothing, so a
script or an AI agent can run it; `--help` lists the rest. To have your AI
agent do the install, give it [docs/agent-install.md](docs/agent-install.md).
Your agent keeps running: nothing needs a restart. The demo agent is left
out through a `docker-compose.override.yml` it writes beside the file, so a
later `docker compose up -d` there leaves it out too. Running it again with
another agent, or `--demo`, changes both in place and keeps RailDash's data.

By hand, run your agent in a container, then point the stack at it and
leave the demo agent out:

```bash
AGENT_CONTAINER=my-agent docker compose up -d --scale demo-agent=0
```

- `railmon-collect` finds the TLS library your agent uses: a `libssl` it
  loads, or one built into its executable, as in Node, Bun and other
  runtimes that bundle OpenSSL or BoringSSL. It captures the processes of
  `my-agent`'s container that use that TLS file, including a worker that
  starts a session of its own, as OpenClaw's CLI does on every turn, but not
  a `docker exec` into it. It attaches again whenever the container
  restarts, so there is no PID or path to look up. `docker compose logs
  railmon-collect` names the process and file it attached to. A second
  runtime in the same container is not captured.

- `railmon-listen` waits for `my-agent` to start, so either can start
  first, and attaches again whenever it restarts. At each attach it records
  the sockets the agent is already listening on, then each one it opens.
- `railmon-files` follows `my-agent` the same way. It sees a file when it is
  opened, so a file the agent opened only before `railmon-files` attached
  (at its start, if the agent started first) is not listed.
- Switching a running stack to another agent this way starts its listener
  and file records afresh: the agent watched before keeps its ASPs in
  RailDash, but none of its sockets or files show up in the new agent's.
  Records from before RailMon `0.1.0-m13` carry no agent's name, so after
  upgrading from an older version, run `docker compose up -d` once before
  switching.
- Lock a baseline in RailDash once the agent has done its normal work for a
  while. Anything it does later that the baseline does not cover is drift.

An agent not in a container can still be captured with `COLLECT_TARGET`; the
listen, files and scan services need a container to attach to. A process
name (`--comm`) matches every process of that name on the machine, and a
`--pid` changes when the agent restarts. A runtime that bundles its own TLS
(Node, for one) loads no `libssl`, so `--comm` alone captures nothing for
it: give `--binary-path` the executable's path as the collector sees it,
which for a process in a container is `/proc/<pid>/root/<path inside the
container>`, with `<pid>` as `docker top <container>` shows it.

The collector pairs each request with its own reply. The probe names the TLS
connection each read and write belongs to (for an agent on OpenSSL, Node's
bundled OpenSSL included, or on BoringSSL or GnuTLS), so two connections
busy on one thread, as a Node agent runs them, each get their own reply. A
request whose reply never comes appears as an incomplete interaction, with
no response: at once when its exchange ends (the connection closed or went
idle, or the probe lost records), after ten minutes (`--pending-timeout`)
otherwise, and `railmon-collect`'s log counts it. When the probe loses
records under load, the connections open at that moment stop being paired
until each closes or goes idle: their requests in flight come through
incomplete, later ones on them are not captured, and the log says so. An
agent on rustls (Codex, for one) names no connection: its requests are paired
with the next response on the same thread, so two connections busy on one
thread, a read landing in the middle of a chunk, or a reply that is not
chunked can still lose a reply or pair it with the wrong request
([railmon#70](https://github.com/datrail/railmon/issues/70)).

### What a real agent looks like

The demo agent is small and predictable. A real one, such as OpenClaw on
Node (CI runs one, from npm, against a stub model:
[`tests/openclaw/`](tests/openclaw)), opens more files:
`observed_file_access` is capped at 512 paths, reads dropped first, so it
shows as `PARTIAL`. Every written file is still listed, so the Data
Guardrail's Saved files rule is judged as usual and can read held. A read
the capped baseline couldn't list is not drift, and neither is a file
written again under a name minted afresh: a new uuid in its name, a SQLite
temp file (`etilqs_…`), or a new mkdtemp directory
(`openclaw-sqlite-readonly-v2-…`). RailDash compares each with `*` in that
place, and the guardrail proposes and allows it that way too (RailDash's
README says exactly which names). A file written under some other new
random name each turn, outside the temp directories that are folded (see
[Troubleshooting](#troubleshooting)), still drifts after every turn and is
a new Saved files row. So does a log named by the date, such as OpenClaw's
`/tmp/openclaw/openclaw-<date>.log`, once a day. A capped list makes Saved
files read unverified only when it lost something else too, such as a
write past the cap or a probe restart.

### An agent in an OpenShell sandbox

With [NVIDIA OpenShell](https://github.com/NVIDIA/OpenShell)'s Docker
driver, each sandbox is a container. OpenShell asks of the image a non-root
user and a `/sandbox` directory that user can write, and of the sandbox's
policy a `network_policies` entry for each outside host the agent calls
([`tests/openshell/`](tests/openshell) has both for the demo agent). Name
the sandbox, not its container, whose name carries an id OpenShell
generates:

```bash
openshell sandbox create --name my-agent --from <your image> --detach -- <your agent>
AGENT_CONTAINER=openshell:my-agent docker compose up -d --scale demo-agent=0
```

The stack finds the sandbox's container itself, again on every attach and
every scan. A new sandbox under the same name (`openshell sandbox delete`
and `create` again) is followed without restarting anything, and RailDash
keeps the agent under the sandbox's name (set `AGENT_KEY` if that name has
capitals, is over 64 characters, or is `default`). The stack can start before the
sandbox does: until it runs, the probes wait and each scan logs that it
found no container, then the next one tries again.

OpenShell's gateway runs as a user systemd service. On a machine with no
desktop session, such as a cloud VM you reach over SSH, turn on lingering
before installing OpenShell, or the gateway does not start:
`sudo loginctl enable-linger $USER`. CI installs OpenShell with
[`tests/openshell/install.sh`](tests/openshell/install.sh).

- OpenShell's supervisor makes every outside connection for the agent,
  and unless an endpoint sets `tls: skip` it terminates the agent's TLS
  with a CA of its own. The collector reads the agent's side either way,
  so each call appears as the agent made it, before OpenShell adds any
  provider credential.
- OpenShell opens every socket for the agent, so a port that was already
  listening when the stack started is listed under `openshell-sandb`, not
  the agent's own process name. `observed_listeners` also lists
  OpenShell's own DNS on `127.0.0.53:53` (TCP and UDP) with the agent's
  ports. The Data Guardrail's proposal already allows those two, labelled
  "OpenShell's DNS".
- Only the Docker driver is covered. Podman, Kubernetes and the MicroVM
  driver run the agent elsewhere.
- It doesn't run on Docker Desktop (a Mac, or Windows with Docker
  Desktop): the sandbox's supervisor looks for OpenShell's gateway at
  `127.0.0.1` and doesn't find it, so the sandbox doesn't start. Use
  native Linux. Docker Desktop still runs the rest of the stack.
- RailDash's Data Guardrail panel shows the sandbox's **Egress** as
  *Contained: it should not reach outside hosts itself; OpenShell
  enforces an allow-list*. It's read from Docker:
  OpenShell's sandbox labels together with a container that has no network
  of its own, no runtime socket and no privilege. Because the baseline is
  contained, the proposed guardrail requires containment, so a sandbox
  that loses it is flagged.
- The allow-list itself stays inside OpenShell. To see it in RailDash, save
  `openshell sandbox get my-agent --policy-only > policy.yaml` and choose
  **Import OpenShell policy** under the Egress line. The line then lists
  each endpoint the policy allows, and a guardrail proposed while RailDash
  holds the policy allows the policy's hosts too. It is as fresh as your
  last import; import again after `openshell policy set` or `update`.
- Instead of importing, you can run the opt-in collector, which keeps the
  policy current and also shows what OpenShell refused:
  `COMPOSE_PROFILES=openshell AGENT_CONTAINER=openshell:my-agent docker
  compose up -d --scale demo-agent=0`. `openshell-collector` reads the
  sandbox's policy whenever it changes and the denials OpenShell's
  supervisor logged, and RailDash shows them under the Egress line as
  **Blocked by OpenShell** (the last 24 hours). A denial isn't a violation,
  since nothing left the sandbox, and neither is the request it refused:
  OpenShell answers it 403 and the collector still captures it, so RailDash
  holds a 403 until OpenShell's denial of it arrives, then drops it (one
  with no denial after 5 minutes is judged as usual). Know what it holds before you start it:
  - It mounts the OpenShell CLI's configuration (`~/.config/openshell`)
    read-only. On a local gateway that is a Platform Admin credential:
    anyone who takes over the container holds the gateway, every sandbox
    and policy on it included. Only an OIDC gateway with
    `OPENSHELL_OIDC_SCOPES_CLAIM` set can issue a narrower one.
  - It shares the host's network, since the gateway listens on the host's
    `127.0.0.1:17670`, so it can reach every service on host loopback.
  - It has no Docker socket, no privilege and no host PID. It runs only
    `openshell policy get` and `openshell logs`, and listens on nothing.
  - OpenShell keeps 2,000 log lines a sandbox and has no resume cursor, so
    a span where denials may be missing is shown as such.
  - It also writes each policy it reads to the `openshell-data` volume,
    which `railmon-scan` reads, so every ASP's `egress_containment` carries
    the sandbox's allow-list as OpenShell enforces it (RailDash's Egress line
    counts its endpoints). The file holds the policy's fields only, never
    the credential; without the collector the allow-list stays unread.
  - Stop the stack with the same profile,
    `COMPOSE_PROFILES=openshell docker compose down -v`. Without it,
    `down` leaves `openshell-collector` running, and since it mounts
    RailDash's volume, `-v` can't delete that: the old baseline, guardrail
    and denials are still there after the next `up`.

#### Enforce the guardrail with OpenShell

Once a guardrail version is in force, **Download as OpenShell policy**
(under the Egress line, beside the imported policy) turns it into an
OpenShell policy file. RailDash never applies it; you do.

- It keeps your imported policy's `filesystem_policy`, `landlock` and
  `process` sections, which OpenShell fixes when a sandbox starts, and
  replaces only `network_policies`. Import the sandbox's policy first: a
  file without those sections is rejected by a running sandbox.
- Each host the guardrail lets the agent call becomes an endpoint with
  your policy's ports and binaries, `read-only`, or `read-write` where the
  guardrail allows uploads. Loopback needs no rule.
- Every L7 endpoint is `enforcement: audit` by default: OpenShell logs what it
  would refuse and blocks nothing. The guardrail was proposed from what
  the agent was seen doing, so switch an endpoint to `enforce` only when
  you are sure of it.
- The file's header comment lists what it couldn't carry: upload sizes,
  service ports, saved files and MCP servers by name, which RailDash keeps
  judging.

Apply it, keeping the way back:

```bash
openshell policy list my-agent        # note the Loaded revision, N
openshell policy set my-agent --policy openshell-policy-<version>.yaml --wait
# to roll back:
openshell policy get my-agent --rev N --base --output json | jq -e .policy > before.json
openshell policy set my-agent --policy before.json --wait
```

`--wait` exits 1 if the sandbox rejects the revision. Under OpenShell's
default `fail_closed`, a revision the sandbox can't load blocks its
traffic, so check `openshell policy list` after setting one.

This repository's CI runs this with OpenShell 0.1.7 and the demo agent
(`STACK_MODE=openshell`): the same walk as the own-agent job, then a call
to `api.github.com` through OpenShell's supervisor, the import, the
collector's policy and denials, the export (a sandbox created from it
reaches Ready, and it is set on the agent's sandbox and rolled back), and a
recreated sandbox.

## Images

Each component runs a fixed published tag from `ghcr.io/datrail`, pinned in
`docker-compose.yml` by its digest too (`0.1.0-m25@sha256:…`), so the image
that runs is the one this file names even if a tag were moved. RailMon and
RailDash carry their own tags:

| Component | Image |
| --- | --- |
| RailMon | `ghcr.io/datrail/railmon:0.1.0-m25` |
| RailDash | `ghcr.io/datrail/raildash:0.2.0-rc.25` |

`docker compose up -d` pulls them the first time. A newer version of this
file pins newer tags; `git pull` (or download the file again) and run
`docker compose up -d`. To run another published tag, name it:

```bash
export RAILMON_IMAGE=ghcr.io/datrail/railmon:<tag> RAILDASH_IMAGE=ghcr.io/datrail/raildash:<tag>
docker compose up -d
```

An image has to be at least as new as this file. The `0.1.0` images
predate interval scanning, `railmon listen` and RailDash's evidence-bundle
route, so they can't run this stack. RailMon's images can from `0.1.0-m4`
on, RailDash's from `0.2.0-rc.1`. Name a version tag rather than `latest`,
which can be older than this file.

Run again, `install.sh` does the update for you, and once RailDash is
healthy it removes the `ghcr.io/datrail` images only the old file named,
unless a container still uses one. Any other image the old file named (an
older `nginx` tag, say), and the `alpine:latest` that installs before 18
November 2026 pulled for the kernel check, may be used outside DatRail, so
for those it prints the `docker image rm` line instead. Images from older
releases stay, if you skipped one: an upgrade removes only what the previous
`docker-compose.yml` named, so remove those with `docker image rm` yourself.

### Verify the images

Each image's release workflow publishes a signed build-provenance
attestation for it, which says the image came from that workflow in its own
repository. To check the images `docker-compose.yml` pins, run this in its
directory with the [GitHub CLI](https://cli.github.com) (`gh auth login`
first):

```bash
for image in $(docker compose config --images | grep '^ghcr\.io/datrail/' | sort -u); do
  repo=${image#ghcr.io/}; repo=${repo%%[:@]*}
  gh attestation verify "oci://$image" --repo "$repo" \
    --signer-workflow "$repo/.github/workflows/container-release.yml"
done
```

Each prints the attestation it verified, and fails if the image has none
from that workflow. CI runs the same loop on every change and daily.

### Build from source

To run each repository's default branch instead, build under local names:

```bash
make update
# which is:
RAILMON_IMAGE=datrail-railmon:local RAILDASH_IMAGE=datrail-raildash:local docker compose up -d --build
```

Keep both names set (in your shell or `.env`) for later `docker compose`
commands, or they go back to the pinned tags. Don't use `--build` without
them: the published names carry a digest, which a build can't be tagged
with. A git URL build context is fetched with its submodules, which RailMon
needs. To build from local checkouts instead, clone them (RailMon with its
submodules):

```bash
git clone --recursive https://github.com/datrail/railmon.git
git clone https://github.com/datrail/raildash.git
RAILMON_SRC=../railmon RAILDASH_SRC=../raildash \
RAILMON_IMAGE=datrail-railmon:local RAILDASH_IMAGE=datrail-raildash:local docker compose up -d --build
```

### What CI proves

This repository's CI runs the install exactly as pinned, pulling both
published images and building nothing (`STACK_IMAGES=pinned`), on every
change and daily. It also runs the same stack built from both default
branches, so a change there that would break the next pin shows first, and
checks the walkthrough above end to end
([`tests/stack-acceptance.sh`](tests/stack-acceptance.sh)). A second job
follows [Watch your own agent](#watch-your-own-agent) with a `my-agent`
container started after the stack (`STACK_MODE=own-agent`), on Docker's
containerd image store, the one Docker Desktop uses. A third runs the
quick start on a native arm64 runner. Another runs [Scan
only](#scan-only-before-granting-ebpf) on the pinned images, and checks that
no container holds `BPF`, `PERFMON` or `SYS_ADMIN` and that the sensors'
lists read BLIND ([`tests/scan-only.sh`](tests/scan-only.sh)). Before a
release, and on any change to this page, [`tests/install-walk.sh`](tests/install-walk.sh) walks this
page itself on fresh x86_64 and arm64 VMs at the default settings: the
clone, Run it and Verify, Watch your own agent, Stop and reset, Without
the repository, and Uninstall, each command as this page gives it, and
checks that [`docs/agent-install.md`](docs/agent-install.md) gives the same
Uninstall command.

## Settings

Set these in your shell or in a `.env` file next to `docker-compose.yml`.
All are optional.

| Variable | Default | Meaning |
| --- | --- | --- |
| `AGENT_CONTAINER` | `datrail-demo-agent` | The container to watch. `railmon-collect`, `railmon-listen` and `railmon-files` attach to it and `railmon-scan` scans it. `openshell:<sandbox>` watches an OpenShell sandbox by its name (see [An agent in an OpenShell sandbox](#an-agent-in-an-openshell-sandbox)). |
| `AGENT_KEY` | the container name, or for `openshell:<sandbox>` usually the sandbox name (see [An agent in an OpenShell sandbox](#an-agent-in-an-openshell-sandbox)) | The identity RailDash files ASPs under, when the agent has no deployment identity of its own (see [docs/glossary.md](docs/glossary.md#identity)). A container started by Compose is identified by its Compose project and service instead. |
| `COLLECT_TARGET` | unset | Only to choose the processes `railmon collect` taps yourself, instead of `AGENT_CONTAINER`'s: `--comm NAME`, `--pid PID`, `--uid UID`, or `--binary-path PATH`. These match across the whole host. |
| `SCAN_INTERVAL` | `60` | Seconds between scans. |
| `RAIL_FILE_CONTENT` | `on` | Whether RailMon names the *served fields* a file the agent writes holds: fields of responses the agent received (a customer's `email` from a `GET` to your CRM) whose values appear in the file. RailMon keeps a keyed digest of each value served, never the value, and drops a file's content once matched. RailDash's saved-files rule then flags a file holding a field it didn't hold before. Off while `RAIL_CENTER_URL` is set (Rail Center doesn't take the fields yet). `off` turns it off. |
| `RAIL_HOST_ID` | `datrail-local` | The name of this machine in every evidence bundle. |
| `RAIL_OWNER` | unset | Who answers for this agent, as `owner` in every evidence bundle. Unset, the scan reads a `RAIL_OWNER` in the agent's own environment, and with neither a bundle has no owner (see [Sanitization](#sanitization)). |
| `RAIL_SANITIZE` | on | `off` turns sanitization off: evidence bundles then leave as collected, and conversations with a model as captured (see [Sanitization](#sanitization)). |
| `RAIL_SANITIZE_POLICY_DIR` | unset | A directory, by its full path, that holds a sanitization policy file of your own, `sanitize.json` (see [Sanitization](#sanitization)). Unset, RailMon's default policy applies. |
| `RAIL_CENTER_URL` | unset | A Rail Center to send every evidence bundle to as well (see [Sending bundles to Rail Center](#sending-bundles-to-rail-center)). Unset, no bundle leaves this machine. |
| `RAIL_AUTH_MODE`, `RAIL_AUTH_TOKEN`, `RAIL_AUTH_AUDIENCE` | `none` | The credential `railmon-scan` presents to Rail Center. Used only with `RAIL_CENTER_URL`. |
| `RAILDASH_PORT` | `8000` | The local port RailDash is published on (always on `127.0.0.1`). |
| `RAILDASH_ALLOWED_HOSTS` | unset | Names RailDash answers to besides `localhost` (and names under it), `raildash` and IP addresses, comma-separated, e.g. `host.docker.internal` for a RailMon in a container on Docker Desktop. A request whose `Host` names anything else gets 400, so a web page can't reach RailDash by pointing its own name at this machine. `*` turns the check off. |
| `RAILDASH_BODY_KINDS` | on | Whether the Data Guardrail tells a real upload (a file, a large or unknown body) from a POST that only passes a few parameters, such as a search query. `off` reads every request body as an upload. |
| `RAILDASH_TOKEN` | unset | RailDash's local write token, if you want to choose it (see below): at least 16 characters of `A-Z a-z 0-9 - _ . ~ + / =`, or RailDash does not start. |
| `RAILMON_IMAGE`, `RAILDASH_IMAGE` | `ghcr.io/datrail/railmon:0.1.0-m25`, `ghcr.io/datrail/raildash:0.2.0-rc.25` | The image each component runs; the defaults are pinned by their digests too (see [Images](#images)). |
| `RAILMON_SRC`, `RAILDASH_SRC` | the GitHub repositories | Where to build each image from, when you build (see [Build from source](#build-from-source)). |
| `DEMO_INTERVAL` | `30` | Seconds between the demo agent's calls. |
| `OPENSHELL_CONFIG_DIR` | `$HOME/.config/openshell` | The OpenShell CLI's configuration, which the opt-in `openshell-collector` mounts read-only (see [An agent in an OpenShell sandbox](#an-agent-in-an-openshell-sandbox)). |
| `OPENSHELL_SANDBOX` | the name in `AGENT_CONTAINER=openshell:<sandbox>` | The sandbox `openshell-collector` reads. |
| `OPENSHELL_INTERVAL` | `60` | Seconds between `openshell-collector`'s polls (5 to 3600). |

### Sanitization

`railmon-scan` sanitizes every evidence bundle before it posts it to
RailDash or sends it to a Rail Center, with nothing to set up:

- A login name is replaced by a pseudonym, `[pseudonym:<class>:<tag>]`,
  and so is the user's part of a home path (`/home/<user>/…`,
  `/Users/<user>/…`). The same name gives the same pseudonym in every scan,
  so RailDash still compares one scan with the next. `root` and a numeric
  uid stay as they are.
- A git name or email the scan finds is removed.
- `owner` is the value of `RAIL_OWNER`, yours or one in the agent's own
  environment, or absent. No git email or login name is put there.

So in RailDash an ASP shows `[pseudonym:account:…]` where the agent's user
stood, and `/home/[pseudonym:path-user:…]/…` for a path under its home
directory. Everything else in a bundle is as collected: container names,
images, hostnames, destinations, ports and the rest of each path.
[RailMon's scanner README](https://github.com/datrail/railmon/blob/master/app/scan/README.md#sanitization)
has the rules and everything that is not covered.

`railmon-collect` sanitizes one kind of call it captures, a conversation
with a model, before it sends the record to RailDash:

- An email address, a phone number, a US social security number and a card
  number are replaced by `[redacted:person]` in what was written in the
  conversation: the messages, the system prompt, a tool's result and the
  model's reply.
- A vendor's API key is replaced by `[redacted:credential]` in every string
  of the conversation, a tool call's arguments included, but for the two
  things named below that are not read at all.

So in RailDash an interaction with a model shows those markers where the
values stood. Every other call is sent as captured. In a conversation, so
are a streamed reply (what it said is sanitized when the agent sends it
back as history in its next request) and a tool call's arguments but for a
key, so the recipient of a message stays the recipient RailDash lists. Two
things in a conversation are not read at all: the tool definitions the
request carries, and encoded data such as an image.
[RailMon's README](https://github.com/datrail/railmon/blob/master/README.md#sanitized-conversation-text)
says which calls and which text, and
[its SECURITY.md](https://github.com/datrail/railmon/blob/master/SECURITY.md)
what the rules do not find: a name or a postal address, for one, and any
value written in a form no rule reads.

A pseudonym is a hash of the name, made with no key, so a name has the same
pseudonym on every machine. It keeps scans comparable and keeps the name
out of plain sight. It does not hide a name from someone who can guess it.
Where that matters, a policy file of your own (below) can have login names
removed and not replaced, with `"remove"` where the example has `"keep"`.

`docker compose logs railmon-scan` has a line the scan writes as it starts:
whether sanitization is on, and which policy is in force.
`docker compose logs railmon-collect` has the collector's, which also says
whether conversation text is sanitized. `RAIL_SANITIZE=off` in `.env` turns
sanitization off for both. Any other value than `on` or `off` stops every
scan and the collector, and those logs say so.

If one of the collector's rules cannot run on a record, the collector exits
rather than send the record as captured, and its log names the rule and the
record. It is started again and goes on with the calls that follow; the
record it stopped on is not sent.

The rules above are RailMon's default policy. To change one, write a policy
file named `sanitize.json` in a directory of its own and name that
directory, by its full path, in `.env`:

```bash
mkdir -p ~/datrail-policy
echo '{ "schema_version": "1.0", "classes": { "account": "keep", "path-user": "keep" } }' > ~/datrail-policy/sanitize.json
echo "RAIL_SANITIZE_POLICY_DIR=$HOME/datrail-policy" >> .env
docker compose up -d
```

This one keeps login names as they are. A class the file does not name
keeps the default policy's action. `railmon-scan` mounts the directory
read-only and reads the file again at every scan, so an edit takes effect
at the next one. A file it cannot use stops every scan, and its log says
why. `railmon-collect` mounts the same directory and reads the file as it
starts, so after an edit run `docker compose restart railmon-collect`; a
file it cannot use stops the collector, and its log says why.

Two members of the file are for conversation text.
`"free_text_detection": { "enabled": false }` has `railmon-collect` send
conversations with a model as captured, and leaves evidence bundles
sanitized. `"person": "keep"` among the `classes` has it leave the four
personal kinds and still replace a key; it also keeps the git name and
email in a bundle.
[RailMon's scanner README](https://github.com/datrail/railmon/blob/master/app/scan/README.md#sanitization)
lists the classes and the actions each can take.

A baseline compares cleanly only with scans made under the same settings.
After changing `RAIL_SANITIZE` or a class's action in a policy file, lock a
new baseline: each value the change touches is written another way, and
RailDash reads it, and what the bundle says of its policy, as drift until
you do. The upgrade to the first version that sanitizes also moves the rule
pack, so ASPs then show Comparison unavailable, reason `CONTRACT_MISMATCH`,
until a new baseline is locked (see [Troubleshooting](#troubleshooting)).

### The RailDash token

Every RailDash route that changes ASP, baseline or Data Guardrail state, or
reads raw evidence, including the one evidence bundles are delivered to,
requires RailDash's local write token in an `X-RailDash-Token` header. The
dashboard page carries it for your browser. RailDash also writes it to
`raildash.db.token` beside its database, and `railmon-scan` and
`railmon-collect` read it from there (a read-only mount), so the stack needs
no token configuration. The collector sends it with every
capture, which marks the capture as its own rather than anyone's who can
reach the webhook, and with a heartbeat every 60 seconds while it is attached
to the agent. A capture without the token is still shown.

A web page can't get the token from the dashboard either. A page on another
site can point its own name at `127.0.0.1` (DNS rebinding), so that the
browser treats RailDash as part of that site, but the browser still sends the
site's name in the `Host` header. RailDash refuses, with 400, a request whose
`Host` is anything but `localhost` (or a name under it), `raildash`, an IP
address, or a name you list in `RAILDASH_ALLOWED_HOSTS` (see
[Settings](#settings)). If you reach RailDash by another name, such as a name
on your network, or `host.docker.internal` for a RailMon in a container on
Docker Desktop, add it there. `*` turns the check off, and lets a web page
read the token again. The check is for browsers: a program on this machine
can send any `Host` it likes, so it changes nothing below.

So the token keeps out other hosts (on Linux with Docker Engine 28 or later;
before that, a host on the same local network could reach a port published on
`127.0.0.1`) and web pages, not other users of this one. Anything that
can open the dashboard can read it from the page, and RailDash listens on
`127.0.0.1`, so that is any user or process on this machine: another local
user, and an agent that runs directly on the host or in a container on the
host's network. On Linux, an agent in a container of its own on Docker's
default network can't reach it (`127.0.0.1` there is the container's own).
A container on DatRail's own network can: it reaches RailDash at
`raildash:8000`, as `railmon-scan` does, so the demo agent can, and so can an
agent you attach to that network. With Docker Desktop, containers can reach
this computer's ports through `host.docker.internal`, so assume they can.
Anyone who can use Docker on this machine (root, the `docker` group, the
owner of a rootless or Docker Desktop engine) can also read
`raildash.db.token` from RailDash's volume. The token allows everything the
dashboard does: deliver evidence bundles; lock, switch or accept baselines;
adopt, edit, switch or turn off a Data Guardrail, and allow or acknowledge its
rows; prune ASPs and change how long they are kept; and read raw bundles and
guardrail rows. So an agent that can get it can turn its own guardrail off and
delete its ASP history.

On a machine only you use, with the agent in a container of its own (not on
DatRail's network), that's fine. On a
shared machine, or to watch an agent that runs outside a container and that
you don't trust with its own baseline, run DatRail on a machine of its own,
such as a VM ([docs/setup-gcp-vm.md](docs/setup-gcp-vm.md)).

RailDash keeps the token in that file across restarts, so `railmon-scan`
keeps delivering after either side restarts. Set `RAILDASH_TOKEN` to choose
the token yourself. A RailDash image built before stable-token support (an
old local build, or an old checkout in `RAILDASH_SRC`) generates a new token
on every start instead; if `docker compose logs railmon-scan` then shows
`HTTP 403` after RailDash restarted, rebuild with `make update` (updating
that checkout first), or run
`docker compose restart railmon-scan`.

### Sending bundles to Rail Center

The stack is local by default. To also send each evidence bundle to a Rail
Center, set `RAIL_CENTER_URL` to its base URL. You need a Rail Center you
have been given access to, and a token it issued for this stack; DatRail
does not come with one. `railmon-scan` then runs
`railmon scan --register`, which POSTs the same bundle it delivers to RailDash
to Rail Center's `/v1/agents/register`, every `SCAN_INTERVAL` seconds. An
unchanged bundle is re-sent as the same bytes, so Rail Center records a
duplicate rather than a new row. While it is set, bundles carry no served
fields (`RAIL_FILE_CONTENT` is off), as Rail Center doesn't take them yet.

```bash
RAIL_CENTER_URL=https://rail-center.example.com \
RAIL_AUTH_MODE=bearer RAIL_AUTH_TOKEN=... docker compose up -d
```

`RAIL_AUTH_MODE` is `none` (the default, which sends no credential),
`bearer` (sends `RAIL_AUTH_TOKEN`), or `gcp` (mints an identity token for
`RAIL_AUTH_AUDIENCE` from the host's service account, on Google Cloud).
Setting `RAIL_AUTH_TOKEN` with `none` is refused rather than ignored. The
two deliveries are independent: if Rail Center is unreachable or refuses the
bundle, `docker compose logs railmon-scan` says so, and RailDash still gets
every bundle.

Rail Center files the agent under its agent key (`AGENT_KEY`, or the
container name). It accepts a key of up to 64 characters that starts with
a lower-case letter or digit and continues with those, `.`, `_` or `-`.
For a container named otherwise, set `AGENT_KEY` to such a name; until
then registration fails on every scan and is logged.

## Troubleshooting

**`docker: command not found` in WSL.** With Docker Desktop: Desktop is not
running, or WSL integration is off for this distro (see [Prerequisites](#prerequisites)).
Right after Desktop starts, give the integration a moment to attach.

**No interactions appear.** Check `docker compose logs railmon-collect`. The
collector needs the capabilities `BPF`, `PERFMON`, `SYS_ADMIN` and `SYS_PTRACE`, the host
PID namespace, and an x86_64 or arm64 kernel with BTF; a `start-up check:`
line names any of them it is missing. On macOS, only processes inside Docker Desktop's VM
are visible. For your own agent, `docker compose logs railmon-collect` says
which process and TLS file it attached to, or that none in the container
uses TLS yet. With `COLLECT_TARGET` set, check that it matches the agent's
processes.

**A sensor's log says `Permission denied` on `/proc/<pid>/ns/pid` or
`map_files`, on Ubuntu or Debian.** The sensors run under Docker's default
AppArmor profile, which lets them follow only processes under that same
profile. An agent outside it, such as a container started with
`--privileged` or `--security-opt apparmor=unconfined`, can't be followed.
Run the agent under the default profile, or add `apparmor=unconfined` to the sensors' `security_opt`
in [docker-compose.yml](docker-compose.yml) (the `x-sensor` block); that takes
away nothing the sensors' capabilities don't already give them.

**A sensor's log says `refused by DatRail docker-proxy`.** The sensors reach
Docker through `docker-proxy`, which only lets them look up containers, so
anything else is refused on purpose. It shows them only the agent's
container, the one `AGENT_CONTAINER` names, so another name gets `not
found`. If a sensor can't find the agent's container because of it, tell us ([SUPPORT.md](https://github.com/datrail/.github/blob/main/SUPPORT.md)).

**No ASPs appear.** Check `docker compose logs railmon-scan`. `docker
inspect failed for container: <name>` most often means `AGENT_CONTAINER`
names a container that does not exist (check `docker ps -a`); otherwise check
that the Docker socket is mounted into `railmon-scan` and reachable;
`HTTP 403` means a stale token (see [The RailDash token](#the-raildash-token)).

**`observed_listeners` or `observed_file_access` is `PARTIAL`, or drifts
after a restart.** The listen or files probe restarted (as it does when the
agent restarts), so sockets or files opened while it was down may be
missing. RailMon reports that as drift rather than "nothing new". Accept the
new state once you have checked it.

**The agent's listener is missing.** The RailMon image predates recording
the sockets an agent was already listening on when `railmon-listen`
attached (an old local build, or an old checkout in `RAILMON_SRC`). Rebuild
with `make update` (see [Build from source](#build-from-source)), updating
that checkout first, or go back to the pinned images.

**After an upgrade, ASPs show Comparison unavailable, reason
`CONTRACT_MISMATCH`.** Each
time RailMon's evidence changes shape it writes a new rule pack, and RailDash
doesn't compare a baseline from an older pack with the new ASPs at all,
rather than reporting each change as drift. A stack from before 7 October
2026 ran no `railmon-files` and wrote pack 6 or earlier. Pack 7 lists
`/proc/<pid>` paths as `/proc/*/`, and pack 8 (8 October 2026) adds the
agent's type, owner, LLM provider, sandbox type and system and user info.
Pack 9 (9 October 2026 UTC) adds `agent_instance`, where this copy runs:
the agent container's hostname, id and host pid, and the scan's own fqdn,
pid and working directory. RailDash leaves its value out of drift, so a new
hostname, container id or pid on its own is not drift. Pack 10 (11 October
2026 UTC) folds Python's bytecode-cache writes into `<dir>/__pycache__/*.pyc`.
Pack 11 (11 October 2026) adds `egress_containment`, whether the agent's
egress is contained as Docker shows it, and `egress_proxy_declared`, the proxy
its environment declares. Pack 12 (23 October 2026) takes the Docker user
from the image's configured user, records each MCP server's tool allow
lists, no longer lists GPG fingerprints or token budgets as credentials,
and reads a config holding `NaN` or `Infinity` as `PARSE_FAILED`. Pack 13
(23 October 2026) records listening sockets, peers and file opens with
AgentSight's process probe and names that probe in each of those
attributes; its TLS capture, behind `observed_destinations`, moves to
AgentSight v1.0.35 too. Pack 14 (29 October 2026) lists a large group of
files written into one directory with one extension as `<dir>/*.<ext>` when
they would not fit the file list (OpenClaw's gateway caches ~490 UI files on
start), reads OpenShell's `openshell:resolve:env:KEY` placeholders as secret
references, names each MCP tool's server with its input schema and
annotations, and carries an OpenShell sandbox's allow-list when
`openshell-collector` runs. Pack 15 (16 November 2026) says whether each
MCP server was reached and why a tool's schema was left out, and follows
`tools/list` pagination. Pack 16 (19 November 2026) adds `tool_schemas`,
each MCP tool's input schema, one copy per place its server was declared;
reads the agent's files instead of running commands in its container
(runtime versions come from build stamps, and the scan's own `sh`, `id` and
`env` leave `observed_file_access`); and names a listener or peer for its
process rather than the thread that opened it. Pack 17 (22 November 2026)
changes only what a GKE pod scan reads. Pack 18 (26 November 2026) also
reads Python's or Node's version from the interpreter the agent's process
runs, when its image sets no `PYTHON_VERSION` or `NODE_VERSION`, so
`framework_identity` can gain a value for your own agent. Pack 19
(1 December 2026) reads `observed_destinations` from `railmon-collect`'s
destinations summary, where it was `BLIND`; no longer reads the agent's own
restart, a reboot or a recreate as drift; and spells a destination's host
without one trailing dot. Pack 26
(RailMon `0.1.0-m27`) lists the agent's own `SKILL.md` skills and its MCP
servers' API specs, and lists Claude Code's and Codex CLI's per-session files
once per kind. A baseline locked on pack 26 or later stays comparable after
an upgrade that only adds to the evidence. Check the
newest ASP's evidence and lock it as the new baseline; it happens once per
upgrade.

**A Codex agent's guardrail turns Violated or Unverified after upgrading to
RailDash `0.2.0-rc.4`.** From that version on, RailDash reads the MCP calls
Codex makes from inside its code-mode `exec` tool, which it couldn't see
before. A call to a server the guardrail doesn't allow is now a violation,
and a script that reaches a tool through a name it doesn't spell keeps the
rules Unverified for a while. If the server belongs there, use **Allow this**
on its row.

**A query POST no longer makes an Uploads row, or a Narrow uploads offer appears, after upgrading to RailDash `0.2.0-rc.15`.**
From that version on, the Data Guardrail reads what each request body was.
A POST that only passes a few parameters (a search query, an ID, a filter)
to a host that isn't an upload host is an out-of-spec call, not an upload,
unless the agent sends more than a day's budget of them (256 KiB a day to
each host, or each wildcard entry the guardrail allows calls to, or 1 MiB
for the agent, whichever is passed first; an edit can raise them). A file, a large body, or one RailDash
can't read still counts. Versions you already have keep their upload hosts,
so nothing that was Held turns Violated, and rows recorded before the
upgrade stay until you acknowledge them. The panel offers **Narrow uploads**
for an upload host the last day only sent parameters to, and an Uploads row
lists each body with its reasons; **This is parameters** answers one RailDash
couldn't decide. `RAILDASH_BODY_KINDS=off` goes back to reading every body as
an upload.

**`observed_file_access` lists new paths after the agent restarts.** A
restarted agent may open files under new names (a new log file, a fresh
directory of its own). A randomly named temp file under `/tmp`, `/var/tmp`
or `/dev/shm`, or directly in the agent's `$TMPDIR`, is folded into one
templated path, so it does not churn. A fixed name inside a randomly named
directory is folded only when the directory's last 6 characters are
random, as Node's `fs.mkdtemp` makes them, below `/tmp`, `/var/tmp`,
`/dev/shm` or a `.cache` directory (RailDash's README says exactly when).
One from `mktemp -d`, or usually Python's `tempfile.mkdtemp`, is not, and
other new names are drift, by design. Accept the new state once you have
checked it.

**Interactions appear twice.** Expected for the demo agent: both ends of its
HTTPS calls are tapped (see [Verify](#verify)).
