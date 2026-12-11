#!/usr/bin/env bash
# Build truststore-jdk25.jks from Temurin JDK 25 cacerts + system/egress-proxy CA certificates.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/common.sh
source "${SCRIPT_DIR}/common.sh"

KEYTOOL="${MC_JDK_DIR}/bin/keytool"
BASE_CACERTS="${MC_JDK_DIR}/lib/security/cacerts"
TMP_TS="${TRUSTSTORE_PATH}.tmp.$$"

[ -x "${KEYTOOL}" ] || { echo "keytool not found at ${KEYTOOL}" >&2; exit 1; }
[ -f "${BASE_CACERTS}" ] || { echo "cacerts not found at ${BASE_CACERTS}" >&2; exit 1; }

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR}" "${TMP_TS}"' EXIT

cp "${BASE_CACERTS}" "${TMP_TS}"
chmod 644 "${TMP_TS}"

# Extract existing cert SHA-256 fingerprints from JDK cacerts to avoid redundant imports
existing_fps="${WORK_DIR}/existing.fps"
"${KEYTOOL}" -list -keystore "${TMP_TS}" -storepass "${TRUSTSTORE_PASSWORD}" 2>/dev/null \
  | awk '/Certificate fingerprint \(SHA-256\):/{print tolower($NF)}' > "${existing_fps}" || true

# Split system CA bundle + any local proxy CA certs into individual PEM files
python3 - "${WORK_DIR}" "${existing_fps}" <<'PYEOF'
import glob, hashlib, os, re, subprocess, sys

work_dir, existing_fps_path = sys.argv[1], sys.argv[2]
with open(existing_fps_path, "r", encoding="utf-8") as f:
    existing = {line.strip().replace(":", "") for line in f if line.strip()}

sources = []
if os.path.exists("/etc/ssl/certs/ca-certificates.crt"):
    sources.append("/etc/ssl/certs/ca-certificates.crt")
for p in sorted(glob.glob("/usr/local/share/ca-certificates/*.crt")):
    sources.append(p)

pem_re = re.compile(r"-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----", re.DOTALL)
seen_pem_hashes = set()
count = 0

for src in sources:
    try:
        with open(src, "r", encoding="utf-8", errors="ignore") as f:
            content = f.read()
    except OSError:
        continue
    for block in pem_re.findall(content):
        norm = block.strip() + "\n"
        h = hashlib.sha256(norm.encode("utf-8")).hexdigest()
        if h in seen_pem_hashes:
            continue
        seen_pem_hashes.add(h)
        out_pem = os.path.join(work_dir, f"ca-{h[:16]}.pem")
        with open(out_pem, "w", encoding="utf-8", newline="\n") as out:
            out.write(norm)
        count += 1

print(f"Extracted {count} unique CA PEM blocks")
PYEOF

imported=0
skipped=0
for pem in "${WORK_DIR}"/ca-*.pem; do
  [ -f "${pem}" ] || continue
  alias_name="$(basename "${pem}" .pem)"
  if "${KEYTOOL}" -importcert -noprompt -trustcacerts \
      -alias "${alias_name}" \
      -file "${pem}" \
      -keystore "${TMP_TS}" \
      -storepass "${TRUSTSTORE_PASSWORD}" >/dev/null 2>&1; then
    imported=$((imported + 1))
  else
    skipped=$((skipped + 1))
  fi
done

mkdir -p "$(dirname "${TRUSTSTORE_PATH}")"
mv "${TMP_TS}" "${TRUSTSTORE_PATH}"
echo "Built ${TRUSTSTORE_PATH} (imported=${imported}, already_present_or_skipped=${skipped})"
