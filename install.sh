#!/usr/bin/env bash
# Idempotent setup script for Minecraft 26.3 (Fabric) + Temurin Java 25 + cloudflared on Muse Secure VM.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/common.sh
source "${SCRIPT_DIR}/bin/common.sh"

ACCEPT_EULA="${EULA:-false}"
SKIP_JDK=false
SKIP_SERVER=false
SKIP_MODS=false
UPDATE_MODS=false
SKIP_CLOUDFLARED=false
SKIP_TRUSTSTORE=false
SKIP_AOT=false
ONLY_TRUSTSTORE=false
ONLY_AOT=false
FORCE_CONFIG=false

usage() {
  cat <<'EOF'
Usage: ./install.sh [options]

Options:
  --accept-eula      Accept Minecraft EULA (writes eula=true to runtime/eula.txt)
  --skip-jdk         Skip Temurin JDK 25 download/installation
  --skip-server      Skip Fabric/Minecraft server download & fabric-libs setup
  --skip-mods        Skip Modrinth mod downloads
  --update-mods      Re-download mods from Modrinth (latest compatible for MC_VERSION)
  --skip-cloudflared Skip cloudflared binary download
  --skip-truststore  Skip truststore-jdk25.jks generation
  --skip-aot         Skip app.aot AOT cache generation
  --only-truststore  Run only truststore generation
  --only-aot         Run only AOT cache generation
  --force-config     Overwrite runtime/server.properties from template
  -h, --help         Show this help
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --accept-eula) ACCEPT_EULA="true" ;;
    --skip-jdk) SKIP_JDK=true ;;
    --skip-server) SKIP_SERVER=true ;;
    --skip-mods) SKIP_MODS=true ;;
    --update-mods) UPDATE_MODS=true ;;
    --skip-cloudflared) SKIP_CLOUDFLARED=true ;;
    --skip-truststore) SKIP_TRUSTSTORE=true ;;
    --skip-aot) SKIP_AOT=true ;;
    --only-truststore) ONLY_TRUSTSTORE=true ;;
    --only-aot) ONLY_AOT=true ;;
    --force-config) FORCE_CONFIG=true ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

info() { printf '[install] %s\n' "$*"; }
warn() { printf '[install][WARN] %s\n' "$*" >&2; }
die()  { printf '[install][ERROR] %s\n' "$*" >&2; exit 1; }

step_init_layout() {
  info "Initializing directory layout under ${MC_BASE_DIR}"
  mc_ensure_dirs

  if [ ! -f "${REPO_DIR}/config/config.env" ] && [ -f "${REPO_DIR}/config/config.env.example" ]; then
    cp "${REPO_DIR}/config/config.env.example" "${REPO_DIR}/config/config.env"
    info "Created config/config.env from config.env.example"
  fi

  # On first-time initialization, place state/DISABLED so server stays stopped until token & checks complete.
  if [ ! -f "${MC_STATE_DIR}/.setup-initialized" ]; then
    touch "${MC_STATE_DIR}/DISABLED"
    touch "${MC_STATE_DIR}/.setup-initialized"
    info "Placed initial ${MC_STATE_DIR}/DISABLED safety lock"
  fi

  chmod +x \
    "${REPO_DIR}/install.sh" \
    "${REPO_DIR}/bin/"*.sh \
    "${REPO_DIR}/bin/"*.py \
    "${REPO_DIR}/hooks/"*.sh 2>/dev/null || true
}

step_check_dependencies() {
  local missing=()
  local cmd
  for cmd in curl tar gzip python3 socat tmux flock unshare ss pgrep; do
    command -v "${cmd}" >/dev/null 2>&1 || missing+=("${cmd}")
  done
  if [ "${#missing[@]}" -gt 0 ]; then
    warn "Missing host tools: ${missing[*]} (install via apt before running server)"
  fi
}

step_install_jdk() {
  local java_bin
  java_bin="$(mc_java_bin)"
  if [ -x "${java_bin}" ]; then
    if "${java_bin}" -version 2>&1 | grep -qE "version \"${JAVA_FEATURE_VERSION}(\.|\"|\+)"; then
      info "Temurin JDK ${JAVA_FEATURE_VERSION} already installed at ${MC_JDK_DIR}"
      return 0
    fi
  fi

  info "Fetching Temurin JDK ${JAVA_FEATURE_VERSION} metadata from Adoptium API"
  local api_url="${ADOPTIUM_API_BASE}/assets/latest/${JAVA_FEATURE_VERSION}/${JAVA_IMPL}?os=${JAVA_OS}&architecture=${JAVA_ARCH}&image_type=jdk&vendor=${JAVA_VENDOR}"
  local meta_json
  meta_json="$(curl -fsSL -A "${HTTP_USER_AGENT}" "${api_url}")"

  local parsed
  parsed="$(python3 -c '
import json, sys
data = json.load(sys.stdin)
if not data:
    sys.exit(1)
pkg = data[0]["binary"]["package"]
print(pkg["link"])
print(pkg["checksum"])
print(data[0].get("version_data", {}).get("semver", "unknown"))
' <<< "${meta_json}")" || die "Failed to parse Adoptium API response"

  local dl_url sha256 semver
  dl_url="$(sed -n '1p' <<< "${parsed}")"
  sha256="$(sed -n '2p' <<< "${parsed}")"
  semver="$(sed -n '3p' <<< "${parsed}")"

  local tmp_dir
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "${tmp_dir}"' RETURN

  info "Downloading Temurin JDK ${semver}"
  curl -fsSL -A "${HTTP_USER_AGENT}" -o "${tmp_dir}/jdk.tar.gz" "${dl_url}"

  if [ -n "${sha256}" ]; then
    echo "${sha256}  ${tmp_dir}/jdk.tar.gz" | sha256sum -c - >/dev/null
    info "Verified JDK SHA-256 checksum"
  fi

  mkdir -p "${tmp_dir}/unpack"
  tar -xzf "${tmp_dir}/jdk.tar.gz" -C "${tmp_dir}/unpack" --strip-components=1
  rm -rf "${MC_JDK_DIR}.new"
  mv "${tmp_dir}/unpack" "${MC_JDK_DIR}.new"
  rm -rf "${MC_JDK_DIR}"
  mv "${MC_JDK_DIR}.new" "${MC_JDK_DIR}"
  info "Installed Temurin JDK ${semver} to ${MC_JDK_DIR}"
}

step_build_truststore() {
  info "Building JDK truststore at ${TRUSTSTORE_PATH}"
  "${REPO_DIR}/bin/build-truststore.sh"
}

step_install_cloudflared() {
  if [ -x "${CLOUDFLARED_BIN}" ]; then
    info "cloudflared already installed at ${CLOUDFLARED_BIN}"
    return 0
  fi

  local dl_url
  if [ "${CLOUDFLARED_VERSION}" = "latest" ]; then
    dl_url="https://github.com/${CLOUDFLARED_GITHUB_REPO}/releases/latest/download/cloudflared-linux-amd64"
  else
    dl_url="https://github.com/${CLOUDFLARED_GITHUB_REPO}/releases/download/${CLOUDFLARED_VERSION}/cloudflared-linux-amd64"
  fi

  local tmp_bin="${CLOUDFLARED_BIN}.tmp.$$"
  info "Downloading cloudflared (${CLOUDFLARED_VERSION})"
  curl -fsSL -A "${HTTP_USER_AGENT}" -o "${tmp_bin}" "${dl_url}"
  chmod 755 "${tmp_bin}"
  "${tmp_bin}" --version >/dev/null
  mv "${tmp_bin}" "${CLOUDFLARED_BIN}"
  info "Installed cloudflared: $("${CLOUDFLARED_BIN}" --version | head -n 1)"
}

step_configure_server() {
  local props="${MC_RUNTIME_DIR}/server.properties"
  local tmpl="${REPO_DIR}/config/server.properties.tmpl"

  if [ ! -f "${props}" ] || [ "${FORCE_CONFIG}" = "true" ]; then
    info "Rendering server.properties from template"
    python3 - "${tmpl}" "${props}.tmp" \
      "${MC_SERVER_IP}" "${MC_SERVER_PORT}" "${MC_ONLINE_MODE}" \
      "${MC_WHITELIST_ENABLED}" "${MC_ENFORCE_WHITELIST}" \
      "${MC_VIEW_DISTANCE}" "${MC_SIMULATION_DISTANCE}" "${MC_SYNC_CHUNK_WRITES}" \
      "${MC_MAX_PLAYERS}" "${MC_PAUSE_WHEN_EMPTY}" "${MC_DIFFICULTY}" \
      "${MC_GAMEMODE}" "${MC_MOTD}" <<'PYEOF'
import sys
(tmpl_path, out_path, ip, port, online, wl, enforce_wl, vd, sd, sync_cw,
 max_p, pause_empty, diff, mode, motd) = sys.argv[1:16]
with open(tmpl_path, "r", encoding="utf-8") as f:
    text = f.read()
repl = {
    "__MC_SERVER_IP__": ip,
    "__MC_SERVER_PORT__": port,
    "__MC_ONLINE_MODE__": online,
    "__MC_WHITELIST_ENABLED__": wl,
    "__MC_ENFORCE_WHITELIST__": enforce_wl,
    "__MC_VIEW_DISTANCE__": vd,
    "__MC_SIMULATION_DISTANCE__": sd,
    "__MC_SYNC_CHUNK_WRITES__": sync_cw,
    "__MC_MAX_PLAYERS__": max_p,
    "__MC_PAUSE_WHEN_EMPTY__": pause_empty,
    "__MC_DIFFICULTY__": diff,
    "__MC_GAMEMODE__": mode,
    "__MC_MOTD__": motd,
}
for k, v in repl.items():
    text = text.replace(k, v)
with open(out_path, "w", encoding="utf-8", newline="\n") as f:
    f.write(text)
PYEOF
    mv "${props}.tmp" "${props}"
  else
    info "Keeping existing ${props} (use --force-config to overwrite)"
  fi

  local eula_file="${MC_RUNTIME_DIR}/eula.txt"
  if [ "${ACCEPT_EULA}" = "true" ]; then
    printf 'eula=true\n' > "${eula_file}"
    info "Wrote eula=true to ${eula_file}"
  elif [ ! -f "${eula_file}" ]; then
    printf 'eula=false\n' > "${eula_file}"
    warn "eula.txt set to false. Pass --accept-eula (after agreeing to https://aka.ms/MinecraftEULA) before starting server."
  fi

  if [ ! -f "${AI_ALLOWLIST_FILE}" ]; then
    printf '%s\n' "${AI_DEFAULT_ALLOWLIST}" > "${AI_ALLOWLIST_FILE}"
  fi
  if [ ! -f "${MC_RUNTIME_DIR}/whitelist.json" ]; then
    printf '[]\n' > "${MC_RUNTIME_DIR}/whitelist.json"
  fi
  if [ ! -f "${MC_RUNTIME_DIR}/ops.json" ]; then
    printf '[]\n' > "${MC_RUNTIME_DIR}/ops.json"
  fi
}

step_install_server() {
  local java_bin
  java_bin="$(mc_java_bin)"
  [ -x "${java_bin}" ] || die "Java not found at ${java_bin}. Run without --skip-jdk first."

  local installer_ver="${FABRIC_INSTALLER_VERSION}"
  if [ "${installer_ver}" = "latest" ]; then
    installer_ver="$(curl -fsSL -A "${HTTP_USER_AGENT}" "${FABRIC_META_BASE}/versions/installer" | python3 -c 'import json,sys; print(json.load(sys.stdin)[0]["version"])')"
  fi

  local target_spec="${MC_VERSION}:${FABRIC_LOADER_VERSION}:${installer_ver}"
  local current_spec=""
  [ -f "${MC_STATE_DIR}/fabric-version" ] && current_spec="$(cat "${MC_STATE_DIR}/fabric-version")"

  local launch_jar="${MC_RUNTIME_DIR}/fabric-server-launch.jar"
  local libs_dir="${MC_RUNTIME_DIR}/fabric-libs"

  if [ "${current_spec}" = "${target_spec}" ] && [ -s "${MC_RUNTIME_DIR}/server.jar" ] && [ -d "${libs_dir}" ] && find "${libs_dir}" -maxdepth 1 -name '*.jar' | grep -q .; then
    info "Fabric server (${target_spec}) and fabric-libs already present"
    return 0
  fi

  local jar_url="${FABRIC_META_BASE}/versions/loader/${MC_VERSION}/${FABRIC_LOADER_VERSION}/${installer_ver}/server/jar"
  info "Downloading Fabric server launcher (${target_spec})"
  curl -fsSL -A "${HTTP_USER_AGENT}" -o "${launch_jar}.tmp" "${jar_url}"
  python3 -m zipfile -t "${launch_jar}.tmp" >/dev/null
  mv "${launch_jar}.tmp" "${launch_jar}"

  # Temporarily ensure server.jar & libraries/ are unpacked via Fabric ServerLauncher.
  # --initSettings causes Minecraft to exit right after Fabric downloads/unpacks jars.
  local ts_opts=()
  if [ -s "${TRUSTSTORE_PATH}" ]; then
    ts_opts=("-Djavax.net.ssl.trustStore=${TRUSTSTORE_PATH}" "-Djavax.net.ssl.trustStorePassword=${TRUSTSTORE_PASSWORD}")
  fi

  info "Bootstrapping Fabric server dependencies (server.jar + libraries/)"
  (
    cd "${MC_RUNTIME_DIR}"
    "${java_bin}" "${ts_opts[@]}" -jar "${launch_jar}" --initSettings >/dev/null 2>&1 || true
  )

  # Build flat fabric-libs/ classpath directory for direct FabricServerLauncher & AOTCache launch
  local tmp_libs="${libs_dir}.tmp.$$"
  rm -rf "${tmp_libs}"
  mkdir -p "${tmp_libs}"

  if [ -d "${MC_RUNTIME_DIR}/libraries" ]; then
    find "${MC_RUNTIME_DIR}/libraries" -type f -name '*.jar' -exec cp -f {} "${tmp_libs}/" \;
  fi
  if [ -d "${MC_RUNTIME_DIR}/.fabric/server" ]; then
    find "${MC_RUNTIME_DIR}/.fabric/server" -type f -name '*.jar' -exec cp -f {} "${tmp_libs}/" \;
  fi
  # Also extract any bundled META-INF/jars/*.jar from fabric-server-launch.jar
  python3 - "${launch_jar}" "${tmp_libs}" <<'PYEOF'
import os, sys, zipfile
jar_path, out_dir = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(jar_path, "r") as zf:
    for name in zf.namelist():
        if name.startswith("META-INF/jars/") and name.endswith(".jar"):
            base = os.path.basename(name)
            dest = os.path.join(out_dir, base)
            if not os.path.exists(dest):
                with zf.open(name) as src, open(dest, "wb") as dst:
                    dst.write(src.read())
PYEOF

  # Verify FabricServerLauncher class exists in fabric-libs
  local has_launcher
  has_launcher="$(python3 - "${tmp_libs}" <<'PYEOF'
import glob, os, sys, zipfile
for p in glob.glob(os.path.join(sys.argv[1], "*.jar")):
    try:
        with zipfile.ZipFile(p, "r") as zf:
            if "net/fabricmc/loader/impl/launch/server/FabricServerLauncher.class" in zf.namelist():
                print("yes")
                sys.exit(0)
    except Exception:
        pass
print("no")
PYEOF
)"
  [ "${has_launcher}" = "yes" ] || die "FabricServerLauncher class not found in ${tmp_libs}"

  rm -rf "${libs_dir}"
  mv "${tmp_libs}" "${libs_dir}"
  printf '%s\n' "${target_spec}" > "${MC_STATE_DIR}/fabric-version"
  info "Prepared ${libs_dir} ($(find "${libs_dir}" -maxdepth 1 -name '*.jar' | wc -l) jars)"
}

step_install_mods() {
  local mods_dir="${MC_RUNTIME_DIR}/mods"
  mkdir -p "${mods_dir}"

  local spec slug pref
  for spec in "${MOD_SPECS[@]}"; do
    slug="${spec%%:*}"
    pref="${spec#*:}"

    if [ "${UPDATE_MODS}" != "true" ] && find "${mods_dir}" -maxdepth 1 -iname "${slug}*.jar" | grep -q .; then
      info "Mod ${slug} already present in ${mods_dir} (use --update-mods to refresh)"
      continue
    fi

    info "Resolving Modrinth version for ${slug} (MC ${MC_VERSION}, preferred ${pref})"
    local api_url="${MODRINTH_API_BASE}/project/${slug}/versions?loaders=%5B%22fabric%22%5D&game_versions=%5B%22${MC_VERSION}%22%5D"
    local resp_json
    resp_json="$(curl -fsSL -A "${HTTP_USER_AGENT}" "${api_url}")"

    local resolved
    resolved="$(python3 - "${pref}" "${UPDATE_MODS}" <<< "${resp_json}" <<'PYEOF'
import json, sys
pref = sys.argv[1]
force_latest = sys.argv[2] == "true"
versions = json.load(sys.stdin)
if not versions:
    sys.exit(1)
chosen = None
if not force_latest and pref:
    for v in versions:
        vn = v.get("version_number", "")
        if vn == pref or vn.startswith(pref):
            chosen = v
            break
if chosen is None:
    chosen = versions[0]
files = chosen.get("files", [])
primary = next((f for f in files if f.get("primary")), files[0] if files else None)
if not primary:
    sys.exit(1)
print(chosen.get("version_number", ""))
print(primary["url"])
print(primary["filename"])
print(primary.get("hashes", {}).get("sha512", ""))
PYEOF
)" || die "No compatible Modrinth version found for ${slug} on MC ${MC_VERSION}"

    local ver dl_url fname sha512
    ver="$(sed -n '1p' <<< "${resolved}")"
    dl_url="$(sed -n '2p' <<< "${resolved}")"
    fname="$(sed -n '3p' <<< "${resolved}")"
    sha512="$(sed -n '4p' <<< "${resolved}")"

    local tmp_jar="${mods_dir}/.${fname}.tmp.$$"
    curl -fsSL -A "${HTTP_USER_AGENT}" -o "${tmp_jar}" "${dl_url}"
    if [ -n "${sha512}" ]; then
      echo "${sha512}  ${tmp_jar}" | sha512sum -c - >/dev/null
    fi
    if [ "${UPDATE_MODS}" = "true" ]; then
      find "${mods_dir}" -maxdepth 1 -iname "${slug}*.jar" -delete
    fi
    mv "${tmp_jar}" "${mods_dir}/${fname}"
    info "Installed mod ${slug} (${ver}) -> ${fname}"
  done
}

step_build_aot() {
  if ! grep -qx 'eula=true' "${MC_RUNTIME_DIR}/eula.txt" 2>/dev/null; then
    warn "Skipping AOT cache generation because runtime/eula.txt is not eula=true"
    return 0
  fi
  info "Generating AOT cache at ${AOT_CACHE_PATH}"
  "${REPO_DIR}/bin/build-aot.sh" --allow-fail
}

main() {
  step_init_layout
  step_check_dependencies

  if [ "${ONLY_TRUSTSTORE}" = "true" ]; then
    step_build_truststore
    exit 0
  fi
  if [ "${ONLY_AOT}" = "true" ]; then
    step_build_aot
    exit 0
  fi

  [ "${SKIP_JDK}" = "true" ] || step_install_jdk
  [ "${SKIP_TRUSTSTORE}" = "true" ] || step_build_truststore
  [ "${SKIP_CLOUDFLARED}" = "true" ] || step_install_cloudflared
  step_configure_server
  [ "${SKIP_SERVER}" = "true" ] || step_install_server
  [ "${SKIP_MODS}" = "true" ] || step_install_mods
  [ "${SKIP_AOT}" = "true" ] || step_build_aot

  info "Installation complete."
  info "Next: place your Cloudflare Tunnel token in ${CLOUDFLARED_TOKEN_FILE} (chmod 600), review ${MC_RUNTIME_DIR}/whitelist.json, register hooks, then remove ${MC_STATE_DIR}/DISABLED."
}

main
