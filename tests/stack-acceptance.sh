#!/usr/bin/env bash
# Bring up docker-compose.yml exactly as the README's quick start does, from
# each component's default branch, and check what a new user should see.
#
# STACK_MODE=own-agent follows INSTALL.md's "Watch your own agent" instead:
# the stack starts without the demo agent, pointed at a container the user
# starts afterwards with `docker run`, which listens on its port at once.
#
# By default both images are built from each component's default branch,
# under local names, so a change there that breaks the stack shows up here.
# RAILMON_IMAGE / RAILDASH_IMAGE run published images instead of a build
# (DR-214), as INSTALL.md's "Images" says: the stack starts without --build,
# so Compose pulls them. STACK_IMAGES=pinned runs the published tags
# docker-compose.yml pins, which is what `docker compose up -d` installs
# (DR-137).
#
# STACK_MODE=existing-agent is the case install.sh is for: the user's agent
# is already running, and the stack is brought up by
# `install.sh --agent my-agent --yes`, which writes the .env
# and override file this checkout's docker-compose.yml then runs with.
#
# STACK_MODE=openshell runs the same agent in an NVIDIA OpenShell sandbox
# (DR-206), started before the stack, as INSTALL.md's "An agent in an
# OpenShell sandbox" says. It needs OpenShell's gateway with the Docker
# driver running (tests/openshell/install.sh on a CI host).
#
# Run only on a disposable host: RailMon's collector, listen probe and files
# probe run with BPF, PERFMON, SYS_ADMIN and SYS_PTRACE in the host's PID namespace,
# which is root-equivalent, and railmon-scan mounts the Docker socket. On a Mac that host
# is Docker Desktop's Linux VM (DR-254): the script itself runs under macOS's
# own bash 3.2 and Python 3, so an empty array is expanded only through
# ${a[@]+"${a[@]}"}, which bash 3.2's `set -u` accepts.
set -euo pipefail
cd "$(dirname "$0")/.."
for tool in docker git curl jq python3; do
  command -v "$tool" > /dev/null || { echo "make test needs $tool on PATH" >&2; exit 2; }
done
: "${COMPOSE_PROJECT_NAME:?set a unique compose project name}"
: "${EVIDENCE_DIR:?set an evidence directory outside the checkout}"
mkdir -p "$EVIDENCE_DIR"

# Faster than a user's defaults, so the drift check fits a CI run.
export SCAN_INTERVAL="${SCAN_INTERVAL:-10}" DEMO_INTERVAL="${DEMO_INTERVAL:-5}"
compose=(docker compose)
mode="${STACK_MODE:-demo}"
if [[ ${STACK_IMAGES:-} == pinned ]]; then
  [[ -z ${RAILMON_IMAGE:-}${RAILDASH_IMAGE:-} ]] \
    || { echo "STACK_IMAGES=pinned runs docker-compose.yml's own tags; unset RAILMON_IMAGE/RAILDASH_IMAGE" >&2; exit 2; }
  pinned=$("${compose[@]}" config --format json)
  RAILMON_IMAGE=$(jq -r '.services["railmon-collect"].image' <<<"$pinned")
  RAILDASH_IMAGE=$(jq -r '.services.raildash.image' <<<"$pinned")
  [[ $RAILMON_IMAGE == ghcr.io/datrail/railmon:* && $RAILDASH_IMAGE == ghcr.io/datrail/raildash:* ]] \
    || { echo "docker-compose.yml pins no published image: $RAILMON_IMAGE $RAILDASH_IMAGE" >&2; exit 1; }
  # Each by its tag and digest (DR-302), so a moved tag can't change what
  # the install runs.
  [[ $RAILMON_IMAGE == *:*@sha256:* && $RAILDASH_IMAGE == *:*@sha256:* ]] \
    || { echo "docker-compose.yml pins a tag without its digest: $RAILMON_IMAGE $RAILDASH_IMAGE" >&2; exit 1; }
fi
# An image's repository: the name without its tag or digest.
repository() {
  local name=${1%@*}
  [[ ${name##*/} != *:* ]] || name=${name%:*}
  echo "$name"
}
# The images this run pulls; empty means that component is built.
pull_railmon=${RAILMON_IMAGE:-}
pull_raildash=${RAILDASH_IMAGE:-}
# docker-compose.yml defaults to the pinned published tags, so a build is
# named locally rather than under the published name.
export RAILMON_IMAGE=${RAILMON_IMAGE:-datrail-railmon:local}
export RAILDASH_IMAGE=${RAILDASH_IMAGE:-datrail-raildash:local}
railmon_image=$RAILMON_IMAGE
raildash_image=$RAILDASH_IMAGE
build=(--build)
[[ -z $pull_railmon$pull_raildash ]] || build=()
platform=()
case "$mode" in
  demo)
    agent=datrail-demo-agent
    up=(up -d ${build[@]+"${build[@]}"})
    ;;
  own-agent)
    # INSTALL.md's command, word for word, plus --build when building.
    agent=my-agent
    export AGENT_CONTAINER=my-agent
    up=(up -d ${build[@]+"${build[@]}"} --scale demo-agent=0)
    ;;
  existing-agent)
    agent=my-agent
    up=()
    ;;
  openshell)
    # The stack follows the sandbox by name (DR-247): RailMon finds the
    # container, named after an id OpenShell generates, itself, and the agent
    # key defaults to the sandbox name. The container is still looked up
    # below, for the `docker exec`s that drive the agent.
    sandbox=my-agent
    export_sandbox=my-agent-export
    # OpenShell answers the sandbox's DNS itself, on 127.0.0.53 in the
    # agent's own container: listeners the proposal allows (DR-247).
    platform=(--proposal-allows tcp/127.0.0.53/53 --proposal-allows udp/127.0.0.53/53)
    up=(up -d ${build[@]+"${build[@]}"} --scale demo-agent=0)
    # The opt-in collector too (DR-249): it reads the sandbox's policy and
    # denials from OpenShell's gateway with the CLI configuration
    # tests/openshell/install.sh wrote.
    export COMPOSE_PROFILES=openshell OPENSHELL_INTERVAL="$SCAN_INTERVAL"
    ;;
  *) echo "unknown STACK_MODE $mode" >&2; exit 2 ;;
esac

# The kernel the stack runs on is Docker's engine's: the host's own on Linux,
# Docker Desktop's VM on a Mac or Windows (DR-254). So it is asked, not the
# host, with INSTALL's Prerequisites check for BTF. Before the cleanup trap,
# which removes the stack's images, so a host that can't run it loses nothing.
{ uname -a; docker info --format 'engine: {{.OperatingSystem}}, kernel {{.KernelVersion}}, {{.Architecture}}'; } \
  > "$EVIDENCE_DIR/kernel.txt"
arch=$(docker info --format '{{.Architecture}}')
case $arch in
  x86_64 | aarch64) ;;
  *) echo "Docker's engine runs on $arch; the images are built for x86_64 and arm64" >&2; exit 1 ;;
esac
# The pull is its own step, tried three times: a registry that doesn't answer
# would otherwise read as a kernel without BTF.
for try in 1 2 3; do
  docker image inspect alpine > /dev/null 2>&1 || docker pull -q alpine > /dev/null && break
  [[ $try != 3 ]] || { echo "couldn't pull alpine to check the kernel with (Docker says why above)" >&2; exit 1; }
  sleep 5
done
docker run --rm alpine test -r /sys/kernel/btf/vmlinux \
  || { echo "Docker's kernel has no /sys/kernel/btf/vmlinux: RailMon's probes need BTF" >&2; exit 1; }
# A pulled image is checked against the registry's digest with buildx,
# which Docker Desktop ships but a Homebrew or distro docker CLI may not.
[[ -z $pull_railmon$pull_raildash ]] || docker buildx version > /dev/null 2>&1 \
  || { echo "make test needs docker buildx to check the pulled images' digests (install the docker-buildx plugin)" >&2; exit 2; }

# The stack must start from nothing: leftover volumes would let an earlier
# run's data pass this one.
[[ -z "$(docker volume ls -q --filter "label=com.docker.compose.project=$COMPOSE_PROJECT_NAME")" ]] \
  || { echo "volumes of compose project $COMPOSE_PROJECT_NAME are left from an earlier run;" \
         "COMPOSE_PROJECT_NAME=$COMPOSE_PROJECT_NAME make clean removes them" >&2; exit 1; }
# The containers' names are fixed: the quick start's demo agent has to be
# stopped first (`docker compose down` keeps the stack's data), and so does
# a user's own agent run as INSTALL's my-agent, which isn't the stack's.
[[ -z "$(docker ps -aq --filter "name=^datrail-demo-agent$")" ]] \
  || { echo "a container named datrail-demo-agent exists: stop your stack first (docker compose down)" >&2; exit 1; }
[[ -z "$(docker ps -aq --filter "name=^my-agent$")" ]] \
  || { echo "a container named my-agent exists: remove it first (docker rm -f my-agent)" >&2; exit 1; }
# install.sh writes these into this checkout, and the cleanup removes them.
[[ $mode != existing-agent || ! ( -e .env || -e docker-compose.override.yml ) ]] \
  || { echo "STACK_MODE=existing-agent writes .env and docker-compose.override.yml here: move yours aside first" >&2; exit 1; }
project_volumes() {
  docker volume ls -q --filter "label=com.docker.compose.project=$COMPOSE_PROJECT_NAME"
}
# What an older version of the stack leaves behind: a volume that the current
# docker-compose.yml no longer declares. `make clean` must remove it.
docker volume create --label "com.docker.compose.project=$COMPOSE_PROJECT_NAME" \
  "${COMPOSE_PROJECT_NAME}_captures" > /dev/null

cleanup() {
  local result=$?
  "${compose[@]}" ps -a > "$EVIDENCE_DIR/services.txt" 2>&1 || true
  "${compose[@]}" logs --no-color > "$EVIDENCE_DIR/services.log" 2>&1 || true
  # What railmon-files recorded: file paths of the CI agent, nothing secret.
  "${compose[@]}" cp railmon-files:/files/files.jsonl "$EVIDENCE_DIR/files.jsonl" \
    > /dev/null 2>&1 || true
  # What railmon-listen recorded, and what the newest bundle made of it:
  # sockets and process names of the CI agent, nothing secret.
  "${compose[@]}" cp railmon-listen:/listen/listen.jsonl "$EVIDENCE_DIR/listen.jsonl" \
    > /dev/null 2>&1 || true
  "${compose[@]}" exec -T railmon-scan python3 -c '
import json
bundle = json.load(open("/.rail/railmon/evidence-bundle.json"))
attributes = bundle["attributes"]
files = attributes["observed_file_access"]
print(json.dumps({"observed_listeners": attributes["observed_listeners"],
                  "observed_file_access": {k: v for k, v in files.items() if k != "value"},
                  "files": [f["path"] for f in files.get("value") or []]}, indent=1))
' > "$EVIDENCE_DIR/observed-evidence.json" 2>&1 || true
  curl -fsS "http://127.0.0.1:${RAILDASH_PORT:-8000}/api/asps?limit=5" \
    > "$EVIDENCE_DIR/asps.json" 2>&1 || true
  # The demo's MCP exchanges as RailDash stored them (DR-205): real captures
  # for RailDash's golden tests. Local, self-signed demo traffic only.
  "${compose[@]}" exec -T raildash python3 -c '
import json, sqlite3
db = sqlite3.connect("file:/data/raildash.db?mode=ro", uri=True)
for row in db.execute("SELECT method, host, path, authenticated, raw FROM interactions WHERE path LIKE ?", ("/mcp%",)):
    print(json.dumps(dict(zip(("method", "host", "path", "authenticated", "raw"), row))))
' > "$EVIDENCE_DIR/mcp-interactions.jsonl" 2>/dev/null || true
  if [[ $mode == own-agent || $mode == existing-agent ]]; then
    # The user's own container: not the stack's, so `make clean` leaves it,
    # and it holds the RailMon image the reset removes.
    docker logs my-agent > "$EVIDENCE_DIR/my-agent.log" 2>&1 || true
    docker rm -f my-agent > /dev/null 2>&1 || true
  fi
  if [[ $mode == openshell ]]; then
    # The sandbox's image is built on RailMon's, which the reset removes.
    openshell logs "$sandbox" -n 2000 > "$EVIDENCE_DIR/my-agent.log" 2>&1 || true
    openshell sandbox delete "$sandbox" > "$EVIDENCE_DIR/sandbox-delete.log" 2>&1 || true
    openshell sandbox delete "${export_sandbox:-}" > /dev/null 2>&1 || true
    for _ in $(seq 30); do
      [[ -z "$(sandbox_containers)" ]] && break
      sleep 2
    done
    docker image rm -f datrail-openshell-agent:local > /dev/null 2>&1 || true
  fi
  # The README's reset, so it is checked on every run: nothing of the
  # project's may survive it, including the older version's volume.
  { make clean && [[ -z "$(project_volumes)" ]] \
      && ! docker image inspect "$railmon_image" > /dev/null 2>&1 \
      && ! docker image inspect "$raildash_image" > /dev/null 2>&1; } \
    > "$EVIDENCE_DIR/cleanup.log" 2>&1 || { [[ $result != 0 ]] || result=1; }
  # What install.sh wrote into this checkout (none was there before), kept
  # for the reset above.
  [[ $mode != existing-agent ]] || rm -f .env docker-compose.override.yml
  exit "$result"
}
sandbox_containers() {
  docker ps -aq --filter "label=openshell.ai/sandbox-name=${sandbox:-}"
}
trap cleanup EXIT

# Which commits this run built: each component's default branch, or the
# git context RAILMON_SRC / RAILDASH_SRC names (a manual run's railmon_src),
# whose ref is resolved the same way. A local folder is named as it is.
for repo in railmon raildash; do
  case $repo in railmon) src=${RAILMON_SRC:-} ;; raildash) src=${RAILDASH_SRC:-} ;; esac
  url="https://github.com/datrail/$repo.git" ref=HEAD
  case $src in
    "") ;;
    *://*) url=${src%%#*}; [[ $src != *#* ]] || { ref=${src#*#}; ref=${ref%%:*}; } ;;
    *) printf '%s %s\n' "$repo" "local $src"; continue ;;
  esac
  # ls-remote matches ref names only; a ref that is a commit is printed as given.
  commit=$(git ls-remote "$url" "$ref" | head -1 | cut -f1) || commit=
  printf '%s %s\n' "$repo" "${commit:-$ref}${src:+ ($src)}"
done | tee "$EVIDENCE_DIR/component-commits.txt"

"${compose[@]}" config --quiet
# Each image is built by one service only (DR-212). Compose builds services
# in parallel, and on Docker Desktop every build of an image name after the
# first fails; Docker on GitHub's runners lets them through, so check the file.
"${compose[@]}" config --format json \
  | jq -e '[.services[] | select(.build) | .image] | group_by(.) | all(length == 1)' >/dev/null \
  || { echo "two services build the same image" >&2; exit 1; }
# docker-compose.yml alone is the install (DR-214): no service may read a
# file from this checkout, so downloading the one file is enough.
"${compose[@]}" config --format json \
  | jq -e --arg d "$PWD" '[.. | strings | select(. == $d or startswith($d + "/"))] | length == 0' >/dev/null \
  || { echo "docker-compose.yml reads a file from its repository" >&2; exit 1; }

if [[ $mode == openshell ]]; then
  [[ -z "$(sandbox_containers)" ]]
  # The agent first, then the stack pointed at its container: the order a
  # user with a sandbox already running follows. The demo agent's loop, as
  # the own-agent job runs it, plus one GET to api.github.com per cycle once
  # /sandbox/outbound exists, which only OpenShell's supervisor can carry.
  if [[ -n $pull_railmon ]]; then
    "${compose[@]}" pull railmon-collect 2>&1 | tee "$EVIDENCE_DIR/build.log"
  else
    "${compose[@]}" build railmon-collect 2>&1 | tee "$EVIDENCE_DIR/build.log"
  fi
  docker build -t datrail-openshell-agent:local --build-arg BASE="$railmon_image" tests/openshell \
    2>&1 | tee -a "$EVIDENCE_DIR/build.log"
  # The sandbox, created again by the recreate step (DR-250). Besides the
  # GET, once /sandbox/post exists the agent also POSTs to api.github.com,
  # which its read-only rule lets OpenShell's supervisor refuse at L7.
  create_sandbox() {
    openshell sandbox create --name "$sandbox" --from datrail-openshell-agent:local \
      --policy tests/openshell/policy.yaml --detach --no-tty -- sh -c '
      set -eu
      demo=/opt/railmon/tools/local-demo
      certs=$(mktemp -d)
      openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=127.0.0.1 \
        -keyout "$certs/key.pem" -out "$certs/cert.pem" >/dev/null 2>&1
      my-agent-bin "$demo/demo_server.py" "$certs/cert.pem" "$certs/key.pem" &
      while sleep '"$DEMO_INTERVAL"'; do
        my-agent-bin "$demo/demo_client.py" || true
        # An opener with no HTTPErrorProcessor reads a 4xx reply too:
        # urlopen raises before the body of a rate-limited 403 is read, and
        # an exchange whose reply ends before its body is forwarded with no
        # status (DR-337).
        if [ -e /sandbox/outbound ]; then
          my-agent-bin -c "import urllib.request as u; o=u.OpenerDirector(); [o.add_handler(h()) for h in (u.ProxyHandler, u.HTTPHandler, u.HTTPSHandler)]; o.open(\"https://api.github.com/zen\", timeout=10).read()" || true
        fi
        if [ -e /sandbox/post ]; then
          my-agent-bin -c "import urllib.request as u; o=u.OpenerDirector(); [o.add_handler(h()) for h in (u.ProxyHandler, u.HTTPHandler, u.HTTPSHandler)]; o.open(u.Request(\"https://api.github.com/markdown\", data=b\"{}\", method=\"POST\"), timeout=10).read()" || true
        fi
      done
    ' 2>&1 | tee -a "$EVIDENCE_DIR/sandbox-create.log"
  }
  # --detach returns as the container is created, so give it a moment to run.
  find_agent() {
    for _ in $(seq 30); do
      agent=$(docker ps --format '{{.Names}}' --filter "label=openshell.ai/sandbox-name=$sandbox" \
        --filter label=openshell.ai/isolation-role=sandbox)
      [[ -n $agent ]] && break
      sleep 1
    done
    [[ $agent == openshell-* && $agent != *$'\n'* ]] \
      || { echo "no single running sandbox container for $sandbox: '$agent'" >&2; exit 1; }
  }
  create_sandbox
  find_agent
  docker inspect "$agent" > "$EVIDENCE_DIR/sandbox-container.json"
  echo "sandbox container: $agent" | tee "$EVIDENCE_DIR/sandbox-container.txt"
  export AGENT_CONTAINER=openshell:$sandbox
fi
start_my_agent() {
  # The user's agent: started after the stack as INSTALL.md says, or before
  # it for existing-agent, as install.sh expects. Here the
  # RailMon image's Python and demo scripts under a process name of its own,
  # serving HTTPS on 8443 the moment it starts and calling itself. Not a
  # Compose service, so RailDash knows it by the scanner's agent key. Compose
  # labelled the image it built with its project and service, and a
  # container inherits its image's labels, so they are blanked here: a
  # user's own image has none. It declares the demo's MCP server as the
  # demo agent does (DR-237).
  docker run -d --name my-agent --entrypoint /bin/sh -e DEMO_INTERVAL \
    -e AGENT_MCP_NAME=demo -e AGENT_MCP_URL=https://127.0.0.1:8443/mcp \
    --label com.docker.compose.project= --label com.docker.compose.service= \
    "$railmon_image" -c '
    set -eu
    demo=/opt/railmon/tools/local-demo
    cp /usr/local/bin/python3 /usr/local/bin/my-agent-bin
    certs=$(mktemp -d)
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 -subj /CN=127.0.0.1 \
      -keyout "$certs/key.pem" -out "$certs/cert.pem" >/dev/null 2>&1
    my-agent-bin "$demo/demo_server.py" "$certs/cert.pem" "$certs/key.pem" &
    while sleep "$DEMO_INTERVAL"; do my-agent-bin "$demo/demo_client.py" || true; done
  ' > /dev/null
}
if [[ $mode == existing-agent ]]; then
  # The agent needs RailMon's image before the stack starts: pulled when
  # named, else built as `up --build` would.
  if [[ -n $pull_railmon ]]; then
    docker pull "$railmon_image" 2>&1 | tee -a "$EVIDENCE_DIR/build.log"
  else
    "${compose[@]}" build railmon-collect 2>&1 | tee -a "$EVIDENCE_DIR/build.log"
  fi
  [[ -n $pull_raildash ]] || "${compose[@]}" build raildash 2>&1 | tee -a "$EVIDENCE_DIR/build.log"
  start_my_agent
fi
# With one image named, the other component is still built from its default
# branch, as --build would; `up` then pulls the named one.
if [[ $mode == existing-agent ]]; then
  bash install.sh --dir "$PWD" --compose-file docker-compose.yml --agent my-agent --yes \
    2>&1 | tee "$EVIDENCE_DIR/up.log"
  grep -qxF AGENT_CONTAINER=my-agent .env && grep -qF 'profiles: [demo]' docker-compose.override.yml \
    || { echo "install.sh didn't write the settings" >&2; exit 1; }
elif [[ ${#build[@]} == 0 && -z $pull_railmon ]]; then
  "${compose[@]}" build railmon-collect 2>&1 | tee -a "$EVIDENCE_DIR/build.log"
elif [[ ${#build[@]} == 0 && -z $pull_raildash ]]; then
  "${compose[@]}" build raildash 2>&1 | tee -a "$EVIDENCE_DIR/build.log"
fi
[[ $mode == existing-agent ]] || "${compose[@]}" "${up[@]}" 2>&1 | tee "$EVIDENCE_DIR/up.log"
# A published image was pulled, not built under its name (Compose builds
# when a pull fails): the local image carries the registry's own digest for
# the tag. On the containerd store a local build has a digest too, just not
# that one. Every service of the component runs it.
for pair in "railmon $pull_railmon" "raildash $pull_raildash"; do
  read -r component image <<<"$pair"
  [[ -n ${image:-} ]] || continue
  # What the registry names now: the tag's digest for a name with a tag (and
  # maybe a digest too), a digest-only name as it is.
  tagged=$image
  [[ $(repository "$image") == "${image%@*}" ]] || tagged=${image%@*}
  remote=$(docker buildx imagetools inspect --format '{{.Manifest.Digest}}' "$tagged")
  # A pin with a digest is the registry's image only if that digest is the
  # tag's now: a moved tag fails here rather than in a user's install.
  [[ $image != *@sha256:* || ${image##*@} == "$remote" ]] \
    || { echo "$image: the registry's tag now names $remote" >&2; exit 1; }
  docker image inspect --format '{{join .RepoDigests "\n"}}' "$image" | grep -qxF "$(repository "$image")@$remote" \
    || { echo "$image was built here, not pulled ($remote)" >&2; exit 1; }
  echo "$component $(repository "$image")@$remote" | tee -a "$EVIDENCE_DIR/component-images.txt"
  for id in $("${compose[@]}" ps -q); do
    service=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.service"}}' "$id")
    [[ $service == "$component"* || ($component == railmon && $service == demo-agent) ]] || continue
    [[ $(docker inspect --format '{{.Config.Image}}' "$id") == "$image" ]] \
      || { echo "$service does not run $image" >&2; exit 1; }
  done
done

if [[ $mode == own-agent || $mode == existing-agent ]]; then
  [[ -z "$(docker ps -aq --filter "name=^datrail-demo-agent$")" ]] \
    || { echo "the stack still started the demo agent" >&2; exit 1; }
fi
[[ $mode != own-agent ]] || start_my_agent

token=""
for _ in $(seq 120); do
  token=$("${compose[@]}" exec -T raildash cat /data/raildash.db.token 2>/dev/null || true)
  [[ -n "$token" ]] && break
  sleep 1
done
[[ -n "$token" ]] || { echo "RailDash never wrote its token file" >&2; exit 1; }

# What each container is allowed, as docker-compose.yml says (DR-288): no
# container of the stack runs privileged, only docker-proxy and railmon-scan
# mount the Docker socket, and the sensors' docker-proxy answers a lookup of
# the agent's container but refuses an exec into it, and a lookup of any
# other container (except for an OpenShell sandbox, whose container name
# OpenShell generates). The openshell job's agent runs as another user, so
# its captures below show the sensors can follow one (SYS_PTRACE). The
# sensors have no limit on locked memory, which kernels before 5.11 need for
# their BPF maps and CI's newer kernels wouldn't miss.
for id in $("${compose[@]}" ps -q); do
  docker inspect --format '{{index .Config.Labels "com.docker.compose.service"}} {{.HostConfig.Privileged}} {{range .Mounts}}{{if eq .Source "/var/run/docker.sock"}}socket{{end}}{{end}}' "$id"
done | sort > "$EVIDENCE_DIR/privileges.txt"
cat "$EVIDENCE_DIR/privileges.txt"
! grep -q ' true' "$EVIDENCE_DIR/privileges.txt" \
  || { echo "a container of the stack runs privileged" >&2; exit 1; }
[[ "$(awk '$3 == "socket" {print $1}' "$EVIDENCE_DIR/privileges.txt" | tr '\n' ' ')" == "docker-proxy railmon-scan " ]] \
  || { echo "only docker-proxy and railmon-scan may mount the Docker socket" >&2; exit 1; }
for sensor in railmon-collect railmon-listen railmon-files; do
  memlock=$(docker inspect --format '{{range .HostConfig.Ulimits}}{{if eq .Name "memlock"}}{{.Soft}} {{.Hard}}{{end}}{{end}}' \
    "$("${compose[@]}" ps -q "$sensor")")
  [[ $memlock == "-1 -1" ]] \
    || { echo "$sensor's locked memory is limited (${memlock:-the default}); kernels before 5.11 need it unlimited" >&2; exit 1; }
done
sensor_docker=("${compose[@]}" exec -T -e DOCKER_CONFIG=/tmp/.docker railmon-listen docker)
"${sensor_docker[@]}" inspect --format '{{.State.Running}}' "$agent" | grep -qx true \
  || { echo "railmon-listen can't look up $agent through docker-proxy" >&2; exit 1; }
if refused=$("${sensor_docker[@]}" exec "$agent" true 2>&1); then
  echo "docker-proxy let railmon-listen exec into $agent" >&2; exit 1
fi
grep -q 'refused by DatRail docker-proxy' <<<"$refused" \
  || { echo "an exec through docker-proxy failed, but not by its refusal: $refused" >&2; exit 1; }
if [[ $mode != openshell ]]; then
  scan_id=$("${compose[@]}" ps -q railmon-scan)
  for other in "$scan_id" "$(docker inspect --format '{{.Name}}' "$scan_id" | cut -c2-)"; do
    if "${sensor_docker[@]}" inspect "$other" >/dev/null 2>&1 < /dev/null; then
      echo "docker-proxy let railmon-listen inspect railmon-scan ($other)" >&2; exit 1
    fi
  done
fi
echo "ok    nothing runs privileged; the Docker socket is docker-proxy's and railmon-scan's only; the sensors' locked memory is unlimited; they can look up $agent but not exec into it, or look up railmon-scan" \
  | tee -a "$EVIDENCE_DIR/privileges.txt"

openshell_policy=()
if [[ $mode == openshell ]]; then
  # DR-250: the file a user imports (INSTALL's OpenShell section). Before
  # importing it, stack_acceptance.py checks the collector's copy arrived
  # (DR-249): the import is newer and becomes what the line shows.
  openshell sandbox get "$sandbox" --policy-only > "$EVIDENCE_DIR/policy.yaml"
  openshell_policy=(--openshell-policy "$EVIDENCE_DIR/policy.yaml")
fi
RAILDASH_TOKEN_VALUE="$token" python3 tests/stack_acceptance.py \
  --url "http://127.0.0.1:${RAILDASH_PORT:-8000}" \
  --project "$COMPOSE_PROJECT_NAME" \
  --agent "$([[ $mode == demo ]] && echo compose:demo-agent || echo key:my-agent)" \
  --open-port "docker exec -d $agent python3 -m http.server 9000 --bind 127.0.0.1" \
  --open-new-port "docker exec -d $agent python3 -m http.server 9100 --bind 127.0.0.1" \
  --agent-exec "docker exec $agent" \
  --settle "$((SCAN_INTERVAL * 3))" \
  --expect-egress "$([[ $mode == openshell ]] && echo allow_list_enforced || echo open)" \
  ${platform[@]+"${platform[@]}"} ${openshell_policy[@]+"${openshell_policy[@]}"} \
  | tee "$EVIDENCE_DIR/acceptance.txt"

# The collector sends RailDash's token with its captures and, while a tap is
# attached, a heartbeat every 60 s: what the Data Guardrail reads to tell a
# quiet agent from a stopped collector (DR-184 M0). Read straight from
# RailDash's database, read-only, since no unauthenticated route shows it.
"${compose[@]}" exec -T raildash python3 - <<'PY' | tee -a "$EVIDENCE_DIR/acceptance.txt"
import datetime, sqlite3, sys, time
deadline = time.time() + 180
while True:
    db = sqlite3.connect("file:/data/raildash.db?mode=ro", uri=True)
    try:
        beat = db.execute("SELECT max(last_heartbeat_at) FROM collector_heartbeats").fetchone()[0]
        authed = db.execute("SELECT count(*) FROM interactions WHERE authenticated = 1").fetchone()[0]
    finally:
        db.close()
    if beat and authed:
        age = datetime.datetime.now(datetime.timezone.utc) - datetime.datetime.fromisoformat(
            beat.replace("Z", "+00:00"))
        if age < datetime.timedelta(minutes=3):
            print(f"ok    the collector's captures are authenticated ({authed}) and it heartbeats ({beat})")
            sys.exit(0)
    if time.time() > deadline:
        sys.exit(f"FAIL  within 180 s: newest heartbeat {beat!r}, authenticated captures {authed}")
    time.sleep(5)
PY

# DR-352: railmon-collect sanitizes the text of a conversation with a model
# before the record leaves it. A request in a model request's shape, with an
# email address and a phone number written in its message, is sent to the
# agent's own HTTPS server, where the collector sees it as it sees the calls
# stack_acceptance.py sends. It is sent after that script: a call is a row to
# the Data Guardrail, and the script checks its rows. What RailDash stored is
# then read straight from its database: neither value is in any column of
# the row, and the message is the one sent with a marker where each stood.
docker exec -i "$agent" python3 - <<'PY'
import http.client, json, ssl
body = json.dumps({"model": "dr352-acceptance", "messages": [{"role": "user", "content":
    "quarterly figures go to alice@example.com, or call 415-555-0132"}]})
conn = http.client.HTTPSConnection("127.0.0.1", 8443, context=ssl._create_unverified_context(), timeout=10)
conn.request("POST", "/dr352/chat", body=body, headers={"Content-Type": "application/json"})
print("POST /dr352/chat", conn.getresponse().status)
PY
"${compose[@]}" exec -T raildash python3 - <<'PY' | tee -a "$EVIDENCE_DIR/acceptance.txt"
import sqlite3, sys, time
deadline = time.time() + 180
while True:
    db = sqlite3.connect("file:/data/raildash.db?mode=ro", uri=True)
    try:
        rows = db.execute("SELECT * FROM interactions WHERE path = '/dr352/chat'").fetchall()
    finally:
        db.close()
    if rows:
        break
    if time.time() > deadline:
        sys.exit("FAIL  within 180 s: the conversation sent to /dr352/chat is not in RailDash")
    time.sleep(5)
stored = "\n".join(str(column) for row in rows for column in row)
for value in ("alice@example.com", "415-555-0132"):
    if value in stored:
        sys.exit(f"FAIL  RailDash stored {value}, which the collector removes from a conversation with a model")
sent = "quarterly figures go to [redacted:person], or call [redacted:person]"
if sent not in stored or "dr352-acceptance" not in stored:
    sys.exit("FAIL  the stored conversation is not the one sent with its two values replaced")
print("ok    a conversation with a model is stored with its email address and phone number replaced")
PY

# DR-300: railmon-scan runs nothing in the agent's container. It reads the
# agent's own files through /proc/<pid>/root, and with no root it reports an
# empty os_release rather than its own. So the newest bundle's os_release
# must be the agent's, as `docker exec` reads it here. The other jobs' agents
# run railmon-scan's own image, so there an equal file shows only that the
# read wasn't empty; the OpenShell sandbox's image adds a line of its own
# (tests/openshell/Dockerfile), which shows the scan read the sandbox's file
# through its supervisor and policy, and not its own.
agent_os_release=$(docker exec "$agent" cat /etc/os-release)
"${compose[@]}" exec -T railmon-scan python3 - "$agent_os_release" "$mode" <<'PY' \
  | tee -a "$EVIDENCE_DIR/acceptance.txt"
import json, sys
def parse(text):
    # As RailMon's parse_os_release reads it.
    fields = {}
    for line in text.splitlines():
        if "=" in line:
            key, value = line.split("=", 1)
            fields[key.lower()] = value.strip().strip('"')
    return fields
expected, mode = parse(sys.argv[1]), sys.argv[2]
own = parse(open("/etc/os-release").read())
info = json.load(open("/.rail/railmon/evidence-bundle.json"))["attributes"]["system_info"]
got = (info.get("value") or {}).get("os_release") or {}
if info.get("status") != "ANSWERED" or not got or got != expected:
    sys.exit(f"FAIL  the scan didn't read the agent's /etc/os-release: system_info "
             f"{info.get('status')}, os_release {got!r}, the agent's {expected!r}")
if mode == "openshell" and expected == own:
    sys.exit("FAIL  the sandbox's /etc/os-release is railmon-scan's own, so this check "
             "can't tell them apart (tests/openshell/Dockerfile adds a line to it)")
print(f"ok    the scan read the agent's /etc/os-release without exec ({got.get('id')} "
      f"{got.get('version_id', '')}{', the sandbox' + chr(39) + 's own' if expected != own else ''})")
PY

# STACK_REBOOT=1 (DR-316): a reboot starts every service at once, since
# `depends_on` orders only `docker compose up`, and railmon-scan's first
# delivery used to meet a RailDash still starting and log "Connection
# refused". Restarting the Docker daemon brings the stack back the way a
# reboot does: each container by its restart policy, together. From then on
# railmon-scan's log must show a delivery to RailDash and no failed one.
if [[ ${STACK_REBOOT:-} == 1 ]]; then
  scan_id=$("${compose[@]}" ps -q railmon-scan)
  before=$(docker inspect --format '{{.State.StartedAt}}' "$scan_id")
  sudo systemctl restart docker
  started=$before
  for _ in $(seq 60); do
    started=$(docker inspect --format '{{.State.StartedAt}}' "$scan_id" 2>/dev/null) || started=$before
    [[ $started != "$before" ]] && break
    sleep 2
  done
  [[ $started != "$before" ]] \
    || { echo "railmon-scan didn't start again within 120 s of the Docker restart" >&2; exit 1; }
  reboot_log="$EVIDENCE_DIR/reboot-railmon-scan.log"
  for _ in $(seq 48); do
    docker logs --since "$started" "$scan_id" > "$reboot_log" 2>&1
    grep -q 'delivered evidence bundle' "$reboot_log" && break
    sleep 5
  done
  "${compose[@]}" ps -a > "$EVIDENCE_DIR/reboot-services.txt" 2>&1 || true
  if grep 'delivery failed' "$reboot_log" >&2; then
    echo "railmon-scan logged a failed delivery after the Docker restart" >&2; exit 1
  fi
  grep -q 'delivered evidence bundle' "$reboot_log" \
    || { echo "railmon-scan delivered nothing within 240 s of starting again" >&2; exit 1; }
  echo "ok    after a Docker restart, which starts the stack as a reboot does, railmon-scan delivers with no failed delivery$(grep -q "isn't up yet" "$reboot_log" && echo ' (it waited for RailDash)')" \
    | tee -a "$EVIDENCE_DIR/acceptance.txt"

  # DR-320: the restart is the agent's own as well as the probes', so an
  # unchanged agent's window lists stay ANSWERED (pack 18 read them PARTIAL,
  # "restarted N times", which RailDash showed as drift). The first scans
  # after the restart can still read the probes' previous start, so this
  # reads the bundle after the third delivery since the restart.
  for _ in $(seq 48); do
    docker logs --since "$started" "$scan_id" > "$reboot_log" 2>&1
    (( $(grep -c 'delivered evidence bundle' "$reboot_log") >= 3 )) && break
    sleep 5
  done
  (( $(grep -c 'delivered evidence bundle' "$reboot_log") >= 3 )) \
    || { echo "railmon-scan delivered fewer than 3 bundles within 240 s of starting again" >&2; exit 1; }
  "${compose[@]}" exec -T railmon-scan python3 - <<'PY' | tee -a "$EVIDENCE_DIR/acceptance.txt"
import json, sys
attributes = json.load(open("/.rail/railmon/evidence-bundle.json"))["attributes"]
bad, other = [], []
for name in ("observed_listeners", "observed_ingress_peers", "observed_file_access"):
    attribute = attributes.get(name) or {}
    notes = " ".join(str(attribute.get(key) or "") for key in ("note", "reason")).strip()
    if "restarted" in notes:
        bad.append(f"{name} {attribute.get('status')} ({notes})")
    elif attribute.get("status") != "ANSWERED":
        # Not this check's subject: a loss the probe really had, such as
        # AgentSight's AGG_MAP_OVERFLOW race (eunomia-bpf/agentsight#289).
        other.append(f"{name} {attribute.get('status')} ({notes or 'no note'})")
if bad:
    sys.exit("FAIL  after the Docker restart the scan counts the agent's own restart as a probe "
             "restart, which reads as drift on an unchanged agent: " + "; ".join(bad))
for line in other:
    print(f"      not from the restart: {line}")
print("ok    after the Docker restart, no window list counts the restart as a probe restart, "
      "so an unchanged agent doesn't read as drift")
PY
fi

if [[ $mode == own-agent || $mode == existing-agent ]]; then
  # INSTALL says the collector follows the agent's container: after a
  # restart, with a new PID nobody looked up, the calls must keep arriving
  # (DR-187).
  # Rows newer than any before the restart (the stopped collector's own
  # flush can still add older calls), timed after it on the wall clock.
  newest_before=$(curl -fsS "http://127.0.0.1:${RAILDASH_PORT:-8000}/api/interactions?limit=1" \
    | python3 -c 'import json,sys; i=json.load(sys.stdin)["items"]; print(i[0]["id"] if i else 0)')
  restarted_at=$(date -u +%Y-%m-%dT%H:%M:%S%z)
  docker restart my-agent > /dev/null
  python3 - "http://127.0.0.1:${RAILDASH_PORT:-8000}" "$newest_before" "$restarted_at" <<'PY' \
    | tee -a "$EVIDENCE_DIR/acceptance.txt"
import datetime, json, sys, time, urllib.request
base, newest_before = sys.argv[1], int(sys.argv[2])
restarted = datetime.datetime.strptime(sys.argv[3], "%Y-%m-%dT%H:%M:%S%z")
def at(text):
    t = datetime.datetime.fromisoformat(text.replace("Z", "+00:00"))
    return t if t.tzinfo else t.replace(tzinfo=datetime.timezone.utc)
deadline = time.time() + 180
while time.time() < deadline:
    with urllib.request.urlopen(f"{base}/api/interactions?limit=50", timeout=10) as r:
        rows = json.load(r)["items"]
    after = [x for x in rows if x["id"] > newest_before and x.get("path") == "/v1/demo"
             and x.get("method") == "POST" and x.get("status_code") == 200
             and x.get("timestamp") and at(x["timestamp"]) > restarted]
    if after:
        print(f"ok    the agent's calls arrive again after docker restart my-agent ({len(after)})")
        sys.exit(0)
    time.sleep(2)
sys.exit("FAIL  no interaction from my-agent within 180 s of its restart")
PY
fi

if [[ $mode == openshell ]]; then
  # A call that leaves the sandbox: OpenShell's supervisor terminates the
  # agent's TLS with a CA of its own and makes the real connection, so the
  # agent's own TLS still carries the plaintext the collector reads.
  docker exec "$agent" touch /sandbox/outbound
  python3 - "http://127.0.0.1:${RAILDASH_PORT:-8000}" <<'PY' | tee -a "$EVIDENCE_DIR/acceptance.txt"
import json, sys, time, urllib.request
base = sys.argv[1]
deadline = time.time() + 180
while time.time() < deadline:
    with urllib.request.urlopen(f"{base}/api/interactions?limit=100", timeout=10) as r:
        rows = json.load(r)["items"]
    # Any answer will do: an unauthenticated runner can be rate limited.
    out = [x for x in rows if "api.github.com" in (x.get("host") or "") and x.get("path") == "/zen"
           and x.get("method") == "GET" and x.get("status_code")]
    if out:
        print(f"ok    the agent's GET to api.github.com through OpenShell's supervisor arrives ({len(out)})")
        sys.exit(0)
    time.sleep(3)
sys.exit("FAIL  no GET https://api.github.com/zen from the sandboxed agent within 180 s")
PY

  # DR-266: railmon scan carries the sandbox's allow-list in the ASP, read
  # from OpenShell by the collector (Daniel, 2026-10-28), not RailDash's record.
  RAILDASH_TOKEN_VALUE="$token" python3 tests/openshell/collector_acceptance.py \
    --url "http://127.0.0.1:${RAILDASH_PORT:-8000}" --phase allow-list \
    | tee -a "$EVIDENCE_DIR/acceptance.txt"
  # DR-250: a POST the read-only rule refuses at L7. The supervisor answers
  # the agent's own TLS with a 403, so the capture carries the request, and
  # the collector carries OpenShell's denial of it.
  # The GET stops meanwhile. GitHub answers it 403 when the runner is rate
  # limited, and RailDash holds any 403 for up to 5 minutes in case OpenShell
  # denied it, so with one GET a cycle something is always held. The timeout
  # outlasts the hold of the last GET.
  docker exec "$agent" rm -f /sandbox/outbound
  docker exec "$agent" touch /sandbox/post
  RAILDASH_TOKEN_VALUE="$token" python3 tests/openshell/collector_acceptance.py \
    --url "http://127.0.0.1:${RAILDASH_PORT:-8000}" --phase l7 --timeout 420 \
    | tee -a "$EVIDENCE_DIR/acceptance.txt"
  docker exec "$agent" rm -f /sandbox/post
  docker exec "$agent" touch /sandbox/outbound
  # DR-259 (DR-194 M4): the guardrail in force, downloaded from RailDash as
  # an OpenShell policy (INSTALL's "Enforce the guardrail with OpenShell").
  RAILDASH_TOKEN_VALUE="$token" python3 tests/openshell/export_acceptance.py \
    --url "http://127.0.0.1:${RAILDASH_PORT:-8000}" --out "$EVIDENCE_DIR/export.yaml" \
    | tee -a "$EVIDENCE_DIR/acceptance.txt"
  # OpenShell takes it as a policy: a new sandbox created from it alone
  # reaches Ready.
  openshell sandbox create --name "$export_sandbox" --from datrail-openshell-agent:local \
    --policy "$EVIDENCE_DIR/export.yaml" --detach --no-tty -- sleep 3600 2>&1 \
    | tee "$EVIDENCE_DIR/export-sandbox-create.log"
  phase=""
  for _ in $(seq 90); do
    phase=$(openshell sandbox get "$export_sandbox" 2>/dev/null | sed -n 's/^ *Phase: *//p')
    [[ $phase == Ready ]] && break
    sleep 2
  done
  [[ $phase == Ready ]] || { echo "the sandbox created from the export isn't Ready: '$phase'" >&2; exit 1; }
  echo "ok    a sandbox created from the export reaches Ready" | tee -a "$EVIDENCE_DIR/acceptance.txt"
  openshell sandbox delete "$export_sandbox" > "$EVIDENCE_DIR/export-sandbox-delete.log" 2>&1
  # Applied to the agent's own sandbox, then rolled back, as INSTALL says:
  # note the revision loaded now, set the export, then set that revision's
  # policy again. Each `--wait` exits 1 if the sandbox rejects the revision.
  openshell policy list "$sandbox" | tee "$EVIDENCE_DIR/policy-list-before-export.txt"
  loaded=$(awk '$3 == "Loaded" {print $1; exit}' "$EVIDENCE_DIR/policy-list-before-export.txt")
  [[ $loaded =~ ^[0-9]+$ ]] || { echo "no Loaded revision in policy list" >&2; exit 1; }
  openshell policy set "$sandbox" --policy "$EVIDENCE_DIR/export.yaml" --wait 2>&1 \
    | tee "$EVIDENCE_DIR/policy-set-export.log"
  openshell sandbox get "$sandbox" --policy-only > "$EVIDENCE_DIR/policy-after-export.yaml"
  grep -q '^  raildash_api_github_com:' "$EVIDENCE_DIR/policy-after-export.yaml" \
    || { echo "the sandbox's policy isn't the export after policy set" >&2; exit 1; }
  echo "ok    policy set loaded the export into the agent's sandbox" | tee -a "$EVIDENCE_DIR/acceptance.txt"
  openshell policy get "$sandbox" --rev "$loaded" --base --output json | jq -e .policy \
    > "$EVIDENCE_DIR/policy-before-export.json"
  openshell policy set "$sandbox" --policy "$EVIDENCE_DIR/policy-before-export.json" --wait 2>&1 \
    | tee "$EVIDENCE_DIR/policy-set-rollback.log"
  openshell sandbox get "$sandbox" --policy-only > "$EVIDENCE_DIR/policy-after-rollback.yaml"
  grep -q '^  github_api:' "$EVIDENCE_DIR/policy-after-rollback.yaml" \
    && ! grep -q 'raildash_' "$EVIDENCE_DIR/policy-after-rollback.yaml" \
    || { echo "the rollback didn't restore revision $loaded's policy" >&2; exit 1; }
  echo "ok    rolled back to revision $loaded through policy get --base --output json" \
    | tee -a "$EVIDENCE_DIR/acceptance.txt"
  # DR-249: removing the rule that lets the agent reach api.github.com makes
  # OpenShell's supervisor refuse its next call at L4; the collector posts
  # that denial and the new revision, and RailDash shows both. Read through
  # RailDash's token-gated guardrail detail, as the panel reads them.
  openshell policy update "$sandbox" --remove-rule github_api --wait 2>&1 \
    | tee "$EVIDENCE_DIR/policy-update.log"
  RAILDASH_TOKEN_VALUE="$token" python3 tests/openshell/collector_acceptance.py \
    --url "http://127.0.0.1:${RAILDASH_PORT:-8000}" --phase denial \
    | tee -a "$EVIDENCE_DIR/acceptance.txt"
  RAILDASH_TOKEN_VALUE="$token" python3 tests/openshell/collector_acceptance.py \
    --url "http://127.0.0.1:${RAILDASH_PORT:-8000}" --phase allow-list-removed \
    | tee -a "$EVIDENCE_DIR/acceptance.txt"
  # DR-250: a new sandbox under the same name is followed without restarting
  # anything (DR-247's promise, INSTALL): its container has a new name, and
  # its calls still arrive under the same agent.
  before=$agent
  # The first sandbox's log, with its denials, before it goes.
  openshell logs "$sandbox" -n 2000 > "$EVIDENCE_DIR/my-agent-first-sandbox.log" 2>&1 || true
  openshell sandbox delete "$sandbox" 2>&1 | tee "$EVIDENCE_DIR/sandbox-recreate-delete.log"
  for _ in $(seq 60); do [[ -z "$(sandbox_containers)" ]] && break; sleep 2; done
  [[ -z "$(sandbox_containers)" ]] || { echo "the deleted sandbox's containers are still there" >&2; exit 1; }
  since=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  create_sandbox
  find_agent
  [[ $agent != "$before" ]] || { echo "the recreated sandbox kept its container name $agent" >&2; exit 1; }
  echo "recreated sandbox container: $agent (was $before)" | tee -a "$EVIDENCE_DIR/sandbox-container.txt"
  RAILDASH_TOKEN_VALUE="$token" python3 tests/openshell/collector_acceptance.py \
    --url "http://127.0.0.1:${RAILDASH_PORT:-8000}" --phase recreated --since "$since" \
    | tee -a "$EVIDENCE_DIR/acceptance.txt"
fi
