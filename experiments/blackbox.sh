#!/usr/bin/env bash
# Optional VM telemetry logger (one line per invocation). Isolated from main server hooks.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=bin/common.sh
source "${REPO_DIR}/bin/common.sh"

mc_ensure_dirs
EXP_DIR="${MC_STATE_DIR}/experiment"
LOG="${MC_LOGS_DIR}/blackbox.log"

if [ -f "${LOG}" ] && [ "$(stat -c %s "${LOG}")" -gt 10485760 ]; then
  mv "${LOG}" "${LOG}.1"
fi

epoch="$(date +%s)"
boot="$(cut -c1-8 /proc/sys/kernel/random/boot_id 2>/dev/null || echo 'unknown')"
avail="$(awk '/MemAvailable/{print $2}' /proc/meminfo 2>/dev/null || echo '-')"
load="$(cut -d' ' -f1 /proc/loadavg 2>/dev/null || echo '-')"
psi_cpu="$(awk '/^some/{print $2}' /proc/pressure/cpu 2>/dev/null | cut -d= -f2 || true)"
psi_mem="$(awk '/^some/{print $2}' /proc/pressure/memory 2>/dev/null | cut -d= -f2 || true)"
psi_io="$(awk '/^some/{print $2}' /proc/pressure/io 2>/dev/null | cut -d= -f2 || true)"

oom="-"
oomkill="-"
for f in /sys/fs/cgroup/memory.events /sys/fs/cgroup/unified/memory.events; do
  if [ -r "${f}" ]; then
    oom="$(awk '$1=="oom"{print $2}' "${f}" 2>/dev/null || echo '-')"
    oomkill="$(awk '$1=="oom_kill"{print $2}' "${f}" 2>/dev/null || echo '-')"
    break
  fi
done

jpid="$(pgrep -x java | head -n 1 || true)"
if [ -n "${jpid}" ]; then
  jrss="$(awk '/VmRSS/{print $2}' "/proc/${jpid}/status" 2>/dev/null || echo '-')"
  jcpu="$(ps -o %cpu= -p "${jpid}" 2>/dev/null | tr -d ' ' || echo '-')"
  online="$(grep -c . "${MC_STATE_DIR}/online.txt" 2>/dev/null || echo 0)"
else
  jrss="-"
  jcpu="-"
  online=0
fi

cond="$(cat "${EXP_DIR}/condition" 2>/dev/null || echo none)"
printf '%s %s avail_kb=%s load=%s psi_cpu=%s psi_mem=%s psi_io=%s oom=%s oom_kill=%s java_rss_kb=%s java_cpu=%s online=%s cond=%s\n' \
  "${epoch}" "${boot}" "${avail}" "${load}" "${psi_cpu:--}" "${psi_mem:--}" "${psi_io:--}" \
  "${oom}" "${oomkill}" "${jrss}" "${jcpu}" "${online}" "${cond}" >> "${LOG}"

exit 0
