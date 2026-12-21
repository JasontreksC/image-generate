# ComfyUI + MiniMax-H3-Image (NVIDIA GB10 Dell Pro — Ubuntu)

NVIDIA GB10 기반 Dell Pro(`aarch64` / ARM64, Blackwell `sm_121`, 128 GB 통합 메모리) **Ubuntu 환경**에서 **ComfyUI + MiniMax-H3-Image**를 Docker Compose로 바로 구동하는 배포 패키지입니다.

- **대상 OS**: Ubuntu 24.04 / NVIDIA DGX OS (Debian 계열 호환)
- **네트워크 보안**: 호스트 외부 포트(`ufw` 포함)를 **단 하나도 열지 않으며**, `cloudflare/cloudflared` 임시 무료 터널(`trycloudflare.com`)로만 접근합니다.

---

## 빠른 시작

Dell Pro 서버에서 저장소를 받은 뒤 아래 명령을 실행하세요.

```bash
chmod +x setup.sh docker/entrypoint.sh scripts/*.sh
./setup.sh
```

완료되면 콘솔에 임시 접속 URL(`https://xxxx.trycloudflare.com`)이 출력됩니다.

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
# 현재 임시 터널 URL 다시 확인 (어느 디렉터리에서 실행해도 동작)
./scripts/tunnel_url.sh --once

# 로그 보기
docker compose logs -f

# 스택 중지
docker compose down

# 모델만 추가/재다운로드 (이어받기 지원)
./scripts/download_models.sh --precision bf16
```

---

## Hugging Face 토큰 설정 & 보안

- `scripts/download_models.sh`는 다음 우선순위로 토큰을 사용합니다:
  1. 환경 변수 `HF_TOKEN`
  2. `.env` 파일의 `HF_TOKEN=`
  3. 프로젝트 루트의 `hf_token.txt` (앞뒤 공백/개행 자동 제거, 값은 로그에 출력하지 않음)
- `.gitignore`에 `.env`, `hf_token.txt`, `data/`, `*.part`가 포함되어 있어 실수로 Git에 커밋되지 않습니다.

---

## 아키텍처 & 보안 주의사항

- `docker-compose.yml`에는 어떠한 `ports:` 매핑도 없으며, `ufw` 등 호스트 방화벽 포트도 열지 않습니다.
- `cloudflared`는 사설 브리지 네트워크(`comfy_net`) 내부의 `http://comfyui:8188`로만 연결하고, 외부로는 아웃바운드 `http2`(TCP 443) 터널을 생성합니다.
- **임시 URL 및 인증 주의**: `trycloudflare.com` Quick Tunnel URL은 컨테이너 재시작 시마다 변경되며, **기본 인증이 없습니다**. URL을 공개 채널에 공유하지 말고 작업 종료 후 `docker compose down`으로 중지하세요.

---

## 라이선스 안내

`MiniMax-H3-Image` 가중치는 **MiniMax-H3-Image Community License**를 따릅니다. 배포 및 상업적 사용 전에 지역 제한(EU/UK/한국/미국 등) 및 매출 기준 등 라이선스 조건을 Hugging Face 모델 카드에서 반드시 확인하세요.

---

## 검증 (macOS 오프라인 환경 포함)

실제 GB10 GPU 없이도 스크립트 구문, Compose 보안 불변식(외부 포트 0개), Dockerfile 감사, dry-run 매트릭스, 모킹된 Ubuntu E2E 시나리오(신규 Ubuntu / DGX OS / `docker.io`, `hf_token.txt` 비밀 보호, 외부 디렉터리 `tunnel_url.sh`)를 검증할 수 있습니다.

```bash
./scripts/verify.sh
```
