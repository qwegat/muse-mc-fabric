#!/usr/bin/env bash
# Generate Leyden AOT cache (app.aot) using the exact production JVM flags.
# Tries Java 25 one-step (-XX:AOTCacheOutput) first, then falls back to two-step
# (-XX:AOTMode=record + -XX:AOTMode=create). Cleans up gracefully on failure.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/common.sh
source "${SCRIPT_DIR}/common.sh"

ALLOW_FAIL=false
TIMEOUT_SECS="${AOT_TRAIN_TIMEOUT_SECS:-120}"

while [ $# -gt 0 ]; do
  case "$1" in
    --allow-fail) ALLOW_FAIL=true ;;
    --timeout) shift; TIMEOUT_SECS="${1:-120}" ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
  shift
done

JAVA_BIN="$(mc_java_bin)"
if [ ! -x "${JAVA_BIN}" ]; then
  echo "[build-aot] Java binary not found: ${JAVA_BIN}" >&2
  [ "${ALLOW_FAIL}" = "true" ] && exit 0 || exit 1
fi

if pgrep -x java >/dev/null 2>&1; then
  echo "[build-aot] Another java process is running; stop the server before regenerating app.aot" >&2
  [ "${ALLOW_FAIL}" = "true" ] && exit 0 || exit 1
fi

if [ ! -d "${MC_RUNTIME_DIR}/fabric-libs" ] || ! find "${MC_RUNTIME_DIR}/fabric-libs" -maxdepth 1 -name '*.jar' | grep -q .; then
  echo "[build-aot] fabric-libs/ not populated under ${MC_RUNTIME_DIR}" >&2
  [ "${ALLOW_FAIL}" = "true" ] && exit 0 || exit 1
fi

mc_ensure_dirs
mc_generate_runtime_hosts "${RUNTIME_HOSTS_PATH}"
mc_build_jvm_opts false

AOT_TMP="${AOT_CACHE_PATH}.tmp.$$"
AOT_CONF="${MC_STATE_DIR}/app.aotconf.tmp.$$"
TRAIN_LOG="${MC_LOGS_DIR}/aot-train.log"
FIFO_IN="${MC_STATE_DIR}/.aot-stdin.$$"

cleanup() {
  rm -f "${AOT_TMP}" "${AOT_CONF}" "${FIFO_IN}"
}
trap cleanup EXIT

run_training_to_done() {
  local extra_flags=("$@")
  : > "${TRAIN_LOG}"
  rm -f "${FIFO_IN}"
  mkfifo "${FIFO_IN}"

  # Keep FIFO open for writing so Java does not see immediate EOF before Done
  exec 7<>"${FIFO_IN}"

  local rc=0
  (
    cd "${MC_RUNTIME_DIR}"
    if unshare --mount true 2>/dev/null; then
      unshare --mount bash -c '
        mount --bind "$1" /etc/hosts
        shift
        exec env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u all_proxy -u ALL_PROXY "$@"
      ' _ "${RUNTIME_HOSTS_PATH}" "${JAVA_BIN}" "${MC_JVM_OPTS[@]}" "${extra_flags[@]}" -cp "fabric-libs/*" net.fabricmc.loader.impl.launch.server.FabricServerLauncher nogui
    else
      env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u all_proxy -u ALL_PROXY \
        "${JAVA_BIN}" "${MC_JVM_OPTS[@]}" "${extra_flags[@]}" -cp "fabric-libs/*" net.fabricmc.loader.impl.launch.server.FabricServerLauncher nogui
    fi
  ) <&7 > "${TRAIN_LOG}" 2>&1 &
  local jpid=$!

  local elapsed=0
  local saw_done=false
  while kill -0 "${jpid}" 2>/dev/null; do
    if grep -q 'Done (' "${TRAIN_LOG}" 2>/dev/null; then
      saw_done=true
      break
    fi
    if [ "${elapsed}" -ge "${TIMEOUT_SECS}" ]; then
      echo "[build-aot] Training timed out after ${TIMEOUT_SECS}s" >&2
      break
    fi
    sleep 1
    elapsed=$((elapsed + 1))
  done

  if [ "${saw_done}" = "true" ]; then
    printf 'stop\n' >&7 || true
  elif kill -0 "${jpid}" 2>/dev/null; then
    kill -TERM "${jpid}" 2>/dev/null || true
  fi

  exec 7>&-
  wait "${jpid}" || rc=$?

  if [ "${saw_done}" = "true" ] && [ "${rc}" -eq 0 ]; then
    return 0
  fi
  return 1
}

echo "[build-aot] Attempting one-step AOT generation (-XX:AOTCacheOutput)"
if run_training_to_done "-XX:AOTCacheOutput=${AOT_TMP}" && [ -s "${AOT_TMP}" ]; then
  mv "${AOT_TMP}" "${AOT_CACHE_PATH}"
  echo "[build-aot] Generated ${AOT_CACHE_PATH} via one-step mode ($(du -h "${AOT_CACHE_PATH}" | awk '{print $1}'))"
  exit 0
fi

rm -f "${AOT_TMP}"
echo "[build-aot] One-step mode failed or unsupported; falling back to two-step AOTMode=record/create"

if run_training_to_done "-XX:AOTMode=record" "-XX:AOTConfiguration=${AOT_CONF}" && [ -s "${AOT_CONF}" ]; then
  if (
    cd "${MC_RUNTIME_DIR}"
    env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u all_proxy -u ALL_PROXY \
      "${JAVA_BIN}" "${MC_JVM_OPTS[@]}" \
      "-XX:AOTMode=create" "-XX:AOTConfiguration=${AOT_CONF}" "-XX:AOTCache=${AOT_TMP}" \
      -cp "fabric-libs/*" net.fabricmc.loader.impl.launch.server.FabricServerLauncher nogui >> "${TRAIN_LOG}" 2>&1
  ) && [ -s "${AOT_TMP}" ]; then
    mv "${AOT_TMP}" "${AOT_CACHE_PATH}"
    echo "[build-aot] Generated ${AOT_CACHE_PATH} via two-step mode ($(du -h "${AOT_CACHE_PATH}" | awk '{print $1}'))"
    exit 0
  fi
fi

echo "[build-aot][WARN] AOT cache generation failed; server will run without -XX:AOTCache. See ${TRAIN_LOG}" >&2
rm -f "${AOT_TMP}" "${AOT_CONF}"
[ "${ALLOW_FAIL}" = "true" ] && exit 0 || exit 1
