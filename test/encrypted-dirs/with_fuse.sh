#!/bin/bash
# With /dev/fuse and SYS_ADMIN, as Docker Compose gives the container. Options:
# autofsTimeout 120, mountCeiling 7, reaperIntervalSeconds 60, evictMinAgeSeconds 45,
# excludePaths "vendored, other/copy".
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
check "options: evict min age" grep -qx 45 /etc/crypt-mount-evict-min-age
check "options: excluded paths, one per line" bash -c '[ "$(cat /etc/crypt-autofs-exclude)" = "$(printf "vendored\nother/copy")" ]'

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

# Makes <name>.encrypted, <name>.masterkey.age and an empty <name>.plain in a directory, as the user.
make_encrypted() {
    as_mdc "set -euo pipefail
cd '$1'
mk=\$(openssl rand -hex 32 | sed 's/\(..\)/\1-/g; s/-\$//')
mkdir -p '$2.encrypted' '$2.plain'
openssl rand -hex 32 | gocryptfs -init -q -nosyslog -scryptn 10 -masterkey \"\$mk\" '$2.encrypted'
echo \"\$mk\" | age -R ~/.ssh/id_ed25519.pub -o '$2.masterkey.age'"
}
helper_mount() { as_root /sbin/mount.gocryptfs "$dir/$1.encrypted" "$dir/$1.plain" -o allow_other; }
unmount_all() {
    while read -r mp; do
        as_root fusermount3 -uz "$mp" 2>/dev/null || as_root umount -l "$mp" 2>/dev/null || true
    done < <(awk '/ - fuse\.gocryptfs / {print $5}' /proc/self/mountinfo)
}

# At the ceiling (7), mounts younger than evictMinAgeSeconds (45) are kept: the 8th mount
# is refused and logged, so a walk over every .plain stops instead of evicting and mounting
# for as long as it runs. With 0, the oldest mount is evicted as before.
for i in 1 2 3 4 5 6 7 8; do make_encrypted "$dir" "n$i"; done
as_root rm -f /var/log/crypt-mount-ceiling.log
for i in 1 2 3 4 5 6 7; do helper_mount "n$i" >/dev/null 2>&1 || true; done
check "seven mounts fill the ceiling" bash -c "[ \"\$(grep -c ' - fuse\.gocryptfs ' /proc/self/mountinfo)\" = 7 ]"
if helper_mount n8 > /tmp/n8.log 2>&1; then n8=0; else n8=1; fi
cat /tmp/n8.log
check "at the ceiling, a mount is refused while every mount is young" bash -c "[ $n8 = 1 ] && ! mountpoint -q '$dir/n8.plain'"
check "the refusal is logged with the reason" bash -c "grep -q 'not evicting: the oldest mount' /var/log/crypt-mount-ceiling.log && grep -q 'refused $dir/n8.plain' /var/log/crypt-mount-ceiling.log"
check "no mount was evicted for it" bash -c "! grep -q 'evicted .* to admit' /var/log/crypt-mount-ceiling.log && [ \"\$(grep -c ' - fuse\.gocryptfs ' /proc/self/mountinfo)\" = 7 ]"
echo 0 | as_root tee /etc/crypt-mount-evict-min-age >/dev/null
helper_mount n8 > /tmp/n8.log 2>&1 || cat /tmp/n8.log
check "with evictMinAgeSeconds 0, the oldest is evicted to admit the new one" bash -c "mountpoint -q '$dir/n8.plain' && grep -q 'evicted $dir/n1.plain to admit $dir/n8.plain' /var/log/crypt-mount-ceiling.log && [ \"\$(grep -c ' - fuse\.gocryptfs ' /proc/self/mountinfo)\" = 7 ]"
echo 45 | as_root tee /etc/crypt-mount-evict-min-age >/dev/null
unmount_all

# The direct map: one line for each .encrypted directory, when the kernel has autofs.
if grep -q autofs /proc/filesystems; then
    # Git worktrees inside the repository and the excludePaths are left out.
    as_mdc "set -euo pipefail
cd '$dir'
git init -q
git -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m start
git worktree add -q .worktrees/wt
mkdir -p .worktrees/wt/copy.encrypted vendored/v.encrypted other/copy/c.encrypted other/kept.encrypted"
    # A .plain that lstat cannot read (a gocryptfs mount whose daemon was killed, as
    # evict_one does) makes find exit 1; the setup still writes the map and exits 0.
    helper_mount n2 >/dev/null 2>&1 || true
    as_root pkill -9 -f "gocryptfs.*$dir/n2.plain" || true
    sleep 1
    if as_root env UNAME=mdc MDC_REPO_ROOT=crypt-test bash /etc/s6-overlay/scripts/autofs-setup.sh > /tmp/autofs-setup.log 2>&1; then rc=0; else rc=$?; fi
    cat /tmp/autofs-setup.log
    check "setup exits 0 although find could not read an entry" bash -c "[ $rc = 0 ] && grep -q 'WARNING: skipped while looking for .encrypted directories' /tmp/autofs-setup.log && grep -q 'Autofs map generation complete' /tmp/autofs-setup.log"
    check "direct map lists the directory" grep -q "^\"$dir/notes.plain\" -fstype=gocryptfs,allow_other :$dir/notes.encrypted$" /etc/auto.crypt-direct
    check "direct map lists a directory outside the excluded paths" grep -q "^\"$dir/other/kept.plain\"" /etc/auto.crypt-direct
    check "direct map leaves out the git worktree" bash -c "! grep -q '/.worktrees/' /etc/auto.crypt-direct"
    check "direct map leaves out the excluded paths" bash -c "! grep -q -e '/vendored/' -e '/other/copy/' /etc/auto.crypt-direct"
    unmount_all
else
    as_root env UNAME=mdc MDC_REPO_ROOT=crypt-test bash /etc/s6-overlay/scripts/autofs-setup.sh > /tmp/autofs-setup.log 2>&1 || true
    check "without autofs in the kernel, setup says so and stops" grep -q 'Kernel does not support autofs' /tmp/autofs-setup.log
fi

as_root rm -rf "$dir"
reportResults
