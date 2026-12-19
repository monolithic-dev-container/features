#!/bin/bash
# port 8443 and secretsFile ~/.secrets/code-server.env.
set -e

# shellcheck source=/dev/null
source dev-container-features-test-lib

conf=/etc/supervisor/features.d/code-server.conf
launcher=/usr/local/share/mdc-features/code-server/start.sh

check "port option in the launcher" grep -q 'MDC_CODE_SERVER_PORT:-8443}' "$launcher"
check "secrets file in the snippet" grep -q 'MDC_CODE_SERVER_SECRETS_FILE="~/.secrets/code-server.env"' "$conf"

# A stand-in code-server that reports what the launcher passed to it.
home="$(mktemp -d)"
stub="$(mktemp -d)"
mkdir -p "$home/.secrets"
cat > "$home/.secrets/code-server.env" <<'ENV'
# comment
MDC_TEST_PLAIN=abc
export MDC_TEST_QUOTED="a b"
MDC_TEST_SINGLE='$HOME'
not a pair
ENV
chmod 644 "$home/.secrets/code-server.env"
cat > "$stub/code-server" <<'STUB'
#!/bin/bash
echo "args=$*"
echo "plain=${MDC_TEST_PLAIN:-}"
echo "quoted=${MDC_TEST_QUOTED:-}"
echo "single=${MDC_TEST_SINGLE:-}"
STUB
chmod 755 "$stub/code-server"
run_launcher() {
    # shellcheck disable=SC2088  # the literal "~/" is what the option holds
    HOME="$home" PATH="$stub:$PATH" MISE_DATA_DIR=/nonexistent \
        MDC_CODE_SERVER_SECRETS_FILE='~/.secrets/code-server.env' "$launcher"
}
out="$(run_launcher)"

check "launcher binds the port option" grep -q '^args=--bind-addr 0.0.0.0:8443 --auth password$' <<< "$out"
check "plain value loaded" grep -qx 'plain=abc' <<< "$out"
check "double quotes removed" grep -qx 'quoted=a b' <<< "$out"
check "nothing expanded" grep -qx 'single=$HOME' <<< "$out"
check "a line that is not KEY=VALUE is skipped and reported" grep -q 'skipped line 5' <<< "$out"
export out
check "values are printed only by the stand-in, not by the launcher" bash -c '[ "$(grep -c abc <<< "$out")" = 1 ]'
check "secrets file made owner-only" bash -c "[ \"\$(stat -c %a '$home/.secrets/code-server.env')\" = 600 ]"

check "port from the container environment wins" bash -c "HOME='$home' PATH='$stub':\$PATH MDC_CODE_SERVER_PORT=9001 '$launcher' | grep -q '^args=--bind-addr 0.0.0.0:9001 '"
check "invalid port from the environment is refused" bash -c "! HOME='$home' PATH='$stub':\$PATH MDC_CODE_SERVER_PORT=70000 '$launcher' >/dev/null 2>&1"

# Through supervisord: the launcher gets the port from supervisord's own
# environment, as it does when the container sets MDC_CODE_SERVER_PORT.
sv="$(mktemp -d)"
chmod 755 "$sv" "$stub"
cat > "$stub/code-server" <<'STUB'
#!/bin/bash
echo "args=$*" > /tmp/mdc-code-server-args
STUB
chmod 755 "$stub/code-server"
cat > "$sv/supervisord.conf" <<CONF
[supervisord]
nodaemon=false
pidfile=$sv/supervisord.pid
logfile=$sv/supervisord.log
[unix_http_server]
file=$sv/supervisor.sock
[rpcinterface:supervisor]
supervisor.rpcinterface_factory = supervisor.rpcinterface:make_main_rpcinterface
[include]
files = /etc/supervisor/safe.d/code-server.conf
CONF
supervised_args() {
    rm -f /tmp/mdc-code-server-args
    env "$@" UNAME=mdc PATH="$stub:$PATH" supervisord -c "$sv/supervisord.conf"
    for _ in $(seq 1 50); do [ -s /tmp/mdc-code-server-args ] && break; sleep 0.2; done
    [ -s "$sv/supervisord.pid" ] && kill "$(cat "$sv/supervisord.pid")"
    for _ in $(seq 1 50); do [ -e "$sv/supervisord.pid" ] || break; sleep 0.2; done
    cat /tmp/mdc-code-server-args 2>/dev/null || true
}
out_default="$(supervised_args MDC_TEST=1)"
out_env="$(supervised_args MDC_CODE_SERVER_PORT=9002)"
export out_default out_env
check "under supervisord, the port option is used" bash -c 'grep -q "^args=--bind-addr 0.0.0.0:8443 " <<< "$out_default"'
check "under supervisord, the container environment wins" bash -c 'grep -q "^args=--bind-addr 0.0.0.0:9002 " <<< "$out_env"'

rm "$home/.secrets/code-server.env"
check "missing secrets file still starts" bash -c "$(declare -f run_launcher); home='$home'; stub='$stub'; launcher='$launcher'; run_launcher | grep -q 'does not exist; starting without it'"

reportResults
