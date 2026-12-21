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
QWEN35_HF_REPO="${QWEN35_HF_REPO:-Comfy-Org/Qwen3.5}"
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
AUX_CLIP_FILE="qwen3.5_9b_w4a8_gptq.safetensors"
PE_FILE="qwen3.8_27b_minimax_h3_image_pe_w4a8_gptq.safetensors"

if [ "${DRY_RUN}" -eq 0 ]; then
    mkdir -p \
        "${DATA_DIR}/models/diffusion_models" \
        "${DATA_DIR}/models/text_encoders" \
        "${DATA_DIR}/models/vae" \
        "${DATA_DIR}/models/loras" \
        "${DATA_DIR}/user/default/workflows"
fi

HF_TREE_CACHE_DIR=""
if [ "${DRY_RUN}" -eq 0 ]; then
    HF_TREE_CACHE_DIR="$(mktemp -d)"
    trap 'rm -rf "${HF_TREE_CACHE_DIR}"' EXIT
fi

tree_cache_file() {
    local repo="$1"
    local safe
    safe="$(printf '%s' "${repo}" | tr '/:' '__')"
    printf '%s/%s.json' "${HF_TREE_CACHE_DIR}" "${safe}"
}

ensure_hf_tree_cache() {
    local repo="$1"
    if [ -z "${HF_TREE_CACHE_DIR}" ]; then
        return 1
    fi
    local cache_file
    cache_file="$(tree_cache_file "${repo}")"
    local fail_marker="${cache_file}.failed"
    if [ -s "${cache_file}" ]; then
        return 0
    fi
    if [ -f "${fail_marker}" ]; then
        return 1
    fi
    local curl_auth_args=()
    if [ -n "${HF_TOKEN}" ]; then
        curl_auth_args=(-H "Authorization: Bearer ${HF_TOKEN}")
    fi
    if curl -fsSL --retry 3 --retry-delay 3 ${curl_auth_args[@]+"${curl_auth_args[@]}"} \
        "https://huggingface.co/api/models/${repo}/tree/main?recursive=true" \
        -o "${cache_file}" 2>/dev/null && [ -s "${cache_file}" ]; then
        return 0
    fi
    rm -f "${cache_file}"
    touch "${fail_marker}"
    echo "[WARN] Could not query Hugging Face tree API for ${repo}; using default paths."
    return 1
}

# Echoes resolved path.
# Returns: 0 = found in repo tree, 1 = repo tree valid but file absent, 2 = tree unavailable (use fallback)
find_hf_path() {
    local repo="$1"
    local subdir="$2"
    local filename="$3"
    local fallback="${subdir}/${filename}"

    if ! ensure_hf_tree_cache "${repo}"; then
        printf '%s' "${fallback}"
        return 2
    fi

    local cache_file
    cache_file="$(tree_cache_file "${repo}")"
    local status_out=""
    if command -v python3 >/dev/null 2>&1; then
        status_out="$(python3 - "${cache_file}" "${fallback}" "${filename}" <<'PY'
import json, sys
tree_file, preferred, basename = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    with open(tree_file, "r", encoding="utf-8") as f:
        items = json.load(f)
    if not isinstance(items, list):
        raise ValueError("not a list")
except Exception:
    print("UNAVAIL")
    sys.exit(0)
paths = [it.get("path", "") for it in items if isinstance(it, dict) and it.get("type") == "file"]
if preferred in paths:
    print("FOUND:" + preferred)
else:
    for p in paths:
        if p == basename or p.endswith("/" + basename):
            print("FOUND:" + p)
            sys.exit(0)
    print("MISSING")
PY
)"
    elif command -v jq >/dev/null 2>&1; then
        status_out="$(jq -r --arg pref "${fallback}" --arg base "${filename}" '
            if type != "array" then "UNAVAIL"
            else
                [ .[] | select(.type=="file") | .path ] as $paths |
                if ($paths | index($pref)) != null then "FOUND:" + $pref
                else
                    (($paths | map(select(. == $base or endswith("/" + $base))) | first) // "") as $m |
                    if $m != "" then "FOUND:" + $m else "MISSING" end
                end
            end
        ' "${cache_file}" 2>/dev/null || echo "UNAVAIL")"
    else
        status_out="UNAVAIL"
    fi

    case "${status_out}" in
        FOUND:*)
            printf '%s' "${status_out#FOUND:}"
            return 0
            ;;
        MISSING)
            return 1
            ;;
        *)
            printf '%s' "${fallback}"
            return 2
            ;;
    esac
}

download_hf_file() {
    local subdir="$1"
    local filename="$2"
    local primary_repo="${3:-${HF_REPO}}"
    local fallback_repo="${4:-}"
    local dest="${DATA_DIR}/models/${subdir}/${filename}"
    local part="${dest}.part"

    if [ "${DRY_RUN}" -eq 1 ]; then
        echo "[dry-run] MODEL ${subdir}/${filename}"
        echo "          URL : https://huggingface.co/${primary_repo}/resolve/main/${subdir}/${filename}"
        if [ -n "${fallback_repo}" ]; then
            echo "          ALT : https://huggingface.co/${fallback_repo}/resolve/main/${subdir}/${filename}"
        fi
        echo "          DEST: ${dest}"
        return 0
    fi

    if [ -s "${dest}" ]; then
        echo "[skip] Already exists: ${dest}"
        return 0
    fi

    local repos=("${primary_repo}")
    if [ -n "${fallback_repo}" ] && [ "${fallback_repo}" != "${primary_repo}" ]; then
        repos+=("${fallback_repo}")
    fi

    local candidate_urls=()
    local repo
    local remote_path
    local rc
    for repo in "${repos[@]}"; do
        rc=0
        remote_path="$(find_hf_path "${repo}" "${subdir}" "${filename}")" || rc=$?
        if [ "${rc}" -eq 0 ] || [ "${rc}" -eq 2 ]; then
            candidate_urls+=("https://huggingface.co/${repo}/resolve/main/${remote_path}")
        fi
    done

    # If tree API returned empty/missing for all repos, still try default paths in order
    if [ "${#candidate_urls[@]}" -eq 0 ]; then
        for repo in "${repos[@]}"; do
            candidate_urls+=("https://huggingface.co/${repo}/resolve/main/${subdir}/${filename}")
        done
    fi

    local curl_args=(-fL --retry 5 --retry-delay 5 -C - -o "${part}")
    if [ -n "${HF_TOKEN}" ]; then
        curl_args+=(-H "Authorization: Bearer ${HF_TOKEN}")
    fi

    local total="${#candidate_urls[@]}"
    local idx=0
    local url
    local http_code=""
    for url in "${candidate_urls[@]}"; do
        idx=$((idx + 1))
        echo "[download] ${filename} -> ${dest}"
        echo "           source: ${url}"
        http_code=""
        if http_code="$(curl -w '%{http_code}' "${curl_args[@]}" "${url}")"; then
            mv -f "${part}" "${dest}"
            echo "[done] ${dest}"
            return 0
        fi
        if [ "${http_code}" = "404" ] && [ "${idx}" -lt "${total}" ]; then
            echo "[WARN] Not found (HTTP 404) at ${url}; trying fallback repository..."
            rm -f "${part}"
            continue
        fi
        if [ "${http_code}" = "401" ] || [ "${http_code}" = "403" ]; then
            echo "[ERROR] Access denied (HTTP ${http_code}) downloading ${url}." >&2
            echo "        Please accept the MiniMax-H3-Image Community License on Hugging Face and set HF_TOKEN in .env." >&2
        else
            echo "[ERROR] Failed to download ${url} (HTTP ${http_code:-unknown})." >&2
            echo "        Partial file kept at ${part} so re-running will resume." >&2
        fi
        exit 1
    done
    exit 1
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

download_hf_file "diffusion_models" "${DIFFUSION_FILE}" "${HF_REPO}"
download_hf_file "text_encoders" "${TEXT_ENCODER_FILE}" "${HF_REPO}"
download_hf_file "text_encoders" "${AUX_CLIP_FILE}" "${HF_REPO}" "${QWEN35_HF_REPO}"
download_hf_file "vae" "${VAE_FILE}" "${HF_REPO}"

if [ "${WITH_PE}" = "1" ]; then
    download_hf_file "text_encoders" "${PE_FILE}" "${HF_REPO}"
fi

download_workflow_template "image_minimax_h3_image_t2i.json"
download_workflow_template "image_minimax_h3_image_edit.json"
download_workflow_template "image_minimax_h3_image_character_swap.json"

echo "[info] Model and workflow download step finished."
