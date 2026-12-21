#!/bin/bash
# Default options. Runs inside a container built from the base image with this
# Feature installed (devcontainer features test).
set -e

# shellcheck source=/dev/null
source dev-container-features-test-lib

as_root() { if [ "$(id -u)" = 0 ]; then "$@"; else sudo "$@"; fi; }

launcher=/usr/local/share/mdc-features/sshd/start.sh
config=/usr/local/share/mdc-features/sshd/sshd_config
conf=/etc/supervisor/features.d/sshd.conf

check "openssh-server is installed" test -x /usr/sbin/sshd
check "launcher is executable" test -x "$launcher"
check "snippet in features.d" test -f "$conf"
check "sshd runs as root under supervisord" grep -qx 'user=root' "$conf"
check "no host key in the image (distribution keys removed)" bash -c '! ls /etc/ssh/ssh_host_* >/dev/null 2>&1'
check "no host key in the image (host key directory)" bash -c '! ls /var/lib/mdc-sshd/ssh_host_* >/dev/null 2>&1'
check "default port in the launcher" grep -q 'MDC_SSHD_PORT:-2222}' "$launcher"
check "password login is off" grep -qx 'PasswordAuthentication no' "$config"
check "root login is off" grep -qx 'PermitRootLogin no' "$config"
check "default authorized keys file" grep -qx 'AuthorizedKeysFile .ssh/authorized_keys' "$config"

# Start sshd through the launcher, as supervisord does, on a test port, and log in
# as the base image's user with a key put in that user's authorized_keys.
user=mdc
home="$(getent passwd "$user" | cut -d: -f6)"
keys="$(mktemp -d)"
ssh-keygen -q -t ed25519 -N '' -f "$keys/id"
as_root mkdir -p "$home/.ssh"
as_root cp "$keys/id.pub" "$home/.ssh/authorized_keys"
as_root chown -R "$user:$(id -gn "$user")" "$home/.ssh"
as_root chmod 700 "$home/.ssh"
as_root chmod 600 "$home/.ssh/authorized_keys"

as_root env MDC_SSHD_PORT=2299 "$launcher" > "$keys/sshd.log" 2>&1 &
for _ in $(seq 1 50); do
    (exec 3<>/dev/tcp/127.0.0.1/2299) 2>/dev/null && break
    sleep 0.2
done
ssh_opts=(-p 2299 -i "$keys/id" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR)
out="$(ssh "${ssh_opts[@]}" "$user@127.0.0.1" 'id -un' 2>&1 || true)"
export out
check "key login as $user on the port from MDC_SSHD_PORT" bash -c '[ "$out" = mdc ]'
check "host keys generated at start, owner-only" bash -c "as_root() { if [ \"\$(id -u)\" = 0 ]; then \"\$@\"; else sudo \"\$@\"; fi; }; [ \"\$(as_root stat -c %a /var/lib/mdc-sshd/ssh_host_ed25519_key)\" = 600 ]"
check "password login refused" bash -c "! ssh -p 2299 -o BatchMode=yes -o PreferredAuthentications=password -o PubkeyAuthentication=no -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null $user@127.0.0.1 true 2>/dev/null"
# A k8s volume with fsGroup can add group read and write to the kept host keys (0660)
# when the ownership of the volume's top does not match. sshd refuses a host key that
# others can read. Restarting through the launcher must still serve the same keys.
as_root pkill -f 'sshd -D -e -f /usr/local/share/mdc-features/sshd/sshd_config' || true
sleep 1
as_root sh -c 'chmod 660 /var/lib/mdc-sshd/ssh_host_*_key'
as_root env MDC_SSHD_PORT=2299 "$launcher" > "$keys/sshd2.log" 2>&1 &
for _ in $(seq 1 50); do
    (exec 3<>/dev/tcp/127.0.0.1/2299) 2>/dev/null && break
    sleep 0.2
done
out="$(ssh "${ssh_opts[@]}" "$user@127.0.0.1" 'id -un' 2>&1 || true)"
export out
cat "$keys/sshd2.log"
check "host keys made group-readable by a volume are fixed at start, and sshd starts" bash -c "as_root() { if [ \"\$(id -u)\" = 0 ]; then \"\$@\"; else sudo \"\$@\"; fi; }; [ \"\$out\" = mdc ] && [ \"\$(as_root stat -c %a /var/lib/mdc-sshd/ssh_host_ed25519_key)\" = 600 ]"
check "invalid port from the environment is refused" bash -c "! env MDC_SSHD_PORT=70000 '$launcher' >/dev/null 2>&1"

as_root pkill -f 'sshd -D -e -f /usr/local/share/mdc-features/sshd/sshd_config' || true
as_root rm -f "$home/.ssh/authorized_keys"

reportResults
