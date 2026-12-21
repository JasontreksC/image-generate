#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

WAIT_SECONDS=60
ONCE=0
COMPOSE_CMD="${COMPOSE_CMD:-docker compose}"

usage() {
    cat <<'EOF'
Usage: scripts/tunnel_url.sh [OPTIONS]

Extract the latest temporary trycloudflare.com URL from cloudflared logs.

Options:
  --wait <seconds>   Maximum seconds to wait for tunnel URL (default: 60)
  --once             Check logs once and exit immediately if not found
  -h, --help         Show this help message
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --wait)
            [ $# -ge 2 ] || { echo "[ERROR] --wait requires a number of seconds" >&2; exit 1; }
            WAIT_SECONDS="$2"
            shift 2
            ;;
        --wait=*)
            WAIT_SECONDS="${1#*=}"
            shift
            ;;
        --once)
            ONCE=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "[ERROR] Unknown option: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

read -r -a compose_arr <<< "${COMPOSE_CMD}"
compose_args=("${compose_arr[@]}" -f "${PROJECT_ROOT}/docker-compose.yml")

extract_url() {
    "${compose_args[@]}" logs --no-color cloudflared 2>&1 \
        | grep -oE 'https://[a-zA-Z0-9-]+\.trycloudflare\.com' \
        | tail -n 1 || true
}

if [ "${ONCE}" -eq 1 ]; then
    url="$(extract_url)"
    if [ -n "${url}" ]; then
        printf '%s\n' "${url}"
        exit 0
    fi
    echo "[ERROR] No trycloudflare.com URL found in cloudflared logs." >&2
    exit 1
fi

elapsed=0
interval=2
while [ "${elapsed}" -le "${WAIT_SECONDS}" ]; do
    url="$(extract_url)"
    if [ -n "${url}" ]; then
        printf '%s\n' "${url}"
        exit 0
    fi
    if [ "${elapsed}" -ge "${WAIT_SECONDS}" ]; then
        break
    fi
    sleep "${interval}"
    elapsed=$((elapsed + interval))
done

echo "[ERROR] Timed out after ${WAIT_SECONDS}s waiting for trycloudflare.com URL." >&2
echo "[ERROR] Recent cloudflared logs:" >&2
"${compose_args[@]}" logs --no-color --tail 40 cloudflared >&2 || true
exit 1
