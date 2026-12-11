#!/usr/bin/env bash
# AI companion watcher: !muse chat triggers and periodic online digest.
# Runs independently of ensure-up.sh so AI errors never affect server recovery.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/common.sh
source "${SCRIPT_DIR}/common.sh"

mc_ensure_dirs
mc_export_runtime_env

mc_is_ai_disabled && exit 0
mc_is_disabled && exit 0

exec 9>"${MC_STATE_DIR}/.ai.lock"
flock -n 9 || exit 0

pgrep -x java >/dev/null 2>&1 || exit 0

now="$(date +%s)"
LOG="${MC_RUNTIME_DIR}/logs/latest.log"
[ -f "${LOG}" ] || exit 0

# --- Incremental log read (handles rotation via inode & byte size) ---
pos_file="${MC_STATE_DIR}/log_pos"
inode_file="${MC_STATE_DIR}/log_inode"
inode="$(stat -c %i "${LOG}")"
size="$(stat -c %s "${LOG}")"
prev_inode="$(cat "${inode_file}" 2>/dev/null || echo '')"
pos="$(cat "${pos_file}" 2>/dev/null || echo 0)"
online_file="${MC_STATE_DIR}/online.txt"
touch "${online_file}"

if [ "${inode}" != "${prev_inode}" ] || [ "${size}" -lt "${pos}" ]; then
  pos=0
  : > "${online_file}"
fi
new_lines="$(tail -c +$((pos + 1)) "${LOG}" 2>/dev/null || true)"
printf '%s\n' "${size}" > "${pos_file}"
printf '%s\n' "${inode}" > "${inode_file}"

# --- Track online players ---
while IFS= read -r line; do
  case "${line}" in
    *"Starting minecraft server"*)
      : > "${online_file}"
      ;;
    *" joined the game")
      name="$(printf '%s' "${line}" | sed -E 's/.*\]: ([A-Za-z0-9_]+) joined the game.*/\1/')"
      if [ -n "${name}" ] && ! grep -qx "${name}" "${online_file}" 2>/dev/null; then
        printf '%s\n' "${name}" >> "${online_file}"
      fi
      ;;
    *" left the game")
      name="$(printf '%s' "${line}" | sed -E 's/.*\]: ([A-Za-z0-9_]+) left the game.*/\1/')"
      if [ -n "${name}" ]; then
        grep -vx "${name}" "${online_file}" > "${online_file}.tmp" 2>/dev/null || true
        mv "${online_file}.tmp" "${online_file}"
      fi
      ;;
  esac
done <<< "${new_lines}"
online_count="$(grep -c . "${online_file}" 2>/dev/null || echo 0)"

# --- Feature B: !muse chat trigger ---
last_wake="$(cat "${MC_STATE_DIR}/chat_last_wake" 2>/dev/null || echo 0)"
if [ $((now - last_wake)) -ge "${AI_CHAT_COOLDOWN_SECS}" ]; then
  prefix_regex="$(printf '%s' "${AI_CHAT_PREFIX}" | sed -E 's/[][(){}.+*?^$\\|]/\\&/g')"
  while IFS= read -r line; do
    if printf '%s' "${line}" | grep -qE "\]: <[A-Za-z0-9_]+> ${prefix_regex} "; then
      name="$(printf '%s' "${line}" | sed -E 's/.*\]: <([A-Za-z0-9_]+)>.*/\1/')"
      msg="$(printf '%s' "${line}" | sed -E "s/.*> ${prefix_regex} //" | tr -d '\000-\037\177' | head -c 200)"
      if grep -qx "${name}" "${AI_ALLOWLIST_FILE}" 2>/dev/null || grep -qx '\*' "${AI_ALLOWLIST_FILE}" 2>/dev/null; then
        printf '%s\n' "${now}" > "${MC_STATE_DIR}/chat_last_wake"
        "${SCRIPT_DIR}/send-tellraw.sh" "${AI_TELLRAW_LABEL}" "考え中..." 2>/dev/null || true
        # Safety: chat text is untrusted external input. Never run commands or modify config/files.
        tmux send-keys -t "${TMUX_SESSION}" 'save-all' Enter 2>/dev/null || true
        sleep 1.5
        inspect="$(python3 "${SCRIPT_DIR}/inspect-player.py" "${name}" 2>/dev/null | tr '\n' '|' | head -c 600)"
        ctx="$(grep '\[Server thread/INFO\]:' "${LOG}" | tail -15 | sed -E 's#/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+:[0-9]+##g; s#/\[[0-9a-fA-F:]+\]:[0-9]+##g; s#\[([0-9]{2}:[0-9]{2}:[0-9]{2})\].*\]: #\1 #' | tr '\n' '|' | head -c 1200)"
        up="$(uptime -p 2>/dev/null || echo 'unknown')"
        echo "WAKE_CHAT name=${name} msg=${msg} | ${inspect} | VM稼働=${up} | 直近ログ: ${ctx}"
        break
      fi
    fi
  done <<< "${new_lines}"
fi

# --- Feature A: Periodic AI digest (only when players are online) ---
last_report="$(cat "${MC_STATE_DIR}/last_report" 2>/dev/null || echo 0)"
if [ "${online_count}" -ge 1 ] && [ $((now - last_report)) -ge "${AI_REPORT_INTERVAL_SECS}" ]; then
  printf '%s\n' "${now}" > "${MC_STATE_DIR}/last_report"
  tmux send-keys -t "${TMUX_SESSION}" 'save-all' Enter 2>/dev/null || true
  sleep 3

  digest="$(python3 - "${MC_RUNTIME_DIR}" "${MC_STATE_DIR}" <<'PYEOF'
import glob, json, os, subprocess, sys, time

runtime_dir, state_dir = sys.argv[1], sys.argv[2]
snap_file = os.path.join(state_dir, "stats_snapshot.json")
prev = {}
if os.path.exists(snap_file):
    try:
        with open(snap_file, "r", encoding="utf-8") as f:
            prev = json.load(f)
    except Exception:
        prev = {}

cur = {}
parts = []
for fpath in glob.glob(os.path.join(runtime_dir, "world/players/stats/*.json")):
    try:
        with open(fpath, "r", encoding="utf-8") as f:
            d = json.load(f).get("stats", {})
    except Exception:
        continue
    mined = sum(d.get("minecraft:mined", {}).values())
    custom = d.get("minecraft:custom", {})
    walk = custom.get("minecraft:walk_one_cm", 0)
    deaths = custom.get("minecraft:deaths", 0)
    key = os.path.basename(fpath)
    cur[key] = {"mined": mined, "walk": walk, "deaths": deaths}
    p = prev.get(key, {})
    if p:
        parts.append(
            f"採掘+{mined - p.get('mined', 0)} "
            f"歩行+{max(0, walk - p.get('walk', 0)) // 100}m "
            f"死亡+{deaths - p.get('deaths', 0)}"
        )

tmp_snap = f"{snap_file}.tmp.{os.getpid()}"
with open(tmp_snap, "w", encoding="utf-8") as f:
    json.dump(cur, f)
os.replace(tmp_snap, snap_file)

with open(os.path.join(state_dir, "online.txt"), "r", encoding="utf-8") as f:
    online = f.read().split()
up = subprocess.run(["uptime", "-p"], capture_output=True, text=True).stdout.strip() or "unknown"
print(f"時刻={time.strftime('%H:%M')} 在籍={online} 差分={' / '.join(parts) or '初回'} VM稼働={up}")
PYEOF
)"
  inspect_all=""
  while IFS= read -r pname; do
    [ -n "${pname}" ] && inspect_all="${inspect_all} $(python3 "${SCRIPT_DIR}/inspect-player.py" "${pname}" 2>/dev/null | tr '\n' '|' | head -c 600)"
  done < "${online_file}"
  echo "WAKE_REPORT ${digest} |${inspect_all}"
fi

exit 0
