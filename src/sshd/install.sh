#!/usr/bin/env bash
# Installs the OpenSSH server and drops its supervisord snippet into the place that
# the Monolithic Dev Container base image reads (contract 1, see /etc/mdc/contract):
#   /etc/supervisor/features.d/sshd.conf
# sshd runs as root under supervisord, so it also starts in a Kubernetes Pod, where
# Feature entrypoints and lifecycle commands do not run.
# Host keys are generated when the container first starts, never here: an image
# that is published must not carry private keys that every container would share.
# Runs as root during the image build. Options arrive as environment variables.
set -euo pipefail

REQUIRED_CONTRACT=1
FEATURE_DIR=/usr/local/share/mdc-features/sshd
LAUNCHER="${FEATURE_DIR}/start.sh"
CONFIG="${FEATURE_DIR}/sshd_config"

PORT="${PORT:-2222}"
HOST_KEY_DIR="${HOSTKEYDIR:-/var/lib/mdc-sshd}"
AUTHORIZED_KEYS_FILE="${AUTHORIZEDKEYSFILE:-.ssh/authorized_keys}"

fail() {
    echo "sshd feature: ERROR: $*" >&2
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
[ -d /etc/supervisor/features.d ] || fail "/etc/supervisor/features.d is missing although the base claims contract ${contract}"

# 2. Options. Values go into sshd_config and a supervisord file, so only plain
#    values are accepted.
if ! [[ "${PORT}" =~ ^[0-9]+$ ]] || [ "${PORT}" -lt 1 ] || [ "${PORT}" -gt 65535 ]; then
    fail "port must be a number from 1 to 65535 (got: ${PORT})"
fi
[[ "${HOST_KEY_DIR}" =~ ^/[A-Za-z0-9._/+-]*$ ]] || fail "hostKeyDir must be an absolute path of letters, digits and . _ / + - (got: ${HOST_KEY_DIR})"
[[ "${AUTHORIZED_KEYS_FILE}" =~ ^[A-Za-z0-9._/%+-]+$ ]] || fail "authorizedKeysFile may contain only letters, digits and . _ / % + - (got: ${AUTHORIZED_KEYS_FILE})"

# 3. OpenSSH server. Debian's package generates host keys in its postinst;
#    remove them so that none ends up in the image.
status="$(dpkg-query -W -f='${Status}' openssh-server 2>/dev/null || true)"
if [ "${status}" != "install ok installed" ]; then
    apt-get update
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends openssh-server
    rm -rf /var/lib/apt/lists/*
fi
rm -f /etc/ssh/ssh_host_*
# In a container, the audit login uid cannot be set, and Debian's PAM stack
# requires it, which ends every session right after login. Make it optional.
if [ -f /etc/pam.d/sshd ]; then
    sed -i -E 's/^(session[[:space:]]+)required([[:space:]]+pam_loginuid\.so)/\1optional\2/' /etc/pam.d/sshd
fi
echo "sshd feature: installed $(dpkg-query -W -f='openssh-server ${Version}' openssh-server)"

# 4. Configuration. A config file of its own, so the distribution's
#    /etc/ssh/sshd_config stays untouched. UsePAM stays on: the base image's
#    user has a locked password, and OpenSSH refuses public key logins to a
#    locked account when PAM is off.
mkdir -p "${FEATURE_DIR}"
cat > "${CONFIG}" <<CONF_EOF
# Written by the sshd Feature (ghcr.io/monolithic-dev-container/features/sshd).
# The port comes from the command line (MDC_SSHD_PORT or the Feature's port option).
HostKey ${HOST_KEY_DIR}/ssh_host_ed25519_key
HostKey ${HOST_KEY_DIR}/ssh_host_ecdsa_key
HostKey ${HOST_KEY_DIR}/ssh_host_rsa_key
AuthorizedKeysFile ${AUTHORIZED_KEYS_FILE}
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no
PermitEmptyPasswords no
UsePAM yes
PrintMotd no
AcceptEnv LANG LC_*
Subsystem sftp internal-sftp
PidFile /run/mdc-sshd.pid
CONF_EOF
chmod 644 "${CONFIG}"

# 5. Launcher. Runs as root under supervisord.
cat > "${LAUNCHER}" <<'LAUNCHER_EOF'
#!/usr/bin/env bash
# Starts sshd under supervisord (installed by the sshd Feature).
#
# MDC_SSHD_PORT   port to listen on. Taken from the container's environment when
#                 set there, otherwise the Feature's port option (written in below).
#
# Host keys are created in the host key directory the first time, and kept there.
set -euo pipefail

port="${MDC_SSHD_PORT:-__MDC_DEFAULT_PORT__}"
if ! [[ "${port}" =~ ^[0-9]+$ ]] || [ "${port}" -lt 1 ] || [ "${port}" -gt 65535 ]; then
    echo "sshd: MDC_SSHD_PORT must be a number from 1 to 65535 (got: ${port})" >&2
    exit 1
fi
config=__MDC_CONFIG__
key_dir=__MDC_HOST_KEY_DIR__

mkdir -p "${key_dir}"
chmod 700 "${key_dir}"
for type in ed25519 ecdsa rsa; do
    key="${key_dir}/ssh_host_${type}_key"
    if [ ! -f "${key}" ]; then
        ssh-keygen -q -t "${type}" -N '' -C "mdc-sshd" -f "${key}"
        echo "sshd: generated the ${type} host key in ${key_dir}"
    fi
    # A k8s volume with fsGroup can add group read and write to kept keys (0660), and
    # sshd refuses a host key that others can read. Put the modes back every start.
    chmod 600 "${key}"
    chmod 644 "${key}.pub"
done
# Privilege separation directory, on the container's tmpfs /run.
mkdir -p /run/sshd
chmod 755 /run/sshd

/usr/sbin/sshd -t -f "${config}" -p "${port}"
echo "sshd: listening on port ${port}"
exec /usr/sbin/sshd -D -e -f "${config}" -p "${port}"
LAUNCHER_EOF
sed -i \
    -e "s|__MDC_DEFAULT_PORT__|${PORT}|" \
    -e "s|__MDC_CONFIG__|${CONFIG}|" \
    -e "s|__MDC_HOST_KEY_DIR__|${HOST_KEY_DIR}|" \
    "${LAUNCHER}"
chmod 755 "${LAUNCHER}"

# 6. supervisord snippet. sshd has to start as root to switch to the user who logs in.
cat > /etc/supervisor/features.d/sshd.conf <<CONF_EOF
# Written by the sshd Feature (ghcr.io/monolithic-dev-container/features/sshd).
# To change a value for yourself, put [program:sshd] with only that key in
# workloads/supervisord/conf.d/ of your repository; it is read after this file.
[program:sshd]
command=${LAUNCHER}
user=root
autostart=true
autorestart=true
startretries=20
priority=10
stdout_logfile=/var/log/supervisor/sshd.log
stdout_logfile_maxbytes=10MB
stdout_logfile_backups=3
stderr_logfile=/var/log/supervisor/sshd-error.log
stderr_logfile_maxbytes=10MB
stderr_logfile_backups=3
CONF_EOF

echo "sshd feature: port ${PORT}, host keys in ${HOST_KEY_DIR}, authorized keys ${AUTHORIZED_KEYS_FILE}"
