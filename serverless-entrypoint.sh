#!/bin/bash
# Dual-mode entrypoint (RunPod Serverless + RunPod Pod):
#
# Mode selection (RUN_MODE env var, or auto-detected):
#   - serverless (default when RUNPOD_ENDPOINT_ID is set, or neither is set):
#       starts /opt/serverless/handler.py immediately so the worker registers
#       fast; ComfyUI listens on 127.0.0.1:8188.
#   - pod (when RUN_MODE=pod, or RUNPOD_POD_ID is set without RUNPOD_ENDPOINT_ID):
#       starts sshd (if installed), binds ComfyUI on 0.0.0.0:8188 (Web UI +
#       /qwenvl/chat), and starts /opt/serverless/pod_server.py on port 8000
#       exposing RunPod API v2-compatible endpoints (/run, /status, /cancel,
#       /health) for ForgeHub.
#
# In both modes, ComfyUI materialization, volume auto-populate and TensorRT
# redirection run in a background subshell; handler.py gates ComfyUI boot on
# the prep-done marker.
set -e

# Resolve execution mode
MODE="${RUN_MODE:-auto}"
if [ "$MODE" = "auto" ]; then
    if [ -n "${RUNPOD_ENDPOINT_ID:-}" ]; then
        MODE="serverless"
    elif [ -n "${RUNPOD_POD_ID:-}" ]; then
        MODE="pod"
    else
        MODE="serverless"
    fi
fi

# Resolve volume root: Serverless mounts at /runpod-volume; Pods mount at /workspace
if [ -z "${VOL_ROOT:-}" ]; then
    if [ -d /runpod-volume ]; then
        VOL_ROOT="/runpod-volume"
    else
        VOL_ROOT="/workspace"
    fi
fi
export VOL_ROOT

# In Pod mode, /workspace is a FUSE network volume — running ComfyUI's Python
# imports, __pycache__ and SQLite DB over FUSE causes 10-15+ min boot hangs
# (blocked in kernel FUSE `request_wait_answer`). Run ComfyUI directly from
# fast local container disk (/opt/comfyui-baked) while keeping models on $VOL_ROOT.
if [ "$MODE" = "pod" ] && [ "${COMFYUI_DIR:-/workspace/runpod-slim/ComfyUI}" = "/workspace/runpod-slim/ComfyUI" ] && [ "$VOL_ROOT" = "/workspace" ]; then
    COMFYUI_DIR="/opt/comfyui-baked"
else
    COMFYUI_DIR="${COMFYUI_DIR:-/workspace/runpod-slim/ComfyUI}"
fi
export COMFYUI_DIR
export PATH="${COMFYUI_DIR}/.venv-${VENV_SUFFIX:-cu130}/bin:$PATH"

echo "entrypoint: mode=${MODE} vol_root=${VOL_ROOT} comfy_dir=${COMFYUI_DIR}"

PREP_DONE="${PREP_DONE:-/tmp/comfy-prep.done}"
rm -f "$PREP_DONE"

(
    set -e
    trap 'touch "$PREP_DONE"' EXIT

    BAKED="/opt/comfyui-baked"

    if [ ! -f "$COMFYUI_DIR/main.py" ]; then
        echo "Materializing baked ComfyUI into workspace..."
        mkdir -p "$COMFYUI_DIR"
        # RunPod network volumes (NFS/FUSE) reject utimensat/chown, which makes
        # `cp -a` exit 1 and abort `set -e` before populate-volume.sh runs.
        cp -rP --preserve=mode --no-preserve=timestamps,ownership "$BAKED/." "$COMFYUI_DIR/"
    fi

    # Models live on the RunPod network volume — shared across serverless
    # workers (/runpod-volume/models) or persistent in a Pod (/workspace/models).
    cat > "$COMFYUI_DIR/extra_model_paths.yaml" << YAML
runpod_volume:
  base_path: ${VOL_ROOT}/models
  checkpoints: checkpoints
  diffusion_models: diffusion_models
  unet: unet
  loras: loras
  vae: vae
  text_encoders: text_encoders
  clip_projections: clip_projections
  LLM: LLM
  clip: clip
  clip_vision: clip_vision
  vae_approx: vae_approx
  ultralytics_bbox: ultralytics/bbox
  ultralytics_segm: ultralytics/segm
  sams: sams
  upscale_models: upscale_models
YAML

    # Publish update-models.sh + fallback models-manifest.txt onto the network
    # volume on every boot (regardless of VOLUME_AUTOPOPULATE) so models and
    # job outputs can be maintained from a cheap Ubuntu CPU Pod.
    if [ -d "$VOL_ROOT" ]; then
        cp -f --no-preserve=timestamps,ownership /opt/serverless/update-models.sh "${VOL_ROOT}/update-models.sh" 2>/dev/null || true
        cp -f --no-preserve=timestamps,ownership /opt/serverless/models-manifest.txt "${VOL_ROOT}/models-manifest.txt" 2>/dev/null || true
        chmod +x "${VOL_ROOT}/update-models.sh" 2>/dev/null || true
    fi

    # Auto-populate the network volume on first boot (models-manifest.txt).
    # Concurrent cold workers serialize on a flock inside populate-volume.sh;
    # disable with VOLUME_AUTOPOPULATE=false.
    if [ "${VOLUME_AUTOPOPULATE:-true}" = "true" ]; then
        # An early download of sam_vit_b (from dl.fbaipublicfiles.com) left a corrupt
        # tar on the volume — populate would skip it as "present". Check the exact
        # byte size of the known-good HF copy and force a re-download on mismatch.
        [ "$(stat -c%s "${VOL_ROOT}/models/sams/sam_vit_b_01ec64.pth" 2>/dev/null)" != "375042383" ] && rm -f "${VOL_ROOT}/models/sams/sam_vit_b_01ec64.pth"
        /opt/serverless/populate-volume.sh || echo "entrypoint: volume populate failed — jobs may error on missing models" >&2
    fi

    # TensorRT engines & ONNX sources: the *-TensorRT-Auto nodes compile engines
    # lazily under models/tensorrt/ and read RIFE ONNX sources from models/onnx/ —
    # redirect both to the network volume so builds and sources persist across restarts.
    if [ -d "$VOL_ROOT" ]; then
        mkdir -p "${VOL_ROOT}/models/tensorrt" "${VOL_ROOT}/models/onnx" "$COMFYUI_DIR/models"
        for sub in tensorrt onnx; do
            dest="$COMFYUI_DIR/models/$sub"
            [ -d "$dest" ] && [ ! -L "$dest" ] && rm -rf "$dest"
            ln -sfn "${VOL_ROOT}/models/$sub" "$dest"
        done
    fi
) &

if [ "$MODE" = "pod" ]; then
    # Start SSH daemon in Pod mode if available (standard RunPod PUBLIC_KEY flow)
    if [ "${START_SSH:-true}" = "true" ] && command -v sshd >/dev/null 2>&1; then
        mkdir -p /var/run/sshd /root/.ssh
        chmod 700 /root/.ssh
        if [ -n "${PUBLIC_KEY:-}" ]; then
            echo "$PUBLIC_KEY" >> /root/.ssh/authorized_keys
            chmod 600 /root/.ssh/authorized_keys
        fi
        ssh-keygen -A >/dev/null 2>&1 || true
        /usr/sbin/sshd || echo "entrypoint: sshd failed to start (continuing)" >&2
    fi

    # Expose ComfyUI Web UI + /qwenvl/chat on 0.0.0.0:8188 in Pod mode
    export COMFYUI_LISTEN="${COMFYUI_LISTEN:-0.0.0.0}"
    export COMFYUI_PORT="${COMFYUI_PORT:-8188}"

    exec python3 /opt/serverless/pod_server.py
fi

exec python3 /opt/serverless/handler.py
