#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="${SCRIPT_DIR}"
OS_RELEASE_FILE="${OS_RELEASE_FILE:-/etc/os-release}"
ARCH_OVERRIDE="${ARCH_OVERRIDE:-}"

PRECISION="int8"
PRECISION_SET=0
WITH_PE=0
SKIP_HOST_INSTALL=0
SKIP_MODEL_DOWNLOAD=0
SKIP_BUILD=0
DRY_RUN=0
USE_SUDO_DOCKER=0

usage() {
    cat <<'EOF'
Usage: ./setup.sh [OPTIONS]

Set up ComfyUI + MiniMax-H3-Image with Docker Compose and a Cloudflare
Named Tunnel (CLOUDFLARED_TUNNEL_TOKEN, zero external host ports opened).

Target hardware: NVIDIA GB10 Dell Pro (ARM64 / Blackwell sm_121 / 128GB unified memory)
Target OS      : Ubuntu 24.04 / NVIDIA DGX OS (Debian derivatives supported)

Options:
  --precision <mode>       Model precision: int8 | bf16 | nvfp4 | w4a8 (default: int8)
  --with-prompt-enhancer   Also download Qwen3.8 27B Prompt Enhancer model
  --skip-host-install      Skip Docker / NVIDIA Container Toolkit installation
  --skip-model-download    Skip MiniMax-H3-Image weight & workflow downloads
  --skip-build             Skip 'docker compose build'
  --dry-run                Print actions without modifying the host or starting containers
  -h, --help               Show this help message
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --precision)
            [ $# -ge 2 ] || { echo "[ERROR] --precision requires a value" >&2; exit 1; }
            PRECISION="$2"
            PRECISION_SET=1
            shift 2
            ;;
        --precision=*)
            PRECISION="${1#*=}"
            PRECISION_SET=1
            shift
            ;;
        --with-prompt-enhancer)
            WITH_PE=1
            shift
            ;;
        --skip-host-install)
            SKIP_HOST_INSTALL=1
            shift
            ;;
        --skip-model-download)
            SKIP_MODEL_DOWNLOAD=1
            shift
            ;;
        --skip-build)
            SKIP_BUILD=1
            shift
            ;;
        --dry-run)
            DRY_RUN=1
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

PRECISION="$(printf '%s' "${PRECISION}" | tr '[:upper:]' '[:lower:]')"
case "${PRECISION}" in
    int8|bf16|nvfp4|w4a8) ;;
    *)
        echo "[ERROR] Invalid precision '${PRECISION}'. Expected one of: int8, bf16, nvfp4, w4a8" >&2
        exit 1
        ;;
esac

log_step() {
    printf '\n==> %s\n' "$1"
}

run_root() {
    if [ "${DRY_RUN}" -eq 1 ]; then
        printf '[dry-run] (root) %s\n' "$*"
        return 0
    fi
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    else
        if ! command -v sudo >/dev/null 2>&1; then
            echo "[ERROR] Root privileges required for '$*', but 'sudo' is not installed." >&2
            exit 1
        fi
        sudo "$@"
    fi
}

run_cmd() {
    if [ "${DRY_RUN}" -eq 1 ]; then
        printf '[dry-run] %s\n' "$*"
        return 0
    fi
    "$@"
}

detect_docker_cmd() {
    USE_SUDO_DOCKER=0
    if [ "${DRY_RUN}" -eq 1 ] || [ "$(id -u)" -eq 0 ]; then
        return 0
    fi
    if ! docker info >/dev/null 2>&1; then
        echo "[info] Current shell cannot access the Docker socket yet (group change pending); using 'sudo docker' for this run."
        USE_SUDO_DOCKER=1
    fi
}

run_docker() {
    if [ "${DRY_RUN}" -eq 1 ]; then
        printf '[dry-run] docker %s\n' "$*"
        return 0
    fi
    if [ "${USE_SUDO_DOCKER}" -eq 1 ]; then
        run_root docker "$@"
    else
        docker "$@"
    fi
}

apt_get() {
    run_root env DEBIAN_FRONTEND=noninteractive apt-get "$@"
}

read_os_field() {
    local key="$1"
    if [ ! -f "${OS_RELEASE_FILE}" ]; then
        return 0
    fi
    local line
    line="$(grep -E "^${key}=" "${OS_RELEASE_FILE}" | head -n 1 || true)"
    if [ -z "${line}" ]; then
        return 0
    fi
    line="${line#*=}"
    line="${line#\"}"
    line="${line%\"}"
    line="${line#\'}"
    line="${line%\'}"
    printf '%s' "${line}"
}

detect_ram_gb() {
    if [ -r /proc/meminfo ]; then
        awk '/^MemTotal:/ { printf "%d", $2 / 1024 / 1024 }' /proc/meminfo
    elif command -v sysctl >/dev/null 2>&1; then
        local bytes
        bytes="$(sysctl -n hw.memsize 2>/dev/null || echo 0)"
        awk -v b="${bytes}" 'BEGIN { printf "%d", b / 1024 / 1024 / 1024 }'
    else
        echo "0"
    fi
}

detect_free_disk_gb() {
    df -Pk "${PROJECT_ROOT}" 2>/dev/null | awk 'NR==2 { printf "%d", $4 / 1024 / 1024 }' || echo "0"
}

# ---------------------------------------------------------------------------
# 1. Preflight & Hardware Check
# ---------------------------------------------------------------------------
log_step "1/7 Preflight & hardware check"

OS_ID="$(read_os_field ID | tr '[:upper:]' '[:lower:]')"
OS_ID_LIKE="$(read_os_field ID_LIKE | tr '[:upper:]' '[:lower:]')"
OS_PRETTY="$(read_os_field PRETTY_NAME)"
ARCH="${ARCH_OVERRIDE:-$(uname -m)}"
RAM_GB="$(detect_ram_gb)"
FREE_DISK_GB="$(detect_free_disk_gb)"

echo "OS        : ${OS_PRETTY:-unknown} (ID=${OS_ID:-unknown}, ID_LIKE=${OS_ID_LIKE:-none})"
echo "Arch      : ${ARCH}"
echo "Total RAM : ${RAM_GB} GB"
echo "Free Disk : ${FREE_DISK_GB} GB (${PROJECT_ROOT})"
echo "Precision : ${PRECISION}"

if [ "${ARCH}" != "aarch64" ] && [ "${ARCH}" != "arm64" ]; then
    echo "[WARN] Host architecture is '${ARCH}', expected 'aarch64'/'arm64' for NVIDIA GB10."
fi

if [ "${PRECISION}" = "bf16" ]; then
    MIN_DISK_GB=110
else
    MIN_DISK_GB=80
fi
if [ "${FREE_DISK_GB}" -lt "${MIN_DISK_GB}" ]; then
    echo "[WARN] Free disk space (${FREE_DISK_GB} GB) is below recommended ${MIN_DISK_GB} GB for '${PRECISION}' preset."
fi

if command -v nvidia-smi >/dev/null 2>&1; then
    echo "NVIDIA GPU driver detected:"
    nvidia-smi --query-gpu=name,driver_version --format=csv,noheader 2>/dev/null || echo "  (nvidia-smi query returned no output)"
else
    echo "[WARN] 'nvidia-smi' not found. Make sure NVIDIA drivers are installed on this GB10 host."
fi

IS_UBUNTU_DEBIAN=0
os_tokens=" ${OS_ID} ${OS_ID_LIKE} "
case "${os_tokens}" in
    *" ubuntu "*|*" debian "*)
        IS_UBUNTU_DEBIAN=1
        ;;
esac

if [ "${IS_UBUNTU_DEBIAN}" -eq 1 ]; then
    echo "OS Family : ubuntu/debian"
else
    echo "OS Family : non-ubuntu (${OS_ID:-unknown})"
    echo "[WARN] This script targets Ubuntu (24.04 / NVIDIA DGX OS). Host package install will be skipped on non-Ubuntu/Debian systems."
fi

# ---------------------------------------------------------------------------
# 2. Host Package Setup (Docker + NVIDIA Container Toolkit on Ubuntu/Debian)
# ---------------------------------------------------------------------------
log_step "2/7 Host package setup (Docker & NVIDIA Container Toolkit)"

install_ubuntu() {
    echo "[info] Using package manager: apt-get (DEBIAN_FRONTEND=noninteractive)"
    apt_get update
    apt_get install -y curl git ca-certificates gnupg python3

    local codename
    codename="$(read_os_field UBUNTU_CODENAME)"
    if [ -z "${codename}" ]; then
        codename="$(read_os_field VERSION_CODENAME)"
    fi
    if [ -z "${codename}" ]; then
        codename="noble"
    fi

    local apt_os="ubuntu"
    if [ "${OS_ID}" = "debian" ]; then
        apt_os="debian"
    fi

    if ! command -v docker >/dev/null 2>&1; then
        echo "[info] Docker not found; installing Docker CE and Compose plugin (${apt_os} ${codename})..."
        run_root install -m 0755 -d /etc/apt/keyrings
        if [ "${DRY_RUN}" -eq 1 ]; then
            echo "[dry-run] (root) curl -fsSL https://download.docker.com/linux/${apt_os}/gpg -o /etc/apt/keyrings/docker.asc"
            echo "[dry-run] (root) chmod a+r /etc/apt/keyrings/docker.asc"
            echo "[dry-run] (root) write /etc/apt/sources.list.d/docker.list (${apt_os} ${codename})"
            echo "[dry-run] (root) env DEBIAN_FRONTEND=noninteractive apt-get update"
        else
            run_root curl -fsSL "https://download.docker.com/linux/${apt_os}/gpg" -o /etc/apt/keyrings/docker.asc
            run_root chmod a+r /etc/apt/keyrings/docker.asc
            printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/%s %s stable\n' \
                "$(dpkg --print-architecture)" "${apt_os}" "${codename}" \
                | run_root tee /etc/apt/sources.list.d/docker.list >/dev/null
            apt_get update
        fi
        apt_get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
        run_root systemctl enable --now docker
    elif ! docker compose version >/dev/null 2>&1; then
        echo "[info] Docker is installed (e.g. docker.io), but 'docker compose' plugin is missing."
        echo "[info] Installing docker-compose-v2 without removing the existing Docker daemon..."
        if [ "${DRY_RUN}" -eq 1 ]; then
            echo "[dry-run] (root) env DEBIAN_FRONTEND=noninteractive apt-get install -y docker-compose-v2 (fallback: docker-compose-plugin)"
        else
            apt_get install -y docker-compose-v2 || apt_get install -y docker-compose-plugin
        fi
    else
        echo "[skip] Docker and Compose v2 plugin already installed."
    fi

    if ! command -v nvidia-ctk >/dev/null 2>&1; then
        echo "[info] Installing NVIDIA Container Toolkit..."
        if [ "${DRY_RUN}" -eq 1 ]; then
            echo "[dry-run] (root) curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey | gpg --dearmor --yes -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg"
            echo "[dry-run] (root) write /etc/apt/sources.list.d/nvidia-container-toolkit.list"
            echo "[dry-run] (root) env DEBIAN_FRONTEND=noninteractive apt-get update"
        else
            run_root install -m 0755 -d /usr/share/keyrings
            curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey \
                | run_root gpg --dearmor --yes -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
            curl -fsSL https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list \
                | sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' \
                | run_root tee /etc/apt/sources.list.d/nvidia-container-toolkit.list >/dev/null
            apt_get update
        fi
        apt_get install -y nvidia-container-toolkit
    else
        echo "[skip] nvidia-container-toolkit already installed."
    fi

    run_root nvidia-ctk runtime configure --runtime=docker
    run_root systemctl restart docker
    echo "[info] Firewall (ufw) untouched: ZERO external host ports are opened (outbound Cloudflare Tunnel only)."
}

if [ "${SKIP_HOST_INSTALL}" -eq 1 ]; then
    echo "[skip] --skip-host-install specified."
elif [ "${IS_UBUNTU_DEBIAN}" -eq 1 ]; then
    install_ubuntu

    target_user="${SUDO_USER:-${USER:-}}"
    if [ -n "${target_user}" ] && [ "${target_user}" != "root" ]; then
        if id -nG "${target_user}" 2>/dev/null | tr ' ' '\n' | grep -qx 'docker'; then
            echo "[skip] User '${target_user}' is already in the 'docker' group."
        else
            echo "[info] Adding user '${target_user}' to the 'docker' group (re-login to use docker without sudo)."
            run_root usermod -aG docker "${target_user}" || echo "[WARN] Could not add '${target_user}' to docker group."
        fi
    fi
else
    echo "[WARN] Skipping automatic host package installation on non-Ubuntu/Debian OS '${OS_PRETTY:-unknown}'."
    echo "       Please ensure Docker, Docker Compose v2, and NVIDIA Container Toolkit are installed, then re-run with --skip-host-install."
fi

# Detect whether this shell needs 'sudo docker' (e.g. fresh docker group addition)
detect_docker_cmd

# ---------------------------------------------------------------------------
# 3. GPU Passthrough Sanity Check
# ---------------------------------------------------------------------------
log_step "3/7 GPU passthrough sanity check"

CUDA_BASE_IMAGE_CHECK="${CUDA_BASE_IMAGE:-nvidia/cuda:13.0.3-devel-ubuntu24.04}"
if [ -f "${PROJECT_ROOT}/.env" ]; then
    env_img="$(grep -E '^CUDA_BASE_IMAGE=' "${PROJECT_ROOT}/.env" | head -n 1 | cut -d= -f2- || true)"
    if [ -n "${env_img}" ]; then
        CUDA_BASE_IMAGE_CHECK="${env_img}"
    fi
fi

if [ "${DRY_RUN}" -eq 1 ]; then
    echo "[dry-run] docker compose version"
    echo "[dry-run] docker run --rm --gpus all ${CUDA_BASE_IMAGE_CHECK} nvidia-smi"
else
    run_docker compose version
    if ! run_docker run --rm --gpus all "${CUDA_BASE_IMAGE_CHECK}" nvidia-smi; then
        echo "[WARN] GPU passthrough sanity check failed. Verify NVIDIA drivers & nvidia-ctk runtime configuration."
        echo "       Continuing carefully; container startup may fail if GPU runtime is misconfigured."
    fi
fi

# ---------------------------------------------------------------------------
# 4. Workspace & .env Initialization
# ---------------------------------------------------------------------------
log_step "4/7 Workspace & .env initialization"

if [ ! -f "${PROJECT_ROOT}/.env" ]; then
    if [ -f "${PROJECT_ROOT}/.env.example" ]; then
        echo "[info] Creating .env from .env.example"
        run_cmd cp "${PROJECT_ROOT}/.env.example" "${PROJECT_ROOT}/.env"
    else
        echo "[WARN] .env.example not found; proceeding with built-in defaults."
    fi
else
    echo "[skip] .env already exists."
fi

run_cmd mkdir -p \
    "${PROJECT_ROOT}/data/models/diffusion_models" \
    "${PROJECT_ROOT}/data/models/text_encoders" \
    "${PROJECT_ROOT}/data/models/vae" \
    "${PROJECT_ROOT}/data/models/loras" \
    "${PROJECT_ROOT}/data/custom_nodes" \
    "${PROJECT_ROOT}/data/input" \
    "${PROJECT_ROOT}/data/output" \
    "${PROJECT_ROOT}/data/user/default/workflows"

# ---------------------------------------------------------------------------
# 5. Model & Workflow Download
# ---------------------------------------------------------------------------
log_step "5/7 Model & workflow download"

if [ "${SKIP_MODEL_DOWNLOAD}" -eq 1 ]; then
    echo "[skip] --skip-model-download specified."
else
    dl_args=()
    if [ "${PRECISION_SET}" -eq 1 ]; then
        dl_args+=(--precision "${PRECISION}")
    fi
    if [ "${WITH_PE}" -eq 1 ]; then
        dl_args+=(--with-prompt-enhancer)
    fi
    if [ "${DRY_RUN}" -eq 1 ]; then
        dl_args+=(--dry-run)
    fi
    "${PROJECT_ROOT}/scripts/download_models.sh" ${dl_args[@]+"${dl_args[@]}"}
fi

# ---------------------------------------------------------------------------
# 6. Build & Launch Stack
# ---------------------------------------------------------------------------
log_step "6/7 Build & launch Docker Compose stack"

# Resolve CLOUDFLARED_TUNNEL_TOKEN from env, .env, or tunnel_token.txt (never print secret)
resolve_tunnel_token() {
    if [ -n "${CLOUDFLARED_TUNNEL_TOKEN:-}" ]; then
        return 0
    fi
    if [ -f "${PROJECT_ROOT}/.env" ]; then
        local env_tok
        env_tok="$(grep -E '^CLOUDFLARED_TUNNEL_TOKEN=' "${PROJECT_ROOT}/.env" | tail -n 1 || true)"
        if [ -n "${env_tok}" ]; then
            env_tok="${env_tok#*=}"
            env_tok="${env_tok#\"}"
            env_tok="${env_tok%\"}"
            env_tok="${env_tok#\'}"
            env_tok="${env_tok%\'}"
            env_tok="$(printf '%s' "${env_tok}" | tr -d '\r\n[:space:]')"
            if [ -n "${env_tok}" ]; then
                export CLOUDFLARED_TUNNEL_TOKEN="${env_tok}"
                return 0
            fi
        fi
    fi
    if [ -s "${PROJECT_ROOT}/tunnel_token.txt" ]; then
        local file_tok
        file_tok="$(tr -d '\r\n[:space:]' < "${PROJECT_ROOT}/tunnel_token.txt")"
        if [ -n "${file_tok}" ]; then
            export CLOUDFLARED_TUNNEL_TOKEN="${file_tok}"
            echo "[info] Using Cloudflare tunnel token from tunnel_token.txt"
            return 0
        fi
    fi
    return 1
}

if [ "${DRY_RUN}" -eq 0 ]; then
    if ! resolve_tunnel_token; then
        echo "[ERROR] CLOUDFLARED_TUNNEL_TOKEN is not set." >&2
        echo "        Set CLOUDFLARED_TUNNEL_TOKEN in .env or place the token in tunnel_token.txt." >&2
        exit 1
    fi
fi

if [ "${SKIP_BUILD}" -eq 1 ]; then
    echo "[skip] --skip-build specified."
else
    run_docker compose -f "${PROJECT_ROOT}/docker-compose.yml" build
fi

run_docker compose -f "${PROJECT_ROOT}/docker-compose.yml" up -d

# ---------------------------------------------------------------------------
# 7. Wait for Health & Verify Cloudflare Tunnel Connection
# ---------------------------------------------------------------------------
log_step "7/7 Waiting for ComfyUI health & Cloudflare Tunnel connection"

if [ "${DRY_RUN}" -eq 1 ]; then
    echo "[dry-run] ${PROJECT_ROOT}/scripts/tunnel_url.sh --wait 90"
    echo ""
    echo "Dry-run completed. No host changes were made."
    exit 0
fi

COMPOSE_CMD_FOR_TUNNEL="docker compose"
if [ "${USE_SUDO_DOCKER}" -eq 1 ]; then
    COMPOSE_CMD_FOR_TUNNEL="sudo docker compose"
fi

TUNNEL_STATUS="$(COMPOSE_CMD="${COMPOSE_CMD_FOR_TUNNEL}" "${PROJECT_ROOT}/scripts/tunnel_url.sh" --wait 90)"

cat <<EOF

====================================================================
  ComfyUI + MiniMax-H3-Image is running!
--------------------------------------------------------------------
  Cloudflare Tunnel status (zero external host ports opened):
    ${TUNNEL_STATUS}

  Access & configuration notes:
    - Access ComfyUI using your Cloudflare custom domain.
    - Ensure the Cloudflare Zero Trust Public Hostname points to:
        Service: HTTP  /  comfyui:8188
    - All models/outputs persist under ./data/
    - Ubuntu firewall (ufw) was left untouched; zero ports opened.

  Useful commands:
    Check tunnel     : ./scripts/tunnel_url.sh --once
    View logs        : ${COMPOSE_CMD_FOR_TUNNEL} logs -f
    Stop stack       : ${COMPOSE_CMD_FOR_TUNNEL} down
    Re-run downloads : ./scripts/download_models.sh --precision ${PRECISION}
====================================================================
EOF
