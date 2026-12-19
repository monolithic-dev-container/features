#!/bin/bash
# Default options. Runs inside a container built from the base image with this
# Feature installed (devcontainer features test).
set -e

# shellcheck source=/dev/null
source dev-container-features-test-lib

# The supervisor module lives in the system python, not in a mise python.
py=""
for p in /usr/bin/python3 python3; do
    if "$p" -c 'import supervisor' >/dev/null 2>&1; then py="$p"; break; fi
done

# Loads a supervisord configuration the way supervisord does, without starting
# it, and prints the program names.
programs_of() {
    UNAME="${UNAME:-mdc}" MDC_REPO_ROOT="${MDC_REPO_ROOT:-workspace}" "$py" -W ignore - "$1" <<'PY'
import sys
from supervisor.options import ServerOptions
o = ServerOptions()
o.realize(args=["-c", sys.argv[1]])
print(" ".join(sorted(g.name for g in o.process_group_configs)))
PY
}

check "code-server is installed at the default version" bash -c "[ \"\$(dpkg-query -W -f='\${Version}' code-server)\" = 4.151.0 ]"
check "launcher is executable" test -x /usr/local/share/mdc-features/code-server/start.sh
check "snippet in features.d" test -f /etc/supervisor/features.d/code-server.conf
check "snippet in safe.d" test -f /etc/supervisor/safe.d/code-server.conf
check "default port in the launcher" grep -q 'MDC_CODE_SERVER_PORT:-4035}' /usr/local/share/mdc-features/code-server/start.sh
check "port not fixed in the snippet" bash -c "! grep -q PORT /etc/supervisor/features.d/code-server.conf"
check "port not fixed in the safe-mode snippet" bash -c "! grep -q PORT /etc/supervisor/safe.d/code-server.conf"
check "no secrets file by default" grep -q 'MDC_CODE_SERVER_SECRETS_FILE=""' /etc/supervisor/features.d/code-server.conf
check "supervisor module found" test -n "$py"
check "layered config loads and has code-server" bash -c "$(declare -f programs_of); py='$py'; programs_of /etc/supervisor/mdc-layered.conf | grep -qw code-server"
check "safe config loads and has code-server" bash -c "$(declare -f programs_of); py='$py'; programs_of /etc/supervisor/mdc-safe.conf | grep -qw code-server"
check "launcher starts code-server" bash -c "HOME=/tmp MDC_CODE_SERVER_PORT=4035 /usr/local/share/mdc-features/code-server/start.sh --version | grep -q '^4\.151\.0 '"

reportResults
