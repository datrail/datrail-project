# Security Policy

This repository runs the open-source DatRail stack: `docker-compose.yml`,
`install.sh` and the docs that install RailMon and RailDash next to your
agent. RailMon captures your agent's decrypted traffic and RailDash stores
and shows it, so a running stack holds data as sensitive as that traffic.

## Reporting a vulnerability

**Please do not open a public issue for a security problem.**

Use the repository's **Security** tab to open a private vulnerability report.

Please include what an attacker can do (not only what is wrong), the commit
or the image tags you ran, the smallest reproduction you have, and whether
you have told anyone else.

## What to expect

| | |
| --- | --- |
| Acknowledgement | within 3 working days |
| First assessment | within 10 working days |
| Progress | at least every 10 working days until it closes |

We ask for **90 days** before public disclosure and will usually be much
faster. If a fix will take longer we will say so and agree a date rather than
let it lapse quietly. You will be credited unless you would rather not be.

## Scope

In scope: this repository — the compose file, `install.sh`, the setup
guides, and the defaults they give a stack (which images and tags it runs,
which ports it opens and where it binds them, what it mounts and with which
privileges).

A problem inside a component belongs to that component's policy:
[RailMon](https://github.com/datrail/railmon/blob/master/SECURITY.md) and
[RailDash](https://github.com/datrail/raildash/blob/master/SECURITY.md).
Report it there, or here if you are unsure; we will route it.

Out of scope, but tell us anyway if it looks serious: Docker, the kernel, an
agent runtime such as NVIDIA OpenShell, and anything that needs an attacker
who already has root on the host. RailMon's probes run with root-equivalent
capabilities (BPF, PERFMON, SYS_ADMIN and SYS_PTRACE in the host's PID
namespace) to load their eBPF probes and follow the agent's processes, and
railmon-scan mounts the Docker socket; that is assumed. docker-proxy limits
what the probes ask Docker; with those capabilities it is no wall against a
probe that is itself compromised. A request that gets past its read-only
allow-list is in scope. [docs/permissions.md](docs/permissions.md) lists
what each container is allowed and why.

## What the stack does and does not protect

- **RailDash listens on `127.0.0.1` only**, and it is the only port the
  stack publishes (RailMon delivers to RailDash's webhook inside the
  stack). An install step or guide that exposes either to another host by
  default is a vulnerability — report it.
- **Captured data is sanitised in one place only.** Credential headers are
  stripped before anything leaves RailMon. In a conversation with a model,
  RailMon also replaces a vendor's key, an email address, a phone number, a
  US social security number and a card number where its rules find one
  (INSTALL.md, Sanitization). Every other request and response body is kept
  as captured, and the rules do not find every value. Treat the stack's
  volumes and anything exported from RailDash as being as sensitive as the
  agent's own traffic. Evidence bundles are sanitised on their own, also by
  default.
- **RailDash's write token keeps out other hosts and web pages, not local
  users.** RailDash refuses a request whose `Host` names another site, so a
  web page can't read the token by pointing its own name at this machine
  (DNS rebinding); `RAILDASH_ALLOWED_HOSTS=*` turns that check off. The
  dashboard page carries the token, so any user or process that can reach
  RailDash (its port on the host, or `raildash:8000` on DatRail's own
  network) or use Docker on the host can do everything the dashboard does:
  deliver bundles, change baselines, turn a Data Guardrail off, prune ASPs
  and read raw bundles. That includes an agent outside a container, or in one on
  DatRail's network ([INSTALL.md, The RailDash
  token](INSTALL.md#the-raildash-token)). A way to get it from another host,
  or from a web page with the check on, is a vulnerability.
- **The images are pinned to fixed published tags and their digests.** A
  guide that installs an unpinned or unverified image is a defect worth
  reporting.
