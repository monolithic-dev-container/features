#!/bin/bash
# Default options, without FUSE. Runs inside a container built from the base image
# with this Feature installed (devcontainer features test).
set -e

# shellcheck source=/dev/null
source dev-container-features-test-lib

py=""
for p in /usr/bin/python3 python3; do
    if "$p" -c 'import supervisor' >/dev/null 2>&1; then py="$p"; break; fi
done
programs_of() {
    UNAME="${UNAME:-mdc}" MDC_REPO_ROOT="${MDC_REPO_ROOT:-workspace}" "$py" -W ignore - "$1" <<'PY'
import sys
from supervisor.options import ServerOptions
o = ServerOptions()
o.realize(args=["-c", sys.argv[1]])
print(" ".join(sorted(g.name for g in o.process_group_configs)))
PY
}

check "age" age --version
check "gocryptfs at /usr/bin/gocryptfs" /usr/bin/gocryptfs -version
check "fusermount3" command -v fusermount3
check "automount" command -v automount
for c in crypt-mount crypt-umount crypt-umount-all crypt-with crypt-setup crypt-rekey crypt-rewrap crypt-status; do
    check "$c on PATH" command -v "$c"
done
check "mount helper" test -x /sbin/mount.gocryptfs
check "direct map in auto.master with the default timeout" grep -qx '/- /etc/auto.crypt-direct --timeout=300' /etc/auto.master
check "only one direct map line" bash -c '[ "$(grep -c auto.crypt-direct /etc/auto.master)" = 1 ]'
check "mount ceiling" grep -qx 100 /etc/crypt-mount-ceiling
check "autofs-setup is a oneshot" grep -qx oneshot /etc/s6-overlay/s6-rc.d/autofs-setup/type
check "autofs-daemon is a longrun after autofs-setup" test -f /etc/s6-overlay/s6-rc.d/autofs-daemon/dependencies.d/autofs-setup
check "autofs-daemon is in the user bundle" test -f /etc/s6-overlay/s6-rc.d/user/contents.d/autofs-daemon
check "reaper snippet" grep -q 'CRYPT_REAP_INTERVAL_SECONDS="300"' /etc/supervisor/features.d/crypt-mount-reaper.conf
check "layered config loads and has the reaper" bash -c "$(declare -f programs_of); py='$py'; programs_of /etc/supervisor/mdc-layered.conf | grep -qw crypt-mount-reaper"

reportResults
