#!/usr/bin/env bash
# Installs the tools for encrypted directories and wires them into the places that
# the Monolithic Dev Container base image reads (contract 1, see /etc/mdc/contract):
#   /etc/s6-overlay/s6-rc.d/autofs-setup/, autofs-daemon/ and user/contents.d/autofs-daemon
#       autofs-setup (oneshot) writes the direct map /etc/auto.crypt-direct from every
#       <name>.encrypted directory of the repository; autofs-daemon runs automount
#   /etc/supervisor/features.d/crypt-mount-reaper.conf
#       unmounts .plain mounts that nothing uses
#   /sbin/mount.gocryptfs   the mount helper autofs calls: unwraps the master key
#                           with the user's SSH key (age) and starts gocryptfs
#   /usr/local/bin/crypt-*  the same steps by hand, and setup, rekey, status
# The container needs /dev/fuse and SYS_ADMIN. Without autofs in the kernel the
# services do nothing and crypt-mount still works.
# Runs as root during the image build. Options arrive as environment variables.
set -euo pipefail

REQUIRED_CONTRACT=1
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FILES="${HERE}/files"
FEATURE_DIR=/usr/local/share/mdc-features/encrypted-dirs
S6_DIR=/etc/s6-overlay/s6-rc.d

AUTOFS_TIMEOUT="${AUTOFSTIMEOUT:-300}"
MOUNT_CEILING="${MOUNTCEILING:-100}"
REAPER_INTERVAL="${REAPERINTERVALSECONDS:-300}"
EVICT_MIN_AGE="${EVICTMINAGESECONDS:-60}"
EXCLUDE_PATHS="${EXCLUDEPATHS:-}"

# Versions and the SHA-256 of their release archives, taken from the GitHub
# releases on 2026-12-20.
AGE_VERSION=1.2.0
GOCRYPTFS_VERSION=2.6.1
sha256_of() {
    case "$1" in
        age-amd64) echo 2ae71cb3ea761118937a944083f057cfd42f0ef11d197ce72fc2b8780d50c4ef ;;
        age-arm64) echo d25a81f3ac011884009d18362eeb8154ce1bca4d151834c35c718654bd6c6353 ;;
        gocryptfs-amd64) echo 49b8c0eb0f6373b6ac99c394a52909d8478e74c08d0961527c1162967cc28c44 ;;
        gocryptfs-arm64) echo 64576d550ab8af3f1dc729e93779540c5ecc00967d0185aae51a29a3755d86d0 ;;
    esac
}

fail() {
    echo "encrypted-dirs feature: ERROR: $*" >&2
    exit 1
}

# 1. The base image must keep the contract this Feature relies on.
contract=0
if [ -r /etc/mdc/contract ]; then
    contract="$(tr -cd '0-9' < /etc/mdc/contract)"
    contract="${contract:-0}"
fi
if [ "${contract}" -lt "${REQUIRED_CONTRACT}" ]; then
    fail "the base image keeps contract ${contract}, this Feature needs ${REQUIRED_CONTRACT} or later (/etc/mdc/contract). Use a newer ghcr.io/monolithic-dev-container/base."
fi
for d in /etc/supervisor/features.d "${S6_DIR}/user/contents.d"; do
    [ -d "${d}" ] || fail "${d} is missing although the base claims contract ${contract}"
done

# 2. Options: plain numbers only.
[[ "${AUTOFS_TIMEOUT}" =~ ^[0-9]+$ ]] && [ "${AUTOFS_TIMEOUT}" -ge 1 ] || fail "autofsTimeout must be a positive number of seconds (got: ${AUTOFS_TIMEOUT})"
[[ "${MOUNT_CEILING}" =~ ^[0-9]+$ ]] && [ "${MOUNT_CEILING}" -ge 1 ] || fail "mountCeiling must be a positive number (got: ${MOUNT_CEILING})"
[[ "${REAPER_INTERVAL}" =~ ^[0-9]+$ ]] && [ "${REAPER_INTERVAL}" -ge 30 ] || fail "reaperIntervalSeconds must be a number of 30 or more (got: ${REAPER_INTERVAL})"
[[ "${EVICT_MIN_AGE}" =~ ^[0-9]+$ ]] || fail "evictMinAgeSeconds must be 0 or a positive number of seconds (got: ${EVICT_MIN_AGE})"
case "${EXCLUDE_PATHS}" in
    *$'\n'*|*'"'*) fail "excludePaths may not contain a line break or a double quote" ;;
esac

arch="$(dpkg --print-architecture)"
case "${arch}" in
    amd64|arm64) ;;
    *) fail "unsupported architecture: ${arch}" ;;
esac

# 3. Packages: FUSE and autofs.
missing=""
for pkg in fuse3 autofs; do
    status="$(dpkg-query -W -f='${Status}' "${pkg}" 2>/dev/null || true)"
    [ "${status}" = "install ok installed" ] || missing="${missing} ${pkg}"
done
if [ -n "${missing}" ]; then
    apt-get update
    # shellcheck disable=SC2086  # the package list is space separated on purpose
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ${missing}
    rm -rf /var/lib/apt/lists/*
fi

# 4. age and gocryptfs from their GitHub releases, checked against the pinned SHA-256.
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT
fetch() {
    local name="$1" url="$2" out="${tmp}/$1.tar.gz"
    curl -fsSL --retry 3 -o "${out}" "${url}"
    echo "$(sha256_of "${name}-${arch}")  ${out}" | sha256sum -c - >/dev/null || fail "SHA-256 of ${url} does not match the pinned value"
    echo "${out}"
}
age_tgz="$(fetch age "https://github.com/FiloSottile/age/releases/download/v${AGE_VERSION}/age-v${AGE_VERSION}-linux-${arch}.tar.gz")"
tar -xzf "${age_tgz}" -C "${tmp}"
install -m 755 "${tmp}/age/age" "${tmp}/age/age-keygen" /usr/local/bin/
gocryptfs_tgz="$(fetch gocryptfs "https://github.com/rfjakob/gocryptfs/releases/download/v${GOCRYPTFS_VERSION}/gocryptfs_v${GOCRYPTFS_VERSION}_linux-static_${arch}.tar.gz")"
mkdir -p "${tmp}/gocryptfs"
tar -xzf "${gocryptfs_tgz}" -C "${tmp}/gocryptfs"
install -m 755 "${tmp}/gocryptfs/gocryptfs" /usr/local/bin/gocryptfs
# The mount helper and autofs call it by this path.
ln -sfn /usr/local/bin/gocryptfs /usr/bin/gocryptfs
echo "encrypted-dirs feature: $(age --version | head -n 1), $(gocryptfs -version | head -n 1)"

# 5. Commands, the mount helper and the reaper.
install -m 755 "${FILES}"/bin/crypt-* /usr/local/bin/
install -m 755 "${FILES}/mount.gocryptfs" /sbin/mount.gocryptfs
mkdir -p "${FEATURE_DIR}"
install -m 755 "${FILES}/crypt-mount-reaper.sh" "${FEATURE_DIR}/crypt-mount-reaper.sh"
echo "${MOUNT_CEILING}" > /etc/crypt-mount-ceiling
echo "${EVICT_MIN_AGE}" > /etc/crypt-mount-evict-min-age
# excludePaths: comma separated in the option, one path per line in the file.
: > /etc/crypt-autofs-exclude
if [ -n "${EXCLUDE_PATHS}" ]; then
    IFS=',' read -r -a exclude_list <<< "${EXCLUDE_PATHS}"
    for p in "${exclude_list[@]}"; do
        p="$(printf '%s' "${p}" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
        if [ -n "${p}" ]; then printf '%s\n' "${p}" >> /etc/crypt-autofs-exclude; fi
    done
fi

# 6. autofs: the direct map in auto.master (one line, replaced if present).
touch /etc/auto.master
sed -i '\|/etc/auto.crypt-direct|d' /etc/auto.master
echo "/- /etc/auto.crypt-direct --timeout=${AUTOFS_TIMEOUT}" >> /etc/auto.master

# 7. s6: map generation (oneshot) and the automount daemon (longrun).
mkdir -p /etc/s6-overlay/scripts
install -m 755 "${FILES}/autofs-setup.sh" /etc/s6-overlay/scripts/autofs-setup.sh
rm -rf "${S6_DIR}/autofs-setup" "${S6_DIR}/autofs-daemon"
cp -R "${FILES}/s6/autofs-setup" "${FILES}/s6/autofs-daemon" "${S6_DIR}/"
chmod 755 "${S6_DIR}/autofs-daemon/run"
touch "${S6_DIR}/user/contents.d/autofs-daemon"

# 8. supervisord: the reaper, as root (it signals automount and stops stuck daemons).
cat > /etc/supervisor/features.d/crypt-mount-reaper.conf <<CONF_EOF
# Written by the encrypted-dirs Feature (ghcr.io/monolithic-dev-container/features/encrypted-dirs).
# To change a value for yourself, put [program:crypt-mount-reaper] with only that key in
# workloads/supervisord/conf.d/ of your repository; it is read after this file.
[program:crypt-mount-reaper]
command=${FEATURE_DIR}/crypt-mount-reaper.sh
user=root
autostart=true
autorestart=true
startretries=20
priority=12
environment=CRYPT_REAP_INTERVAL_SECONDS="${REAPER_INTERVAL}"
stdout_logfile=/var/log/supervisor/crypt-mount-reaper.log
stdout_logfile_maxbytes=10MB
stdout_logfile_backups=3
stderr_logfile=/var/log/supervisor/crypt-mount-reaper-error.log
stderr_logfile_maxbytes=10MB
stderr_logfile_backups=3
CONF_EOF

echo "encrypted-dirs feature: autofs timeout ${AUTOFS_TIMEOUT}s, mount ceiling ${MOUNT_CEILING}, evict mounts ${EVICT_MIN_AGE}s or older, reaper every ${REAPER_INTERVAL}s, excluded paths: ${EXCLUDE_PATHS:-none}"
