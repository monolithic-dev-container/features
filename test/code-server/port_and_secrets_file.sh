#!/bin/bash
# port 8443 and secretsFile ~/.secrets/code-server.env.
set -e

# shellcheck source=/dev/null
source dev-container-features-test-lib

conf=/etc/supervisor/features.d/code-server.conf
launcher=/usr/local/share/mdc-features/code-server/start.sh

check "port in the snippet" grep -q 'MDC_CODE_SERVER_PORT="8443"' "$conf"
check "secrets file in the snippet" grep -q 'MDC_CODE_SERVER_SECRETS_FILE="~/.secrets/code-server.env"' "$conf"
check "port in the safe-mode snippet" grep -q 'MDC_CODE_SERVER_PORT="8443"' /etc/supervisor/safe.d/code-server.conf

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
        MDC_CODE_SERVER_PORT=8443 MDC_CODE_SERVER_SECRETS_FILE='~/.secrets/code-server.env' "$launcher"
}
out="$(run_launcher)"

check "launcher binds the port" grep -q '^args=--bind-addr 0.0.0.0:8443 --auth password$' <<< "$out"
check "plain value loaded" grep -qx 'plain=abc' <<< "$out"
check "double quotes removed" grep -qx 'quoted=a b' <<< "$out"
check "nothing expanded" grep -qx 'single=$HOME' <<< "$out"
check "a line that is not KEY=VALUE is skipped and reported" grep -q 'skipped line 5' <<< "$out"
export out
check "values are printed only by the stand-in, not by the launcher" bash -c '[ "$(grep -c abc <<< "$out")" = 1 ]'
check "secrets file made owner-only" bash -c "[ \"\$(stat -c %a '$home/.secrets/code-server.env')\" = 600 ]"

rm "$home/.secrets/code-server.env"
check "missing secrets file still starts" bash -c "$(declare -f run_launcher); home='$home'; stub='$stub'; launcher='$launcher'; run_launcher | grep -q 'does not exist; starting without it'"

reportResults
