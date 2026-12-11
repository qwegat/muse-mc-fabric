#!/usr/bin/env bash
# Auto-recovery watchdog for local TCP relays, cloudflared, Fabric server, and world backups.
# Does nothing when state/DISABLED exists. Uses flock to prevent overlapping runs.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/common.sh
source "${SCRIPT_DIR}/common.sh"

mc_ensure_dirs
mc_is_disabled && exit 0

exec 9>"${MC_STATE_DIR}/.ensure.lock"
flock -n 9 || exit 0

now="$(date +%s)"
ENSURE_LOG="${MC_LOGS_DIR}/ensure-up.log"
SERVER_LOG="${MC_LOGS_DIR}/server.log"

# --- 1. boot_id reset detection (clears stale server_started & online.txt to prevent false WAKE) ---
boot_id="$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo 'unknown')"
prev_boot="$(cat "${MC_STATE_DIR}/boot_id" 2>/dev/null || echo '')"
if [ -n "${prev_boot}" ] && [ "${prev_boot}" != "${boot_id}" ]; then
  mc_log "${MC_LOGS_DIR}/vm-resets.log" "VM replacement detected boot_id: ${prev_boot} -> ${boot_id}"
  mc_log "${ENSURE_LOG}" "VM reset detected (${prev_boot} -> ${boot_id}); clearing server_started"
  rm -f "${MC_STATE_DIR}/server_started"
  : > "${MC_STATE_DIR}/online.txt" 2>/dev/null || true
fi
printf '%s\n' "${boot_id}" > "${MC_STATE_DIR}/boot_id"

# --- 2. Log missing proxy env variable names only (never print values) ---
missing_proxy=""
for v in http_proxy https_proxy HTTP_PROXY HTTPS_PROXY all_proxy ALL_PROXY; do
  [ -z "${!v:-}" ] && missing_proxy="${missing_proxy} ${v}"
done
if [ -n "${missing_proxy}" ]; then
  mc_log "${ENSURE_LOG}" "proxy env missing:${missing_proxy}"
fi

# --- 3. Generate runtime-hosts atomically from /etc/hosts + config/relays.conf ---
mc_generate_runtime_hosts "${RUNTIME_HOSTS_PATH}"

# --- 4. Ensure local TCP relays (socat -> egress proxy CONNECT) ---
start_relay() {
  local bind_addr="$1" local_port="$2" remote_host="$3" remote_port="$4"
  ss -ltn | grep -qF "${bind_addr}:${local_port} " && return 0
  nohup socat \
    "TCP-LISTEN:${local_port},bind=${bind_addr},fork,reuseaddr" \
    "PROXY:${EGRESS_PROXY_HOST}:${remote_host}:${remote_port},proxyport=${EGRESS_PROXY_PORT}" \
    >> "${MC_LOGS_DIR}/socat.log" 2>&1 9>&- &
  mc_log "${ENSURE_LOG}" "relay start ${bind_addr}:${local_port} -> ${remote_host}:${remote_port}"
}

while read -r bind_addr local_port remote_host remote_port; do
  start_relay "${bind_addr}" "${local_port}" "${remote_host}" "${remote_port}"
done < <(mc_read_relays)

# --- 5. Ensure cloudflared named tunnel ---
ready_json="$(curl -sf --noproxy '*' --max-time 5 "http://${CLOUDFLARED_METRICS_ADDR}/ready" 2>/dev/null || echo '')"
ready_conns="$(printf '%s' "${ready_json}" | grep -oE '"readyConnections":[0-9]+' | grep -oE '[0-9]+$' || echo 0)"
if [ "${ready_conns:-0}" -ge 1 ]; then
  rm -f "${MC_STATE_DIR}/cf_down_since"
else
  if [ ! -s "${CLOUDFLARED_TOKEN_FILE}" ]; then
    mc_log "${ENSURE_LOG}" "cloudflared token file missing or empty: ${CLOUDFLARED_TOKEN_FILE}"
    echo "WAKE cloudflared token file が未配置です (${CLOUDFLARED_TOKEN_FILE})"
  elif ! pgrep -f "${CLOUDFLARED_BIN} tunnel" >/dev/null 2>&1; then
    edge_args=()
    while read -r _bind _port rhost rport; do
      case "${rhost}" in
        *argotunnel.com) edge_args+=("--edge" "${rhost}:${rport}") ;;
      esac
    done < <(mc_read_relays)

    nohup unshare --mount bash -c '
      mount --bind "$1" /etc/hosts
      shift
      exec "$@"
    ' _ "${RUNTIME_HOSTS_PATH}" \
      "${CLOUDFLARED_BIN}" tunnel --no-autoupdate \
      --protocol "${CLOUDFLARED_PROTOCOL}" \
      --metrics "${CLOUDFLARED_METRICS_ADDR}" \
      "${edge_args[@]}" \
      run --token-file "${CLOUDFLARED_TOKEN_FILE}" \
      >> "${MC_LOGS_DIR}/cloudflared.log" 2>&1 9>&- &
    mc_log "${ENSURE_LOG}" "cloudflared start requested"
    printf '%s\n' "${now}" > "${MC_STATE_DIR}/cf_down_since"
  else
    cf_since="$(cat "${MC_STATE_DIR}/cf_down_since" 2>/dev/null || echo "${now}")"
    printf '%s\n' "${cf_since}" > "${MC_STATE_DIR}/cf_down_since"
    if [ $((now - cf_since)) -ge "${CLOUDFLARED_DOWN_TIMEOUT_SECS}" ]; then
      echo "WAKE cloudflared readyConnections=0 が ${CLOUDFLARED_DOWN_TIMEOUT_SECS}秒以上継続"
    fi
  fi
fi

# --- 6. Ensure Fabric server ---
JAVA_BIN="$(mc_java_bin)"
if ! pgrep -x java >/dev/null 2>&1; then
  # Auto-fallback if previous startup failed due to an incompatible/corrupt AOT cache
  if [ -s "${AOT_CACHE_PATH}" ] && [ -f "${SERVER_LOG}" ]; then
    if grep -qiE '(Unable to use AOT cache|Failed to load AOT|shared archive file|AOTCache.*error)' "${SERVER_LOG}" 2>/dev/null; then
      mv "${AOT_CACHE_PATH}" "${AOT_CACHE_PATH}.broken.${now}"
      mc_log "${ENSURE_LOG}" "Quarantined incompatible AOT cache; falling back to launch without -XX:AOTCache"
    fi
  fi

  started="$(cat "${MC_STATE_DIR}/server_started" 2>/dev/null || echo 0)"
  if [ "${started}" != "0" ] && [ $((now - started)) -ge "${SERVER_START_TIMEOUT_SECS}" ]; then
    echo "WAKE Fabricサーバーが起動後 ${SERVER_START_TIMEOUT_SECS}秒以内に定着していない"
  fi
  printf '%s\n' "${now}" > "${MC_STATE_DIR}/server_started"

  mc_build_jvm_opts true
  # Build safely quoted command string for tmux execution
  jvm_cmd_str=""
  for arg in "${MC_JVM_OPTS[@]}"; do
    jvm_cmd_str="${jvm_cmd_str} $(printf '%q' "${arg}")"
  done
  launch_cmd="unshare --mount bash -c $(printf '%q' "mount --bind \"${RUNTIME_HOSTS_PATH}\" /etc/hosts && env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY -u all_proxy -u ALL_PROXY $(printf '%q' "${JAVA_BIN}")${jvm_cmd_str} -cp \"fabric-libs/*\" net.fabricmc.loader.impl.launch.server.FabricServerLauncher nogui") 2>&1 | tee $(printf '%q' "${SERVER_LOG}")"

  tmux kill-session -t "${TMUX_SESSION}" 2>/dev/null || true
  tmux new-session -d -s "${TMUX_SESSION}" -c "${MC_RUNTIME_DIR}" "${launch_cmd}" 9>&-
  mc_log "${ENSURE_LOG}" "fabric server start requested"
fi

# --- 7. Periodic world backup (with save-on trap safety) ---
last_backup="$(cat "${MC_STATE_DIR}/last_backup" 2>/dev/null || echo 0)"
if [ $((now - last_backup)) -ge "${BACKUP_INTERVAL_SECS}" ] \
   && pgrep -x java >/dev/null 2>&1 \
   && [ -d "${MC_RUNTIME_DIR}/world" ] \
   && grep -q 'Done (' "${SERVER_LOG}" 2>/dev/null; then
  printf '%s\n' "${now}" > "${MC_STATE_DIR}/last_backup"
  (
    exec 8>"${MC_STATE_DIR}/.backup.lock"
    flock -n 8 || exit 0
    trap 'tmux send-keys -t "${TMUX_SESSION}" "save-on" Enter 2>/dev/null || true' EXIT
    tmux send-keys -t "${TMUX_SESSION}" 'save-off' Enter
    sleep 2
    tmux send-keys -t "${TMUX_SESSION}" 'save-all flush' Enter
    sleep 5
    tar -czf "${MC_BACKUPS_DIR}/world-$(date +%Y%m%d-%H%M%S).tar.gz" -C "${MC_RUNTIME_DIR}" world 2>/dev/null
    ls -t "${MC_BACKUPS_DIR}"/world-*.tar.gz 2>/dev/null | tail -n +$((BACKUP_KEEP_COUNT + 1)) | xargs -r rm -f
  ) >> "${ENSURE_LOG}" 2>&1 9>&- &
fi

exit 0
