#!/bin/bash
# With /dev/fuse and SYS_ADMIN, as Docker Compose gives the container. Options:
# autofsTimeout 120, mountCeiling 7, reaperIntervalSeconds 60.
# Makes an encrypted directory the way crypt-setup does (without fetching keys from
# GitHub), then mounts it as the user with crypt-mount and as root through the
# mount helper that autofs calls.
set -e

# shellcheck source=/dev/null
source dev-container-features-test-lib

as_root() { if [ "$(id -u)" = 0 ]; then "$@"; else sudo "$@"; fi; }
as_mdc() { as_root su -s /bin/bash mdc -c "$1"; }

check "options: autofs timeout" grep -qx '/- /etc/auto.crypt-direct --timeout=120' /etc/auto.master
check "options: mount ceiling" grep -qx 7 /etc/crypt-mount-ceiling
check "options: reaper interval" grep -q 'CRYPT_REAP_INTERVAL_SECONDS="60"' /etc/supervisor/features.d/crypt-mount-reaper.conf

dir=/home/mdc/crypt-test
as_root rm -rf "$dir"
as_mdc "mkdir -p '$dir' ~/.ssh && chmod 700 ~/.ssh && rm -f ~/.ssh/id_ed25519 ~/.ssh/id_ed25519.pub && ssh-keygen -q -t ed25519 -N '' -f ~/.ssh/id_ed25519"
as_mdc "set -euo pipefail
cd '$dir'
MASTERKEY=\$(openssl rand -hex 32 | sed 's/\(..\)/\1-/g; s/-\$//')
mkdir notes.encrypted
openssl rand -hex 32 | gocryptfs -init -q -nosyslog -masterkey \"\$MASTERKEY\" notes.encrypted
echo \"\$MASTERKEY\" | age -R ~/.ssh/id_ed25519.pub -o notes.masterkey.age
mkdir notes.plain"

out="$(as_mdc "cd '$dir' && crypt-mount notes && echo secret-text > notes.plain/a.txt && crypt-umount notes" 2>&1 || true)"
echo "$out"
check "crypt-mount and crypt-umount as the user" bash -c "! mountpoint -q '$dir/notes.plain'"
check "the encrypted side does not hold the plain text" bash -c "! grep -rq secret-text '$dir/notes.encrypted'"
check "the plain side is empty when unmounted" bash -c "[ -z \"\$(ls -A '$dir/notes.plain')\" ]"
check "crypt-mount again reads the file back" bash -c "$(declare -f as_root as_mdc); as_mdc \"cd '$dir' && crypt-mount notes >/dev/null && cat notes.plain/a.txt && crypt-umount notes >/dev/null\" | grep -qx secret-text"

# The path autofs takes: automount calls mount -t gocryptfs, which runs the helper
# as root; the helper unwraps the key with the user's SSH key.
as_root /sbin/mount.gocryptfs "$dir/notes.encrypted" "$dir/notes.plain" -o allow_other > /tmp/helper.log 2>&1 || cat /tmp/helper.log
check "the mount helper mounts as root with the user's key" bash -c "grep -q ' fuse.gocryptfs ' /proc/self/mountinfo && cat '$dir/notes.plain/a.txt' | grep -qx secret-text"
as_root fusermount3 -u "$dir/notes.plain" 2>/dev/null || as_root umount "$dir/notes.plain" || true

# The direct map: one line for each .encrypted directory, when the kernel has autofs.
as_root env UNAME=mdc MDC_REPO_ROOT=crypt-test bash /etc/s6-overlay/scripts/autofs-setup.sh > /tmp/autofs-setup.log 2>&1 || true
if grep -q autofs /proc/filesystems; then
    check "direct map lists the directory" grep -q "^\"$dir/notes.plain\" -fstype=gocryptfs,allow_other :$dir/notes.encrypted$" /etc/auto.crypt-direct
else
    check "without autofs in the kernel, setup says so and stops" grep -q 'Kernel does not support autofs' /tmp/autofs-setup.log
fi

as_root rm -rf "$dir"
reportResults
