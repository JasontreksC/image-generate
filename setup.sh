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

usage() {
    cat <<'EOF'
Usage: ./setup.sh [OPTIONS]

Set up ComfyUI + MiniMax-H3-Image with Docker Compose and a temporary
trycloudflare.com tunnel (zero external host ports opened).

Target hardware: NVIDIA GB10 Dell Pro (ARM64 / Blackwell sm_121 / 128GB unified memory)
Supported OS   : Red Hat family (RHEL, Rocky, AlmaLinux, CentOS Stream, Fedora)
                 and Ubuntu/Debian (NVIDIA DGX OS)

Options:
  --precision <mode>       Model precision: int8 | bf16 | nvfp4 | w4a8 (default: int8)
  --with-prompt-enhancer   Also download Qwen3.8 27B Prompt Enhancer model
  --skip-host-install      Skip Docker CE / NVIDIA Container Toolkit installation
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

is_podman_docker_shim() {
    if command -v docker >/dev/null 2>&1; then
        if docker --version 2>&1 | grep -qi 'podman'; then
            return 0
        fi
    fi
    return 1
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

# Classify OS family
OS_FAMILY="unknown"
os_tokens=" ${OS_ID} ${OS_ID_LIKE} "
case "${os_tokens}" in
    *" rhel "*|*" fedora "*|*" centos "*|*" rocky "*|*" almalinux "*|*" ol "*)
        OS_FAMILY="redhat"
        ;;
    *" ubuntu "*|*" debian "*)
        OS_FAMILY="debian"
        ;;
esac
echo "OS Family : ${OS_FAMILY}"

# ---------------------------------------------------------------------------
# 2. Host Package Setup (Docker CE + NVIDIA Container Toolkit)
# ---------------------------------------------------------------------------
log_step "2/7 Host package setup (Docker CE & NVIDIA Container Toolkit)"

install_redhat() {
    local pkg_mgr="dnf"
    if ! command -v dnf >/dev/null 2>&1; then
        pkg_mgr="yum"
    fi

    echo "[info] Using package manager: ${pkg_mgr}"
    run_root "${pkg_mgr}" install -y curl git ca-certificates python3

    local need_docker=0
    if ! command -v docker >/dev/null 2>&1 || is_podman_docker_shim; then
        need_docker=1
    elif ! docker compose version >/dev/null 2>&1; then
        need_docker=1
    fi

    if [ "${need_docker}" -eq 1 ]; then
        if is_podman_docker_shim; then
            echo "[WARN] Detected podman-docker shim; installing Docker CE so NVIDIA Container Toolkit & Compose work reliably."
        fi
        local repo_flavor="centos"
        case "${OS_ID}" in
            rhel)
                repo_flavor="rhel"
                ;;
            fedora)
                repo_flavor="fedora"
                ;;
            centos|rocky|almalinux|ol|*)
                repo_flavor="centos"
                ;;
        esac
        local docker_repo_url="https://download.docker.com/linux/${repo_flavor}/docker-ce.repo"
        echo "[info] Configuring Docker CE repository: ${docker_repo_url}"
        if [ "${DRY_RUN}" -eq 1 ]; then
            echo "[dry-run] (root) curl -fsSL ${docker_repo_url} -o /etc/yum.repos.d/docker-ce.repo"
        else
            run_root curl -fsSL "${docker_repo_url}" -o /etc/yum.repos.d/docker-ce.repo
        fi
        run_root "${pkg_mgr}" install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
        run_root systemctl enable --now docker
    else
        echo "[skip] Docker CE and Compose plugin already installed."
    fi

    if ! command -v nvidia-ctk >/dev/null 2>&1; then
        local nctk_repo_url="https://nvidia.github.io/libnvidia-container/stable/rpm/nvidia-container-toolkit.repo"
        echo "[info] Configuring NVIDIA Container Toolkit repository: ${nctk_repo_url}"
        if [ "${DRY_RUN}" -eq 1 ]; then
            echo "[dry-run] (root) curl -fsSL ${nctk_repo_url} -o /etc/yum.repos.d/nvidia-container-toolkit.repo"
        else
            run_root curl -fsSL "${nctk_repo_url}" -o /etc/yum.repos.d/nvidia-container-toolkit.repo
        fi
        run_root "${pkg_mgr}" install -y nvidia-container-toolkit
    else
        echo "[skip] nvidia-container-toolkit already installed."
    fi

    run_root nvidia-ctk runtime configure --runtime=docker
    run_root systemctl restart docker

    if command -v getenforce >/dev/null 2>&1; then
        local selinux_mode
        selinux_mode="$(getenforce 2>/dev/null || echo 'Unknown')"
        if [ "${selinux_mode}" = "Enforcing" ]; then
            echo "[info] SELinux is Enforcing: enabling container_use_devices boolean (and docker-compose.yml sets security_opt: label=disable)."
            if command -v setsebool >/dev/null 2>&1; then
                run_root setsebool -P container_use_devices on || echo "[WARN] Could not set container_use_devices boolean; continuing."
            fi
        fi
    fi

    echo "[info] Firewall untouched: ZERO external host ports are opened (outbound trycloudflare tunnel only)."
}

install_debian() {
    echo "[info] Using package manager: apt-get"
    run_root apt-get update
    run_root apt-get install -y curl git ca-certificates gnupg python3

    local need_docker=0
    if ! command -v docker >/dev/null 2>&1; then
        need_docker=1
    elif ! docker compose version >/dev/null 2>&1; then
        need_docker=1
    fi

    if [ "${need_docker}" -eq 1 ]; then
        echo "[info] Installing Docker CE and Compose plugin..."
        run_root install -m 0755 -d /etc/apt/keyrings
        local apt_os="ubuntu"
        if [ "${OS_ID}" = "debian" ]; then
            apt_os="debian"
        fi
        local codename
        codename="$(read_os_field VERSION_CODENAME)"
        if [ -z "${codename}" ]; then
            codename="noble"
        fi
        if [ "${DRY_RUN}" -eq 1 ]; then
            echo "[dry-run] (root) install Docker APT gpg key & repo (${apt_os} ${codename})"
        else
            run_root curl -fsSL "https://download.docker.com/linux/${apt_os}/gpg" -o /etc/apt/keyrings/docker.asc
            run_root chmod a+r /etc/apt/keyrings/docker.asc
            printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/%s %s stable\n' \
                "$(dpkg --print-architecture)" "${apt_os}" "${codename}" \
                | run_root tee /etc/apt/sources.list.d/docker.list >/dev/null
            run_root apt-get update
        fi
        run_root apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
        run_root systemctl enable --now docker
    else
        echo "[skip] Docker CE and Compose plugin already installed."
    fi

    if ! command -v nvidia-ctk >/dev/null 2>&1; then
        echo "[info] Installing NVIDIA Container Toolkit..."
        if [ "${DRY_RUN}" -eq 1 ]; then
            echo "[dry-run] (root) install NVIDIA Container Toolkit APT gpg key & repo"
        else
            run_root install -m 0755 -d /usr/share/keyrings
            run_root curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey \
                -o /tmp/nvidia-container-toolkit.gpgkey
            run_root gpg --dearmor --yes -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg \
                /tmp/nvidia-container-toolkit.gpgkey
            rm -f /tmp/nvidia-container-toolkit.gpgkey
            curl -fsSL https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list \
                | sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' \
                | run_root tee /etc/apt/sources.list.d/nvidia-container-toolkit.list >/dev/null
            run_root apt-get update
        fi
        run_root apt-get install -y nvidia-container-toolkit
    else
        echo "[skip] nvidia-container-toolkit already installed."
    fi

    run_root nvidia-ctk runtime configure --runtime=docker
    run_root systemctl restart docker
    echo "[info] Firewall untouched: ZERO external host ports are opened (outbound trycloudflare tunnel only)."
}

if [ "${SKIP_HOST_INSTALL}" -eq 1 ]; then
    echo "[skip] --skip-host-install specified."
else
    case "${OS_FAMILY}" in
        redhat)
            install_redhat
            ;;
        debian)
            install_debian
            ;;
        *)
            echo "[WARN] Unsupported or unrecognized OS '${OS_PRETTY:-unknown}'. Skipping automatic host package installation."
            echo "       Please ensure Docker CE, Docker Compose v2, and NVIDIA Container Toolkit are installed, then re-run with --skip-host-install."
            ;;
    esac

    target_user="${SUDO_USER:-${USER:-}}"
    if [ -n "${target_user}" ] && [ "${target_user}" != "root" ]; then
        if id -nG "${target_user}" 2>/dev/null | tr ' ' '\n' | grep -qx 'docker'; then
            echo "[skip] User '${target_user}' is already in the 'docker' group."
        else
            echo "[info] Adding user '${target_user}' to the 'docker' group (re-login to take effect without sudo)."
            run_root usermod -aG docker "${target_user}" || echo "[WARN] Could not add '${target_user}' to docker group."
        fi
    fi
fi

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
    echo "[dry-run] docker run --rm --gpus all --security-opt=label=disable ${CUDA_BASE_IMAGE_CHECK} nvidia-smi"
else
    docker compose version
    if ! docker run --rm --gpus all --security-opt=label=disable "${CUDA_BASE_IMAGE_CHECK}" nvidia-smi; then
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

if [ "${SKIP_BUILD}" -eq 1 ]; then
    echo "[skip] --skip-build specified."
else
    run_cmd docker compose -f "${PROJECT_ROOT}/docker-compose.yml" build
fi

run_cmd docker compose -f "${PROJECT_ROOT}/docker-compose.yml" up -d

# ---------------------------------------------------------------------------
# 7. Wait for Health & Print trycloudflare.com URL
# ---------------------------------------------------------------------------
log_step "7/7 Waiting for ComfyUI health & trycloudflare.com tunnel URL"

if [ "${DRY_RUN}" -eq 1 ]; then
    echo "[dry-run] ${PROJECT_ROOT}/scripts/tunnel_url.sh --wait 90"
    echo ""
    echo "Dry-run completed. No host changes were made."
    exit 0
fi

TUNNEL_URL="$("${PROJECT_ROOT}/scripts/tunnel_url.sh" --wait 90)"

cat <<EOF

====================================================================
  ComfyUI + MiniMax-H3-Image is running!
--------------------------------------------------------------------
  Public URL (temporary, no external host ports opened):
    ${TUNNEL_URL}

  Security & persistence notes:
    - The trycloudflare.com URL is temporary (changes on restart)
      and has NO authentication by default. Do not share widely.
    - All models/outputs persist under ./data/
    - No host firewall ports were opened.

  Useful commands:
    Check tunnel URL : ./scripts/tunnel_url.sh --once
    View logs        : docker compose logs -f
    Stop stack       : docker compose down
    Re-run downloads : ./scripts/download_models.sh --precision ${PRECISION}
====================================================================
EOF
