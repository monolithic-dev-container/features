#!/usr/bin/env bash
# Adds an s6 oneshot that wires repositories shared from the host, using the place
# the Monolithic Dev Container base image reads for s6 services (contract 1, see
# /etc/mdc/contract):
#   /etc/s6-overlay/s6-rc.d/host-repos/   and   user/contents.d/host-repos
# It runs once at start, after the base image's docker-entrypoint oneshot. It also
# installs /usr/local/bin/mdc-refresh-repos, which rebuilds ~/repos (run at start, and
# by hand after cloning into a shared root).
# Runs as root during the image build. Options arrive as environment variables.
set -euo pipefail

REQUIRED_CONTRACT=1
FEATURE_DIR=/usr/local/share/mdc-features/host-repos
S6_DIR=/etc/s6-overlay/s6-rc.d
MOUNTS_FILE="${MOUNTSFILE:-.devcontainer/tmp/repos-mounts.json}"
REFRESH_SCRIPT="${REFRESHSCRIPT:-.devcontainer/build/refresh-repos-links.sh}"

fail() {
    echo "host-repos feature: ERROR: $*" >&2
    exit 1
}

contract=0
if [ -r /etc/mdc/contract ]; then
    contract="$(tr -cd '0-9' < /etc/mdc/contract)"
    contract="${contract:-0}"
fi
if [ "${contract}" -lt "${REQUIRED_CONTRACT}" ]; then
    fail "the base image keeps contract ${contract}, this Feature needs ${REQUIRED_CONTRACT} or later (/etc/mdc/contract). Use a newer ghcr.io/monolithic-dev-container/base."
fi
[ -d "${S6_DIR}/docker-entrypoint" ] || fail "the base image has no docker-entrypoint s6 service to run after"
[ -d "${S6_DIR}/user/contents.d" ] || fail "${S6_DIR}/user/contents.d is missing although the base claims contract ${contract}"

for v in "${MOUNTS_FILE}" "${REFRESH_SCRIPT}"; do
    [[ "${v}" =~ ^[A-Za-z0-9._/+-]+$ ]] || fail "paths may contain only letters, digits and . _ / + - (got: ${v})"
done
command -v jq >/dev/null || fail "jq is missing from the base image"

FILES="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/files"
mkdir -p "${FEATURE_DIR}"
install -m 755 "${FILES}/mdc-refresh-repos" /usr/local/bin/mdc-refresh-repos
# Where mdc-refresh-repos finds the mounts file when run by hand (relative to the repository).
printf '%s\n' "${MOUNTS_FILE}" > "${FEATURE_DIR}/mounts-file"

cat > "${FEATURE_DIR}/wire.sh" <<'WIRE_EOF'
#!/command/with-contenv bash
# Written by the host-repos Feature (ghcr.io/monolithic-dev-container/features/host-repos).
# Runs once as root when the container starts (s6 oneshot host-repos).
#
# The host bind-mounts shared repositories at their own absolute paths and writes
# the mounts file (JSON) before the container starts:
#   { "masked": [ { "path": "<dependency directory masked by a named volume>" } ],
#     "roots":  [ { "name": "<name>", "kind": "repo" | "workspace", "path": "<mounted root>",
#                   "home_link": "<alias to create, or null>", "link": true | false } ],
#     "link_root": "<optional; default ~/repos>" }
# (see /usr/local/bin/mdc-refresh-repos for what kind, name and link mean)
# This script
#   1. gives the masked directories (named volumes, created empty and owned by root)
#      to the user, but only when they really are mount points
#   2. creates each home_link as a link to its root, when nothing is there yet
#   3. rebuilds ~/repos as links to the repositories in the roots, with
#      mdc-refresh-repos, or with the repository's own refresh script when it has one
# Nothing here stops the container from starting.
set -uo pipefail

repo="/home/${UNAME}/${MDC_REPO_ROOT}"
resolve() { case "$1" in /*) echo "$1" ;; *) echo "${repo}/$1" ;; esac; }
mounts_json="$(resolve '__MDC_MOUNTS_FILE__')"
refresh="$(resolve '__MDC_REFRESH_SCRIPT__')"

echo "host-repos: wiring shared repository mounts"
if [ ! -f "${mounts_json}" ]; then
  echo "host-repos: ${mounts_json} not found; nothing to wire"
  exit 0
fi

# A named volume that failed to mount must not be chown'ed: the path would then be
# the host's own directory.
is_mountpoint() {
  awk -v target="$1" '$5 == target { found = 1 } END { exit found ? 0 : 1 }' /proc/self/mountinfo
}

while IFS= read -r masked; do
  [ -n "${masked}" ] || continue
  if [ ! -d "${masked}" ]; then
    echo "host-repos: masked path not found: ${masked}"
    continue
  fi
  if ! is_mountpoint "${masked}"; then
    echo "host-repos: ${masked} is not a mount point; leaving its owner as it is"
    continue
  fi
  if [ "$(stat -c '%U' "${masked}" 2>/dev/null)" = root ]; then
    chown -R "${UNAME}:${GNAME}" "${masked}"
    echo "host-repos: chown ${masked}"
  fi
done < <(jq -r '.masked[]?.path' "${mounts_json}")

while IFS=$'\t' read -r alias_path root_path; do
  [ -n "${alias_path}" ] && [ "${alias_path}" != null ] || continue
  [ -d "${root_path}" ] || continue
  if [ -L "${alias_path}" ]; then
    [ "$(readlink "${alias_path}")" = "${root_path}" ] && continue
  elif [ -d "${alias_path}" ]; then
    # An empty directory becomes the link. One with content is the user's data.
    if [ -n "$(ls -A "${alias_path}" 2>/dev/null)" ]; then
      echo "host-repos: skip ${alias_path}: it already holds files"
      continue
    fi
    rmdir "${alias_path}" 2>/dev/null || true
  elif [ -e "${alias_path}" ]; then
    echo "host-repos: skip ${alias_path}: a file is already there"
    continue
  fi
  mkdir -p "$(dirname "${alias_path}")"
  ln -sfn "${root_path}" "${alias_path}"
  chown -h "${UNAME}:${GNAME}" "${alias_path}"
  echo "host-repos: ${alias_path} -> ${root_path}"
done < <(jq -r '.roots[]? | select(.home_link != null and .home_link != "") | [.home_link, .path] | @tsv' "${mounts_json}")

if [ -f "${refresh}" ]; then
  refresh_cmd=(bash "${refresh}")
else
  refresh_cmd=(/usr/local/bin/mdc-refresh-repos)
fi
if UNAME="${UNAME}" GNAME="${GNAME}" MDC_REPOS_MOUNTS_JSON="${mounts_json}" "${refresh_cmd[@]}"; then
  echo "host-repos: shared repository mounts wired"
else
  echo "host-repos: rebuilding ~/repos failed; the shared roots are still reachable at their own paths"
fi
exit 0
WIRE_EOF
sed -i \
    -e "s|__MDC_MOUNTS_FILE__|${MOUNTS_FILE}|" \
    -e "s|__MDC_REFRESH_SCRIPT__|${REFRESH_SCRIPT}|" \
    "${FEATURE_DIR}/wire.sh"
chmod 755 "${FEATURE_DIR}/wire.sh"

mkdir -p "${S6_DIR}/host-repos/dependencies.d"
echo oneshot > "${S6_DIR}/host-repos/type"
echo "${FEATURE_DIR}/wire.sh" > "${S6_DIR}/host-repos/up"
touch "${S6_DIR}/host-repos/dependencies.d/docker-entrypoint"
touch "${S6_DIR}/user/contents.d/host-repos"

echo "host-repos feature: mounts file ${MOUNTS_FILE}, refresh script ${REFRESH_SCRIPT}"
