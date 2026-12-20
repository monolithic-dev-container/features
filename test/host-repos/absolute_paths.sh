#!/bin/bash
# mountsFile and refreshScript as absolute paths.
set -e

# shellcheck source=/dev/null
source dev-container-features-test-lib

wire=/usr/local/share/mdc-features/host-repos/wire.sh
check "absolute mounts file kept as it is" grep -q "resolve '/etc/mdc-repos/mounts.json'" "$wire"
check "absolute refresh script kept as it is" grep -q "resolve '/etc/mdc-repos/refresh.sh'" "$wire"

reportResults
