#!/usr/bin/env bash
# Installs code-server and drops its supervisord snippets into the places that the
# Monolithic Dev Container base image reads (contract 1, see /etc/mdc/contract):
#   /etc/supervisor/features.d/code-server.conf   normal start
#   /etc/supervisor/safe.d/code-server.conf       safe mode, so a broken snippet
#                                                 can still be fixed from the browser
# Runs as root during the image build. Options arrive as environment variables.
set -euo pipefail

REQUIRED_CONTRACT=1
FEATURE_DIR=/usr/local/share/mdc-features/code-server
LAUNCHER="${FEATURE_DIR}/start.sh"

VERSION="${VERSION:-4.151.0}"
PORT="${PORT:-4035}"
SECRETS_FILE="${SECRETSFILE:-}"

# SHA-256 of the .deb files of the default version, taken from the GitHub release.
PINNED_VERSION=4.151.0
pinned_sha256() {
    case "$1" in
        amd64) echo e1b6f213383e0c5021ee5652a68769b99879fbdcc01cc0eac01a16967143be01 ;;
        arm64) echo a7bfacea27dd6540399102df2f4e82197090e933081212d1187b170a809466f2 ;;
    esac
}

fail() {
    echo "code-server feature: ERROR: $*" >&2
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
for d in /etc/supervisor/features.d /etc/supervisor/safe.d; do
    [ -d "${d}" ] || fail "${d} is missing although the base claims contract ${contract}"
done

# 2. Options. Values go into a supervisord file, where %, quotes, commas and
#    spaces would change its meaning, so only plain values are accepted.
[[ "${VERSION}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "version must look like 4.151.0 (got: ${VERSION})"
if ! [[ "${PORT}" =~ ^[0-9]+$ ]] || [ "${PORT}" -lt 1 ] || [ "${PORT}" -gt 65535 ]; then
    fail "port must be a number from 1 to 65535 (got: ${PORT})"
fi
[[ "${SECRETS_FILE}" =~ ^[A-Za-z0-9._/~+-]*$ ]] || fail "secretsFile may contain only letters, digits and . _ / ~ + - (got: ${SECRETS_FILE})"

# 3. code-server from the .deb on its GitHub release.
arch="$(dpkg --print-architecture)"
case "${arch}" in
    amd64|arm64) ;;
    *) fail "unsupported architecture: ${arch}" ;;
esac

# Ask dpkg, not code-server: code-server --version writes a config file into the
# home directory of whoever runs it.
installed="$(dpkg-query -W -f='${Version}' code-server 2>/dev/null || true)"
if [ "${installed}" = "${VERSION}" ]; then
    echo "code-server feature: code-server ${VERSION} is already installed"
else
    tmp="$(mktemp -d)"
    trap 'rm -rf "${tmp}"' EXIT
    deb="${tmp}/code-server_${VERSION}_${arch}.deb"
    url="https://github.com/coder/code-server/releases/download/v${VERSION}/code-server_${VERSION}_${arch}.deb"
    echo "code-server feature: downloading ${url}"
    curl -fsSL --retry 3 -o "${deb}" "${url}"
    if [ "${VERSION}" = "${PINNED_VERSION}" ]; then
        echo "$(pinned_sha256 "${arch}")  ${deb}" | sha256sum -c - >/dev/null || fail "SHA-256 of ${url} does not match the pinned value"
        echo "code-server feature: SHA-256 matches the pinned value"
    else
        echo "code-server feature: WARNING: version ${VERSION} is not the default; its SHA-256 is not checked" >&2
    fi
    dpkg -i "${deb}" >/dev/null
fi
echo "code-server feature: installed code-server $(dpkg-query -W -f='${Version}' code-server)"

# 4. Launcher. Runs as the container user under supervisord.
mkdir -p "${FEATURE_DIR}"
cat > "${LAUNCHER}" <<'LAUNCHER_EOF'
#!/usr/bin/env bash
# Starts code-server under supervisord (installed by the code-server Feature).
#
# MDC_CODE_SERVER_PORT          port to listen on. Taken from the container's
#                               environment when set there, otherwise the
#                               Feature's port option (written in below).
# MDC_CODE_SERVER_SECRETS_FILE  optional file of KEY=VALUE lines to load first.
#                               A leading ~/ means the user's home directory.
#
# The secrets file is read line by line, never sourced: blank lines and lines
# starting with # are skipped, "export " in front of a line is allowed, and
# one pair of matching quotes around a value is removed. Nothing is expanded.
# Values are never printed. A missing or unreadable file does not stop
# code-server from starting.
set -euo pipefail

port="${MDC_CODE_SERVER_PORT:-__MDC_DEFAULT_PORT__}"
if ! [[ "${port}" =~ ^[0-9]+$ ]] || [ "${port}" -lt 1 ] || [ "${port}" -gt 65535 ]; then
    echo "code-server: MDC_CODE_SERVER_PORT must be a number from 1 to 65535 (got: ${port})" >&2
    exit 1
fi
# Kept for tools that read the port code-server listens on.
export CODE_SERVER_PORT="${port}"
secrets="${MDC_CODE_SERVER_SECRETS_FILE:-}"
# shellcheck disable=SC2088  # a literal "~/" from the option, expanded here on purpose
case "${secrets}" in
    "~/"*) secrets="${HOME}/${secrets#\~/}" ;;
esac

# Tools that code-server's terminals use come from mise; supervisord does not
# put its shims on PATH.
export PATH="${MISE_DATA_DIR:-/mise}/shims:${PATH}"

load_secrets() {
    local file="$1" line key value n=0 lineno=0
    while IFS= read -r line || [ -n "${line}" ]; do
        lineno=$((lineno + 1))
        line="${line%$'\r'}"
        [[ "${line}" =~ ^[[:space:]]*(#|$) ]] && continue
        if [[ "${line}" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]]; then
            key="${BASH_REMATCH[2]}"
            value="${BASH_REMATCH[3]}"
            if [ "${#value}" -ge 2 ]; then
                case "${value}" in
                    \"*\") value="${value:1:${#value}-2}" ;;
                    \'*\') value="${value:1:${#value}-2}" ;;
                esac
            fi
            export "${key}=${value}"
            n=$((n + 1))
        else
            echo "code-server: skipped line ${lineno} of ${file} (not KEY=VALUE)"
        fi
    done < "${file}"
    echo "code-server: loaded ${n} variable(s) from ${file}"
}

if [ -n "${secrets}" ]; then
    if [ ! -f "${secrets}" ]; then
        echo "code-server: ${secrets} does not exist; starting without it"
    elif ! chmod 600 "${secrets}" 2>/dev/null; then
        echo "code-server: could not make ${secrets} readable by its owner only; starting without it"
    elif [ ! -r "${secrets}" ]; then
        echo "code-server: ${secrets} is not readable; starting without it"
    else
        load_secrets "${secrets}"
    fi
fi

exec code-server --bind-addr "0.0.0.0:${port}" --auth password "$@"
LAUNCHER_EOF
sed -i "s/__MDC_DEFAULT_PORT__/${PORT}/" "${LAUNCHER}"
chmod 755 "${LAUNCHER}"

# 5. supervisord snippets. %(ENV_UNAME)s and %(ENV_MDC_REPO_ROOT)s are expanded by
#    supervisord when the container starts. The port is not set here: the
#    launcher inherits the container's environment through supervisord, so
#    MDC_CODE_SERVER_PORT set on the container changes it without a rebuild.
cat > /etc/supervisor/features.d/code-server.conf <<CONF_EOF
# Written by the code-server Feature (ghcr.io/monolithic-dev-container/features/code-server).
# To change a value for yourself, put [program:code-server] with only that key in
# workloads/supervisord/conf.d/ of your repository; it is read after this file.
[program:code-server]
command=${LAUNCHER}
user=%(ENV_UNAME)s
directory=/home/%(ENV_UNAME)s/%(ENV_MDC_REPO_ROOT)s
autostart=true
autorestart=false
priority=10
environment=HOME="/home/%(ENV_UNAME)s",MDC_CODE_SERVER_SECRETS_FILE="${SECRETS_FILE}"
stdout_logfile=/var/log/supervisor/code-server.log
stdout_logfile_maxbytes=10MB
stdout_logfile_backups=3
stderr_logfile=/var/log/supervisor/code-server-error.log
stderr_logfile_maxbytes=10MB
stderr_logfile_backups=3
CONF_EOF

# Safe mode: same program, logs to the container log, and no working directory,
# so it starts even when the repository path is the thing that is broken.
cat > /etc/supervisor/safe.d/code-server.conf <<CONF_EOF
# Written by the code-server Feature. Used only in the base image's safe mode.
[program:code-server]
command=${LAUNCHER}
user=%(ENV_UNAME)s
autostart=true
autorestart=false
priority=10
environment=HOME="/home/%(ENV_UNAME)s",MDC_CODE_SERVER_SECRETS_FILE="${SECRETS_FILE}"
stdout_logfile=/dev/stdout
stdout_logfile_maxbytes=0
stderr_logfile=/dev/stderr
stderr_logfile_maxbytes=0
CONF_EOF

echo "code-server feature: port ${PORT}, secrets file: ${SECRETS_FILE:-(none)}"
