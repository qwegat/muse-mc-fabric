#!/usr/bin/env bash
# Optional VM lifetime experiment state machine (E1-E5).
# Isolated from main runtime; requires explicit activation via ${MC_STATE_DIR}/experiment/active.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=bin/common.sh
source "${REPO_DIR}/bin/common.sh"

mc_ensure_dirs
EXP="${MC_STATE_DIR}/experiment"
mkdir -p "${EXP}"
[ -f "${EXP}/active" ] || exit 0

now="$(date +%s)"
phase="$(cat "${EXP}/phase" 2>/dev/null || echo night)"
cond="$(cat "${EXP}/condition" 2>/dev/null || echo E1)"
started="$(cat "${EXP}/cond_started" 2>/dev/null || echo "${now}")"
boot="$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || echo 'unknown')"
last_boot="$(cat "${EXP}/last_boot" 2>/dev/null || echo "${boot}")"
resets="$(cat "${EXP}/cond_resets" 2>/dev/null || echo 0)"

if [ "${boot}" != "${last_boot}" ]; then
  : > "${MC_STATE_DIR}/online.txt" 2>/dev/null || true
  resets=$((resets + 1))
  printf '%s\n' "${resets}" > "${EXP}/cond_resets"
  printf '%s %s %s reset#%s\n' "${now}" "${phase}" "${cond}" "${resets}" >> "${EXP}/events.log"
fi
printf '%s\n' "${boot}" > "${EXP}/last_boot"

CONFIG_FILE="${REPO_DIR}/config/config.env"
PROPS_FILE="${MC_RUNTIME_DIR}/server.properties"

set_config_kv() {
  local key="$1" val="$2"
  [ -f "${CONFIG_FILE}" ] || cp "${REPO_DIR}/config/config.env.example" "${CONFIG_FILE}"
  if grep -qE "^${key}=" "${CONFIG_FILE}"; then
    sed -i "s|^${key}=.*|${key}=\"${val}\"|" "${CONFIG_FILE}"
  else
    printf '%s="%s"\n' "${key}" "${val}" >> "${CONFIG_FILE}"
  fi
}

apply_condition() {
  local c="$1"
  printf '%s\n' "${c}" > "${EXP}/condition"
  printf '%s\n' "${now}" > "${EXP}/cond_started"
  printf '0\n' > "${EXP}/cond_resets"
  printf '%s %s apply %s\n' "${now}" "${phase}" "${c}" >> "${EXP}/events.log"

  [ -f "${PROPS_FILE}" ] && sed -i 's/^white-list=.*/white-list=true/' "${PROPS_FILE}"
  touch "${MC_STATE_DIR}/AI_DISABLED"

  case "${c}" in
    E1)
      touch "${MC_STATE_DIR}/DISABLED"
      pkill -x socat 2>/dev/null || true
      pkill -f "${CLOUDFLARED_BIN}" 2>/dev/null || true
      ;;
    E2|E3|E4|E5)
      if [ -f "${PROPS_FILE}" ]; then
        if [ "${c}" = "E2" ] || [ "${c}" = "E5" ]; then
          sed -i 's/^pause-when-empty-seconds=.*/pause-when-empty-seconds=-1/' "${PROPS_FILE}"
        else
          sed -i 's/^pause-when-empty-seconds=.*/pause-when-empty-seconds=60/' "${PROPS_FILE}"
        fi
      fi
      if [ "${c}" = "E4" ]; then
        set_config_kv "JVM_TIERED_STOP_LEVEL" ""
        set_config_kv "AOT_CACHE_PATH" "${MC_RUNTIME_DIR}/app-e4.aot"
      else
        set_config_kv "JVM_TIERED_STOP_LEVEL" "1"
        set_config_kv "AOT_CACHE_PATH" "${MC_RUNTIME_DIR}/app.aot"
      fi
      touch "${MC_STATE_DIR}/DISABLED"
      tmux send-keys -t "${TMUX_SESSION}" 'stop' Enter 2>/dev/null || true
      ( sleep 25; rm -f "${MC_STATE_DIR}/DISABLED" ) >/dev/null 2>&1 9>&- &
      ;;
  esac
}

finish_phase() {
  [ -f "${PROPS_FILE}" ] && sed -i 's/^pause-when-empty-seconds=.*/pause-when-empty-seconds=-1/' "${PROPS_FILE}"
  set_config_kv "JVM_TIERED_STOP_LEVEL" "1"
  set_config_kv "AOT_CACHE_PATH" "${MC_RUNTIME_DIR}/app.aot"
  touch "${MC_STATE_DIR}/DISABLED"
  tmux send-keys -t "${TMUX_SESSION}" 'stop' Enter 2>/dev/null || true
  pkill -x socat 2>/dev/null || true
  pkill -f "${CLOUDFLARED_BIN}" 2>/dev/null || true
  printf '%s %s finished\n' "${now}" "${phase}" >> "${EXP}/events.log"
}

if [ "${phase}" = "wait_day" ]; then
  sched="$(cat "${EXP}/day_start_epoch" 2>/dev/null || echo 0)"
  if [ "${now}" -ge "${sched}" ]; then
    printf 'day\n' > "${EXP}/phase"
    phase="day"
    apply_condition E2
  fi
  exit 0
fi

# Switch condition after 45 min or 4 VM resets
if [ $((now - started)) -ge 2700 ] || [ "${resets}" -ge 4 ]; then
  if [ "${phase}" = "night" ]; then
    case "${cond}" in
      E1) apply_condition E2 ;;
      E2) apply_condition E3 ;;
      E3) apply_condition E4 ;;
      E4) apply_condition E5 ;;
      E5)
        finish_phase
        printf 'wait_day\n' > "${EXP}/phase"
        python3 - <<'PYEOF' > "${EXP}/day_start_epoch"
import datetime
tz = datetime.timezone(datetime.timedelta(hours=9))
n = datetime.datetime.now(tz)
t = n.replace(hour=13, minute=0, second=0, microsecond=0)
if t <= n:
    t += datetime.timedelta(days=1)
print(int(t.timestamp()))
PYEOF
        echo "WAKE_EXPERIMENT_NIGHT_DONE"
        ;;
    esac
  else
    case "${cond}" in
      E2) apply_condition E3 ;;
      E3)
        finish_phase
        rm -f "${EXP}/active"
        printf 'done\n' > "${EXP}/phase"
        echo "WAKE_EXPERIMENT_ALL_DONE"
        ;;
    esac
  fi
fi

exit 0
