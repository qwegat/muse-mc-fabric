#!/usr/bin/env bash
# Muse hook wrapper for Minecraft server auto-recovery.
# Recommended poll_interval_secs: 5
set -euo pipefail

# shellcheck source=/dev/null
source "${HATCH_HOOK_RUNTIME}"

HOOK_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -f "${HOOK_DIR}/../bin/common.sh" ]; then
  REPO_DIR="$(cd "${HOOK_DIR}/.." && pwd)"
else
  REPO_DIR="${MC_REPO_DIR:-/home/hatch/pdata/mc-fabric/repo}"
fi

# shellcheck source=bin/common.sh
source "${REPO_DIR}/bin/common.sh"

out="$("${REPO_DIR}/bin/ensure-up.sh" 2>&1 || true)"
if printf '%s' "${out}" | grep -q '^WAKE '; then
  reason="$(printf '%s' "${out}" | grep '^WAKE ' | head -n 1 | sed 's/^WAKE //')"
  mc_log "${MC_LOGS_DIR}/wakes.log" "ensure: ${reason}"
  wake "mc-ensure-up: ${reason}" '{}'
else
  silent "mc-ensure-up ok" '{}'
fi
