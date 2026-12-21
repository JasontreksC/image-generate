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
# Layer 1: Line endings, permissions, shebangs & .gitignore
# ---------------------------------------------------------------------------
echo "=== Layer 1: Line endings, permissions, shebangs & .gitignore ==="
for f in "${SCRIPTS[@]}" "${PROJECT_ROOT}/Dockerfile" "${PROJECT_ROOT}/docker-compose.yml" "${PROJECT_ROOT}/.env.example" "${PROJECT_ROOT}/.gitignore" "${PROJECT_ROOT}/README.md"; do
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

if [ -f "${PROJECT_ROOT}/.gitignore" ] \
    && grep -qx 'hf_token.txt' "${PROJECT_ROOT}/.gitignore" \
    && grep -qx 'tunnel_token.txt' "${PROJECT_ROOT}/.gitignore" \
    && grep -qx '.env' "${PROJECT_ROOT}/.gitignore" \
    && grep -qx 'data/' "${PROJECT_ROOT}/.gitignore"; then
    pass ".gitignore ignores hf_token.txt, tunnel_token.txt, .env, and data/"
else
    fail ".gitignore missing required ignore entries (hf_token.txt, tunnel_token.txt, .env, data/)"
fi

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
        # Ubuntu cleanliness invariant: NO RHEL/SELinux security_opt
        services.each do |name, cfg|
            raise "Service #{name} MUST NOT define ports!" if cfg.is_a?(Hash) && cfg.key?("ports")
            raise "Service #{name} MUST NOT set security_opt on Ubuntu!" if cfg.is_a?(Hash) && cfg.key?("security_opt")
        end

        comfy = services["comfyui"]
        raise "comfyui must not set both shm_size and ipc" if comfy.key?("shm_size") && comfy.key?("ipc")
        devices = comfy.dig("deploy", "resources", "reservations", "devices")
        raise "comfyui missing deploy.resources.reservations.devices" unless devices.is_a?(Array) && !devices.empty?
        gpu = devices.find { |d| d["driver"] == "nvidia" && Array(d["capabilities"]).include?("gpu") }
        raise "comfyui missing NVIDIA GPU reservation" unless gpu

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
        cf_env = Array(cf["environment"])
        raise "cloudflared missing TUNNEL_TOKEN referencing CLOUDFLARED_TUNNEL_TOKEN" unless cf_env.any? { |e| e.to_s.include?("TUNNEL_TOKEN=") && e.to_s.include?("CLOUDFLARED_TUNNEL_TOKEN") }
        cf_cmd = Array(cf["command"]).map(&:to_s)
        raise "cloudflared must include tunnel, --no-autoupdate, --protocol, run" unless %w[tunnel --no-autoupdate --protocol run].all? { |t| cf_cmd.include?(t) }
        proto_idx = cf_cmd.index("--protocol")
        run_idx = cf_cmd.index("run")
        raise "cloudflared --protocol must appear before run" unless proto_idx && run_idx && proto_idx < run_idx
        cond = cf.dig("depends_on", "comfyui", "condition")
        raise "cloudflared must depend on comfyui condition: service_healthy (got #{cond.inspect})" unless cond == "service_healthy"
    ' "${compose_file}"; then
        pass "docker-compose.yml structure, GPU config, no security_opt, zero-ports & Named Tunnel checks (ruby YAML)"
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
    assert "security_opt" not in cfg, f"{name} must not define security_opt"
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

venv_line="$(grep -n 'python3 -m venv' "${df_path}" | head -n 1 | cut -d: -f1)"
pip_line="$(grep -n 'pip install' "${df_path}" | head -n 1 | cut -d: -f1)"
if [ "${venv_line}" -lt "${pip_line}" ]; then
    pass "Dockerfile creates venv (L${venv_line}) before pip install (L${pip_line})"
else
    fail "Dockerfile runs pip install before venv creation"
fi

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
        && printf '%s' "${out}" | grep -q "qwen3.5_9b_w4a8_gptq.safetensors" \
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
# Layer 6: Mocked Ubuntu end-to-end harness
# ---------------------------------------------------------------------------
echo ""
echo "=== Layer 6: Mocked Ubuntu end-to-end harness ==="

create_mock_bin() {
    local bin_dir="$1"
    local log_file="$2"
    mkdir -p "${bin_dir}"

    cat > "${bin_dir}/sudo" <<EOF
#!/usr/bin/env bash
echo "sudo \$*" >> "${log_file}"
SUDO_CALL=1 "\$@"
EOF

    cat > "${bin_dir}/apt-get" <<EOF
#!/usr/bin/env bash
echo "apt-get DEBIAN_FRONTEND=\${DEBIAN_FRONTEND:-} \$*" >> "${log_file}"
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
cat >/dev/null
exit 0
EOF

    cat > "${bin_dir}/install" <<EOF
#!/usr/bin/env bash
echo "install \$*" >> "${log_file}"
exit 0
EOF

    cat > "${bin_dir}/chmod" <<EOF
#!/usr/bin/env bash
echo "chmod \$*" >> "${log_file}"
exit 0
EOF

    cat > "${bin_dir}/dpkg" <<EOF
#!/usr/bin/env bash
echo "arm64"
EOF

    cat > "${bin_dir}/docker" <<EOF
#!/usr/bin/env bash
echo "docker \$*" >> "${log_file}"
if [ "\${1:-}" = "info" ]; then
    exit 0
fi
if [ "\${1:-}" = "compose" ] && [ "\${2:-}" = "version" ]; then
    echo "Docker Compose version v2.35.0"
    exit 0
fi
if [ "\${1:-}" = "compose" ] && printf '%s' "\$*" | grep -q "logs"; then
    cat <<'LOGS'
comfyui-cloudflared | 2026-12-21T06:00:00Z INF Starting tunnel tunnelID=00000000-0000-0000-0000-000000000000
comfyui-cloudflared | 2026-12-21T06:00:02Z INF Registered tunnel connection connIndex=0 connection=abc event=0 ip=198.51.100.1 location=nrt01 protocol=quic
comfyui-cloudflared | 2026-12-21T06:00:04Z INF Registered tunnel connection connIndex=1 connection=def event=0 ip=198.51.100.2 location=icn01 protocol=quic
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

cat > "${TMP_ROOT}/os_ubuntu" <<'EOF'
NAME="Ubuntu"
ID=ubuntu
ID_LIKE=debian
PRETTY_NAME="Ubuntu 24.04.2 LTS"
VERSION_CODENAME=noble
UBUNTU_CODENAME=noble
EOF

# Test A: Fresh Ubuntu 24.04 aarch64 (no docker, no nvidia-ctk, needs sudo docker fallback, token in .env)
test_a_dir="${TMP_ROOT}/test_ubuntu_fresh"
stage_project_copy "${test_a_dir}"
printf 'CLOUDFLARED_TUNNEL_TOKEN=mock_env_tunnel_token_abc\n' > "${test_a_dir}/.env"
mock_a_bin="${TMP_ROOT}/mock_a_bin"
mock_a_log="${TMP_ROOT}/mock_a.log"
create_mock_bin "${mock_a_bin}" "${mock_a_log}"
rm -f "${mock_a_bin}/docker" "${mock_a_bin}/nvidia-ctk"

cat > "${mock_a_bin}/apt-get" <<EOF
#!/usr/bin/env bash
echo "apt-get DEBIAN_FRONTEND=\${DEBIAN_FRONTEND:-} \$*" >> "${mock_a_log}"
if printf '%s' "\$*" | grep -q "docker-ce"; then
    cat > "${mock_a_bin}/docker" <<'INNER_EOF'
#!/usr/bin/env bash
echo "docker (SUDO=\${SUDO_CALL:-0}) \$*" >> "__LOG__"
if [ "\${1:-}" = "info" ]; then
    # Simulate non-sudo docker failing before re-login; sudo docker succeeds
    [ "\${SUDO_CALL:-0}" = "1" ] && exit 0 || exit 1
fi
if [ "\${1:-}" = "compose" ] && [ "\${2:-}" = "version" ]; then
    echo "Docker Compose version v2.35.0"
    exit 0
fi
if [ "\${1:-}" = "compose" ] && printf '%s' "\$*" | grep -q "logs"; then
    echo "comfyui-cloudflared | 2026-12-21T06:00:04Z INF Registered tunnel connection connIndex=0 location=icn01 protocol=quic"
    exit 0
fi
exit 0
INNER_EOF
    sed -i.bak "s|__LOG__|${mock_a_log}|g" "${mock_a_bin}/docker"
    rm -f "${mock_a_bin}/docker.bak"
    /bin/chmod +x "${mock_a_bin}/docker"
fi
if printf '%s' "\$*" | grep -q "nvidia-container-toolkit"; then
    printf '#!/usr/bin/env bash\necho "nvidia-ctk \$*" >> "%s"\nexit 0\n' "${mock_a_log}" > "${mock_a_bin}/nvidia-ctk"
    /bin/chmod +x "${mock_a_bin}/nvidia-ctk"
fi
exit 0
EOF
chmod +x "${mock_a_bin}/apt-get"

if out_a="$(env -u CLOUDFLARED_TUNNEL_TOKEN PATH="${mock_a_bin}:/usr/bin:/bin" OS_RELEASE_FILE="${TMP_ROOT}/os_ubuntu" ARCH_OVERRIDE="aarch64" "${test_a_dir}/setup.sh" --skip-model-download 2>&1)"; then
    if grep -q 'apt-get DEBIAN_FRONTEND=noninteractive install -y curl git ca-certificates gnupg python3' "${mock_a_log}" \
        && grep -q 'download.docker.com/linux/ubuntu/gpg' "${mock_a_log}" \
        && grep -q 'apt-get DEBIAN_FRONTEND=noninteractive install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin' "${mock_a_log}" \
        && grep -q 'gpg --dearmor --yes -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg' "${mock_a_log}" \
        && grep -q 'nvidia-ctk runtime configure --runtime=docker' "${mock_a_log}" \
        && grep -q 'systemctl restart docker' "${mock_a_log}" \
        && grep -q 'sudo docker compose -f .*docker-compose.yml build' "${mock_a_log}" \
        && grep -q 'sudo docker compose -f .*docker-compose.yml up -d' "${mock_a_log}" \
        && ! grep -q '/tmp/nvidia-container-toolkit.gpgkey' "${mock_a_log}" \
        && ! grep -q 'label=disable' "${mock_a_log}" \
        && printf '%s' "${out_a}" | grep -q 'Connected (location=icn01)'; then
        pass "Test A: Fresh Ubuntu 24.04 aarch64 (CE install + gpg pipe + sudo docker fallback + Named Tunnel)"
    else
        fail "Test A: Fresh Ubuntu 24.04 missing expected actions"
        cat "${mock_a_log}" >&2
    fi
else
    fail "Test A: Fresh Ubuntu 24.04 setup.sh failed"
    printf '%s\n' "${out_a}" >&2
fi

# Test B: Pre-installed DGX OS Ubuntu 24.04 aarch64 (skips install, no sudo docker, token in .env)
test_b_dir="${TMP_ROOT}/test_dgx_os"
stage_project_copy "${test_b_dir}"
printf 'CLOUDFLARED_TUNNEL_TOKEN=mock_dgx_tunnel_token_xyz\n' > "${test_b_dir}/.env"
mock_b_bin="${TMP_ROOT}/mock_b_bin"
mock_b_log="${TMP_ROOT}/mock_b.log"
create_mock_bin "${mock_b_bin}" "${mock_b_log}"
cat > "${TMP_ROOT}/os_dgx" <<'EOF'
NAME="Ubuntu"
ID=ubuntu
ID_LIKE=debian
PRETTY_NAME="NVIDIA DGX OS (Ubuntu 24.04.2 LTS)"
VERSION_CODENAME=noble
UBUNTU_CODENAME=noble
EOF

if out_b="$(env -u CLOUDFLARED_TUNNEL_TOKEN PATH="${mock_b_bin}:/usr/bin:/bin" OS_RELEASE_FILE="${TMP_ROOT}/os_dgx" ARCH_OVERRIDE="aarch64" "${test_b_dir}/setup.sh" --skip-model-download 2>&1)"; then
    if ! grep -q 'install -y docker-ce' "${mock_b_log}" \
        && ! grep -q 'install -y nvidia-container-toolkit' "${mock_b_log}" \
        && ! grep -q 'sudo docker compose' "${mock_b_log}" \
        && grep -q '^docker compose -f .*docker-compose.yml up -d' "${mock_b_log}" \
        && printf '%s' "${out_b}" | grep -q 'Connected (location=icn01)'; then
        pass "Test B: Pre-installed DGX OS Ubuntu 24.04 (skips install, no sudo docker, Named Tunnel)"
    else
        fail "Test B: Pre-installed DGX OS unexpected behavior"
        cat "${mock_b_log}" >&2
    fi
else
    fail "Test B: Pre-installed DGX OS setup.sh failed"
    printf '%s\n' "${out_b}" >&2
fi

# Test C: Ubuntu with docker.io pre-installed, missing docker compose + tunnel_token.txt fallback (never prints secret)
test_c_dir="${TMP_ROOT}/test_docker_io"
stage_project_copy "${test_c_dir}"
FAKE_TUNNEL_SECRET="mock_tunnel_secret_never_print_54321"
printf '  %s  \n' "${FAKE_TUNNEL_SECRET}" > "${test_c_dir}/tunnel_token.txt"
mock_c_bin="${TMP_ROOT}/mock_c_bin"
mock_c_log="${TMP_ROOT}/mock_c.log"
create_mock_bin "${mock_c_bin}" "${mock_c_log}"
cat > "${mock_c_bin}/docker" <<EOF
#!/usr/bin/env bash
echo "docker \$*" >> "${mock_c_log}"
if [ "\${1:-}" = "info" ]; then
    exit 0
fi
if [ "\${1:-}" = "compose" ] && [ "\${2:-}" = "version" ]; then
    if [ -f "${TMP_ROOT}/c_compose_installed" ]; then
        echo "Docker Compose version v2.29.0"
        exit 0
    fi
    exit 1
fi
if [ "\${1:-}" = "compose" ] && printf '%s' "\$*" | grep -q "logs"; then
    echo "comfyui-cloudflared | 2026-12-21T06:00:04Z INF Registered tunnel connection connIndex=0 location=icn01 protocol=http2"
    exit 0
fi
exit 0
EOF
cat > "${mock_c_bin}/apt-get" <<EOF
#!/usr/bin/env bash
echo "apt-get DEBIAN_FRONTEND=\${DEBIAN_FRONTEND:-} \$*" >> "${mock_c_log}"
if printf '%s' "\$*" | grep -q "docker-compose-v2"; then
    touch "${TMP_ROOT}/c_compose_installed"
fi
exit 0
EOF
chmod +x "${mock_c_bin}/docker" "${mock_c_bin}/apt-get"

if out_c="$(env -u CLOUDFLARED_TUNNEL_TOKEN PATH="${mock_c_bin}:/usr/bin:/bin" OS_RELEASE_FILE="${TMP_ROOT}/os_ubuntu" ARCH_OVERRIDE="aarch64" "${test_c_dir}/setup.sh" --skip-model-download 2>&1)"; then
    if grep -q 'install -y docker-compose-v2' "${mock_c_log}" \
        && ! grep -q 'install -y docker-ce' "${mock_c_log}" \
        && printf '%s' "${out_c}" | grep -q 'Using Cloudflare tunnel token from tunnel_token.txt' \
        && ! printf '%s' "${out_c}" | grep -q "${FAKE_TUNNEL_SECRET}"; then
        pass "Test C: Ubuntu docker.io + tunnel_token.txt fallback (never prints secret)"
    else
        fail "Test C: Ubuntu docker.io unexpected behavior or token leaked"
        cat "${mock_c_log}" >&2
    fi
else
    fail "Test C: Ubuntu docker.io setup.sh failed"
    printf '%s\n' "${out_c}" >&2
fi

# Test D: download_models.sh reads hf_token.txt safely without printing secret
test_d_dir="${TMP_ROOT}/test_hf_token"
stage_project_copy "${test_d_dir}"
FAKE_SECRET="hf_mock_secret_do_not_print_98765"
printf '  %s  \n' "${FAKE_SECRET}" > "${test_d_dir}/hf_token.txt"
mock_d_bin="${TMP_ROOT}/mock_d_bin"
mock_d_log="${TMP_ROOT}/mock_d.log"
mkdir -p "${mock_d_bin}"
cat > "${mock_d_bin}/curl" <<EOF
#!/usr/bin/env bash
echo "curl \$*" >> "${mock_d_log}"
prev=""
out_file=""
want_code=0
for arg in "\$@"; do
    if [ "\${prev}" = "-o" ]; then out_file="\${arg}"; fi
    if [ "\${arg}" = "%{http_code}" ]; then want_code=1; fi
    prev="\${arg}"
done
if [ -n "\${out_file}" ]; then
    echo "[]" > "\${out_file}"
fi
if [ "\${want_code}" -eq 1 ]; then
    printf '200'
fi
exit 0
EOF
chmod +x "${mock_d_bin}/curl"

if d_out="$(env -u HF_TOKEN PATH="${mock_d_bin}:/usr/bin:/bin" "${test_d_dir}/scripts/download_models.sh" --precision int8 2>&1)"; then
    if printf '%s' "${d_out}" | grep -q 'Using Hugging Face token from hf_token.txt' \
        && ! printf '%s' "${d_out}" | grep -q "${FAKE_SECRET}" \
        && grep -q "Authorization: Bearer ${FAKE_SECRET}" "${mock_d_log}"; then
        pass "Test D: download_models.sh uses hf_token.txt and never prints secret"
    else
        fail "Test D: hf_token.txt fallback failed or leaked token"
    fi
else
    fail "Test D: download_models.sh with hf_token.txt exited non-zero"
    printf '%s\n' "${d_out}" >&2
fi

# Test E: tunnel_url.sh works when invoked from outside repo dir (/tmp)
mock_e_bin="${TMP_ROOT}/mock_e_bin"
mock_e_log="${TMP_ROOT}/mock_e.log"
create_mock_bin "${mock_e_bin}" "${mock_e_log}"
if parsed_url="$(cd /tmp && PATH="${mock_e_bin}:/usr/bin:/bin" "${PROJECT_ROOT}/scripts/tunnel_url.sh" --once 2>&1)"; then
    if [ "${parsed_url}" = "Connected (location=icn01)" ] \
        && grep -q -- "-f ${PROJECT_ROOT}/docker-compose.yml logs" "${mock_e_log}"; then
        pass "Test E: tunnel_url.sh works from /tmp with -f compose path and detects Named Tunnel location"
    else
        fail "Test E: tunnel_url.sh returned unexpected status or missing -f flag: ${parsed_url}"
        cat "${mock_e_log}" >&2
    fi
else
    fail "Test E: tunnel_url.sh failed from /tmp"
fi

# Test F: docker/entrypoint.sh seeds ComfyUI-Manager and builds exact CLI args
ep_root="${TMP_ROOT}/entrypoint_test"
mkdir -p "${ep_root}/comfy" "${ep_root}/manager_src"
touch "${ep_root}/manager_src/manager_marker"
if ep_out="$(COMFYUI_DIR="${ep_root}/comfy" MANAGER_SRC="${ep_root}/manager_src" COMFYUI_EXTRA_ARGS="--disable-mmap --disable-dynamic-vram" DRY_RUN=1 "${PROJECT_ROOT}/docker/entrypoint.sh" 2>&1)"; then
    if [ -f "${ep_root}/comfy/custom_nodes/ComfyUI-Manager/manager_marker" ] \
        && [ -d "${ep_root}/comfy/models/diffusion_models" ] \
        && [ -d "${ep_root}/comfy/user/default/workflows" ] \
        && printf '%s' "${ep_out}" | grep -q -- '--listen 0.0.0.0 --port 8188 --disable-mmap --disable-dynamic-vram'; then
        pass "Test F: entrypoint.sh directory setup, Manager seeding & CLI flags"
    else
        fail "Test F: entrypoint.sh missing expected dirs, marker, or CLI flags"
        printf '%s\n' "${ep_out}" >&2
    fi
else
    fail "Test F: entrypoint.sh failed"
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
