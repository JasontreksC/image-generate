# ComfyUI + MiniMax-H3-Image (NVIDIA GB10 Dell Pro — Ubuntu)

NVIDIA GB10 기반 Dell Pro(`aarch64` / ARM64, Blackwell `sm_121`, 128 GB 통합 메모리) **Ubuntu 환경**에서 **ComfyUI + MiniMax-H3-Image**를 Docker Compose로 바로 구동하는 배포 패키지입니다.

- **대상 OS**: Ubuntu 24.04 / NVIDIA DGX OS (Debian 계열 호환)
- **네트워크 보안**: 호스트 외부 포트(`ufw` 포함)를 **단 하나도 열지 않으며**, **Cloudflare Named Tunnel(`CLOUDFLARED_TUNNEL_TOKEN`)**로 본인 도메인에 안전하게 연결합니다.

---

## 빠른 시작

1. **Cloudflare Zero Trust 대시보드 설정**
   - **Networks → Tunnels**에서 터널을 생성하고 토큰을 복사합니다.
   - **Public Hostname** 추가 시 Service를 아래처럼 지정합니다.
     - Type: `HTTP`
     - URL: **`comfyui:8188`**
2. **토큰 설정** (`.env` 또는 `tunnel_token.txt`)
   - `.env`에 `CLOUDFLARED_TUNNEL_TOKEN=<토큰>` 추가 (또는 프로젝트 루트의 `tunnel_token.txt`에 저장)
   - Hugging Face 토큰도 `.env`의 `HF_TOKEN=` 또는 `hf_token.txt`에 저장 가능
3. **실행**
   ```bash
   chmod +x setup.sh docker/entrypoint.sh scripts/*.sh
   ./setup.sh
   ```

- Docker가 설치되지 않은 신규 Ubuntu 환경이면 공식 Docker CE + Compose v2와 NVIDIA Container Toolkit을 `DEBIAN_FRONTEND=noninteractive apt-get`으로 자동 설치합니다.
- `docker.io`만 설치되어 있고 `docker compose`가 없는 경우 기존 데몬을 건드리지 않고 `docker-compose-v2`를 추가 설치합니다.
- 방금 `docker` 그룹에 추가되어 현재 셸에서 소켓 권한이 아직 없는 경우, 이번 실행에 한해 자동으로 `sudo docker`로 전환해 끝까지 마무리합니다.

---

## 주요 옵션

```bash
./setup.sh [OPTIONS]
```

| 옵션 | 설명 |
| --- | --- |
| `--precision int8\|bf16\|nvfp4\|w4a8` | MiniMax-H3-Image 정밀도 선택 (기본: `int8`, ~54 GB) |
| `--with-prompt-enhancer` | Qwen3.8 27B Prompt Enhancer 모델 추가 다운로드 |
| `--skip-host-install` | Docker / NVIDIA Container Toolkit 설치 단계 생략 |
| `--skip-model-download` | 모델 및 워크플로우 다운로드 생략 |
| `--skip-build` | `docker compose build` 생략 |
| `--dry-run` | 호스트 변경 없이 실행 계획만 출력 |

### 정밀도 프리셋

| 프리셋 | Diffusion Model | Text Encoder | 비고 |
| --- | --- | --- | --- |
| `int8` (기본) | `minimax_h3_image_pruned_int8_convrot.safetensors` | `qwen3vl_32b_minimax_h3_int8_convrot.safetensors` | 공식 템플릿 기본값, ~54 GB |
| `bf16` | `minimax_h3_image_pruned_bf16.safetensors` | `qwen3vl_32b_minimax_h3_int8_convrot.safetensors` | 최고 화질, ~73 GB |
| `nvfp4` | `minimax_h3_image_pruned_nvfp4.safetensors` | `qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors` | Blackwell 네이티브 FP4 |
| `w4a8` | `minimax_h3_image_pruned_w4a8.safetensors` | `qwen3vl_32b_minimax_h3_nvfp4_awq.safetensors` | 최소 용량/메모리 |

공통 VAE(`minimax_h3_image_vae_fp16.safetensors`), 공식 템플릿 `clip_name_1`용 `qwen3.5_9b_w4a8_gptq.safetensors`(~7.3 GB), 그리고 공식 워크플로우 템플릿(`t2i`, `edit`, `character_swap`)은 함께 다운로드됩니다.

---

## 운영 명령어

```bash
# Cloudflare 터널 연결 상태 확인 (어느 디렉터리에서 실행해도 동작)
./scripts/tunnel_url.sh --once

# cloudflared만 재적용 (토큰/프로토콜 변경 시, comfyui 재빌드 불필요)
docker compose up -d --force-recreate cloudflared

# 로그 보기
docker compose logs -f

# 스택 중지
docker compose down

# 모델만 추가/재다운로드 (이어받기 지원)
./scripts/download_models.sh --precision bf16
```

---

## 토큰 관리 & 보안

- **Cloudflare Tunnel 토큰 우선순위** (`setup.sh`):
  1. 환경 변수 `CLOUDFLARED_TUNNEL_TOKEN`
  2. `.env` 파일의 `CLOUDFLARED_TUNNEL_TOKEN=`
  3. 프로젝트 루트의 `tunnel_token.txt` (앞뒤 공백/개행 자동 제거, 값은 로그에 출력하지 않음)
- **Hugging Face 토큰 우선순위** (`scripts/download_models.sh`):
  1. 환경 변수 `HF_TOKEN`
  2. `.env` 파일의 `HF_TOKEN=`
  3. 프로젝트 루트의 `hf_token.txt`
- `.gitignore`에 `.env`, `hf_token.txt`, `tunnel_token.txt`, `data/`, `*.part`가 포함되어 있어 실수로 Git에 커밋되지 않습니다.
- `docker-compose.yml`에는 어떠한 `ports:` 매핑도 없으며, `ufw` 등 호스트 방화벽 포트도 열지 않습니다.
- 본인 도메인을 외부에 공개할 때는 **Cloudflare Access(Zero Trust 로그인)** 정책을 함께 설정해 두는 것을 강력히 권장합니다.

---

## 라이선스 안내

`MiniMax-H3-Image` 가중치는 **MiniMax-H3-Image Community License**를 따릅니다. 배포 및 상업적 사용 전에 지역 제한(EU/UK/한국/미국 등) 및 매출 기준 등 라이선스 조건을 Hugging Face 모델 카드에서 반드시 확인하세요.

---

## 검증 (macOS 오프라인 환경 포함)

```bash
./scripts/verify.sh
```
