#!/usr/bin/env bash
#
# crypt-mount-reaper: 使われなくなった gocryptfs のマウントを一定間隔で回収する。
#
# 背景:
#   DevContainer の中では、*.plain を開くと autofs が gocryptfs をマウントする
#   （/etc/auto.crypt-direct、--timeout=300）。ところが gocryptfs が覆った .plain は
#   autofs の期限切れ判定で外れないことがある。外れないと、リポジトリ全体を走査する
#   ツール（grep -r、エディタの索引など）が 1 回動いただけで多数のマウントが残り、
#   gocryptfs のプロセスとスレッドがコンテナのプロセス数の上限を食い続ける。
#
# やること（INTERVAL 秒ごと）:
#   1. gocryptfs のマウントが 1 件も無ければ何もしない
#   2. 応答しない gocryptfs デーモンを先に止める
#      （無応答のデーモンがあると、automount 自身の umount(2) が戻らなくなり、
#        以後すべてのマウント要求が止まるため）
#   3. automount へ SIGUSR1 を送り、使われていないマウントの解除を強制させる
#      （使用中のマウントは umount(2) が EBUSY で断るので残る。外れたものは次に
#        開いたときに autofs がまたマウントするので、失うのはマウントだけで内容ではない）
#
# root で動かす（supervisord の program 定義で user=root）。
set -euo pipefail

INTERVAL="${CRYPT_REAP_INTERVAL_SECONDS:-300}"
PROBE_TIMEOUT="${CRYPT_REAP_PROBE_TIMEOUT_SECONDS:-2}"
LOG_FILE="${CRYPT_REAP_LOG_FILE:-/var/log/crypt-mount-ceiling.log}"

if ! [[ "$INTERVAL" =~ ^[0-9]+$ ]] || [ "$INTERVAL" -lt 30 ]; then
  echo "ERROR: CRYPT_REAP_INTERVAL_SECONDS must be an integer >= 30 (got: ${INTERVAL})" >&2
  exit 1
fi

timestamp() { date -u +%Y-%m-%dT%H:%M:%SZ; }

count_mounts() {
  grep -c ' - fuse\.gocryptfs ' /proc/self/mountinfo 2>/dev/null || true
}

# gocryptfs の各プロセスについて、マウント先のファイル名一覧を読み、PROBE_TIMEOUT 秒以内に
# 返らなければ無応答とみなして SIGKILL する。名前の一覧を読むだけなので、使用中の
# マウントを外すことはない。stat ではなく一覧を読むのは、マウント先そのものの属性は
# カーネルがキャッシュしていて、デーモンが止まっていても stat が返ることがあるため。FUSE はサーバー側のプロセスが消えると
# カーネルがマウントを切り離すので、umount の完了を待つ必要はない。
# 一覧の読み取りを裏で走らせ、PROBE_TIMEOUT 秒のあいだ終わるのを待つ。
# timeout コマンドは使わない。無応答の FUSE で読み取りが割り込み不能の待ち（D 状態）に
# 入ると、SIGKILL でも止まらず、timeout 自身がその終了を待って戻らなくなるため。
# 終わらなかった読み取りは放っておく（デーモンを止めればカーネルが待ちを解く）。
probe_answers() {
  local mp="$1" probe_pid waited=0 limit=$((PROBE_TIMEOUT * 5))
  ls -f -- "$mp" >/dev/null 2>&1 &
  probe_pid=$!
  while [ "$waited" -lt "$limit" ]; do
    if ! kill -0 "$probe_pid" 2>/dev/null; then
      wait "$probe_pid" 2>/dev/null || true
      return 0
    fi
    sleep 0.2
    waited=$((waited + 1))
  done
  return 1
}

# マウント元（暗号文のディレクトリ）から、そのマウントを担う gocryptfs のプロセスを探す。
# gocryptfs は起動後に作業ディレクトリを / へ移すので、相対パスで起動されたものは
# cmdline の引数だけでは絶対パスにできない。mountinfo のマウント元は絶対パスなので、
# 引数が絶対パスなら一致、相対パスなら末尾一致で照合する。
pids_for_cipherdir() {
  local src="$1" pid arg
  for pid in $(pgrep -x gocryptfs 2>/dev/null || true); do
    [ -r "/proc/${pid}/cmdline" ] || continue
    arg="$(tr '\0' '\n' < "/proc/${pid}/cmdline" 2>/dev/null | grep '\.encrypted/\{0,1\}$' | tail -n 1 || true)"
    arg="${arg%/}"
    [ -n "$arg" ] || continue
    case "$arg" in
      /*) [ "$arg" = "$src" ] && echo "$pid" ;;
      *) [[ "$src" == */"$arg" || "$src" == "$arg" ]] && echo "$pid" ;;
    esac
  done
}

kill_unresponsive_daemons() {
  local mp src pid
  # mountinfo の 5 列目がマウント先、" - " の 2 つ後ろがマウント元
  while read -r mp src; do
    [ -n "$mp" ] && [ -n "$src" ] || continue
    probe_answers "$mp" && continue
    for pid in $(pids_for_cipherdir "$src"); do
      printf '%s crypt-mount-reaper: gocryptfs pid=%s mp=%s did not answer a directory listing within %ss; killing it\n' \
        "$(timestamp)" "$pid" "$mp" "$PROBE_TIMEOUT" | tee -a "$LOG_FILE" >&2 || true
      kill -9 "$pid" 2>/dev/null || true
    done
  done < <(awk '/ - fuse\.gocryptfs / { for (i = 7; i <= NF; i++) if ($i == "-") { print $5, $(i + 2); break } }' \
             /proc/self/mountinfo 2>/dev/null)
}

echo "$(timestamp) crypt-mount-reaper started (interval ${INTERVAL}s)"

while true; do
  sleep "$INTERVAL"

  # autofs が動いていなければ、手で付けたマウント（gocryptfs -idle で自分で外れる）しか無い
  pgrep -x automount >/dev/null 2>&1 || continue

  before="$(count_mounts)"
  [ "${before:-0}" -gt 0 ] || continue

  kill_unresponsive_daemons
  pkill -USR1 -x automount || true

  # 強制解除は非同期に進むので、少し待ってから数え直す
  sleep 5
  after="$(count_mounts)"
  echo "$(timestamp) reaped gocryptfs mounts: ${before} -> ${after}"
done
