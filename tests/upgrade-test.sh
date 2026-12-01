#!/usr/bin/env bash
# install.sh's upgrade on a real Docker (DR-302): an install from an older
# docker-compose.yml that pins the images by tag, then install.sh again from
# this commit, whose file pins them by tag and digest. CI runs it once on
# overlay2 and once on the containerd image store, Docker Desktop's
# default; tests/install-sh-test.sh covers the same cleanup
# with a stand-in docker.
#
# Each component goes one of the cleanup's two ways, read from the two files'
# pins: a new release's old image is removed, under every name, and said so;
# an unchanged tag names the image the new file runs by digest, which is left
# alone and not mentioned. The default older file, e7b64d6, pins RailMon
# 0.1.0-m18 and RailDash 0.2.0-rc.19; against m21 and rc.20 both are new
# releases, and the job stays meaningful as pins move.
#
# UPGRADE_FROM is the older commit, whose file pins by tag alone. UPGRADE_TO
# is the commit to upgrade to (default: this checkout's HEAD). Both have to
# be on GitHub, since install.sh downloads the file each names.
# EVIDENCE_DIR receives both runs' output and the images before and after.
set -euo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
from=${UPGRADE_FROM:-e7b64d6}
to=${UPGRADE_TO:-$(git -C "$here" rev-parse HEAD)}
evidence=${EVIDENCE_DIR:-$(mktemp -d)}
dir=$(mktemp -d)
mkdir -p "$evidence"

fail() { echo "::error::$1" >&2; exit 1; }
# For the evidence only. An image pulled by digest alone has no tag, and
# `docker image ls` may leave it out, so an empty list isn't a failure.
images() { docker image ls --digests --format '{{.Repository}}:{{.Tag}} {{.Digest}} {{.ID}}' | { grep '^ghcr\.io/datrail/' || :; } | sort; }
pins() { # pins REF: the DatRail images that ref's docker-compose.yml names
  curl -fsSL "https://raw.githubusercontent.com/datrail/datrail-project/$1/docker-compose.yml" -o "$evidence/compose-$1.yml"
  docker compose -f "$evidence/compose-$1.yml" config --images | grep '^ghcr\.io/datrail/' | sort -u
}
cleanup() {
  (cd "$dir" && docker compose down -v --remove-orphans > "$evidence/down.log" 2>&1) || :
  images > "$evidence/images-end.txt" 2>&1 || :
}
trap cleanup EXIT

docker info -f '{{.Driver}} {{.DriverStatus}}' > "$evidence/store.txt"
old=$(pins "$from")
new=$(pins "$to")
printf '%s\n' "$old" > "$evidence/pins-from.txt"
printf '%s\n' "$new" > "$evidence/pins-to.txt"
declare -A old_pin new_pin old_id
for component in railmon raildash; do
  old_pin[$component]=$(grep "/$component:" <<< "$old") || fail "$from's file doesn't pin $component"
  new_pin[$component]=$(grep "/$component:" <<< "$new") || fail "$to's file doesn't pin $component"
  [[ ${old_pin[$component]} != *@sha256:* ]] || fail "$from's file should pin $component by tag alone: ${old_pin[$component]}"
  [[ ${new_pin[$component]} == *@sha256:* ]] || fail "$to's file should pin $component by digest: ${new_pin[$component]}"
done

bash "$here/install.sh" --dir "$dir" --ref "$from" --demo --yes 2>&1 | tee "$evidence/install-from.log"
images > "$evidence/images-from.txt"
for component in railmon raildash; do
  old_id[$component]=$(docker image inspect -f '{{.Id}}' "${old_pin[$component]}") \
    || fail "the first install didn't pull ${old_pin[$component]}"
done

bash "$here/install.sh" --dir "$dir" --ref "$to" --demo --yes 2>&1 | tee "$evidence/install-to.log"
images > "$evidence/images-to.txt"

# What the cleanup said, one line each: removed, failed, kept or left.
said=$(grep "^Removed the previous release's images:\|^Couldn't remove\|^Keeping \|^Left on disk" "$evidence/install-to.log" || :)
printf '%s\n' "$said" > "$evidence/cleanup-said.txt"
removed=$(grep "^Removed the previous release's images:" <<< "$said" | tr ' ' '\n' || :)
! grep -q "^Couldn't remove\|^Keeping ghcr" <<< "$said" || fail "the cleanup failed on or kept a DatRail image: $said"
ways=()
for component in railmon raildash; do
  was=${old_pin[$component]} now=${new_pin[$component]}
  docker image inspect "$now" > /dev/null || fail "$now isn't on disk"
  if [[ ${now%@*} == "$was" ]]; then
    # The same tag: the image the stack runs, kept and not reported.
    docker image inspect "$was" > /dev/null || fail "$was was removed, but it is the image the stack runs"
    ! grep -q "/$component:" <<< "$said" || fail "the cleanup named $component's image, which the stack runs: $said"
    ways+=("$component kept")
  else
    # A new release: the old image gone, under every name, and said so.
    grep -qxF "$was" <<< "$removed" || fail "install.sh didn't say it removed $was: $said"
    ! docker image inspect "$was" > /dev/null 2>&1 || fail "$was is still on disk"
    ! docker image inspect "${old_id[$component]}" > /dev/null 2>&1 \
      || fail "$was's image (${old_id[$component]}) is still on disk under another name"
    ways+=("$component removed")
  fi
done
# The stack runs the new pins.
for service in railmon-scan raildash; do
  component=${service%-scan}
  id=$(cd "$dir" && docker compose ps -q "$service")
  [[ -n $id ]] || fail "$service isn't running after the upgrade"
  ran=$(docker inspect -f '{{.Image}}' "$id")
  want=$(docker image inspect -f '{{.Id}}' "${new_pin[$component]}")
  [[ $ran == "$want" ]] || fail "$service runs $ran, not the new pin's $want"
done
echo "ok: upgrade $from -> $to (${ways[*]}) on the store: $(tr -d '\n' < "$evidence/store.txt")"
