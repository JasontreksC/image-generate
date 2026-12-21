#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

# Load .env defaults without overriding explicitly set environment variables
if [ -f "${PROJECT_ROOT}/.env" ]; then
    while IFS= read -r line || [ -n "${line}" ]; do
        case "${line}" in
            ''|'#'*) continue ;;
        esac
        key="${line%%=*}"
        val="${line#*=}"
        key="$(printf '%s' "${key}" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
        case "${key}" in
            ''|*[!A-Za-z0-9_]*) continue ;;
        esac
        if [ -z "${!key+x}" ]; then
            export "${key}=${val}"
        fi
    done < "${PROJECT_ROOT}/.env"
fi

PRECISION="${MINIMAX_PRECISION:-int8}"
WITH_PE="${DOWNLOAD_PROMPT_ENHANCER:-0}"
HF_REPO="${HF_REPO:-Comfy-Org/MiniMax-H3-Image}"
HF_TOKEN="${HF_TOKEN:-}"
if [ -z "${HF_TOKEN}" ] && [ -s "${PROJECT_ROOT}/hf_token.txt" ]; then
    HF_TOKEN="$(tr -d '\r\n[:space:]' < "${PROJECT_ROOT}/hf_token.txt")"
    if [ -n "${HF_TOKEN}" ]; then
        echo "[info] Using Hugging Face token from hf_token.txt"
    fi
fi
DATA_DIR="${PROJECT_ROOT}/data"
DRY_RUN=0

usage() {
    cat <<'EOF'
Usage: scripts/download_models.sh [OPTIONS]

Download MiniMax-H3-Image weights and official ComfyUI workflow templates.

Options:
  --precision <mode>       Model precision: int8 | bf16 | nvfp4 | w4a8 (default: int8)
  --with-prompt-enhancer   Also download Qwen3.8 27B Prompt Enhancer model
  --data-dir <path>        Target data directory (default: ./data)
  --dry-run                Print planned downloads without downloading files
  -h, --help               Show this help message
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --precision)
            [ $# -ge 2 ] || { echo "[ERROR] --precision requires a value" >&2; exit 1; }
            PRECISION="$2"
            shift 2
            ;;
        --precision=*)
            PRECISION="${1#*=}"
            shift
            ;;
        --with-prompt-enhancer)
            WITH_PE=1
            shift
            ;;
        --data-dir)
            [ $# -ge 2 ] || { echo "[ERROR] --data-dir requires a path" >&2; exit 1; }
            DATA_DIR="$2"
            shift 2
            ;;
        --data-dir=*)
            DATA_DIR="${1#*=}"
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
    int8)
        DIFFUSION_FILE="minimax_h3_image_pruned_int8_convrot.safetensors"
        TEXT_ENCODER_FILE="qwen3vl_32b_minimax_h3_int8_convrot.safetensors"
        ;;
    bf16)
        DIFFUSION_FILE="minimax_h3_image_pruned_bf16.safetensors"
        TEXT_ENCODER_FILE="qwen3vl_32b_minimax_h3_int8_convrot.safetensors"
        ;;
    nvfp4)
        DIFFUSION_FILE="minimax_h3_image_pruned_nvfp4.safetensors"
        TEXT_ENCODER_FILE="qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors"
        ;;
    w4a8)
        DIFFUSION_FILE="minimax_h3_image_pruned_w4a8.safetensors"
        TEXT_ENCODER_FILE="qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors"
        ;;
    *)
        echo "[ERROR] Invalid precision '${PRECISION}'. Expected one of: int8, bf16, nvfp4, w4a8" >&2
        exit 1
        ;;
esac

VAE_FILE="minimax_h3_image_vae_fp16.safetensors"
PE_FILE="qwen3.8_27b_minimax_h3_image_pe_w4a8_gptq.safetensors"

if [ "${DRY_RUN}" -eq 0 ]; then
    mkdir -p \
        "${DATA_DIR}/models/diffusion_models" \
        "${DATA_DIR}/models/text_encoders" \
        "${DATA_DIR}/models/vae" \
        "${DATA_DIR}/models/loras" \
        "${DATA_DIR}/user/default/workflows"
fi

HF_TREE_CACHE=""
if [ "${DRY_RUN}" -eq 0 ]; then
    tmp_tree="$(mktemp)"
    curl_auth_args=()
    if [ -n "${HF_TOKEN}" ]; then
        curl_auth_args=(-H "Authorization: Bearer ${HF_TOKEN}")
    fi
    if curl -fsSL --retry 3 --retry-delay 3 ${curl_auth_args[@]+"${curl_auth_args[@]}"} \
        "https://huggingface.co/api/models/${HF_REPO}/tree/main?recursive=true" \
        -o "${tmp_tree}" 2>/dev/null; then
        HF_TREE_CACHE="${tmp_tree}"
        trap 'rm -f "${HF_TREE_CACHE}"' EXIT
    else
        rm -f "${tmp_tree}"
        echo "[WARN] Could not query Hugging Face tree API for ${HF_REPO}; using default paths."
    fi
fi

resolve_hf_path() {
    local subdir="$1"
    local filename="$2"
    local fallback="${subdir}/${filename}"

    if [ -z "${HF_TREE_CACHE}" ] || [ ! -s "${HF_TREE_CACHE}" ]; then
        printf '%s' "${fallback}"
        return 0
    fi

    local resolved=""
    if command -v python3 >/dev/null 2>&1; then
        resolved="$(python3 - "${HF_TREE_CACHE}" "${fallback}" "${filename}" <<'PY'
import json, sys
tree_file, preferred, basename = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    with open(tree_file, "r", encoding="utf-8") as f:
        items = json.load(f)
except Exception:
    sys.exit(0)
paths = [it.get("path", "") for it in items if isinstance(it, dict) and it.get("type") == "file"]
if preferred in paths:
    print(preferred)
else:
    for p in paths:
        if p == basename or p.endswith("/" + basename):
            print(p)
            break
PY
)"
    elif command -v jq >/dev/null 2>&1; then
        resolved="$(jq -r --arg pref "${fallback}" --arg base "${filename}" '
            [ .[] | select(.type=="file") | .path ] as $paths |
            if ($paths | index($pref)) != null then $pref
            else ($paths | map(select(. == $base or endswith("/" + $base))) | first // "")
            end
        ' "${HF_TREE_CACHE}" 2>/dev/null || true)"
    fi

    if [ -n "${resolved}" ]; then
        printf '%s' "${resolved}"
    else
        printf '%s' "${fallback}"
    fi
}

download_hf_file() {
    local subdir="$1"
    local filename="$2"
    local remote_path
    remote_path="$(resolve_hf_path "${subdir}" "${filename}")"
    local url="https://huggingface.co/${HF_REPO}/resolve/main/${remote_path}"
    local dest="${DATA_DIR}/models/${subdir}/${filename}"
    local part="${dest}.part"

    if [ "${DRY_RUN}" -eq 1 ]; then
        echo "[dry-run] MODEL ${subdir}/${filename}"
        echo "          URL : ${url}"
        echo "          DEST: ${dest}"
        return 0
    fi

    if [ -s "${dest}" ]; then
        echo "[skip] Already exists: ${dest}"
        return 0
    fi

    echo "[download] ${filename} -> ${dest}"
    curl_args=(-fL --retry 5 --retry-delay 5 -C - -o "${part}")
    if [ -n "${HF_TOKEN}" ]; then
        curl_args+=(-H "Authorization: Bearer ${HF_TOKEN}")
    fi

    local http_code=""
    if ! http_code="$(curl -w '%{http_code}' "${curl_args[@]}" "${url}")"; then
        if [ "${http_code}" = "401" ] || [ "${http_code}" = "403" ]; then
            echo "[ERROR] Access denied (HTTP ${http_code}) downloading ${url}." >&2
            echo "        Please accept the MiniMax-H3-Image Community License on Hugging Face and set HF_TOKEN in .env." >&2
        else
            echo "[ERROR] Failed to download ${url} (HTTP ${http_code:-unknown})." >&2
            echo "        Partial file kept at ${part} so re-running will resume." >&2
        fi
        exit 1
    fi

    mv -f "${part}" "${dest}"
    echo "[done] ${dest}"
}

download_workflow_template() {
    local wf_name="$1"
    local url="https://raw.githubusercontent.com/Comfy-Org/workflow_templates/main/templates/${wf_name}"
    local dest="${DATA_DIR}/user/default/workflows/${wf_name}"

    if [ "${DRY_RUN}" -eq 1 ]; then
        echo "[dry-run] WORKFLOW ${wf_name}"
        echo "          URL : ${url}"
        echo "          DEST: ${dest}"
        return 0
    fi

    if [ -s "${dest}" ]; then
        echo "[skip] Workflow already exists: ${dest}"
        return 0
    fi

    if curl -fsSL --retry 3 --retry-delay 3 -o "${dest}.part" "${url}"; then
        mv -f "${dest}.part" "${dest}"
        echo "[done] Workflow saved: ${dest}"
    else
        rm -f "${dest}.part"
        echo "[WARN] Could not download workflow template ${wf_name} (non-fatal)."
    fi
}

echo "[info] MiniMax-H3-Image repo     : ${HF_REPO}"
echo "[info] Precision preset          : ${PRECISION}"
echo "[info] Download prompt enhancer  : ${WITH_PE}"
echo "[info] Target data directory     : ${DATA_DIR}"

download_hf_file "diffusion_models" "${DIFFUSION_FILE}"
download_hf_file "text_encoders" "${TEXT_ENCODER_FILE}"
download_hf_file "vae" "${VAE_FILE}"

if [ "${WITH_PE}" = "1" ]; then
    download_hf_file "text_encoders" "${PE_FILE}"
fi

download_workflow_template "image_minimax_h3_image_t2i.json"
download_workflow_template "image_minimax_h3_image_edit.json"
download_workflow_template "image_minimax_h3_image_character_swap.json"

echo "[info] Model and workflow download step finished."
