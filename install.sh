#!/usr/bin/env bash
# Install DatRail (RailMon + RailDash) and point it at an agent you already
# run, asking as it goes. One command, from nothing:
#
#   curl -fsSL https://raw.githubusercontent.com/datrail/datrail-project/master/install.sh | bash
#
# or, with no questions, for a script or for an AI agent doing the install:
#
#   curl -fsSL https://raw.githubusercontent.com/datrail/datrail-project/master/install.sh \
#     | bash -s -- --agent my-agent --yes
#
# It checks Docker, downloads docker-compose.yml into a directory of its own
# (~/datrail by default), checks that RailDash's port is free and, in
# RailMon's image, that the probes can run (a host that can't is told before
# .env is written or anything starts), writes the choices into a .env file
# beside it, starts the stack, and waits until RailDash answers.
# Afterwards, plain `docker compose` commands in that directory work as
# INSTALL.md describes. Running it again changes the choices in place; it
# never deletes RailDash's data. After an upgrade it removes the previous
# release's DatRail images.
#
# It runs under macOS's own bash 3.2 as well as Linux's bash, and needs only
# docker and curl besides the shell's usual tools.
set -euo pipefail

usage() {
  cat <<'EOF'
Usage: install.sh [options]

Which agent to watch (asked if none is given):
  --agent NAME            the Docker container NAME, or openshell:SANDBOX for
                          an agent in an NVIDIA OpenShell sandbox
  --demo                  the demo agent the stack brings along

Options:
  --dir DIR               where the stack's files go (default: ~/datrail)
  --openshell-collector   also run the OpenShell collector (INSTALL.md says
                          what it holds); only with --agent openshell:SANDBOX
  --port PORT             RailDash's local port (default 8000)
  --ref REF               the git branch, tag or commit of datrail-project to
                          download docker-compose.yml from (default master)
  --compose-file FILE     use this docker-compose.yml instead of downloading
  --check                 only check that this machine can run the stack;
                          it pulls RailMon's image, which the install uses
  -y, --yes               ask nothing; needs --agent or --demo
  -h, --help              this text
EOF
}

say() { printf '%s\n' "$*"; }
step() { printf '\n==> %s\n' "$*"; }
die() { printf 'install.sh: %s\n' "$1" >&2; exit "${2:-1}"; }

agent=""
demo=0
dir="${DATRAIL_DIR:-$HOME/datrail}"
openshell_collector=0
port=""
ref=master
compose_file=""
check_only=0
yes=0
while [ $# -gt 0 ]; do
  case $1 in
    --agent) [ $# -ge 2 ] || die "--agent needs a name" 2; agent=$2; shift ;;
    --agent=*) agent=${1#*=} ;;
    --demo) demo=1 ;;
    --dir) [ $# -ge 2 ] || die "--dir needs a directory" 2; dir=$2; shift ;;
    --dir=*) dir=${1#*=} ;;
    --openshell-collector) openshell_collector=1 ;;
    --port) [ $# -ge 2 ] || die "--port needs a number" 2; port=$2; shift ;;
    --port=*) port=${1#*=} ;;
    --ref) [ $# -ge 2 ] || die "--ref needs a branch, tag or commit" 2; ref=$2; shift ;;
    --ref=*) ref=${1#*=} ;;
    --compose-file) [ $# -ge 2 ] || die "--compose-file needs a file" 2; compose_file=$2; shift ;;
    --compose-file=*) compose_file=${1#*=} ;;
    --check) check_only=1 ;;
    -y | --yes) yes=1 ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "unknown option: $1" 2 ;;
  esac
  shift
done
[ -n "$agent" ] && [ "$demo" = 1 ] && die "--agent and --demo exclude each other" 2
if [ -n "$port" ]; then
  case $port in *[!0-9]*) die "--port takes a number from 1 to 65535: $port" 2 ;; esac
  [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || die "--port takes a number from 1 to 65535: $port" 2
fi
case $ref in '' | *[!A-Za-z0-9._/-]*) die "--ref takes a branch, tag or commit: $ref" 2 ;; esac

# Answers come from the terminal, so `curl ... | bash` can still ask: there
# stdin is the script itself. Without a terminal they come from stdin
# (`bash install.sh < answers`), except when stdin is this script: then
# there is nobody to ask, and --yes is the way. With the agent named, nothing
# has to be asked, so that run goes on; a question it would have liked to
# ask (can_ask=0) is told instead, as with --yes.
can_ask=1
if [ "$yes" = 0 ] && { exec 3< /dev/tty; } 2> /dev/null; then
  :
elif [ "$yes" = 0 ] && [ "$check_only" = 0 ] && [ "$demo" = 0 ] && [ -z "$agent" ] \
  && [ -z "${BASH_SOURCE[0]:-}" ]; then
  die "there's no terminal to ask in; run it with --yes and --agent NAME or --demo (--help lists them)" 2
else
  exec 3<&0
  [ -n "${BASH_SOURCE[0]:-}" ] || can_ask=0
fi
ask() { # ask PROMPT DEFAULT -> $answer
  if [ "$yes" = 1 ]; then answer=$2; return; fi
  printf '%s ' "$1" >&2
  if ! IFS= read -r answer <&3; then
    die "no answer to \"$1\" (no terminal); run with --yes and --agent or --demo" 2
  fi
  [ -n "$answer" ] || answer=$2
}

# ---------------------------------------------------------------- the machine
step "Checking that this machine can run DatRail"
command -v docker > /dev/null 2>&1 || die "Docker isn't installed. Install Docker (Docker Desktop on a Mac or Windows, Docker Engine on Linux), then run this again. INSTALL.md#prerequisites says more."
command -v curl > /dev/null 2>&1 || [ -n "$compose_file" ] || die "curl isn't installed; install it, then run this again."
# When `docker info` fails, say why, from Docker's own error and its socket.
# Permission denied on a local socket comes first: in WSL that is usually a
# running Docker Desktop and a user not in the distro's docker group. Then
# Docker Desktop gets Desktop's advice: its own socket, or Desktop's CLI (on
# a Mac or in WSL with Desktop's integration) talking to /var/run/docker.sock
# or to no socket at all. Desktop's CLI with another engine's socket (Colima,
# OrbStack) is that engine's. Otherwise: no daemon yet (a new VM may still be
# installing it), a daemon that doesn't answer, or, with no socket in the
# error (a remote DOCKER_HOST), Docker's own first line. A Mac without
# Desktop gets Colima's and OrbStack's start commands.
docker_unreachable() { # docker_unreachable ERROR
  local sock cli start="sudo systemctl start docker"
  sock=$(printf '%s\n' "$1" | sed -n 's|.*unix://\([^ ;:"]*\).*|\1|p' | head -n 1)
  sock=${sock%.}
  if [ -n "$sock" ]; then
    case $1 in
      *"ermission denied"*)
        die "Docker is running, but this user may not use it (permission denied on $sock). Add yourself to the docker group, which is equivalent to root on this machine: sudo usermod -aG docker \"\$USER\", then log out and back in, and run this again." ;;
    esac
  fi
  cli=$(readlink -f "$(command -v docker)" 2> /dev/null) || cli=
  case "$sock" in
    */.docker/run/docker.sock | */.docker/desktop/docker.sock) cli=Docker.app ;;
    "" | /var/run/docker.sock) ;;
    *) cli= ;;
  esac
  case $cli in
    */docker-desktop/* | *Docker.app*)
      die "Docker Desktop isn't running, or this terminal can't reach it. Open Docker Desktop and wait until it says Engine running; in WSL, also check that Settings, Resources, WSL integration is on for this distro. Then run this again." ;;
  esac
  case $sock in /run/user/* | "${XDG_RUNTIME_DIR:-/nonexistent}"/*) start="systemctl --user start docker" ;; esac
  [ "$(uname -s)" != Darwin ] || start="open Docker Desktop, or start your engine: colima start, or open OrbStack"
  if [ -z "$sock" ]; then
    die "Docker is installed but install.sh can't reach it. Docker says: $(printf '%s\n' "$1" | head -n 1)"
  elif [ -S "$sock" ]; then
    die "Docker's socket ($sock) is there, but the daemon doesn't answer. Start it ($start), then run this again."
  else
    die "Docker isn't running here: there's no daemon socket at $sock. If Docker is still being installed (on a new VM from gcp-vm.sh, about 2 minutes), wait and run this again. Otherwise start it: $start."
  fi
}
docker_error=$(docker info 2>&1 > /dev/null) || docker_unreachable "$docker_error"
docker compose version > /dev/null 2>&1 || die "Docker Compose v2 (\`docker compose\`) is missing. Docker Desktop includes it; on Linux install the docker-compose-plugin package."
engine_arch=$(docker info --format '{{.Architecture}}')
engine_os=$(docker info --format '{{.OperatingSystem}}')
case $engine_arch in
  x86_64 | aarch64) ;;
  *) die "Docker's engine runs on $engine_arch; DatRail's images are built for x86_64 and arm64." ;;
esac
# The probes run with BPF, PERFMON and SYS_ADMIN (not privileged) and read
# BTF from the kernel Docker runs on: the host's own on Linux, Docker
# Desktop's VM on a Mac or Windows. So a container with those capabilities
# is asked, in RailMon's own image as docker-compose.yml pins it (or as a
# RAILMON_IMAGE in .env or the environment names it), which the stack pulls
# anyway: no other image is pulled for the check or left behind by it. A
# Docker too old to know BPF and PERFMON fails here too. Run in the
# directory holding docker-compose.yml.
check_probes() {
  local proxy image
  # Every RailMon service runs the one image (x-railmon). railmon-listen's
  # images are that one and its dependency docker-proxy's, so it is those
  # less docker-proxy's.
  proxy=$(docker compose config --images docker-proxy 2> /dev/null) || proxy=
  image=$(docker compose config --images railmon-listen 2> /dev/null | grep -vxF -e "$proxy" | sort -u) || image=
  case $image in
    "" | *[[:space:]]*) die "can't tell RailMon's image from docker-compose.yml; \`docker compose config --images\` in $PWD lists the images it names." ;;
  esac
  if ! docker image inspect "$image" > /dev/null 2>&1; then
    say "Pulling RailMon's image ($image) to check the kernel with; the stack runs it anyway."
    docker pull -q "$image" > /dev/null || die "couldn't pull $image (Docker says why above)."
  fi
  docker run --rm --cap-add BPF --cap-add PERFMON --cap-add SYS_ADMIN --entrypoint test "$image" \
    -r /sys/kernel/btf/vmlinux > /dev/null 2>&1 \
    || die "Docker can't run RailMon's probes here: a container with the capabilities BPF, PERFMON and SYS_ADMIN that can read BTF (/sys/kernel/btf/vmlinux). INSTALL.md#prerequisites says which setups have them."
  say "RailMon's probes can run here: OK"
}
desktop=0
case "$(uname -s) $engine_os" in
  Darwin* | *"Docker Desktop"*) desktop=1 ;;
esac
say "Docker $engine_arch, $engine_os: OK"
if [ "$desktop" = 1 ]; then
  say "Note: with Docker Desktop, DatRail sees only agents running in Docker containers, not one running directly on this computer."
fi
compose_url="https://raw.githubusercontent.com/datrail/datrail-project/$ref/docker-compose.yml"
if [ "$check_only" = 1 ]; then
  # The install directory is left alone: docker-compose.yml goes to a
  # directory of its own, only to say which RailMon image to check with,
  # with a copy of the install's .env, if there is one, so a RAILMON_IMAGE
  # there is the image checked, as it is the one the install runs.
  check_dir=$(mktemp -d)
  trap 'rm -rf "$check_dir"' EXIT
  [ ! -f "$dir/.env" ] || cp "$dir/.env" "$check_dir/.env"
  if [ -n "$compose_file" ]; then
    cp "$compose_file" "$check_dir/docker-compose.yml" 2> /dev/null || die "can't read $compose_file"
  else
    curl -fsSL "$compose_url" -o "$check_dir/docker-compose.yml" || die "couldn't download $compose_url"
  fi
  (cd "$check_dir" && check_probes)
  say "This machine can run DatRail."
  exit 0
fi

# ----------------------------------------------------------- the stack's files
step "Getting docker-compose.yml into $dir"
mkdir -p "$dir"
dir=$(cd "$dir" && pwd)
target="$dir/docker-compose.yml"
if [ -n "$compose_file" ]; then
  [ -r "$compose_file" ] || die "can't read $compose_file"
  src=$(cd "$(dirname "$compose_file")" && pwd)/$(basename "$compose_file")
  [ "$src" = "$target" ] || cp "$src" "$target"
else
  curl -fsSL "$compose_url" -o "$target.new" || die "couldn't download $compose_url"
  if [ -f "$target" ] && ! cmp -s "$target" "$target.new"; then
    say "Updating the docker-compose.yml already there (the old one is kept as docker-compose.yml.old)."
    mv "$target" "$target.old"
  fi
  mv "$target.new" "$target"
fi
cd "$dir"
# Compose names the project after the directory; the containers it labels
# with that name are the stack's own, not an agent to watch.
project=$( (docker compose config 2> /dev/null || true) | sed -n 's/^name: //p')
[ -n "$project" ] || die "docker compose can't read $target, or a .env beside it; \`docker compose config\` in $dir says why."
# Another copy of the stack (a clone's quick start, say) would hold RailDash's
# port and the demo agent's name: one copy at a time.
other=$(docker ps --filter label=com.docker.compose.service=raildash \
  --format '{{.Label "com.docker.compose.project"}}|{{.Label "com.docker.compose.project.working_dir"}}' \
  | grep -v "^$project|" | head -n 1 || true)
[ -z "$other" ] || die "DatRail is already running from ${other#*|} (Compose project ${other%%|*}). Stop it there first (docker compose down keeps its data), then run this again."

# RailDash's port has to be free before anything is asked, .env written or
# the stack started, unless this stack's own RailDash is the one on it (a run
# that keeps the port). Something answering on 127.0.0.1:PORT counts as in use;
# bash connects by itself, so no other tool is needed. Docker on another
# host (DOCKER_HOST) publishes the port there, where nothing here can look,
# so then the check is skipped.
port_in_use() { # port_in_use PORT
  (exec 3<> "/dev/tcp/127.0.0.1/$1") 2> /dev/null
}
previous_port=""
[ ! -f .env ] || previous_port=$(sed -n 's/^RAILDASH_PORT=//p' .env | tail -n 1)
previous_port=${previous_port:-8000}
wanted_port=${port:-$previous_port}
ours=$(docker compose ps -q raildash 2> /dev/null || true)
case ${DOCKER_HOST:-} in "" | unix://*) docker_here=1 ;; *) docker_here=0 ;; esac
if [ "$docker_here" = 1 ] && { [ -z "$ours" ] || [ "$wanted_port" != "$previous_port" ]; } && port_in_use "$wanted_port"; then
  die "port $wanted_port is in use; pick another with --port, and open RailDash on that one instead."
fi

step "Checking that RailMon's probes can run here"
check_probes

# ------------------------------------------------------------- which agent
# Running containers that could be the agent: one line each,
# "choice|image|status" ('|', since a tab is whitespace to `read` and an
# empty label between two would vanish). An OpenShell sandbox is offered by its name, as
# openshell:<sandbox>; its other containers and this stack's are left out.
candidates() {
  docker ps --format '{{.Names}}|{{.Image}}|{{.Status}}|{{.Label "com.docker.compose.project"}}|{{.Label "openshell.ai/sandbox-name"}}|{{.Label "openshell.ai/isolation-role"}}' \
    | while IFS='|' read -r name image status cproject sandbox role; do
        [ "$cproject" = "$project" ] && continue
        [ "$name" = datrail-demo-agent ] && continue
        if [ -n "$sandbox" ]; then
          [ "$role" = sandbox ] || continue
          name="openshell:$sandbox"
        fi
        printf '%s|%s|%s\n' "$name" "$image" "$status"
      done
}

running() { # running CHOICE: the container (or sandbox's container) is up
  case $1 in
    openshell:*)
      [ -n "$(docker ps -q --filter "label=openshell.ai/sandbox-name=${1#openshell:}" --filter label=openshell.ai/isolation-role=sandbox)" ] ;;
    *) [ "$(docker inspect --type container --format '{{.State.Running}}' "$1" 2> /dev/null)" = true ] ;;
  esac
}

# Edits (a character inserted, deleted or replaced) that turn one name into
# the other, case apart.
distance() { # distance A B
  awk -v a="$1" -v b="$2" 'BEGIN {
    a = tolower(a); b = tolower(b); la = length(a); lb = length(b)
    for (j = 0; j <= lb; j++) prev[j] = j
    for (i = 1; i <= la; i++) {
      cur[0] = i
      for (j = 1; j <= lb; j++) {
        m = prev[j] + 1
        if (cur[j - 1] + 1 < m) m = cur[j - 1] + 1
        c = (substr(a, i, 1) != substr(b, j, 1))
        if (prev[j - 1] + c < m) m = prev[j - 1] + c
        cur[j] = m
      }
      for (j = 0; j <= lb; j++) prev[j] = cur[j]
    }
    print prev[lb]
  }'
}

# The running name nearest to NAME when it is within two edits (one, for a
# name under five characters): a typo and an agent that isn't started yet
# look the same to Docker, so the near miss is pointed out.
closest() { # closest NAME CANDIDATES (one per line) -> the nearest, or nothing
  local best="" best_d=3 limit=2 n d
  [ "${#1}" -ge 5 ] || limit=1
  [ -n "$2" ] || return 0
  while IFS= read -r n; do
    [ -n "$n" ] || continue
    d=$(distance "$1" "$n")
    if [ "$d" -le "$limit" ] && [ "$d" -lt "$best_d" ]; then best=$n; best_d=$d; fi
  done <<EOF
$2
EOF
  printf '%s' "$best"
}

not_in_a_container() {
  say ""
  say "DatRail watches an agent that runs in a Docker container (or an OpenShell sandbox)."
  if [ "$desktop" = 1 ]; then
    say "With Docker Desktop it can't see an agent running directly on this computer at all."
  else
    say "On Linux it can capture the TLS calls of an agent outside a container (COLLECT_TARGET in INSTALL.md),"
    say "but not the files and ports it opens, so its profile stays incomplete."
  fi
  say "To watch your agent fully, run it in a container, then run this again and pick it."
  say "INSTALL.md#watch-your-own-agent says more; or run this with --demo to try DatRail first."
}

if [ "$demo" = 0 ] && [ -z "$agent" ]; then
  [ "$yes" = 0 ] || die "--yes needs --agent NAME or --demo" 2
  step "Which agent should DatRail watch?"
  list=$(candidates)
  i=0
  if [ -n "$list" ]; then
    say "Containers running now:"
    while IFS='|' read -r name image status; do
      i=$((i + 1))
      printf '  %2d) %s   (%s, %s)\n' "$i" "$name" "$image" "$status"
    done <<EOF
$list
EOF
  else
    say "No container is running now, apart from DatRail's own."
    say "Start your agent's container first, then run this again: it will be listed here. Or:"
  fi
  say "   d) the demo agent, to try DatRail first"
  say "   o) an agent in an OpenShell sandbox that isn't running yet (you'll type its exact name)"
  say "   c) a container that isn't running yet (you'll type its exact name)"
  say "   n) my agent doesn't run in a container"
  while :; do
    ask "Your choice:" ""
    case $answer in
      d | D) demo=1; break ;;
      o | O) ask "The sandbox's name:" ""; [ -n "$answer" ] && { agent="openshell:$answer"; break; } ;;
      c | C) ask "The container's name:" ""; [ -n "$answer" ] && { agent=$answer; break; } ;;
      n | N) not_in_a_container; exit 3 ;;
      *[!0-9]* | '') ;;
      *)
        if [ "$answer" -ge 1 ] && [ "$answer" -le "$i" ]; then
          agent=$(printf '%s\n' "$list" | sed -n "${answer}p" | cut -d'|' -f1)
          break
        fi
        ;;
    esac
    say "Type one of the numbers or letters above."
  done
fi

# A container or sandbox name is letters, digits and `_.-` (Docker's own
# rule), whether given or typed, so nothing else reaches .env, where Compose
# would read it.
case $agent in
  *[!A-Za-z0-9_.:-]*) die "an agent is a container name, or openshell:<sandbox>: $agent" 2 ;;
esac
if [ -n "$agent" ]; then
  case $agent in
    openshell:) die "openshell: needs the sandbox's name: openshell:<sandbox>" 2 ;;
    datrail-demo-agent) demo=1; agent="" ;;
  esac
fi
if [ -n "$agent" ]; then
  case $agent in
    openshell:*)
      [ "$desktop" = 0 ] || die "an agent in an OpenShell sandbox needs native Linux; OpenShell doesn't run on Docker Desktop (INSTALL.md#an-agent-in-an-openshell-sandbox)."
      ;;
    *)
      # A name no container has is either an agent that isn't started yet,
      # which is supported, or a typo, which would look like success. So the
      # running containers are shown, and a near miss asked about; a run
      # that can't be asked (--yes, or the script on stdin) is told and goes
      # on. Only a container name is guessed (the list shows sandboxes too):
      # a sandbox name has its own checks above, which ran on the name given.
      # And only a name the check above would pass: the guess replaces a
      # name that passed it, and the list is text Docker printed.
      if ! docker inspect --type container "$agent" > /dev/null 2>&1; then
        say "No container named $agent exists yet."
        others=$(candidates | cut -d'|' -f1)
        [ -z "$others" ] || say "Containers running now: $(printf '%s\n' "$others" | paste -sd, - | sed 's/,/, /g')"
        nearest=$(closest "$agent" "$(printf '%s\n' "$others" | grep -v '^openshell:' | grep -v '[^A-Za-z0-9_.-]' || true)")
        if [ -n "$nearest" ] && [ "$yes" = 0 ] && [ "$can_ask" = 1 ]; then
          # Read directly, not through ask(): with no answer (stdin at its
          # end) the name given stays, as it does with --yes, since the
          # agent was named and nothing else has to be asked. A last line
          # with no newline after it is still an answer.
          printf 'Did you mean %s? [Y/n] ' "$nearest" >&2
          if IFS= read -r answer <&3 || [ -n "$answer" ]; then
            case $answer in n* | N*) ;; *) agent=$nearest ;; esac
          else
            printf '\n' >&2
            say "No answer, so the name stays as given."
          fi
        elif [ -n "$nearest" ]; then
          say "Did you mean $nearest? If so, run this again with --agent $nearest."
        fi
        [ "$agent" = "$nearest" ] || say "DatRail will wait for $agent and attach when it starts."
      fi
      ;;
  esac
fi
[ "$openshell_collector" = 0 ] || case $agent in openshell:*) ;; *) die "--openshell-collector goes with --agent openshell:SANDBOX" 2 ;; esac

# The name RailDash and Rail Center file the agent under: the container's
# (or sandbox's) name when it is a valid agent key, else that name made into
# one (lower case, other characters as '-', at most 64; `default`, which
# RailMon keeps for itself, prefixed).
agent_key=""
if [ -n "$agent" ]; then
  base=${agent#openshell:}
  key=$(printf '%s' "$base" | tr '[:upper:]' '[:lower:]' | sed -e 's/[^a-z0-9._-]/-/g' -e 's/^[^a-z0-9]*//' | cut -c1-64)
  [ "$key" = default ] && key=openshell-default
  [ -n "$key" ] || key=my-agent
  [ "$key" = "$base" ] || agent_key=$key
fi

# ------------------------------------------------------------- the settings
# .env holds the choices, so a later `docker compose up -d` in this directory
# starts the same stack. Only the lines this script owns are replaced.
set_env() { # set_env KEY [VALUE]: no VALUE removes the line
  local tmp
  tmp=$(mktemp "$dir/.env.XXXXXX")
  if [ -f .env ]; then grep -v "^$1=" .env > "$tmp" || true; fi
  [ $# -lt 2 ] || printf '%s=%s\n' "$1" "$2" >> "$tmp"
  mv "$tmp" .env
}
override=docker-compose.override.yml
marker="# Written by install.sh"
if [ -f "$override" ] && ! head -n 1 "$override" | grep -qF "$marker"; then
  die "$dir/$override exists and isn't install.sh's; move it aside, or set AGENT_CONTAINER in .env and run docker compose yourself (INSTALL.md#watch-your-own-agent)."
fi

step "Writing the settings to $dir/.env"
if [ "$demo" = 1 ]; then
  set_env AGENT_CONTAINER
  set_env AGENT_KEY
  set_env COMPOSE_PROFILES
  rm -f "$override"
  say "Watching the demo agent."
else
  # Leave the demo agent out: in a profile nobody starts, so `docker compose
  # up -d` here leaves it out too, as `--scale demo-agent=0` does once. A
  # demo agent an earlier install started goes first.
  docker compose rm -sf demo-agent > /dev/null 2>&1 || true
  cat > "$override" <<EOF
$marker for an agent of your own: the demo agent
# starts only if you ask for it (--profile demo). Delete this file, or run
# install.sh --demo, to bring it back.
services:
  demo-agent:
    profiles: [demo]
EOF
  # An AGENT_KEY already there for the same agent stays, whoever set it:
  # changing it would file the agent anew, away from its baseline.
  previous=""
  [ ! -f .env ] || previous=$(sed -n 's/^AGENT_CONTAINER=//p' .env | tail -n 1)
  if [ "$previous" != "$agent" ] || ! grep -q '^AGENT_KEY=' .env 2> /dev/null; then
    if [ -n "$agent_key" ]; then set_env AGENT_KEY "$agent_key"; else set_env AGENT_KEY; fi
  else
    agent_key=$(sed -n 's/^AGENT_KEY=//p' .env | tail -n 1)
  fi
  set_env AGENT_CONTAINER "$agent"
  if [ "$openshell_collector" = 1 ]; then set_env COMPOSE_PROFILES openshell; else set_env COMPOSE_PROFILES; fi
  say "Watching $agent${agent_key:+, filed as $agent_key}."
fi
[ -z "$port" ] || set_env RAILDASH_PORT "$port"
port=$wanted_port

# ---------------------------------------------------------------- start it
step "Starting DatRail (the first run downloads the rest of its images)"
# An OpenShell collector an earlier install started goes when it is no
# longer wanted: left behind, it holds RailDash's volume, so a later
# `docker compose down -v` couldn't delete it.
if [ "$openshell_collector" = 0 ]; then
  COMPOSE_PROFILES=openshell docker compose rm -sf openshell-collector > /dev/null 2>&1 || true
fi
docker compose up -d --remove-orphans \
  || die "the stack didn't start; \`docker compose logs\` in $dir says why."
say "Waiting for RailDash..."
health=""
waited=0
while [ "$waited" -lt 180 ]; do
  id=$(docker compose ps -q raildash 2> /dev/null || true)
  health=$( [ -z "$id" ] || docker inspect --format '{{.State.Health.Status}}' "$id" 2> /dev/null || true)
  [ "$health" = healthy ] && break
  sleep 3
  waited=$((waited + 3))
done
[ "$health" = healthy ] || die "RailDash didn't become healthy in 3 minutes; \`docker compose logs raildash\` in $dir says why."
docker compose ps

# ------------------------------------------------- the old release's images
# An upgrade that replaced docker-compose.yml leaves behind the images only
# the old file (docker-compose.yml.old) named. Those under ghcr.io/datrail
# are DatRail's own and go, unless a container still uses one; any other
# image may be the user's too, so its removal is printed, not done. An old
# install's kernel check left alpine:latest (before the check ran in
# RailMon's image), named by neither file: printed too. A RAILMON_IMAGE or
# RAILDASH_IMAGE in .env names the same image in both files, so it stays.
# Keyed on the .old file rather than on this run's download, so a run after
# an upgrade that stopped before RailDash was healthy still cleans up; a
# later run finds DatRail's old images gone and prints the rest again.
# An image the new file names too, by another name (a tag the old file
# named that the new one pins by digest), is the one the stack runs: left
# alone. Removing a name:tag@digest reference removes only that reference,
# so an image first pulled by its tag keeps that tag; DatRail's other names
# for the same image are removed with it.
if [ -z "$compose_file" ] && [ -f "$target.old" ] && ! cmp -s "$target" "$target.old"; then
  new_images=$(docker compose config --images 2> /dev/null | sort -u) || new_images=
  old_images=$(docker compose -f "$target.old" config --images 2> /dev/null | sort -u) || old_images=
  if [ -z "$new_images" ] || [ -z "$old_images" ]; then
    say "Couldn't list the images the old docker-compose.yml named, so none are removed."
  else
    new_ids=$(while IFS= read -r image; do docker image inspect -f '{{.Id}}' "$image" 2> /dev/null || :; done <<< "$new_images")
    removed="" failed="" left=""
    while IFS= read -r image; do
      case $image in "" | -*) continue ;; esac
      id=$(docker image inspect -f '{{.Id}}' "$image" 2> /dev/null) || continue
      grep -qxF -e "$id" <<< "$new_ids" && continue
      if [ -n "$(docker ps -aq --filter "ancestor=$image")" ]; then
        [ "$image" = alpine:latest ] || say "Keeping $image: a container still uses it."
        continue
      fi
      case $image in
        ghcr.io/datrail/*)
          ok=y
          docker image rm "$image" > /dev/null 2>&1 || ok=
          for ref in $(docker image inspect -f '{{range .RepoTags}}{{.}} {{end}}' "$id" 2> /dev/null); do
            case $ref in ghcr.io/datrail/*) docker image rm "$ref" > /dev/null 2>&1 || ok= ;; esac
          done
          if [ -n "$ok" ]; then removed="$removed $image"; else failed="$failed $image"; fi ;;
        *) left="$left $image" ;;
      esac
    done < <(comm -23 <(echo "$old_images") <(echo "$new_images"); echo alpine:latest)
    [ -z "$removed" ] || say "Removed the previous release's images:$removed"
    [ -z "$failed" ] || say "Couldn't remove the previous release's images (Docker says why if you run it yourself): docker image rm$failed"
    [ -z "$left" ] || say "Left on disk, since they may be used outside DatRail; to free the space: docker image rm$left"
  fi
fi

# ----------------------------------------------------------- the agent itself
# Nothing to restart: RailMon attaches to the agent as it runs, and again
# whenever it restarts. What it can't see is the past.
if [ -n "$agent" ] && running "$agent"; then
  say ""
  say "No need to restart $agent: RailMon attaches to it while it runs."
  say "Its calls and the ports it listens on are seen from now. A file it opened only before now"
  say "(its configuration, read at start) appears once it opens that file again."
fi

# --------------------------------------------------------------- next steps
step "DatRail is running"
say "Open http://127.0.0.1:$port in a browser on this computer."
say ""
say "Next:"
say "  1. Let the agent do its normal work for a while. RailMon scans it every minute,"
say "     and its Agent Security Profile (ASP) appears in RailDash."
say "  2. In RailDash, lock that ASP as the agent's baseline. Anything it does later that"
say "     the baseline doesn't cover is shown as drift."
say "  3. Adopt the proposed Data Guardrail, which checks every upload, saved file, port and call."
say ""
say "The stack keeps running and restarts with Docker. In $dir:"
say "  docker compose logs -f     what it is doing"
say "  docker compose down        stop it (RailDash keeps its data)"
say "  docker compose down -v     stop it and delete the data"
# The removal line is for pasting, so the path is quoted for the shell. It
# ends in rm -rf only when the directory holds nothing but the stack's own
# files (the compose file, the backup an update keeps, .env and the
# override): --dir accepts any directory, and another's files are not the
# stack's to delete. Otherwise it removes just those of the stack's files
# the directory holds.
qdir=$(printf '%s' "$dir" | sed "s/'/'\\\\''/g")
removal="cd '$qdir' && COMPOSE_PROFILES=openshell docker compose down -v --remove-orphans --rmi all"
own_dir=1 own_files=
for f in "$dir"/* "$dir"/.[!.]* "$dir"/..?*; do
  [ -e "$f" ] || [ -L "$f" ] || continue
  case ${f##*/} in
  docker-compose.yml | docker-compose.yml.old | .env | docker-compose.override.yml) own_files="$own_files ${f##*/}" ;;
  *) own_dir=0 ;;
  esac
done
say "To remove it completely, images included (INSTALL.md, Uninstall):"
if [ "$own_dir" = 1 ]; then
  say "  $removal && cd ~ && rm -rf '$qdir'"
else
  say "  $removal && rm -f$own_files"
  say "  (the directory holds other files too, so it stays)"
fi
say "Run install.sh again to watch another agent."
