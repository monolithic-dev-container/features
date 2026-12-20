#!/usr/bin/env bash
# Installs the Docker CLI and an s6 service that relays the host's Docker socket,
# using the place the Monolithic Dev Container base image reads for s6 services
# (contract 1, see /etc/mdc/contract):
#   /etc/s6-overlay/s6-rc.d/docker-sock-proxy/   and   user/contents.d/docker-sock-proxy
#
# The host socket is mounted at the hostSocket option's path (for example
# /var/run/docker.sock:/var/run/docker-host.sock in Docker Compose). The relay
# serves it at /var/run/docker.sock as root:docker 0660, so the docker group of
# the image is enough and the host socket's group ID does not matter.
# Runs as root during the image build. Options arrive as environment variables.
set -euo pipefail

REQUIRED_CONTRACT=1
S6_DIR=/etc/s6-overlay/s6-rc.d
HOST_SOCKET="${HOSTSOCKET:-/var/run/docker-host.sock}"
# Fingerprint of Docker's apt signing key (https://docs.docker.com/engine/install/debian/).
DOCKER_KEY_FINGERPRINT=9DC858229FC7DD38854AE2D88D81803C0EBFCD88
KEYRING=/usr/share/keyrings/docker-archive-keyring.gpg
SOURCES=/etc/apt/sources.list.d/docker.list

fail() {
    echo "docker-socket feature: ERROR: $*" >&2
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
[ -d "${S6_DIR}/user/contents.d" ] || fail "${S6_DIR}/user/contents.d is missing although the base claims contract ${contract}"

# 2. Options. The path goes into a shell script, so only plain paths are accepted.
[[ "${HOST_SOCKET}" =~ ^/[A-Za-z0-9._/+-]*$ ]] || fail "hostSocket must be an absolute path of letters, digits and . _ / + - (got: ${HOST_SOCKET})"
[ "${HOST_SOCKET}" != /var/run/docker.sock ] || fail "hostSocket must not be /var/run/docker.sock, where the relay listens"

# 3. Docker CLI, compose and buildx plugins from Docker's apt repository, and socat.
missing=""
for pkg in docker-ce-cli docker-compose-plugin docker-buildx-plugin socat; do
    status="$(dpkg-query -W -f='${Status}' "${pkg}" 2>/dev/null || true)"
    [ "${status}" = "install ok installed" ] || missing="${missing} ${pkg}"
done
if [ -n "${missing}" ]; then
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ca-certificates curl gnupg
    tmp="$(mktemp -d)"
    trap 'rm -rf "${tmp}"' EXIT
    curl -fsSL --retry 3 -o "${tmp}/docker.asc" https://download.docker.com/linux/debian/gpg
    fingerprint="$(gpg --show-keys --with-colons "${tmp}/docker.asc" | awk -F: '$1 == "fpr" { print $10; exit }')"
    [ "${fingerprint}" = "${DOCKER_KEY_FINGERPRINT}" ] || fail "Docker's apt key has fingerprint ${fingerprint}, expected ${DOCKER_KEY_FINGERPRINT}"
    gpg --dearmor < "${tmp}/docker.asc" > "${KEYRING}"
    chmod 644 "${KEYRING}"
    # shellcheck source=/dev/null
    codename="$(. /etc/os-release && echo "${VERSION_CODENAME}")"
    # The same file and keyring names as the base image used, so that the two
    # never declare one repository with two different keys.
    echo "deb [arch=$(dpkg --print-architecture) signed-by=${KEYRING}] https://download.docker.com/linux/debian ${codename} stable" > "${SOURCES}"
    apt-get update
    # shellcheck disable=SC2086  # the package list is space separated on purpose
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends ${missing}
    rm -rf /var/lib/apt/lists/*
fi
echo "docker-socket feature: $(docker --version)"

# 4. The docker group, and the base image's user in it.
getent group docker >/dev/null || groupadd -r docker
if id mdc >/dev/null 2>&1; then
    usermod -aG docker mdc
fi

# 5. The relay, as an s6 longrun. Without a host socket it sleeps instead of
#    exiting, so that s6 does not restart it over and over.
mkdir -p "${S6_DIR}/docker-sock-proxy"
echo longrun > "${S6_DIR}/docker-sock-proxy/type"
cat > "${S6_DIR}/docker-sock-proxy/run" <<RUN_EOF
#!/usr/bin/env bash
# Written by the docker-socket Feature (ghcr.io/monolithic-dev-container/features/docker-socket).
set -euo pipefail

HOST_SOCK="${HOST_SOCKET}"
CONTAINER_SOCK="/var/run/docker.sock"

if [ ! -S "\${HOST_SOCK}" ]; then
  echo "docker-sock-proxy: no Docker socket at \${HOST_SOCK}; waiting without relaying" >&2
  exec sleep infinity
fi

rm -f "\${CONTAINER_SOCK}"
exec socat -t 86400 \\
  "UNIX-LISTEN:\${CONTAINER_SOCK},fork,mode=660,user=root,group=docker" \\
  "UNIX-CONNECT:\${HOST_SOCK}"
RUN_EOF
chmod 755 "${S6_DIR}/docker-sock-proxy/run"
touch "${S6_DIR}/user/contents.d/docker-sock-proxy"

echo "docker-socket feature: relays ${HOST_SOCKET} to /var/run/docker.sock (root:docker 0660)"
