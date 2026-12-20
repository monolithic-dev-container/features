#!/bin/bash
# Default options. Runs inside a container built from the base image with this
# Feature installed (devcontainer features test).
set -e

# shellcheck source=/dev/null
source dev-container-features-test-lib

as_root() { if [ "$(id -u)" = 0 ]; then "$@"; else sudo "$@"; fi; }

run=/etc/s6-overlay/s6-rc.d/docker-sock-proxy/run

check "docker CLI" docker --version
check "compose plugin" docker compose version
check "buildx plugin" docker buildx version
check "socat" command -v socat
check "s6 service is a longrun" grep -qx longrun /etc/s6-overlay/s6-rc.d/docker-sock-proxy/type
check "s6 service is in the user bundle" test -f /etc/s6-overlay/s6-rc.d/user/contents.d/docker-sock-proxy
check "relay script is executable" test -x "$run"
check "default host socket in the relay" grep -qx 'HOST_SOCK="/var/run/docker-host.sock"' "$run"
check "docker group exists" getent group docker
check "the base image's user is in the docker group" bash -c 'id -nG mdc | tr " " "\n" | grep -qx docker'

# A stand-in for the host's Docker daemon: answers every connection with one
# HTTP response. The relay must pass it through /var/run/docker.sock.
work="$(mktemp -d)"
as_root rm -f /var/run/docker-host.sock /var/run/docker.sock
cat > "$work/host.py" <<'PY'
import os, socketserver
from http.server import BaseHTTPRequestHandler

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        body = b"from-host"
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def address_string(self):
        return "host-socket"

class Server(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
    daemon_threads = True

path = "/var/run/docker-host.sock"
server = Server(path, Handler)
os.chmod(path, 0o600)
server.serve_forever()
PY
as_root /usr/bin/python3 "$work/host.py" > "$work/host.log" 2>&1 &
for _ in $(seq 1 50); do [ -S /var/run/docker-host.sock ] && break; sleep 0.1; done
as_root "$run" > "$work/relay.log" 2>&1 &
for _ in $(seq 1 50); do [ -S /var/run/docker.sock ] && break; sleep 0.1; done

check "relay listens on /var/run/docker.sock" test -S /var/run/docker.sock
check "relayed socket is owned by root:docker" bash -c '[ "$(stat -c %U:%G /var/run/docker.sock)" = root:docker ]'
check "relayed socket is 0660" bash -c '[ "$(stat -c %a /var/run/docker.sock)" = 660 ]'
check "a request reaches the host socket through the relay" bash -c 'as_root() { if [ "$(id -u)" = 0 ]; then "$@"; else sudo "$@"; fi; }; as_root curl -fsS --unix-socket /var/run/docker.sock http://localhost/_ping | grep -qx from-host'
check "a member of the docker group can use the relayed socket" bash -c 'as_root() { if [ "$(id -u)" = 0 ]; then "$@"; else sudo "$@"; fi; }; as_root su -s /bin/bash mdc -c "curl -fsS --unix-socket /var/run/docker.sock http://localhost/_ping" | grep -qx from-host'

as_root pkill -f 'UNIX-LISTEN:/var/run/docker.sock' || true
as_root pkill -f "$work/host.py" || true
as_root rm -f /var/run/docker-host.sock /var/run/docker.sock

# Without a host socket, the relay waits instead of exiting.
as_root timeout 2 "$run" > "$work/wait.log" 2>&1 && status=0 || status=$?
export status
check "without a host socket the relay keeps running (stopped by timeout)" bash -c '[ "$status" = 124 ]'

reportResults
