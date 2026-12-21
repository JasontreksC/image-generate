#!/usr/bin/env bash
set -Eeuo pipefail

COMFYUI_DIR="${COMFYUI_DIR:-/app/ComfyUI}"
MANAGER_SRC="${MANAGER_SRC:-/opt/comfyui-manager}"
COMFYUI_EXTRA_ARGS="${COMFYUI_EXTRA_ARGS:-}"
DRY_RUN="${DRY_RUN:-0}"

# Ensure persistent directory layout exists under mounted volumes
mkdir -p \
    "${COMFYUI_DIR}/models/diffusion_models" \
    "${COMFYUI_DIR}/models/text_encoders" \
    "${COMFYUI_DIR}/models/vae" \
    "${COMFYUI_DIR}/models/loras" \
    "${COMFYUI_DIR}/custom_nodes" \
    "${COMFYUI_DIR}/input" \
    "${COMFYUI_DIR}/output" \
    "${COMFYUI_DIR}/user/default/workflows"

# Seed ComfyUI-Manager into bind-mounted custom_nodes if absent
if [ ! -d "${COMFYUI_DIR}/custom_nodes/ComfyUI-Manager" ] && [ -d "${MANAGER_SRC}" ]; then
    echo "[entrypoint] Seeding ComfyUI-Manager into ${COMFYUI_DIR}/custom_nodes/ComfyUI-Manager"
    cp -a "${MANAGER_SRC}" "${COMFYUI_DIR}/custom_nodes/ComfyUI-Manager"
fi

extra_args=()
if [ -n "${COMFYUI_EXTRA_ARGS}" ]; then
    read -r -a extra_args <<< "${COMFYUI_EXTRA_ARGS}"
fi

cmd=(python3 "${COMFYUI_DIR}/main.py" --listen 0.0.0.0 --port 8188 ${extra_args[@]+"${extra_args[@]}"})

if [ "${DRY_RUN}" = "1" ]; then
    printf '[entrypoint][dry-run] %s\n' "${cmd[*]}"
    exit 0
fi

echo "[entrypoint] Starting ComfyUI: ${cmd[*]}"
exec "${cmd[@]}"
