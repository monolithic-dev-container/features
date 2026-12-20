#!/bin/bash
# hostSocket /run/host/docker.sock.
set -e

# shellcheck source=/dev/null
source dev-container-features-test-lib

check "host socket option in the relay" grep -qx 'HOST_SOCK="/run/host/docker.sock"' /etc/s6-overlay/s6-rc.d/docker-sock-proxy/run

reportResults
