#!/bin/bash
# Default options. Runs inside a container built from the base image with this
# Feature installed (devcontainer features test).
set -e

# shellcheck source=/dev/null
source dev-container-features-test-lib

as_root() { if [ "$(id -u)" = 0 ]; then "$@"; else sudo "$@"; fi; }

wire=/usr/local/share/mdc-features/host-repos/wire.sh
s6=/etc/s6-overlay/s6-rc.d/host-repos

check "oneshot" grep -qx oneshot "$s6/type"
check "runs the wiring script" grep -qx "$wire" "$s6/up"
check "after the base image's docker-entrypoint" test -f "$s6/dependencies.d/docker-entrypoint"
check "in the user bundle" test -f /etc/s6-overlay/s6-rc.d/user/contents.d/host-repos
check "default mounts file" grep -q "resolve '.devcontainer/tmp/repos-mounts.json'" "$wire"
check "default refresh script" grep -q "resolve '.devcontainer/build/refresh-repos-links.sh'" "$wire"

repo=/home/mdc/host-repos-test
as_root rm -rf "$repo" /srv/shared /home/mdc/proj-a /home/mdc/proj-b /tmp/host-repos-refresh
run_wire() { as_root env UNAME=mdc GNAME=mdc MDC_REPO_ROOT=host-repos-test bash "$wire"; }

out="$(run_wire)"
export out
check "without the mounts file it does nothing and says so" grep -q 'not found; nothing to wire' <<< "$out"

as_root mkdir -p "$repo/.devcontainer/tmp" "$repo/.devcontainer/build" /srv/shared/proj-a/node_modules /srv/shared/proj-b /home/mdc/proj-b
as_root touch /home/mdc/proj-b/keep
as_root tee "$repo/.devcontainer/tmp/repos-mounts.json" > /dev/null <<'JSON'
{
  "masked": [ { "path": "/srv/shared/proj-a/node_modules" } ],
  "roots": [
    { "path": "/srv/shared/proj-a", "home_link": "/home/mdc/proj-a" },
    { "path": "/srv/shared/proj-b", "home_link": "/home/mdc/proj-b" },
    { "path": "/srv/shared/proj-c", "home_link": "/home/mdc/proj-c" }
  ]
}
JSON
as_root tee "$repo/.devcontainer/build/refresh-repos-links.sh" > /dev/null <<'SH'
echo "user=${UNAME} json=${MDC_REPOS_MOUNTS_JSON}" > /tmp/host-repos-refresh
SH

out="$(run_wire)"
export out
check "alias link to the root" bash -c '[ "$(readlink /home/mdc/proj-a)" = /srv/shared/proj-a ]'
check "alias owned by the user" bash -c '[ "$(stat -c %U /home/mdc/proj-a)" = mdc ]'
check "a directory with files is not replaced" bash -c '[ -d /home/mdc/proj-b ] && [ ! -L /home/mdc/proj-b ] && [ -f /home/mdc/proj-b/keep ]'
check "a root that is not there gets no alias" bash -c '[ ! -e /home/mdc/proj-c ]'
check "a masked path that is not a mount point keeps its owner" bash -c '[ "$(stat -c %U /srv/shared/proj-a/node_modules)" = root ] && grep -q "is not a mount point" <<< "$out"'
check "the refresh script ran with the user and the mounts file" grep -qx "user=mdc json=$repo/.devcontainer/tmp/repos-mounts.json" /tmp/host-repos-refresh
check "running again changes nothing" bash -c "$(declare -f as_root run_wire); wire='$wire'; run_wire >/dev/null && [ \"\$(readlink /home/mdc/proj-a)\" = /srv/shared/proj-a ]"

as_root rm -rf "$repo" /srv/shared /home/mdc/proj-a /home/mdc/proj-b /tmp/host-repos-refresh
reportResults
