# runpod-minimax-h3 — MiniMax H3 INT8 serverless worker (CUDA 13.0)
#
# - Comfy-Org INT8 ConvRot DiTs + Qwen3-VL-32B Heretic NVFP4 TE + lightx2v
#   turbo LoRAs, loaded from the network volume (~100GB, needs a 48GB+ GPU)
# - Missing volume files are auto-downloaded at worker boot from
#   models-manifest.txt (populate-volume.sh, VOLUME_AUTOPOPULATE=false to skip)
# - runpod serverless handler drives ComfyUI per-job (handler.py)
#

FROM huchukato/comfyui-base:cu130

# ──────────────────────────────────────────────────────────────────────────────
# Custom nodes — same stack as the pod image
# ──────────────────────────────────────────────────────────────────────────────
ENV GIT_TERMINAL_PROMPT=0
RUN dl() { \
    local user="$1" repo="$2" branch="${3:-main}" dir="$4"; \
    echo "Cloning $user/$repo ($branch) -> $dir"; \
    git clone --depth 1 --branch "$branch" "https://github.com/$user/$repo.git" "/opt/comfyui-baked/custom_nodes/$dir"; \
  } && \
    cd /opt/comfyui-baked/custom_nodes && \
    dl Kosinkadink ComfyUI-VideoHelperSuite main ComfyUI-VideoHelperSuite && \
    dl yolain ComfyUI-Easy-Use main ComfyUI-Easy-Use && \
    dl huchukato ComfyUI-QwenVL-Mod main ComfyUI-QwenVL-Mod && \
    dl huchukato ComfyUI-RIFE-TensorRT-Auto master ComfyUI-RIFE-TensorRT-Auto && \
    dl huchukato ComfyUI-Upscaler-TensorRT-Auto master ComfyUI-Upscaler-TensorRT-Auto && \
    dl huchukato ComfyUI-TagForge v2.3.0 ComfyUI-TagForge && \
    dl huchukato ComfyUI-PerfectVideoResolution master ComfyUI-PerfectVideoResolution && \
    dl huchukato ComfyUI-MiniMaxH3-Director-Enhanced main ComfyUI-MiniMaxH3-Director-Enhanced && \
    dl pixaroma ComfyUI-Pixaroma main ComfyUI-Pixaroma && \
    dl kijai ComfyUI-KJNodes main ComfyUI-KJNodes && \
    dl ltdrdata ComfyUI-Impact-Pack Main ComfyUI-Impact-Pack && \
    dl ltdrdata ComfyUI-Impact-Subpack main ComfyUI-Impact-Subpack && \
    rm -rf /opt/comfyui-baked/custom_nodes/*/.git


# ──────────────────────────────────────────────────────────────────────────────
# Requirements + runpod serverless SDK
# ──────────────────────────────────────────────────────────────────────────────
# libgl1/libglib2.0-0: opencv-python (VideoHelperSuite) fails to import without
# them → the whole pack never registers → missing_node_type on VHS_* nodes.
# aria2: fast multi-connection model downloads in populate-volume.sh.
RUN apt-get update && apt-get install -y --no-install-recommends libgl1 libglib2.0-0 aria2 \
    && rm -rf /var/lib/apt/lists/*

RUN bash -c 'cd /opt/comfyui-baked/custom_nodes && for node_dir in */; do \
        if [ -f "$node_dir/requirements.txt" ]; then \
            echo "Installing requirements for $node_dir..." && \
            pip install --no-cache-dir -r "$node_dir/requirements.txt" || echo "Failed to install requirements for $node_dir"; \
        fi; \
    done' && \
    pip install --no-cache-dir --no-deps "transformers>=5.2.0" && \
    pip install --no-cache-dir 'runpod>=1.12' aiohttp requests boto3 "huggingface_hub[cli]" && \
    pip cache purge && \
    # Patch segment_anything.build_sam once at build time (PyTorch >= 2.6 weights_only=True
    # rejects legacy-tar sam_vit_b_01ec64.pth) instead of scanning /usr and /opt every boot.
    find /usr /opt -name build_sam.py -exec sed -i 's|torch\.load(f)|torch.load(f, weights_only=False)|' {} + 2>/dev/null || true

# ──────────────────────────────────────────────────────────────────────────────
# Model dirs (empty — real models come from the network volume via
# extra_model_paths.yaml written by the entrypoint)
# ──────────────────────────────────────────────────────────────────────────────
RUN mkdir -p /opt/comfyui-baked/models/{vae,vae_approx,diffusion_models,unet,text_encoders,clip_projections,loras,checkpoints,LLM,clip,clip_vision,ultralytics/bbox,sams}


# ──────────────────────────────────────────────────────────────────────────────
# Dual-mode entrypoint (Serverless + Pod) + handler + Pod API server
# ──────────────────────────────────────────────────────────────────────────────
COPY handler.py /opt/serverless/handler.py
COPY pod_server.py /opt/serverless/pod_server.py
COPY serverless-entrypoint.sh /opt/serverless/entrypoint.sh
COPY populate-volume.sh /opt/serverless/populate-volume.sh
COPY update-models.sh /opt/serverless/update-models.sh
COPY models-manifest.txt /opt/serverless/models-manifest.txt
COPY models-deprecated.txt /opt/serverless/models-deprecated.txt
RUN sed -i 's/\r$//' /opt/serverless/entrypoint.sh /opt/serverless/populate-volume.sh /opt/serverless/update-models.sh /opt/serverless/models-manifest.txt /opt/serverless/models-deprecated.txt && \
    chmod +x /opt/serverless/entrypoint.sh /opt/serverless/populate-volume.sh /opt/serverless/update-models.sh

ARG FORGEHUB_REPO="marcoscmonteiro/ForgeHub"
ARG FORGEHUB_BRANCH="main"
ARG FORGEHUB_ENDPOINT_NAME="MiniMax H3"

ENV COMFYUI_DIR="/workspace/runpod-slim/ComfyUI" \
    WORKFLOWS_DIR="/opt/workflows" \
    JOB_TIMEOUT_S="1800" \
    VENV_SUFFIX="cu130" \
    RUN_MODE="auto" \
    POD_API_PORT="8000" \
    FORGEHUB_REPO="${FORGEHUB_REPO}" \
    FORGEHUB_BRANCH="${FORGEHUB_BRANCH}" \
    FORGEHUB_ENDPOINT_NAME="${FORGEHUB_ENDPOINT_NAME}"

# Bake current ForgeHub workflows into /opt/workflows as a resilient fallback
# in case the GitHub API rate-limits or is unreachable during a cold boot.
RUN mkdir -p /opt/workflows && \
    WF_SYNC_DIR=/opt/workflows python3 -c "import sys; sys.path.insert(0, '/opt/serverless'); import handler; handler._sync_workflows()"

EXPOSE 8188 8000

# OCI image metadata placed at the end so incrementing BUILD_NUMBER never busts layer cache
ARG PROJECT_NAME="runpod-minimax-h3"
ARG APP_VERSION="v1.1.17"
ARG BUILD_NUMBER="0"

LABEL org.opencontainers.image.title="${PROJECT_NAME}" \
      org.opencontainers.image.version="${APP_VERSION}-build.${BUILD_NUMBER}" \
      org.opencontainers.image.description="${PROJECT_NAME} (${APP_VERSION}-build.${BUILD_NUMBER}) — MiniMax H3 INT8 ComfyUI dual-mode worker (Serverless + Pod)"

# Base image carries ENTRYPOINT ["/start.sh"] (pod mode) — override with our
# dual-mode entrypoint that auto-detects RunPod Serverless vs RunPod Pod.
ENTRYPOINT ["/opt/serverless/entrypoint.sh"]
