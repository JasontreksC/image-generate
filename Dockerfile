# Multi-arch CUDA 13 base image for NVIDIA GB10 (Grace-Blackwell, linux/arm64, sm_121)
ARG CUDA_BASE_IMAGE=nvidia/cuda:13.0.3-devel-ubuntu24.04
FROM ${CUDA_BASE_IMAGE}

ARG PYTORCH_INDEX_URL=https://download.pytorch.org/whl/cu130
ARG COMFYUI_REF=master

ENV DEBIAN_FRONTEND=noninteractive \
    PYTHONUNBUFFERED=1 \
    PIP_NO_CACHE_DIR=1 \
    TORCH_CUDA_ARCH_LIST="12.0 12.1+PTX" \
    VIRTUAL_ENV=/opt/venv \
    PATH="/opt/venv/bin:${PATH}"

RUN apt-get update && apt-get install -y --no-install-recommends \
    python3 \
    python3-venv \
    python3-pip \
    python3-dev \
    git \
    curl \
    ca-certificates \
    ffmpeg \
    libgl1 \
    libglib2.0-0 \
    build-essential \
    cmake \
    ninja-build \
    && rm -rf /var/lib/apt/lists/*

# Create an isolated virtualenv to avoid Ubuntu 24.04 PEP 668 externally-managed errors
RUN python3 -m venv "${VIRTUAL_ENV}" && \
    pip install --upgrade pip setuptools wheel

# Install ARM64 CUDA 13 PyTorch wheels supporting Blackwell (sm_120/sm_121)
RUN pip install --index-url "${PYTORCH_INDEX_URL}" \
    torch torchvision torchaudio

# Install ComfyUI (>= v0.45.0 required for native MiniMax-H3-Image support)
RUN git clone https://github.com/comfyanonymous/ComfyUI.git /app/ComfyUI && \
    cd /app/ComfyUI && \
    git checkout "${COMFYUI_REF}" && \
    pip install -r requirements.txt && \
    pip install comfyui-workflow-templates && \
    (pip install comfy-kitchen || echo "[WARN] comfy-kitchen unavailable for this platform/version; continuing without it.")

# Stage ComfyUI-Manager outside the bind-mounted custom_nodes path
RUN git clone --depth 1 https://github.com/ltdrdata/ComfyUI-Manager.git /opt/comfyui-manager && \
    if [ -f /opt/comfyui-manager/requirements.txt ]; then \
        pip install -r /opt/comfyui-manager/requirements.txt; \
    fi

COPY docker/entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod +x /usr/local/bin/entrypoint.sh

WORKDIR /app/ComfyUI

# Container-internal documentation only; no host port is published in docker-compose.yml
EXPOSE 8188

HEALTHCHECK --interval=15s --timeout=5s --start-period=60s --retries=20 \
    CMD curl -fsS http://127.0.0.1:8188/system_stats >/dev/null || exit 1

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
