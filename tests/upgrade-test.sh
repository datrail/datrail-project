#!/usr/bin/env bash
# install.sh's upgrade on a real Docker (DR-302): an install from an older
# docker-compose.yml that pins the images by tag, then install.sh again from
# this commit, whose file pins them by tag and digest. Run once on the
# runner's own image store and once on the containerd image store, which is
# Docker Desktop's default; tests/install-sh-test.sh covers the same cleanup
# with a stand-in docker.
#
# The older file (UPGRADE_FROM, default e7b64d6) pins RailMon 0.1.0-m18 and
# RailDash 0.2.0-rc.19, so one upgrade checks both ways the cleanup goes:
# RailMon's old image is another image and is removed, and RailDash's old
# name is the image the new file runs by digest and is left alone.
#
# UPGRADE_TO is the commit to upgrade to (default: this checkout's HEAD); it
# has to be on GitHub, since install.sh downloads the file it names.
# EVIDENCE_DIR receives both runs' output and the images before and after.
set -euo pipefail

here=$(cd "$(dirname "$0")/.." && pwd)
from=${UPGRADE_FROM:-e7b64d6}
to=${UPGRADE_TO:-$(git -C "$here" rev-parse HEAD)}
evidence=${EVIDENCE_DIR:-$(mktemp -d)}
dir=$(mktemp -d)
mkdir -p "$evidence"

fail() { echo "::error::$1" >&2; exit 1; }
images() { docker image ls --digests --format '{{.Repository}}:{{.Tag}} {{.Digest}} {{.ID}}' | grep '^ghcr\.io/datrail/' | sort; }
pins() { # pins REF: the DatRail images that ref's docker-compose.yml names
  curl -fsSL "https://raw.githubusercontent.com/datrail/datrail-project/$1/docker-compose.yml" -o "$evidence/compose-$1.yml"
  docker compose -f "$evidence/compose-$1.yml" config --images | grep '^ghcr\.io/datrail/' | sort -u
}
cleanup() {
  (cd "$dir" && docker compose down -v --remove-orphans > "$evidence/down.log" 2>&1) || :
  images > "$evidence/images-end.txt" 2>&1 || :
}
trap cleanup EXIT

docker info -f '{{.DriverStatus}}' > "$evidence/store.txt"
old=$(pins "$from") new=$(pins "$to")
printf '%s\n' "$old" > "$evidence/pins-from.txt"
printf '%s\n' "$new" > "$evidence/pins-to.txt"
old_railmon=$(grep '/railmon:' <<< "$old") old_raildash=$(grep '/raildash:' <<< "$old")
new_railmon=$(grep '/railmon:' <<< "$new") new_raildash=$(grep '/raildash:' <<< "$new")
[[ $old_railmon != *@sha256:* && $old_raildash != *@sha256:* ]] || fail "$from's file should pin by tag alone: $old"
[[ $new_railmon == *@sha256:* && $new_raildash == *@sha256:* ]] || fail "$to's file should pin by digest: $new"
[[ ${new_raildash%@*} == "$old_raildash" ]] || fail "RailDash should keep its tag across the upgrade: $old_raildash -> $new_raildash"
[[ ${new_railmon%@*} != "$old_railmon" ]] || fail "RailMon should change release across the upgrade: $old_railmon -> $new_railmon"

bash "$here/install.sh" --dir "$dir" --ref "$from" --demo --yes 2>&1 | tee "$evidence/install-from.log"
images > "$evidence/images-from.txt"
docker image inspect "$old_railmon" > /dev/null || fail "the first install didn't pull $old_railmon"
old_railmon_id=$(docker image inspect -f '{{.Id}}' "$old_railmon")

bash "$here/install.sh" --dir "$dir" --ref "$to" --demo --yes 2>&1 | tee "$evidence/install-to.log"
images > "$evidence/images-to.txt"

# What the cleanup said, one line each: removed, failed, kept or left.
said=$(grep "^Removed the previous release's images:\|^Couldn't remove\|^Keeping \|^Left on disk" "$evidence/install-to.log" || :)
printf '%s\n' "$said" > "$evidence/cleanup-said.txt"
# RailMon's old release: gone, under every name, and said so.
grep "^Removed the previous release's images:" <<< "$said" | tr ' ' '\n' | grep -qxF "$old_railmon" \
  || fail "install.sh didn't say it removed $old_railmon: $said"
! docker image inspect "$old_railmon" > /dev/null 2>&1 || fail "$old_railmon is still on disk"
! docker image inspect "$old_railmon_id" > /dev/null 2>&1 || fail "$old_railmon's image ($old_railmon_id) is still on disk under another name"
# RailDash's old name is the image the stack runs: kept, and not reported.
docker image inspect "$new_raildash" > /dev/null || fail "$new_raildash isn't on disk"
docker image inspect "$old_raildash" > /dev/null || fail "$old_raildash was removed, but it is the image the stack runs"
! grep -q "raildash" <<< "$said" || fail "the cleanup named RailDash's image, which the stack runs: $said"
! grep -q "^Couldn't remove\|^Keeping ghcr" <<< "$said" || fail "the cleanup failed on or kept a DatRail image: $said"
# The stack runs the new pins.
for service in railmon-scan raildash; do
  id=$(cd "$dir" && docker compose ps -q "$service")
  [[ -n $id ]] || fail "$service isn't running after the upgrade"
  ran=$(docker inspect -f '{{.Image}}' "$id")
  want=$(docker image inspect -f '{{.Id}}' "$([[ $service == raildash ]] && echo "$new_raildash" || echo "$new_railmon")")
  [[ $ran == "$want" ]] || fail "$service runs $ran, not the new pin's $want"
done
echo "ok: upgrade $from -> $to on the store: $(tr -d '\n' < "$evidence/store.txt")"
