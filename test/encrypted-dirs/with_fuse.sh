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

trap unmount_all EXIT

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

# A value that is not a number in the environment does not switch the guard off: the
# helper warns and uses the file's value (45), so young mounts are still kept.
as_root rm -f /var/log/crypt-mount-ceiling.log
as_root env CRYPT_EVICT_MIN_AGE_SECONDS=60s /sbin/mount.gocryptfs "$dir/n1.encrypted" "$dir/n1.plain" -o allow_other > /tmp/n1.log 2>&1 || true
cat /tmp/n1.log
check "a non-numeric CRYPT_EVICT_MIN_AGE_SECONDS is reported and does not evict" bash -c "! grep -q 'evicted .* to admit' /var/log/crypt-mount-ceiling.log && grep -q 'CRYPT_EVICT_MIN_AGE_SECONDS is not a number' /var/log/crypt-mount-ceiling.log && ! mountpoint -q '$dir/n1.plain'"
as_root env CRYPT_MOUNT_CEILING=abc /sbin/mount.gocryptfs "$dir/n1.encrypted" "$dir/n1.plain" -o allow_other > /tmp/n1.log 2>&1 || true
check "a non-numeric CRYPT_MOUNT_CEILING keeps the ceiling" bash -c "grep -q 'CRYPT_MOUNT_CEILING is not a number' /var/log/crypt-mount-ceiling.log && ! mountpoint -q '$dir/n1.plain' && [ \"\$(grep -c ' - fuse\.gocryptfs ' /proc/self/mountinfo)\" = 7 ]"

# Past the age, only the oldest mount is evicted, one for each new mount.
sleep 4
as_root rm -f /var/log/crypt-mount-ceiling.log
as_root env CRYPT_EVICT_MIN_AGE_SECONDS=3 /sbin/mount.gocryptfs "$dir/n1.encrypted" "$dir/n1.plain" -o allow_other > /tmp/n1.log 2>&1 || cat /tmp/n1.log
check "a mount older than the age is evicted, and only one" bash -c "mountpoint -q '$dir/n1.plain' && grep -q 'evicted $dir/n2.plain to admit $dir/n1.plain' /var/log/crypt-mount-ceiling.log && [ \"\$(grep -c 'evicted .* to admit' /var/log/crypt-mount-ceiling.log)\" = 1 ] && [ \"\$(grep -c ' - fuse\.gocryptfs ' /proc/self/mountinfo)\" = 7 ]"

# An umount that hangs (the D state that evict_one is written for) must not keep the lock
# that serializes mounts: the next mount goes through at once. A stand-in umount that sleeps
# plays the hung one; a lazy unmount (-l) goes to the real umount.
real_umount="$(command -v umount)"
stub="$(mktemp -d)"
printf '#!/bin/sh\ncase " $* " in *" -l "*) exec %s "$@" ;; esac\nexec sleep 120\n' "$real_umount" > "$stub/umount"
chmod 755 "$stub/umount"
free_one() { for i in 1 2 3 4 5 6 7 8; do mountpoint -q "$dir/n$i.plain" || { echo "n$i"; return; }; done; }
as_root rm -f /var/log/crypt-mount-ceiling.log
a="$(free_one)"
as_root env PATH="$stub:$PATH" CRYPT_EVICT_MIN_AGE_SECONDS=0 CRYPT_EVICT_WAIT_DECISECONDS=10 /sbin/mount.gocryptfs "$dir/$a.encrypted" "$dir/$a.plain" -o allow_other > /tmp/hang.log 2>&1 || cat /tmp/hang.log
b="$(free_one)"
t0=$(date +%s)
as_root env CRYPT_EVICT_MIN_AGE_SECONDS=0 timeout 25 /sbin/mount.gocryptfs "$dir/$b.encrypted" "$dir/$b.plain" -o allow_other > /tmp/after-hang.log 2>&1 || cat /tmp/after-hang.log
t1=$(date +%s)
cat /var/log/crypt-mount-ceiling.log
check "a hung umount does not keep the lock: the next mount goes through at once" bash -c "mountpoint -q '$dir/$b.plain' && [ $((t1 - t0)) -lt 10 ] && ! grep -q 'held the lock' /var/log/crypt-mount-ceiling.log"
as_root pkill -f 'sleep 120' || true
rm -rf "$stub"
check "the lock file is readable and writable by root only" bash -c "[ \"\$(stat -c %a /run/crypt-mount-ceiling.lock)\" = 600 ]"
unmount_all

# At the ceiling, a refusal costs a fixed number of processes, however many gocryptfs
# processes run. Stand-in gocryptfs processes (a shell script of that name that sleeps,
# with a .plain argument) add 60 entries to the scan. The PIDs given out between two
# shells count the processes that one call started.
for i in 1 2 3 4 5 6 7; do helper_mount "n$i" >/dev/null 2>&1 || true; done
fake="$(mktemp -d)"
printf '#!/bin/sh\nwhile :; do sleep 300; done\n' > "$fake/gocryptfs"
chmod 755 "$fake/gocryptfs"
for i in $(seq 1 60); do "$fake/gocryptfs" -q "$fake/f$i.encrypted" "$fake/f$i.plain" & done
sleep 1
pids_used() { local a b; a="$(sh -c 'echo $$')"; "$@" >/dev/null 2>&1 || true; b="$(sh -c 'echo $$')"; echo $((b - a)); }
as_root rm -f /var/log/crypt-mount-ceiling.log /run/crypt-mount-next-evict
first="$(pids_used as_root env CRYPT_EVICT_MIN_AGE_SECONDS=10 /sbin/mount.gocryptfs "$dir/n8.encrypted" "$dir/n8.plain" -o allow_other)"
second="$(pids_used as_root env CRYPT_EVICT_MIN_AGE_SECONDS=10 /sbin/mount.gocryptfs "$dir/n8.encrypted" "$dir/n8.plain" -o allow_other)"
echo "processes started by a refusal at the ceiling: first ${first}, second ${second}"
cat /var/log/crypt-mount-ceiling.log
check "a refusal at the ceiling starts few processes with 67 gocryptfs processes running" bash -c "[ $first -lt 60 ] && ! mountpoint -q '$dir/n8.plain'"
check "the next refusal before the deadline does not scan the processes again" bash -c "[ $second -le $first ] && [ \"\$(grep -c 'not evicting: the oldest mount' /var/log/crypt-mount-ceiling.log)\" = 1 ] && [ \"\$(grep -c 'refused $dir/n8.plain' /var/log/crypt-mount-ceiling.log)\" = 2 ] && ! mountpoint -q '$dir/n8.plain'"
check "the saved deadline is readable and writable by root only" bash -c "[ \"\$(stat -c %a /run/crypt-mount-next-evict)\" = 600 ]"
as_root pkill -f "$fake/gocryptfs" || true
as_root pkill -f "sleep 300" || true
wait 2>/dev/null || true
rm -rf "$fake"
# Past the deadline nothing is refused from the saved deadline: the oldest is evicted.
sleep 10
as_root env CRYPT_EVICT_MIN_AGE_SECONDS=10 /sbin/mount.gocryptfs "$dir/n8.encrypted" "$dir/n8.plain" -o allow_other > /tmp/n8.log 2>&1 || cat /tmp/n8.log
check "once the oldest mount is past the age, it is evicted although a deadline was saved" bash -c "mountpoint -q '$dir/n8.plain' && [ \"\$(grep -c 'evicted .* to admit $dir/n8.plain' /var/log/crypt-mount-ceiling.log)\" = 1 ]"
# A saved deadline is used only on the boot that wrote it and only when it is no further
# away than the age: one written on another boot, or one too far away, is ignored.
now_ticks() { awk '{print $22}' /proc/self/stat; }
hz="$(getconf CLK_TCK)"
read -r boot < /proc/sys/kernel/random/boot_id
as_root rm -f /var/log/crypt-mount-ceiling.log
a="$(free_one)"
printf 'another-boot 10 %s\n' "$(( $(now_ticks) + 5 * hz ))" | as_root tee /run/crypt-mount-next-evict >/dev/null
as_root env CRYPT_EVICT_MIN_AGE_SECONDS=10 /sbin/mount.gocryptfs "$dir/$a.encrypted" "$dir/$a.plain" -o allow_other > /tmp/n8.log 2>&1 || cat /tmp/n8.log
check "a deadline saved on another boot is ignored" bash -c "mountpoint -q '$dir/$a.plain'"
b="$(free_one)"
printf '%s 10 %s\n' "$boot" "$(( $(now_ticks) + 1000 * hz ))" | as_root tee /run/crypt-mount-next-evict >/dev/null
as_root env CRYPT_EVICT_MIN_AGE_SECONDS=10 /sbin/mount.gocryptfs "$dir/$b.encrypted" "$dir/$b.plain" -o allow_other > /tmp/n8.log 2>&1 || cat /tmp/n8.log
check "a deadline further away than the age is ignored" bash -c "mountpoint -q '$dir/$b.plain'"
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

    # The excluded paths are read the way people write them: ./x, x//y/, spaces around,
    # several leading slashes. "." would mean the whole repository, so it is refused.
    as_root cp /etc/crypt-autofs-exclude /tmp/exclude.saved
    printf '%s\n' './vendored' '  other//copy/  ' '//.worktrees' '.' | as_root tee /etc/crypt-autofs-exclude >/dev/null
    if as_root env UNAME=mdc MDC_REPO_ROOT=crypt-test bash /etc/s6-overlay/scripts/autofs-setup.sh > /tmp/autofs-setup.log 2>&1; then rc=0; else rc=$?; fi
    cat /tmp/autofs-setup.log
    check "excluded paths written as ./x, x//y/ with spaces and //x are left out" bash -c "[ $rc = 0 ] && ! grep -q -e '/vendored/' -e '/other/copy/' -e '/.worktrees/' /etc/auto.crypt-direct && grep -q '/other/kept.plain' /etc/auto.crypt-direct"
    check "an excluded path of . is refused with a warning" grep -q 'ignoring the excluded path . ' /tmp/autofs-setup.log
    as_root cp /tmp/exclude.saved /etc/crypt-autofs-exclude

    # When find cannot walk the repository at all, the map in place is kept: the
    # workspace is missing, or the workspace itself is unreadable (here a .plain whose
    # gocryptfs daemon was killed is used as the workspace).
    # Through autofs: when automount runs in this container, the setup tells it to read
    # the map again, and opening a .plain mounts it.
    if pgrep -x automount >/dev/null 2>&1; then
        out="$(as_mdc "ls '$dir/notes.plain'" 2>&1 || true)"
        echo "$out"
        check "opening a .plain mounts it through autofs" bash -c "grep -q ' $dir/notes.plain .* - fuse\.gocryptfs ' /proc/self/mountinfo && grep -qx a.txt <<< '$out'"
    else
        echo "automount does not run in this test container; the mount through autofs is not tried here"
    fi

    as_root cp /etc/auto.crypt-direct /tmp/map.saved
    if as_root env UNAME=mdc MDC_REPO_ROOT=crypt-test/no-such-dir bash /etc/s6-overlay/scripts/autofs-setup.sh > /tmp/autofs-setup.log 2>&1; then rc=0; else rc=$?; fi
    cat /tmp/autofs-setup.log
    check "a missing workspace keeps the map in place and fails" bash -c "[ $rc != 0 ] && cmp -s /tmp/map.saved /etc/auto.crypt-direct"
    if as_root env UNAME=mdc MDC_REPO_ROOT=crypt-test/n2.plain bash /etc/s6-overlay/scripts/autofs-setup.sh > /tmp/autofs-setup.log 2>&1; then rc=0; else rc=$?; fi
    cat /tmp/autofs-setup.log
    check "an unreadable workspace keeps the map in place and fails" bash -c "[ $rc != 0 ] && cmp -s /tmp/map.saved /etc/auto.crypt-direct"
    unmount_all
else
    as_root env UNAME=mdc MDC_REPO_ROOT=crypt-test bash /etc/s6-overlay/scripts/autofs-setup.sh > /tmp/autofs-setup.log 2>&1 || true
    check "without autofs in the kernel, setup says so and stops" grep -q 'Kernel does not support autofs' /tmp/autofs-setup.log
fi

as_root rm -rf "$dir"
reportResults
