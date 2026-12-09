# What each container is allowed, and why

One page for whoever reviews DatRail before it runs next to an agent. It
describes the stack `docker-compose.yml` starts; the comments in that file
are the source for each line here.

**In short:** nothing runs privileged, and RailDash's port on `127.0.0.1` is
the only one published. Three RailMon sensors hold `BPF`, `PERFMON`,
`SYS_ADMIN` and `SYS_PTRACE` in the host's PID namespace, and `railmon-scan`
mounts the Docker socket. Each of those is root-equivalent on the host, so
run DatRail where you would run any root service.

## The containers

| Container | Allowed | What for |
| --- | --- | --- |
| `raildash` | No added capability. Publishes `127.0.0.1:8000` only. Its own volume (`raildash-data`). | The dashboard and the store (SQLite) for everything RailMon delivers. |
| `railmon-collect` | `BPF`, `PERFMON`, `SYS_ADMIN`, `SYS_PTRACE`; host PID namespace; no limit on locked memory; Docker through `docker-proxy` only. | Its eBPF probe taps the TLS library the agent's processes use (a loaded libssl, or one built into the binary, as Node's is), for the agent's container only (or the processes `COLLECT_TARGET` names). `SYS_ADMIN` also reads the agent's memory maps to find that library; `SYS_PTRACE` follows an agent that runs as another user. With `RAIL_FILE_CONTENT` on it keeps a keyed digest of each value served to the agent, never the value, in the `content-data` volume it shares with `railmon-files` (read-only to `railmon-scan`). |
| `railmon-listen` | The same as `railmon-collect`, plus the kernel's tracing folder read-only. | Records each socket the agent opens to accept traffic. |
| `railmon-files` | The same as `railmon-listen`. | Records the first time each of the agent's processes opens a file to read, write or run: the path and the access. With `RAIL_FILE_CONTENT` on (the default, off while `RAIL_CENTER_URL` is set) it also reads each file the agent writes, through the agent's root, and keeps only which served fields it holds; the content is dropped after the match. |
| `railmon-scan` | `SYS_PTRACE`; host PID namespace; the Docker socket, mounted directly. | Reads the agent's own files through `/proc/<pid>/root`, inspects its container and asks the MCP server the agent's `AGENT_MCP_NAME` and `AGENT_MCP_URL` name, if set, for its tools, then builds the evidence bundle. |
| `docker-proxy` | The Docker socket. Its own network, which only the three sensors join; no published port. | Answers the sensors' few Docker reads (ping, version, listing containers, inspecting the agent's container). |
| `demo-agent` | Nothing added. | A stand-in agent for a first run; replaced by yours. |
| `openshell-collector` (opt-in, `--profile openshell`) | The host's network; the OpenShell CLI's configuration, read-only. No capability, no Docker, no host PID. | Reads an OpenShell sandbox's policy and the denials its supervisor logged, from OpenShell's gateway on the host's loopback. |

The three sensors, `railmon-scan` and `docker-proxy` run with a read-only
filesystem and `no-new-privileges`.

## What they never do

| | Enforced by | Kept by the code only |
| --- | --- | --- |
| Start, stop, change or exec into a container | `docker-proxy`, for the sensors: any write is refused (403), any read but the ones above gets 404, and only the agent's container can be inspected (any container, for an OpenShell sandbox, whose container name OpenShell chooses) | `railmon-scan`, which still mounts the socket itself: since RailMon's rule pack 16 it only inspects, and runs nothing in the agent's container |
| Keep the contents of a file the agent wrote | | `railmon-files` reads it, matches it against the served values and drops it. `content-data` holds the install key, a keyed digest of each served value (not the value) and which served fields each file holds; with the key beside them, a reader of that volume can test a guessed value. `RAIL_FILE_CONTENT=off` turns the read off |
| Listen on another interface | The `127.0.0.1` port binding | |
| Gain a privilege after start (the sensors, `railmon-scan`, `docker-proxy`) | `no-new-privileges` | |

A sensor that is itself compromised is not held by `docker-proxy`: with
these capabilities it could reach Docker another way.

## What leaves the machine

- **Nothing RailMon captures, by default.** RailMon delivers to RailDash
  inside the stack's own network.
- **To the agent's MCP server**, on every scan, when the agent's container
  sets both `AGENT_MCP_NAME` and an `http(s)` `AGENT_MCP_URL`: `railmon-scan`
  asks that URL for the server's tool list (`initialize`, then
  `tools/list`). A redirect is not followed. A file passed to
  the scan with `--mcp-config` adds its servers, with the headers it gives
  them.
- **To a Rail Center**, only when `RAIL_CENTER_URL` is set: `railmon-scan`
  registers there and sends each evidence bundle, with the credential
  `RAIL_AUTH_MODE` names ([INSTALL.md](../INSTALL.md)).
- **To a model you configure**, only when `RAILDASH_CLASSIFIER_MODEL_URL` and
  `RAILDASH_CLASSIFIER_MODEL` are set (`docker-compose.yml` passes neither):
  RailDash asks it to classify a tool its own rules couldn't, sending the
  tool's name, description and argument schema, never a captured value.
  The API key goes to that URL only; a redirect is refused.

What RailMon captures (the agent's request and response bodies, among the
rest) stays in the stack's volumes. Treat them as being as sensitive as the
agent's own traffic ([SECURITY.md](../SECURITY.md)).
