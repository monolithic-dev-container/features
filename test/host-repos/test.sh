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

# --- The built-in mdc-refresh-repos (the repository has no refresh script) ---
as_root rm -rf "$repo" /srv/shared /home/mdc/proj-a /home/mdc/proj-b /tmp/host-repos-refresh /home/mdc/repos
check "mdc-refresh-repos on PATH" test -x /usr/local/bin/mdc-refresh-repos
as_root mkdir -p "$repo/.devcontainer/tmp" /srv/ws/alpha /srv/ws/beta /srv/one /srv/hidden/gamma /home/mdc/repos/inside-only
as_root ln -s /srv/ws/old /home/mdc/repos/old
as_root ln -s /elsewhere/gone /home/mdc/repos/foreign
as_root tee "$repo/.devcontainer/tmp/repos-mounts.json" > /dev/null <<'JSON'
{
  "masked": [],
  "roots": [
    { "name": "ws", "kind": "workspace", "path": "/srv/ws", "home_link": null },
    { "name": "one", "kind": "repo", "path": "/srv/one", "home_link": null },
    { "name": "hidden", "kind": "workspace", "path": "/srv/hidden", "home_link": null, "link": false }
  ]
}
JSON
out="$(run_wire)"
export out
check "workspace root: one link per directory" bash -c '[ "$(readlink /home/mdc/repos/alpha)" = /srv/ws/alpha ] && [ "$(readlink /home/mdc/repos/beta)" = /srv/ws/beta ]'
check "repo root: one link by its name" bash -c '[ "$(readlink /home/mdc/repos/one)" = /srv/one ]'
check "link false: no link" bash -c '[ ! -e /home/mdc/repos/gamma ] && [ ! -L /home/mdc/repos/hidden ]'
check "links and ~/repos owned by the user" bash -c '[ "$(stat -c %U /home/mdc/repos/alpha)" = mdc ] && [ "$(stat -c %U /home/mdc/repos)" = mdc ]'
check "a gone target inside a root is removed" bash -c '[ ! -L /home/mdc/repos/old ]'
check "a gone target outside the roots is kept" bash -c '[ -L /home/mdc/repos/foreign ]'
check "a real directory in ~/repos is kept and reported" bash -c '[ -d /home/mdc/repos/inside-only ] && grep -q "inside-only is not shared with the host" <<< "$out"'
as_root mkdir -p /srv/ws/delta
as_mdc() { as_root runuser -l mdc -c "$1"; }
as_mdc "MDC_REPOS_MOUNTS_JSON=$repo/.devcontainer/tmp/repos-mounts.json mdc-refresh-repos" >/dev/null
check "by hand as the user: a new clone appears" bash -c '[ "$(readlink /home/mdc/repos/delta)" = /srv/ws/delta ] && [ "$(stat -c %U /home/mdc/repos/delta)" = mdc ]'
out="$(as_mdc "MDC_REPO_ROOT=host-repos-test mdc-refresh-repos")"
export out
check "by hand without arguments: finds the mounts file from MDC_REPO_ROOT" grep -q "repositories linked" <<< "$out"
as_root rm -rf /srv/ws/beta
check "running again removes the link to a deleted clone" bash -c "$(declare -f as_root run_wire); wire='$wire'; run_wire >/dev/null && [ ! -L /home/mdc/repos/beta ] && [ -L /home/mdc/repos/alpha ]"

as_root rm -rf "$repo" /srv/shared /srv/ws /srv/one /srv/hidden /home/mdc/proj-a /home/mdc/proj-b /tmp/host-repos-refresh /home/mdc/repos
reportResults
