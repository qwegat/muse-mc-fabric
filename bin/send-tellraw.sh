#!/usr/bin/env bash
# Safe in-game chat sender via tellraw @a.
# Usage: send-tellraw.sh "<label>" "<text>"
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/common.sh
source "${SCRIPT_DIR}/common.sh"

LABEL="${1:-${AI_TELLRAW_LABEL}}"
TEXT="${2:-}"

[ -n "${TEXT}" ] || exit 0
tmux has-session -t "${TMUX_SESSION}" 2>/dev/null || {
  echo "tmux session '${TMUX_SESSION}' not running" >&2
  exit 1
}

python3 - "${TMUX_SESSION}" "${LABEL}" "${TEXT}" <<'PYEOF'
import json, re, subprocess, sys

session, label, text = sys.argv[1], sys.argv[2], sys.argv[3]
# Strip control characters and newlines, enforce 200-char cap on text and 30-char cap on label
label = re.sub(r"[\x00-\x1f\x7f]", " ", label).strip()[:30]
text = re.sub(r"[\x00-\x1f\x7f]", " ", text).strip()[:200]
if not text:
    sys.exit(0)

payload = {"text": f"{label} {text}", "color": "aqua"}
cmd = "tellraw @a " + json.dumps(payload, ensure_ascii=False)
subprocess.run(["tmux", "send-keys", "-t", session, cmd, "Enter"], check=True)
PYEOF
