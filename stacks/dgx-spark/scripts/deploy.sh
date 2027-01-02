#!/usr/bin/env bash

set -euo pipefail
# Runs on DGX OS (Bash 5); empty arrays under set -u need Bash 4.4 or newer.
(( BASH_VERSINFO[0] * 100 + BASH_VERSINFO[1] >= 404 )) || { echo "${0##*/} needs Bash 4.4 or newer." >&2; exit 1; }

cd "$(dirname "$0")/.."

for command_name in docker nvidia-smi tailscale python3; do
  command -v "$command_name" >/dev/null || { echo "$command_name is required." >&2; exit 1; }
done
[[ "$(uname -m)" == aarch64 ]] || { echo "DGX Spark deployment requires aarch64." >&2; exit 1; }
nvidia-smi >/dev/null || { echo "NVIDIA GPU is not available." >&2; exit 1; }
docker info >/dev/null 2>&1 || { echo "Docker is not available to $USER." >&2; exit 1; }
docker compose version >/dev/null || { echo "Docker Compose plugin is required." >&2; exit 1; }

if [[ -f .env ]]; then
  set -a
  # shellcheck disable=SC1091
  source .env
  set +a
fi

# The parsers and speculative decoding in Compose belong to the default Qwen4 model, whose
# draft layer is part of the checkpoint. A pin with a separate draft model, or without a
# served name, was written for an earlier default and would start a mismatched combination.
if [[ -n "${LLM_DRAFT_MODEL:-}" || ( -n "${LLM_MODEL:-}" && -z "${LLM_SERVED_NAME:-}" ) ]]; then
  echo ".env pins a model of an earlier stack (LLM_MODEL=${LLM_MODEL:-}). Remove LLM_MODEL, LLM_DRAFT_MODEL and LLM_SERVED_NAME to use the default model, or set LLM_MODEL and LLM_SERVED_NAME to a Qwen4 checkpoint and remove LLM_DRAFT_MODEL." >&2
  exit 1
fi

tailscale wait --timeout=120s
TAILSCALE_IP="$(tailscale ip -4)"
SPARK_MODE="${SPARK_MODE:-models}"
COMFYUI_IMAGE="${COMFYUI_IMAGE:-dockpad-comfyui:v0.50.0}"
COMFYUI_VERSION="${COMFYUI_VERSION:-v0.50.0}"
NGC_PYTORCH_IMAGE="${NGC_PYTORCH_IMAGE:-nvcr.io/nvidia/pytorch:25.11-py3}"
COMFYUI_DATA_PATH="${COMFYUI_DATA_PATH:-$HOME/.local/share/comfyui}"
VLLM_IMAGE="${VLLM_IMAGE:-vllm/vllm-openai:v0.36.0}"
LLM_MODEL="${LLM_MODEL:-RedHatAI/Qwen4-35B-A3B-NVFP4}"
LLM_ADAPTER_MODEL="${LLM_ADAPTER_MODEL:-LPFchan/Qwen4-35B-A3B-Multilingual-Fix-LoRA}"
LLM_SERVED_NAME="${LLM_SERVED_NAME:-qwen4-35b-a3b}"
LLM_MAX_MODEL_LEN="${LLM_MAX_MODEL_LEN:-262144}"

[[ "$TAILSCALE_IP" =~ ^100\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "invalid Tailscale IPv4: $TAILSCALE_IP" >&2; exit 1; }
[[ "$SPARK_MODE" == comfyui || "$SPARK_MODE" == models ]] || { echo "SPARK_MODE must be comfyui or models." >&2; exit 1; }
[[ "$LLM_MAX_MODEL_LEN" =~ ^[0-9]+$ ]] || { echo "LLM_MAX_MODEL_LEN must be an integer." >&2; exit 1; }
[[ "$COMFYUI_DATA_PATH" =~ ^/[a-zA-Z0-9._/-]+$ ]] || { echo "invalid COMFYUI_DATA_PATH: $COMFYUI_DATA_PATH" >&2; exit 1; }
for value in "$COMFYUI_IMAGE" "$COMFYUI_VERSION" "$NGC_PYTORCH_IMAGE" "$VLLM_IMAGE" "$LLM_MODEL" "$LLM_ADAPTER_MODEL" "$LLM_SERVED_NAME"; do
  [[ "$value" != *$'\n'* && "$value" != *' '* ]] || { echo "model settings must not contain whitespace." >&2; exit 1; }
done

temporary="$(mktemp .env.XXXXXX)"
cleanup() {
  rm -f -- "$temporary"
}
trap cleanup EXIT
chmod 0600 "$temporary"
printf '%s\n' \
  "TAILSCALE_IP=$TAILSCALE_IP" \
  "SPARK_MODE=$SPARK_MODE" \
  "COMFYUI_IMAGE=$COMFYUI_IMAGE" \
  "COMFYUI_VERSION=$COMFYUI_VERSION" \
  "NGC_PYTORCH_IMAGE=$NGC_PYTORCH_IMAGE" \
  "COMFYUI_DATA_PATH=$COMFYUI_DATA_PATH" \
  "VLLM_IMAGE=$VLLM_IMAGE" \
  "LLM_MODEL=$LLM_MODEL" \
  "LLM_ADAPTER_MODEL=$LLM_ADAPTER_MODEL" \
  "LLM_SERVED_NAME=$LLM_SERVED_NAME" \
  "LLM_MAX_MODEL_LEN=$LLM_MAX_MODEL_LEN" > "$temporary"
if [[ -f .env ]]; then
  python3 -B - "$temporary" <<'PY'
import sys
from pathlib import Path

temporary = Path(sys.argv[1])
updates = dict(line.split("=", 1) for line in temporary.read_text().splitlines())
lines = []
for line in Path(".env").read_text().splitlines():
    key = line.partition("=")[0]
    lines.append(f"{key}={updates.pop(key)}" if key in updates else line)
lines.extend(f"{key}={value}" for key, value in updates.items())
temporary.write_text("\n".join(lines) + "\n")
PY
fi
if [[ ! -f .env ]] || ! cmp -s "$temporary" .env; then
  mv "$temporary" .env
  temporary=""
  echo "== updated .env for $TAILSCALE_IP"
fi

compose=(docker compose)
compose+=(--profile "$SPARK_MODE")
if [[ -s .env.grafana ]]; then
  # config.alloy reads account values from .env.grafana; a missing key breaks Alloy only after restart.
  missing_grafana_keys=()
  for key in GCLOUD_FM_URL GCLOUD_FM_USERNAME GCLOUD_PROM_URL GCLOUD_PROM_USERNAME GCLOUD_FM_COLLECTOR_ID GCLOUD_RW_API_KEY; do
    grep -Eq "^${key}=(\"[^\"]|[^\"])" .env.grafana || missing_grafana_keys+=("$key")
  done
  if (( ${#missing_grafana_keys[@]} > 0 )); then
    echo ".env.grafana is missing: ${missing_grafana_keys[*]}. Run dot add monitoring (or scripts/setup-grafana.sh) to add them." >&2
    exit 1
  fi
  compose+=(--profile monitoring)
fi
"${compose[@]}" config --quiet
python3 -B scripts/services.py list models >/dev/null

services=()
if [[ -n "${ONLY:-}" ]]; then
  services+=("$ONLY")
fi

if (( ${#services[@]} > 0 )); then
  active_services="$("${compose[@]}" config --services)"
  for service in "${services[@]}"; do
    if ! grep -Fxq -- "$service" <<< "$active_services"; then
      echo "Service is not enabled in $SPARK_MODE mode: $service; use scripts/switch-mode.sh first." >&2
      exit 1
    fi
  done
fi

if [[ "${DRY_RUN:-false}" == true ]]; then
  echo "DGX Spark configuration is valid."
  exit 0
fi

if [[ "${SKIP_PULL:-false}" != true ]]; then
  "${compose[@]}" pull --ignore-buildable "${services[@]}"
fi

build_comfyui=false
if (( ${#services[@]} == 0 )); then
  [[ "$SPARK_MODE" == comfyui ]] && build_comfyui=true
else
  for service in "${services[@]}"; do
    [[ "$service" == comfyui ]] && build_comfyui=true
  done
fi
if [[ "$build_comfyui" == true ]]; then
  build_args=(build)
  [[ "${SKIP_PULL:-false}" == true ]] || build_args+=(--pull)
  if [[ "${SKIP_BUILD:-false}" != true ]]; then
    "${compose[@]}" "${build_args[@]}" comfyui
  fi
  mkdir -p \
    "$COMFYUI_DATA_PATH/models" \
    "$COMFYUI_DATA_PATH/input" \
    "$COMFYUI_DATA_PATH/output" \
    "$COMFYUI_DATA_PATH/user" \
    "$COMFYUI_DATA_PATH/custom_nodes"
fi
if [[ "${SKIP_PULL:-false}" != true && "$SPARK_MODE" == models ]]; then
  echo "== model snapshots"
  snapshot_args=(--mode "$SPARK_MODE")
  [[ -z "${ONLY:-}" ]] || snapshot_args+=("$ONLY")
  snapshots="$(python3 -B scripts/services.py snapshots "${snapshot_args[@]}")"
  while IFS=$'\t' read -r service model revision; do
    [[ -n "$service" ]] || continue
    snapshot_model_args=("$model")
    [[ -z "$revision" ]] || snapshot_model_args+=("$revision")
    "${compose[@]}" run --rm --no-deps -T \
      --entrypoint python3 -e HF_HUB_OFFLINE=0 -e TRANSFORMERS_OFFLINE=0 \
      "$service" \
      -c 'from huggingface_hub import snapshot_download; import sys; snapshot_download(repo_id=sys.argv[1], revision=sys.argv[2] if len(sys.argv) > 2 else None)' \
      "${snapshot_model_args[@]}" </dev/null >/dev/null
    echo "   $service: $model"
  done <<< "$snapshots"
fi
[[ "${PREPARE_ONLY:-false}" != true ]] || exit 0
python3 -B scripts/services.py write-targets "$SPARK_MODE"
for inactive_mode in models comfyui; do
  [[ "$inactive_mode" == "$SPARK_MODE" ]] || scripts/compose.sh stop-mode "$inactive_mode"
done

# A service removed from Compose would otherwise keep running and hold shared GPU memory.
up_args=(up -d --remove-orphans)
if [[ "${FORCE_RECREATE:-false}" == true ]]; then
  up_args+=(--force-recreate)
fi
"${compose[@]}" "${up_args[@]}" "${services[@]}"
