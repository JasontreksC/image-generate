#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

PASS_COUNT=0
FAIL_COUNT=0

pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    printf '  [PASS] %s\n' "$1"
}

fail() {
    FAIL_COUNT=$((FAIL_COUNT + 1))
    printf '  [FAIL] %s\n' "$1" >&2
}

TMP_ROOT="$(mktemp -d)"
trap 'rm -rf "${TMP_ROOT}"' EXIT

SCRIPTS=(
    "${PROJECT_ROOT}/setup.sh"
    "${PROJECT_ROOT}/docker/entrypoint.sh"
    "${PROJECT_ROOT}/scripts/download_models.sh"
    "${PROJECT_ROOT}/scripts/tunnel_url.sh"
    "${PROJECT_ROOT}/scripts/verify.sh"
)

# ---------------------------------------------------------------------------
# Layer 1: Line endings, permissions, and shebangs
# ---------------------------------------------------------------------------
echo "=== Layer 1: Line endings, permissions & shebangs ==="
for f in "${SCRIPTS[@]}" "${PROJECT_ROOT}/Dockerfile" "${PROJECT_ROOT}/docker-compose.yml" "${PROJECT_ROOT}/.env.example" "${PROJECT_ROOT}/README.md"; do
    rel="${f#"${PROJECT_ROOT}/"}"
    if [ ! -f "${f}" ]; then
        fail "Missing expected file: ${rel}"
        continue
    fi
    if LC_ALL=C grep -q $'\r' "${f}"; then
        fail "CRLF line endings found in ${rel}"
    else
        pass "LF line endings: ${rel}"
    fi
done

for s in "${SCRIPTS[@]}"; do
    rel="${s#"${PROJECT_ROOT}/"}"
    if [ -x "${s}" ]; then
        pass "Executable bit (+x): ${rel}"
    else
        fail "Missing executable bit (+x): ${rel}"
    fi
    first_line="$(head -n 1 "${s}")"
    if [ "${first_line}" = "#!/usr/bin/env bash" ]; then
        pass "Valid shebang: ${rel}"
    else
        fail "Unexpected shebang in ${rel}: ${first_line}"
    fi
done

# ---------------------------------------------------------------------------
# Layer 2: Bash syntax check (bash -n)
# ---------------------------------------------------------------------------
echo ""
echo "=== Layer 2: Bash syntax check ==="
for s in "${SCRIPTS[@]}"; do
    rel="${s#"${PROJECT_ROOT}/"}"
    if bash -n "${s}"; then
        pass "bash -n: ${rel}"
    else
        fail "bash -n failed: ${rel}"
    fi
done

# ---------------------------------------------------------------------------
# Layer 3: YAML & Docker Compose structural & security validation
# ---------------------------------------------------------------------------
echo ""
echo "=== Layer 3: YAML & Docker Compose validation ==="
compose_file="${PROJECT_ROOT}/docker-compose.yml"
if command -v ruby >/dev/null 2>&1; then
    if ruby -ryaml -e '
        data = YAML.load_file(ARGV[0])
        raise "Root must be a Hash" unless data.is_a?(Hash)
        raise "Deprecated version key must be omitted" if data.key?("version")
        services = data["services"]
        raise "Missing services section" unless services.is_a?(Hash)
        %w[comfyui cloudflared].each do |svc|
            raise "Missing service: #{svc}" unless services.key?(svc)
        end

        # Hard security invariant: NO ports published on ANY service
        services.each do |name, cfg|
            raise "Service #{name} MUST NOT define ports!" if cfg.is_a?(Hash) && cfg.key?("ports")
        end

        comfy = services["comfyui"]
        raise "comfyui must not set both shm_size and ipc" if comfy.key?("shm_size") && comfy.key?("ipc")
        devices = comfy.dig("deploy", "resources", "reservations", "devices")
        raise "comfyui missing deploy.resources.reservations.devices" unless devices.is_a?(Array) && !devices.empty?
        gpu = devices.find { |d| d["driver"] == "nvidia" && Array(d["capabilities"]).include?("gpu") }
        raise "comfyui missing NVIDIA GPU reservation" unless gpu
        sec_opt = Array(comfy["security_opt"])
        raise "comfyui missing security_opt label=disable" unless sec_opt.include?("label=disable")

        expected_mounts = [
            "./data/models:/app/ComfyUI/models",
            "./data/custom_nodes:/app/ComfyUI/custom_nodes",
            "./data/input:/app/ComfyUI/input",
            "./data/output:/app/ComfyUI/output",
            "./data/user:/app/ComfyUI/user",
        ]
        mounts = Array(comfy["volumes"])
        expected_mounts.each do |m|
            raise "comfyui missing expected volume mount: #{m}" unless mounts.include?(m)
        end

        cf = services["cloudflared"]
        cf_cmd = cf["command"]
        cf_cmd_str = cf_cmd.is_a?(Array) ? cf_cmd.join(" ") : cf_cmd.to_s
        raise "cloudflared must target http://comfyui:8188" unless cf_cmd_str.include?("http://comfyui:8188")
        cond = cf.dig("depends_on", "comfyui", "condition")
        raise "cloudflared must depend on comfyui condition: service_healthy (got #{cond.inspect})" unless cond == "service_healthy"
    ' "${compose_file}"; then
        pass "docker-compose.yml structure, GPU config, SELinux, zero-ports & tunnel checks (ruby YAML)"
    else
        fail "docker-compose.yml validation failed"
    fi
elif python3 -c "import yaml" >/dev/null 2>&1; then
    if python3 - "${compose_file}" <<'PY'
import sys, yaml
with open(sys.argv[1], "r", encoding="utf-8") as f:
    data = yaml.safe_load(f)
assert isinstance(data, dict)
assert "version" not in data
services = data["services"]
assert "comfyui" in services and "cloudflared" in services
for name, cfg in services.items():
    assert "ports" not in cfg, f"{name} must not define ports"
PY
    then
        pass "docker-compose.yml validation (python3 PyYAML)"
    else
        fail "docker-compose.yml validation failed"
    fi
else
    fail "Neither ruby nor python3 PyYAML is available to validate docker-compose.yml"
fi

# ---------------------------------------------------------------------------
# Layer 4: Dockerfile static audit
# ---------------------------------------------------------------------------
echo ""
echo "=== Layer 4: Dockerfile static audit ==="
df_path="${PROJECT_ROOT}/Dockerfile"

check_grep() {
    local label="$1"
    local pattern="$2"
    local target="$3"
    if grep -qE "${pattern}" "${target}"; then
        pass "${label}"
    else
        fail "${label} (pattern not found: ${pattern})"
    fi
}

check_grep "Dockerfile uses CUDA 13 Ubuntu 24.04 base" "nvidia/cuda:13\..*ubuntu24\.04" "${df_path}"
check_grep "Dockerfile sets TORCH_CUDA_ARCH_LIST including 12.1" "TORCH_CUDA_ARCH_LIST=.*12\.1" "${df_path}"
check_grep "Dockerfile installs PyTorch from cu130 index" "download\.pytorch\.org/whl/cu130" "${df_path}"
check_grep "Dockerfile creates isolated venv /opt/venv" "python3 -m venv" "${df_path}"
check_grep "Dockerfile defines HEALTHCHECK" "^HEALTHCHECK " "${df_path}"
check_grep "Dockerfile defines ENTRYPOINT" "^ENTRYPOINT " "${df_path}"

# Verify venv creation precedes pip install
venv_line="$(grep -n 'python3 -m venv' "${df_path}" | head -n 1 | cut -d: -f1)"
pip_line="$(grep -n 'pip install' "${df_path}" | head -n 1 | cut -d: -f1)"
if [ "${venv_line}" -lt "${pip_line}" ]; then
    pass "Dockerfile creates venv (L${venv_line}) before pip install (L${pip_line})"
else
    fail "Dockerfile runs pip install before venv creation"
fi

# Verify COPY source exists on disk
if [ -f "${PROJECT_ROOT}/docker/entrypoint.sh" ]; then
    pass "Dockerfile COPY source docker/entrypoint.sh exists"
else
    fail "Dockerfile COPY source docker/entrypoint.sh missing"
fi

# ---------------------------------------------------------------------------
# Layer 5: Dry-run & argument matrix tests
# ---------------------------------------------------------------------------
echo ""
echo "=== Layer 5: Dry-run & argument matrix tests ==="

if "${PROJECT_ROOT}/setup.sh" --help >/dev/null; then
    pass "setup.sh --help exits 0"
else
    fail "setup.sh --help failed"
fi

if dry_out="$("${PROJECT_ROOT}/setup.sh" --dry-run 2>&1)"; then
    if printf '%s' "${dry_out}" | grep -q 'Dry-run completed'; then
        pass "setup.sh --dry-run completes cleanly"
    else
        fail "setup.sh --dry-run missing completion marker"
    fi
else
    fail "setup.sh --dry-run exited non-zero"
fi

# Verify download_models.sh across all 4 precision modes + prompt enhancer
check_download_mode() {
    local mode="$1"
    local expect_dit="$2"
    local expect_te="$3"
    local extra_flag="${4:-}"
    local expect_pe="${5:-}"

    local cmd=("${PROJECT_ROOT}/scripts/download_models.sh" --precision "${mode}" --dry-run --data-dir "${TMP_ROOT}/dl_${mode}")
    if [ -n "${extra_flag}" ]; then
        cmd+=("${extra_flag}")
    fi

    local out
    if ! out="$("${cmd[@]}" 2>&1)"; then
        fail "download_models.sh --precision ${mode} failed"
        return
    fi

    if printf '%s' "${out}" | grep -q "${expect_dit}" \
        && printf '%s' "${out}" | grep -q "${expect_te}" \
        && printf '%s' "${out}" | grep -q "minimax_h3_image_vae_fp16.safetensors" \
        && { [ -z "${expect_pe}" ] || printf '%s' "${out}" | grep -q "${expect_pe}"; }; then
        pass "download_models.sh --precision ${mode}${extra_flag:+ ${extra_flag}}"
    else
        fail "download_models.sh --precision ${mode}${extra_flag:+ ${extra_flag}} missing expected filenames"
    fi
}

check_download_mode "int8" "minimax_h3_image_pruned_int8_convrot.safetensors" "qwen3vl_32b_minimax_h3_int8_convrot.safetensors"
check_download_mode "bf16" "minimax_h3_image_pruned_bf16.safetensors" "qwen3vl_32b_minimax_h3_int8_convrot.safetensors"
check_download_mode "nvfp4" "minimax_h3_image_pruned_nvfp4.safetensors" "qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors"
check_download_mode "w4a8" "minimax_h3_image_pruned_w4a8.safetensors" "qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors" "--with-prompt-enhancer" "qwen3.8_27b_minimax_h3_image_pe_w4a8_gptq.safetensors"

# ---------------------------------------------------------------------------
# Layer 6: Mocked Linux end-to-end harness
# ---------------------------------------------------------------------------
echo ""
echo "=== Layer 6: Mocked Linux end-to-end harness ==="

create_mock_bin() {
    local bin_dir="$1"
    local log_file="$2"
    mkdir -p "${bin_dir}"

    cat > "${bin_dir}/sudo" <<EOF
#!/usr/bin/env bash
echo "sudo \$*" >> "${log_file}"
"\$@"
EOF

    cat > "${bin_dir}/dnf" <<EOF
#!/usr/bin/env bash
echo "dnf \$*" >> "${log_file}"
exit 0
EOF

    cat > "${bin_dir}/apt-get" <<EOF
#!/usr/bin/env bash
echo "apt-get \$*" >> "${log_file}"
exit 0
EOF

    cat > "${bin_dir}/systemctl" <<EOF
#!/usr/bin/env bash
echo "systemctl \$*" >> "${log_file}"
exit 0
EOF

    cat > "${bin_dir}/nvidia-ctk" <<EOF
#!/usr/bin/env bash
echo "nvidia-ctk \$*" >> "${log_file}"
exit 0
EOF

    cat > "${bin_dir}/nvidia-smi" <<EOF
#!/usr/bin/env bash
echo "NVIDIA GB10, 580.12.01"
exit 0
EOF

    cat > "${bin_dir}/getenforce" <<EOF
#!/usr/bin/env bash
echo "Enforcing"
EOF

    cat > "${bin_dir}/setsebool" <<EOF
#!/usr/bin/env bash
echo "setsebool \$*" >> "${log_file}"
exit 0
EOF

    cat > "${bin_dir}/curl" <<EOF
#!/usr/bin/env bash
echo "curl \$*" >> "${log_file}"
exit 0
EOF

    cat > "${bin_dir}/usermod" <<EOF
#!/usr/bin/env bash
echo "usermod \$*" >> "${log_file}"
exit 0
EOF

    cat > "${bin_dir}/tee" <<EOF
#!/usr/bin/env bash
echo "tee \$*" >> "${log_file}"
cat >/dev/null
EOF

    cat > "${bin_dir}/gpg" <<EOF
#!/usr/bin/env bash
echo "gpg \$*" >> "${log_file}"
exit 0
EOF

    cat > "${bin_dir}/dpkg" <<EOF
#!/usr/bin/env bash
echo "arm64"
EOF

    cat > "${bin_dir}/docker" <<EOF
#!/usr/bin/env bash
echo "docker \$*" >> "${log_file}"
if [ "\${1:-}" = "compose" ] && [ "\${2:-}" = "version" ]; then
    echo "Docker Compose version v2.35.0"
    exit 0
fi
if [ "\${1:-}" = "compose" ] && printf '%s' "\$*" | grep -q "logs"; then
    cat <<'LOGS'
cloudflared-1 | 2026-12-21T02:00:00Z INF Requesting new quick Tunnel on trycloudflare.com...
cloudflared-1 | 2026-12-21T02:00:02Z INF |  https://old-expired-url.trycloudflare.com  |
cloudflared-1 | 2026-12-21T02:00:05Z INF |  https://mock-gb10-test.trycloudflare.com   |
LOGS
    exit 0
fi
exit 0
EOF

    chmod +x "${bin_dir}"/*
}

stage_project_copy() {
    local dest="$1"
    mkdir -p "${dest}/scripts" "${dest}/docker"
    cp "${PROJECT_ROOT}/setup.sh" "${dest}/setup.sh"
    cp "${PROJECT_ROOT}/docker-compose.yml" "${dest}/docker-compose.yml"
    cp "${PROJECT_ROOT}/Dockerfile" "${dest}/Dockerfile"
    cp "${PROJECT_ROOT}/.env.example" "${dest}/.env.example"
    cp "${PROJECT_ROOT}/docker/entrypoint.sh" "${dest}/docker/entrypoint.sh"
    cp "${PROJECT_ROOT}/scripts/download_models.sh" "${dest}/scripts/download_models.sh"
    cp "${PROJECT_ROOT}/scripts/tunnel_url.sh" "${dest}/scripts/tunnel_url.sh"
    chmod +x "${dest}/setup.sh" "${dest}/docker/entrypoint.sh" "${dest}/scripts/download_models.sh" "${dest}/scripts/tunnel_url.sh"
}

# Test A: Mock RHEL 9 aarch64 (SELinux Enforcing)
test_a_dir="${TMP_ROOT}/test_rhel9"
stage_project_copy "${test_a_dir}"
mock_a_bin="${TMP_ROOT}/mock_rhel9_bin"
mock_a_log="${TMP_ROOT}/mock_rhel9.log"
create_mock_bin "${mock_a_bin}" "${mock_a_log}"
cat > "${TMP_ROOT}/os_rhel9" <<'EOF'
NAME="Red Hat Enterprise Linux"
ID="rhel"
ID_LIKE="fedora"
PRETTY_NAME="Red Hat Enterprise Linux 9.5 (Plow)"
VERSION_ID="9.5"
EOF
# Remove docker/nvidia-ctk from mock bin temporarily to force install path via symlink absence?
# Better: test full install path by wrapping PATH with ONLY mock tools + minimal coreutils
min_a_bin="${TMP_ROOT}/min_rhel9_bin"
cp -a "${mock_a_bin}" "${min_a_bin}"
rm -f "${min_a_bin}/nvidia-ctk"
cat > "${min_a_bin}/docker" <<EOF
#!/usr/bin/env bash
if [ ! -f "${TMP_ROOT}/rhel9_docker_installed" ]; then
    exit 127
fi
echo "docker \$*" >> "${mock_a_log}"
if [ "\${1:-}" = "compose" ] && [ "\${2:-}" = "version" ]; then
    echo "Docker Compose version v2.35.0"
    exit 0
fi
if [ "\${1:-}" = "compose" ] && printf '%s' "\$*" | grep -q "logs"; then
    echo "cloudflared | https://mock-gb10-test.trycloudflare.com |"
    exit 0
fi
exit 0
EOF
cat > "${min_a_bin}/dnf" <<EOF
#!/usr/bin/env bash
echo "dnf \$*" >> "${mock_a_log}"
if printf '%s' "\$*" | grep -q "docker-ce"; then
    touch "${TMP_ROOT}/rhel9_docker_installed"
fi
if printf '%s' "\$*" | grep -q "nvidia-container-toolkit"; then
    printf '#!/usr/bin/env bash\necho "nvidia-ctk \$*" >> "%s"\nexit 0\n' "${mock_a_log}" > "${min_a_bin}/nvidia-ctk"
    chmod +x "${min_a_bin}/nvidia-ctk"
fi
exit 0
EOF
chmod +x "${min_a_bin}/docker" "${min_a_bin}/dnf"

if out_a="$(PATH="${min_a_bin}:/usr/bin:/bin" OS_RELEASE_FILE="${TMP_ROOT}/os_rhel9" ARCH_OVERRIDE="aarch64" "${test_a_dir}/setup.sh" --skip-model-download 2>&1)"; then
    if grep -q 'linux/rhel/docker-ce.repo' "${mock_a_log}" \
        && grep -q 'nvidia-container-toolkit.repo' "${mock_a_log}" \
        && grep -q 'dnf install -y nvidia-container-toolkit' "${mock_a_log}" \
        && grep -q 'nvidia-ctk runtime configure --runtime=docker' "${mock_a_log}" \
        && grep -q 'setsebool -P container_use_devices on' "${mock_a_log}" \
        && grep -q 'docker compose.*build' "${mock_a_log}" \
        && grep -q 'docker compose.*up -d' "${mock_a_log}" \
        && printf '%s' "${out_a}" | grep -q 'https://mock-gb10-test.trycloudflare.com'; then
        pass "Test A: Mock RHEL 9 aarch64 (SELinux Enforcing) E2E"
    else
        fail "Test A: Mock RHEL 9 missing expected actions in log"
        cat "${mock_a_log}" >&2
    fi
else
    fail "Test A: Mock RHEL 9 setup.sh failed"
    printf '%s\n' "${out_a}" >&2
fi

# Test B: Mock Rocky Linux 9 aarch64 -> verifies centos/docker-ce.repo
test_b_dir="${TMP_ROOT}/test_rocky9"
stage_project_copy "${test_b_dir}"
mock_b_bin="${TMP_ROOT}/mock_rocky9_bin"
mock_b_log="${TMP_ROOT}/mock_rocky9.log"
create_mock_bin "${mock_b_bin}" "${mock_b_log}"
cat > "${TMP_ROOT}/os_rocky9" <<'EOF'
NAME="Rocky Linux"
ID="rocky"
ID_LIKE="rhel centos fedora"
PRETTY_NAME="Rocky Linux 9.5 (Blue Onyx)"
EOF
cat > "${mock_b_bin}/docker" <<EOF
#!/usr/bin/env bash
echo "docker \$*" >> "${mock_b_log}"
if [ "\${1:-}" = "--version" ]; then
    echo "podman version 4.9.4"
    exit 0
fi
if [ "\${1:-}" = "compose" ] && [ "\${2:-}" = "version" ]; then
    echo "Docker Compose version v2.35.0"
    exit 0
fi
if [ "\${1:-}" = "compose" ] && printf '%s' "\$*" | grep -q "logs"; then
    echo "cloudflared | https://mock-rocky-test.trycloudflare.com |"
    exit 0
fi
exit 0
EOF
chmod +x "${mock_b_bin}/docker"
if out_b="$(PATH="${mock_b_bin}:/usr/bin:/bin" OS_RELEASE_FILE="${TMP_ROOT}/os_rocky9" ARCH_OVERRIDE="aarch64" "${test_b_dir}/setup.sh" --skip-model-download 2>&1)"; then
    if grep -q 'linux/centos/docker-ce.repo' "${mock_b_log}" \
        && grep -q 'Detected podman-docker shim' <<< "${out_b}"; then
        pass "Test B: Mock Rocky Linux 9 aarch64 (podman shim -> centos docker-ce.repo)"
    else
        fail "Test B: Mock Rocky Linux 9 missing expected centos repo or podman detection"
        cat "${mock_b_log}" >&2
    fi
else
    fail "Test B: Mock Rocky Linux 9 setup.sh failed"
fi

# Test C: Mock Ubuntu 24.04 DGX OS aarch64 -> verifies apt-get path
test_c_dir="${TMP_ROOT}/test_ubuntu"
stage_project_copy "${test_c_dir}"
mock_c_bin="${TMP_ROOT}/mock_ubuntu_bin"
mock_c_log="${TMP_ROOT}/mock_ubuntu.log"
create_mock_bin "${mock_c_bin}" "${mock_c_log}"
cat > "${TMP_ROOT}/os_ubuntu" <<'EOF'
NAME="Ubuntu"
ID=ubuntu
ID_LIKE=debian
PRETTY_NAME="NVIDIA DGX OS (Ubuntu 24.04.2 LTS)"
VERSION_CODENAME=noble
EOF
if PATH="${mock_c_bin}:/usr/bin:/bin" OS_RELEASE_FILE="${TMP_ROOT}/os_ubuntu" ARCH_OVERRIDE="aarch64" "${test_c_dir}/setup.sh" --skip-model-download >/dev/null 2>&1; then
    if grep -q 'apt-get update' "${mock_c_log}" \
        && grep -q 'nvidia-ctk runtime configure --runtime=docker' "${mock_c_log}" \
        && ! grep -q '^dnf ' "${mock_c_log}"; then
        pass "Test C: Mock Ubuntu 24.04 DGX OS aarch64 (apt-get path)"
    else
        fail "Test C: Mock Ubuntu 24.04 missing expected apt-get actions"
        cat "${mock_c_log}" >&2
    fi
else
    fail "Test C: Mock Ubuntu 24.04 setup.sh failed"
fi

# Test D: scripts/tunnel_url.sh parses latest URL from multi-line output
mock_d_bin="${TMP_ROOT}/mock_tunnel_bin"
mock_d_log="${TMP_ROOT}/mock_tunnel.log"
create_mock_bin "${mock_d_bin}" "${mock_d_log}"
if parsed_url="$(PATH="${mock_d_bin}:/usr/bin:/bin" "${PROJECT_ROOT}/scripts/tunnel_url.sh" --once 2>&1)"; then
    if [ "${parsed_url}" = "https://mock-gb10-test.trycloudflare.com" ]; then
        pass "Test D: tunnel_url.sh extracts latest trycloudflare.com URL"
    else
        fail "Test D: tunnel_url.sh returned unexpected URL: ${parsed_url}"
    fi
else
    fail "Test D: tunnel_url.sh failed"
fi

# Test E: docker/entrypoint.sh seeds ComfyUI-Manager and builds exact CLI args
ep_root="${TMP_ROOT}/entrypoint_test"
mkdir -p "${ep_root}/comfy" "${ep_root}/manager_src"
touch "${ep_root}/manager_src/manager_marker"
if ep_out="$(COMFYUI_DIR="${ep_root}/comfy" MANAGER_SRC="${ep_root}/manager_src" COMFYUI_EXTRA_ARGS="--disable-mmap --disable-dynamic-vram" DRY_RUN=1 "${PROJECT_ROOT}/docker/entrypoint.sh" 2>&1)"; then
    if [ -f "${ep_root}/comfy/custom_nodes/ComfyUI-Manager/manager_marker" ] \
        && [ -d "${ep_root}/comfy/models/diffusion_models" ] \
        && [ -d "${ep_root}/comfy/user/default/workflows" ] \
        && printf '%s' "${ep_out}" | grep -q -- '--listen 0.0.0.0 --port 8188 --disable-mmap --disable-dynamic-vram'; then
        pass "Test E: entrypoint.sh directory setup, Manager seeding & CLI flags"
    else
        fail "Test E: entrypoint.sh missing expected dirs, marker, or CLI flags"
        printf '%s\n' "${ep_out}" >&2
    fi
else
    fail "Test E: entrypoint.sh failed"
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
echo ""
echo "========================================"
printf 'Verification summary: %d passed, %d failed\n' "${PASS_COUNT}" "${FAIL_COUNT}"
echo "========================================"

if [ "${FAIL_COUNT}" -gt 0 ]; then
    exit 1
fi
