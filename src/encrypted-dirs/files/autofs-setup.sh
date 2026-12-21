#!/command/with-contenv bash
# shellcheck shell=bash
# Writes the autofs direct map /etc/auto.crypt-direct: one entry for each
# <name>.encrypted directory of the repository, mounted at <name>.plain on access.
# Runs as root, as the s6 oneshot autofs-setup (autofs-daemon depends on it), and by
# hand to regenerate the map.
set -euo pipefail

# If the kernel does not support autofs, skip initialization gracefully.
if ! grep -q autofs /proc/filesystems; then
  echo "WARNING: Kernel does not support autofs. crypt-mount must be managed manually." >&2
  exit 0
fi

WORKSPACE_DIR="/home/${UNAME}/${MDC_REPO_ROOT}"
DIRECT_MAP_FILE="/etc/auto.crypt-direct"
# Paths to leave out of the map, relative to the repository root, one per line
# (the Feature's excludePaths option; can be changed without a rebuild).
EXCLUDE_FILE="${CRYPT_AUTOFS_EXCLUDE_FILE:-/etc/crypt-autofs-exclude}"

# Without the workspace there is nothing to map. Keep the map in place and say so,
# rather than replacing it with an empty one.
if [ ! -d "${WORKSPACE_DIR}" ]; then
  echo "ERROR: the workspace ${WORKSPACE_DIR} is not a directory; the map in ${DIRECT_MAP_FILE} is left as it is" >&2
  exit 1
fi

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

# Makes a path literal for find -path, which reads * ? [ ] and \ as a pattern.
literal_pattern() {
  printf '%s' "$1" | sed 's/[][*?\\]/\\&/g'
}

# Directories whose .encrypted copies are not mapped. Each one is pruned, so find
# does not walk into it.
prune_dirs=()

# Git worktrees inside the repository are separate working trees. Mapping their
# copies multiplies the triggers, and a trigger left behind after the worktree is
# removed mounts on the next walk (rm -rf of the worktree then cannot finish).
# git runs as the repository's user: as root it refuses a repository it does not own.
if command -v git >/dev/null 2>&1 && [ -e "${WORKSPACE_DIR}/.git" ]; then
  # git prints the real path; find walks the path as written, so map one onto the other.
  real_ws="$(realpath "${WORKSPACE_DIR}")"
  if worktrees="$(runuser -u "${UNAME}" -- env HOME="/home/${UNAME}" git -C "${WORKSPACE_DIR}" worktree list --porcelain 2>"${work}/git.err")"; then
    while IFS= read -r line; do
      case "${line}" in
        "worktree "*) wt="${line#worktree }" ;;
        *) continue ;;
      esac
      case "${wt}" in
        "${real_ws}"/*)
          prune_dirs+=("${WORKSPACE_DIR}/${wt#"${real_ws}"/}")
          echo "Leaving out the git worktree ${WORKSPACE_DIR}/${wt#"${real_ws}"/}"
          ;;
      esac
    done <<< "${worktrees}"
  else
    echo "WARNING: could not list the git worktrees of ${WORKSPACE_DIR}; worktrees inside it are mapped too: $(head -n 3 "${work}/git.err" | tr '\n' ' ')" >&2
  fi
fi

if [ -r "${EXCLUDE_FILE}" ]; then
  while IFS= read -r rel || [ -n "${rel}" ]; do
    # Read the path the way people write it: spaces around, ./ in front, // inside,
    # / at either end. find -path compares the whole path as find prints it, so any
    # of these would otherwise match nothing and leave the path in, without a word.
    rel="$(printf '%s' "${rel}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    case "${rel}" in
      ''|\#*) continue ;;
    esac
    rel="$(printf '%s' "${rel}" | sed -e 's#//*#/#g' -e 's#^/##' -e 's#/$##' -e 's#^\(\./\)*##' -e 's#/\./#/#g' -e 's#/\.$##')"
    case "${rel}" in
      ''|.)
        echo "WARNING: ignoring the excluded path . (it is the whole repository; to map nothing, remove the .encrypted directories)" >&2
        continue
        ;;
      ..|../*|*/..|*/../*)
        echo "WARNING: ignoring the excluded path ${rel} (it leaves the repository)" >&2
        continue
        ;;
    esac
    prune_dirs+=("${WORKSPACE_DIR}/${rel}")
    echo "Leaving out ${WORKSPACE_DIR}/${rel} (excludePaths)"
  done < "${EXCLUDE_FILE}"
fi

prune_expr=()
for d in ${prune_dirs[@]+"${prune_dirs[@]}"}; do
  prune_expr+=(-path "$(literal_pattern "${d}")" -prune -o)
done

echo "Generating autofs direct map at $DIRECT_MAP_FILE..."

# find reports an entry it cannot read (a .plain that is a dead FUSE mount, an autofs
# trigger whose source was removed) and then exits 1 after printing everything else.
# Such an entry is no reason to leave automount stopped, so its errors become
# warnings; only a failure to write the map stops the setup.
find_status=0
find "$WORKSPACE_DIR" ${prune_expr[@]+"${prune_expr[@]}"} -name "*.plain" -prune -o -name "*.encrypted" -type d -print0 \
  2>"${work}/find.err" > "${work}/found" || find_status=$?
if [ -s "${work}/find.err" ]; then
  while IFS= read -r err; do
    echo "WARNING: skipped while looking for .encrypted directories: ${err}" >&2
  done < "${work}/find.err"
fi
# find found nothing and failed: it could not walk the workspace itself (it is a dead
# mount, or it went away). Keep the map in place rather than empty it.
if [ "${find_status}" -ne 0 ] && [ ! -s "${work}/found" ]; then
  echo "ERROR: find exited ${find_status} and found nothing in ${WORKSPACE_DIR}; the map in ${DIRECT_MAP_FILE} is left as it is" >&2
  exit 1
fi

# autofs の sanitize_path() は map key の各 byte を signed char として 32 と比較するため、
# 0x80 以上の byte（日本語などのマルチバイト文字）を含む key を無言で捨てる。
# key 全体を double quote で囲むとこの検査を通過する。double quote を含むパスは
# map 上で表現できないため、fail-loud で skip する。
: > "${work}/map"
while IFS= read -r -d '' enc; do
    [ -z "$enc" ] && continue
    plain="${enc%.encrypted}.plain"
    if [[ "$plain" == *'"'* || "$plain" == *$'\n'* ]]; then
        echo "WARNING: skipping map entry (path contains a double quote or a line break): $plain" >&2
        continue
    fi
    enc_esc="${enc// /\\ }"
    echo "\"$plain\" -fstype=gocryptfs,allow_other :$enc_esc" >> "${work}/map"
done < <(sort -z "${work}/found")

# Replace the map in one step, so automount never reads half of it.
install -m 644 "${work}/map" "${DIRECT_MAP_FILE}.new"
mv -f "${DIRECT_MAP_FILE}.new" "${DIRECT_MAP_FILE}"

# A running automount reads the map again only on SIGHUP (automount(8)). At the start
# of the container it is not running yet and reads the map when it starts.
if pkill -HUP -x automount 2>/dev/null; then
  echo "Told the running automount to read the map again."
fi

echo "Autofs map generation complete ($(grep -c . "${DIRECT_MAP_FILE}" || true) entries)."
