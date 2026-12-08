#!/usr/bin/env bash
# Install (or update) the SRM mesh exporter on this host. Idempotent: re-run it
# after any change under srm-exporter/.
#
#   sudo SRM_USER=monitor SRM_PASSWORD=... srm-exporter/deploy.sh
#
# Pass the password through the environment (or `bws run`), never as an
# argument. It is written to a 0600 /etc/default/srm-exporter. If that file
# already exists and SRM_USER/SRM_PASSWORD are unset, it is left alone, so a
# plain re-run only refreshes the code and the unit.
set -euo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SRC
readonly DEST="/opt/srm-exporter"
readonly ENV_FILE="/etc/default/srm-exporter"
readonly UNIT_DIR="/etc/systemd/system"

if [[ $EUID -ne 0 ]]; then
  echo "run as root" >&2
  exit 1
fi

python3 -c 'import sys; sys.exit(sys.version_info < (3, 10))' ||
  { echo "python3 >= 3.10 required" >&2; exit 1; }

install -d -m 0755 "${DEST}" "${DEST}/srm_exporter"
install -m 0644 "${SRC}"/srm_exporter/*.py "${DEST}/srm_exporter/"

# systemd EnvironmentFile value: double-quoted, with backslash and double
# quote escaped, so any password character survives. A newline cannot (checked
# below, in this shell: an exit inside $(envq ...) would only end the subshell).
envq() {
  local v="$1"
  v=${v//\\/\\\\}
  v=${v//\"/\\\"}
  printf '"%s"' "$v"
}

for v in "${SRM_USER:-}" "${SRM_PASSWORD:-}" "${SRM_URL:-}"; do
  if [[ "$v" == *$'\n'* ]]; then
    echo "newline in SRM_USER/SRM_PASSWORD/SRM_URL is not supported" >&2
    exit 1
  fi
done

if [[ -n "${SRM_USER:-}" && -n "${SRM_PASSWORD:-}" ]]; then
  umask 077
  tmp=$(mktemp "${ENV_FILE}.XXXXXX")
  {
    printf 'SRM_USER=%s\nSRM_PASSWORD=%s\n' "$(envq "${SRM_USER}")" "$(envq "${SRM_PASSWORD}")"
    if [[ -n "${SRM_URL:-}" ]]; then printf 'SRM_URL=%s\n' "$(envq "${SRM_URL}")"; fi
  } >"${tmp}"
  chmod 0600 "${tmp}"
  mv "${tmp}" "${ENV_FILE}"
elif [[ ! -f "${ENV_FILE}" ]]; then
  echo "no ${ENV_FILE} and SRM_USER/SRM_PASSWORD not set" >&2
  exit 1
fi

install -m 0644 "${SRC}/systemd/srm-exporter.service" "${UNIT_DIR}/"
systemctl daemon-reload
systemctl enable srm-exporter.service
systemctl restart srm-exporter.service
echo "installed; check: curl -s localhost:9811/metrics | grep srm_up"
