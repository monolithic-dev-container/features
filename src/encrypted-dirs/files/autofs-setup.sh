#!/command/with-contenv bash
# shellcheck shell=bash
set -euo pipefail

# H1: If the kernel does not support autofs, skip initialization gracefully.
if ! grep -q autofs /proc/filesystems; then
  echo "WARNING: Kernel does not support autofs. crypt-mount must be managed manually." >&2
  exit 0
fi

WORKSPACE_DIR="/home/${UNAME}/${MDC_REPO_ROOT}"
DIRECT_MAP_FILE="/etc/auto.crypt-direct"

echo "Generating autofs direct map at $DIRECT_MAP_FILE..."
: > "$DIRECT_MAP_FILE"

# autofs の sanitize_path() は map key の各 byte を signed char として 32 と比較するため、
# 0x80 以上の byte（日本語などのマルチバイト文字）を含む key を無言で捨てる。
# key 全体を double quote で囲むとこの検査を通過する。double quote を含むパスは
# map 上で表現できないため、fail-loud で skip する。
find "$WORKSPACE_DIR" -name "*.plain" -prune -o -name "*.encrypted" -type d -print | sort | while IFS= read -r enc; do
    [ -z "$enc" ] && continue
    plain="${enc%.encrypted}.plain"
    if [[ "$plain" == *'"'* ]]; then
        echo "WARNING: skipping map entry (path contains a double quote): $plain" >&2
        continue
    fi
    enc_esc="${enc// /\\ }"
    echo "\"$plain\" -fstype=gocryptfs,allow_other :$enc_esc" >> "$DIRECT_MAP_FILE"
done

echo "Autofs map generation complete."
