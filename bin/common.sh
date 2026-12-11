#!/usr/bin/env bash
# Common configuration loader and shared helpers for muse-mc-fabric.
# Sourced by install.sh, bin/*.sh, hooks/*.sh, and experiments/*.sh.

if [ -n "${_MC_COMMON_LOADED:-}" ]; then
  return 0
fi
_MC_COMMON_LOADED=1

# Resolve repository root relative to bin/common.sh
MC_COMMON_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="${REPO_DIR:-$(cd "${MC_COMMON_DIR}/.." && pwd)}"

# Load pinned versions if present
if [ -f "${REPO_DIR}/versions.env" ]; then
  # shellcheck source=/dev/null
  source "${REPO_DIR}/versions.env"
fi

# Load user configuration overrides if present
MC_CONFIG_FILE="${MC_CONFIG_FILE:-${REPO_DIR}/config/config.env}"
if [ -f "${MC_CONFIG_FILE}" ]; then
  # shellcheck source=/dev/null
  source "${MC_CONFIG_FILE}"
fi

# --- Default Paths (separated code / runtime / jdk / secrets / state / logs) ---
MC_BASE_DIR="${MC_BASE_DIR:-/home/hatch/pdata/mc-fabric}"
MC_REPO_DIR="${MC_REPO_DIR:-${MC_BASE_DIR}/repo}"
MC_RUNTIME_DIR="${MC_RUNTIME_DIR:-${MC_BASE_DIR}/runtime}"
MC_JDK_DIR="${MC_JDK_DIR:-${MC_BASE_DIR}/jdk-25}"
MC_SECRETS_DIR="${MC_SECRETS_DIR:-${MC_BASE_DIR}/secrets}"
MC_STATE_DIR="${MC_STATE_DIR:-${MC_BASE_DIR}/state}"
MC_LOGS_DIR="${MC_LOGS_DIR:-${MC_BASE_DIR}/logs}"
MC_BACKUPS_DIR="${MC_BACKUPS_DIR:-${MC_BASE_DIR}/backups}"

MC_RELAYS_CONF="${MC_RELAYS_CONF:-${REPO_DIR}/config/relays.conf}"
CLOUDFLARED_TOKEN_FILE="${CLOUDFLARED_TOKEN_FILE:-${MC_SECRETS_DIR}/cloudflared.token}"
CLOUDFLARED_BIN="${CLOUDFLARED_BIN:-${MC_RUNTIME_DIR}/cloudflared-bin}"
TRUSTSTORE_PATH="${TRUSTSTORE_PATH:-${MC_RUNTIME_DIR}/truststore-jdk25.jks}"
TRUSTSTORE_PASSWORD="${TRUSTSTORE_PASSWORD:-changeit}"
AOT_CACHE_PATH="${AOT_CACHE_PATH:-${MC_RUNTIME_DIR}/app.aot}"
RUNTIME_HOSTS_PATH="${RUNTIME_HOSTS_PATH:-${MC_STATE_DIR}/runtime-hosts}"

# --- Network & Egress Proxy ---
EGRESS_PROXY_HOST="${EGRESS_PROXY_HOST:-hatch-egress-proxy}"
EGRESS_PROXY_PORT="${EGRESS_PROXY_PORT:-3128}"
CLOUDFLARED_METRICS_ADDR="${CLOUDFLARED_METRICS_ADDR:-127.0.0.1:20241}"
CLOUDFLARED_PROTOCOL="${CLOUDFLARED_PROTOCOL:-http2}"
MC_PUBLIC_HOST="${MC_PUBLIC_HOST:-mc.example.com}"
HTTP_USER_AGENT="${HTTP_USER_AGENT:-muse-mc-fabric/1.0 (https://github.com/example/muse-mc-fabric)}"

# --- JVM & Server Settings ---
TMUX_SESSION="${TMUX_SESSION:-mc-fabric}"
JVM_XMS="${JVM_XMS:-256M}"
JVM_XMX="${JVM_XMX:-512M}"
JVM_MAX_METASPACE="${JVM_MAX_METASPACE:-160M}"
JVM_TIERED_STOP_LEVEL="${JVM_TIERED_STOP_LEVEL-1}"
JVM_USE_COMPACT_HEADERS="${JVM_USE_COMPACT_HEADERS:-true}"
JVM_EXTRA_OPTS="${JVM_EXTRA_OPTS:-}"

# --- server.properties Template Defaults ---
MC_SERVER_IP="${MC_SERVER_IP:-127.0.0.1}"
MC_SERVER_PORT="${MC_SERVER_PORT:-25565}"
MC_ONLINE_MODE="${MC_ONLINE_MODE:-true}"
MC_WHITELIST_ENABLED="${MC_WHITELIST_ENABLED:-true}"
MC_ENFORCE_WHITELIST="${MC_ENFORCE_WHITELIST:-true}"
MC_VIEW_DISTANCE="${MC_VIEW_DISTANCE:-8}"
MC_SIMULATION_DISTANCE="${MC_SIMULATION_DISTANCE:-6}"
MC_SYNC_CHUNK_WRITES="${MC_SYNC_CHUNK_WRITES:-true}"
MC_MAX_PLAYERS="${MC_MAX_PLAYERS:-5}"
MC_PAUSE_WHEN_EMPTY="${MC_PAUSE_WHEN_EMPTY:--1}"
MC_DIFFICULTY="${MC_DIFFICULTY:-easy}"
MC_GAMEMODE="${MC_GAMEMODE:-survival}"
MC_MOTD="${MC_MOTD:-A Muse Fabric Minecraft Server}"

# --- Auto-Recovery & Backup ---
BACKUP_INTERVAL_SECS="${BACKUP_INTERVAL_SECS:-1800}"
BACKUP_KEEP_COUNT="${BACKUP_KEEP_COUNT:-6}"
SERVER_START_TIMEOUT_SECS="${SERVER_START_TIMEOUT_SECS:-300}"
CLOUDFLARED_DOWN_TIMEOUT_SECS="${CLOUDFLARED_DOWN_TIMEOUT_SECS:-600}"

# --- AI Companion ---
AI_REPORT_INTERVAL_SECS="${AI_REPORT_INTERVAL_SECS:-900}"
AI_CHAT_COOLDOWN_SECS="${AI_CHAT_COOLDOWN_SECS:-20}"
AI_CHAT_PREFIX="${AI_CHAT_PREFIX:-!muse}"
AI_ALLOWLIST_FILE="${AI_ALLOWLIST_FILE:-${MC_RUNTIME_DIR}/muse-chat-allowlist.txt}"
AI_TELLRAW_LABEL="${AI_TELLRAW_LABEL:-[Muse]}"
AI_REPORT_LABEL="${AI_REPORT_LABEL:-[Muse 時報]}"
AI_STATS_BASELINE_SECS="${AI_STATS_BASELINE_SECS:-600}"
AI_DEFAULT_ALLOWLIST="${AI_DEFAULT_ALLOWLIST:-*}"

# --- Hook Defaults ---
HOOK_ENSURE_POLL_SECS="${HOOK_ENSURE_POLL_SECS:-5}"
HOOK_AI_POLL_SECS="${HOOK_AI_POLL_SECS:-5}"

mc_ensure_dirs() {
  mkdir -p \
    "${MC_RUNTIME_DIR}" \
    "${MC_RUNTIME_DIR}/mods" \
    "${MC_RUNTIME_DIR}/fabric-libs" \
    "${MC_JDK_DIR}" \
    "${MC_SECRETS_DIR}" \
    "${MC_STATE_DIR}" \
    "${MC_LOGS_DIR}" \
    "${MC_BACKUPS_DIR}"
  chmod 700 "${MC_SECRETS_DIR}" 2>/dev/null || true
}

mc_log() {
  local logfile="$1"
  shift
  mkdir -p "$(dirname "${logfile}")"
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S %Z')" "$*" >> "${logfile}"
}

mc_is_disabled() {
  [ -f "${MC_STATE_DIR}/DISABLED" ]
}

mc_is_ai_disabled() {
  [ -f "${MC_STATE_DIR}/AI_DISABLED" ]
}

mc_java_bin() {
  printf '%s/bin/java' "${MC_JDK_DIR}"
}

mc_read_relays() {
  [ -f "${MC_RELAYS_CONF}" ] || return 1
  awk '
    /^[[:space:]]*#/ { next }
    /^[[:space:]]*$/ { next }
    NF >= 4 { print $1, $2, $3, $4 }
  ' "${MC_RELAYS_CONF}"
}

mc_generate_runtime_hosts() {
  local target="${1:-${RUNTIME_HOSTS_PATH}}"
  local tmp="${target}.tmp.$$"
  mkdir -p "$(dirname "${target}")"
  {
    cat /etc/hosts 2>/dev/null || true
    printf '\n# Generated by muse-mc-fabric from %s\n' "${MC_RELAYS_CONF}"
    mc_read_relays | while read -r bind_addr _port remote_host _rport; do
      printf '%s %s\n' "${bind_addr}" "${remote_host}"
    done
  } > "${tmp}" && mv "${tmp}" "${target}"
}

mc_build_jvm_opts() {
  local include_aot="${1:-true}"
  MC_JVM_OPTS=(
    "-Xms${JVM_XMS}"
    "-Xmx${JVM_XMX}"
    "-XX:+UseSerialGC"
    "-XX:MaxMetaspaceSize=${JVM_MAX_METASPACE}"
  )

  if [ -n "${JVM_TIERED_STOP_LEVEL}" ]; then
    MC_JVM_OPTS+=("-XX:TieredStopAtLevel=${JVM_TIERED_STOP_LEVEL}")
  fi

  if [ "${JVM_USE_COMPACT_HEADERS}" = "true" ]; then
    MC_JVM_OPTS+=("-XX:+UseCompactObjectHeaders")
  fi

  if [ "${include_aot}" = "true" ] && [ -s "${AOT_CACHE_PATH}" ]; then
    MC_JVM_OPTS+=("-XX:AOTCache=${AOT_CACHE_PATH}")
  fi

  MC_JVM_OPTS+=(
    "-Djdk.net.hosts.file=${RUNTIME_HOSTS_PATH}"
    "-Djava.net.preferIPv4Stack=true"
  )

  if [ -s "${TRUSTSTORE_PATH}" ]; then
    MC_JVM_OPTS+=(
      "-Djavax.net.ssl.trustStore=${TRUSTSTORE_PATH}"
      "-Djavax.net.ssl.trustStorePassword=${TRUSTSTORE_PASSWORD}"
    )
  fi

  if [ -n "${JVM_EXTRA_OPTS}" ]; then
    local extra_arr=()
    # shellcheck disable=SC2206
    extra_arr=(${JVM_EXTRA_OPTS})
    MC_JVM_OPTS+=("${extra_arr[@]}")
  fi
}

mc_export_runtime_env() {
  export MC_BASE_DIR MC_REPO_DIR MC_RUNTIME_DIR MC_JDK_DIR MC_SECRETS_DIR \
    MC_STATE_DIR MC_LOGS_DIR MC_BACKUPS_DIR AI_STATS_BASELINE_SECS
}
