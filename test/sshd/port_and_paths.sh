#!/bin/bash
# port 2022, hostKeyDir /srv/ssh-host-keys, authorizedKeysFile /etc/mdc-ssh/authorized_keys
# (an absolute path, as a Secret mounted in a Pod would be).
set -e

# shellcheck source=/dev/null
source dev-container-features-test-lib

as_root() { if [ "$(id -u)" = 0 ]; then "$@"; else sudo "$@"; fi; }

launcher=/usr/local/share/mdc-features/sshd/start.sh
config=/usr/local/share/mdc-features/sshd/sshd_config

check "port option in the launcher" grep -q 'MDC_SSHD_PORT:-2022}' "$launcher"
check "host key directory in the config" grep -qx 'HostKey /srv/ssh-host-keys/ssh_host_ed25519_key' "$config"
check "authorized keys file in the config" grep -qx 'AuthorizedKeysFile /etc/mdc-ssh/authorized_keys' "$config"

keys="$(mktemp -d)"
ssh-keygen -q -t ed25519 -N '' -f "$keys/id"
as_root mkdir -p /etc/mdc-ssh
as_root cp "$keys/id.pub" /etc/mdc-ssh/authorized_keys
as_root chmod 644 /etc/mdc-ssh/authorized_keys

as_root "$launcher" > "$keys/sshd.log" 2>&1 &
for _ in $(seq 1 50); do
    (exec 3<>/dev/tcp/127.0.0.1/2022) 2>/dev/null && break
    sleep 0.2
done
out="$(ssh -p 2022 -i "$keys/id" -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR mdc@127.0.0.1 'id -un' 2>&1 || true)"
export out
check "key login with the absolute authorized keys file on the port option" bash -c '[ "$out" = mdc ]'
check "host keys in the chosen directory" bash -c "as_root() { if [ \"\$(id -u)\" = 0 ]; then \"\$@\"; else sudo \"\$@\"; fi; }; as_root test -f /srv/ssh-host-keys/ssh_host_ed25519_key"

# The same keys after a restart.
before="$(as_root ssh-keygen -lf /srv/ssh-host-keys/ssh_host_ed25519_key.pub)"
as_root pkill -f 'sshd -D -e -f /usr/local/share/mdc-features/sshd/sshd_config' || true
sleep 1
as_root "$launcher" >> "$keys/sshd.log" 2>&1 &
sleep 1
after="$(as_root ssh-keygen -lf /srv/ssh-host-keys/ssh_host_ed25519_key.pub)"
export before after
check "host keys kept across a restart" bash -c '[ "$before" = "$after" ]'

as_root pkill -f 'sshd -D -e -f /usr/local/share/mdc-features/sshd/sshd_config' || true

reportResults
