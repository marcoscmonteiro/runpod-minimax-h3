![MiniMax H3 Singularity — one model to rule them all](https://raw.githubusercontent.com/marcoscmonteiro/runpod-minimax-h3/main/media/banner-singularity.jpg)

# MiniMax H3 Turbo — ComfyUI Serverless Worker

[![Runpod](https://api.runpod.io/badge/marcoscmonteiro/runpod-minimax-h3)](https://console.runpod.io/hub)

A production-ready [Runpod Serverless](https://docs.runpod.io/serverless/overview) worker running **MiniMax H3** (Comfy-Org INT8 ConvRot) on ComfyUI — text/image/first-last-frame/reference-to-video **with audio**, multi-scene **storyboards via the Director**, **H3-Image stills** (T2I + Edit), distilled turbo checkpoints, TensorRT RIFE + upscaling, wildcards and an uncensored Qwen3-VL enhancer. Forked from [huchukato/runpod-minimax-h3](https://github.com/huchukato/runpod-minimax-h3) with baked workflow fallback, optional `GITHUB_TOKEN` sync, and env-var S3 offload fallback for direct Runpod API usage alongside [ForgeHub](https://github.com/marcoscmonteiro/ForgeHub).

## Deploy

1. **Storage first**: create a [network volume](https://console.runpod.io/user/storage) (≥160GB, 200GB recommended) in a datacenter with 96GB Pro GPUs — e.g. `US-NE-1`. Optionally pre-populate it from a cheap temporary Pod using `populate-volume.sh`.
2. **Import Git Repository on Runpod Serverless**: go to **Serverless → New Endpoint → Import Git Repository**, select `marcoscmonteiro/runpod-minimax-h3` (`main`, `Dockerfile`), pick `BLACKWELL_96` GPUs with **CUDA 13.0+**, **Container Disk ≥ 30GB**, **Max workers = 1**, **Execution Timeout ≥ 1800s**, and attach your network volume. Cold start is heavy (~120GB of models on first boot), so keep one warm worker — Runpod's default of 3 cold workers loses every time. No volume = every job fails on missing models.
3. **Environment variables** (optional):
   - `VOLUME_AUTOPOPULATE` (`true` by default; set `false` after the volume is populated for faster cold starts)
   - `COMFY_PREP_TIMEOUT_S` (`900` by default; increase e.g. to `3600` if downloading ~120GB on first serverless boot)
   - `FORGEHUB_REPO` / `FORGEHUB_BRANCH` / `FORGEHUB_ENDPOINT_NAME` (defaults: `marcoscmonteiro/ForgeHub`, `main`, `MiniMax H3`)
   - `GITHUB_TOKEN` (optional token for authenticated ForgeHub workflow sync to avoid GitHub API rate limits; baked `/opt/workflows` acts as automatic fallback)
   - `S3_ENDPOINT_URL`, `S3_BUCKET_NAME`, `S3_ACCESS_KEY_ID`, `S3_SECRET_ACCESS_KEY`, `S3_REGION` (optional fallback for offloading outputs >10MB when calling the Runpod API directly without `s3Config` in the job payload)
4. Call it via the Runpod API or ForgeHub below — workflows, wildcards, job queue and outputs included; paste your API key and it detects the endpoint by itself.

## Deploy as a Runpod Pod (ComfyUI UI + ForgeHub-compatible API)

The same Docker image automatically switches to **Pod mode** when `RUNPOD_POD_ID` is present (without `RUNPOD_ENDPOINT_ID`), or explicitly when `RUN_MODE=pod`:

1. **Template**: use this image with a **≥160GB Network Volume** (200GB recommended, mounted at `/workspace`), **Container Disk ≥ 30GB**, GPU with **96GB VRAM + CUDA 13.0+**, and expose HTTP ports **`8188`** (ComfyUI Web UI + `/qwenvl/chat`) and **`8000`** (RunPod API v2-compatible endpoint for ForgeHub).
2. **Environment variables**:
   - `POD_API_KEY` — **strongly recommended**: Bearer token required on `/run`, `/runsync`, `/status/{id}`, and `/cancel/{id}` (falls back to `RUNPOD_API_KEY` if set).
   - `RUN_MODE` (`auto` by default; set `pod` or `serverless` to force a mode).
   - `POD_API_PORT` (`8000` by default) / `POD_PUBLIC_URL` (auto-detected as `https://<RUNPOD_POD_ID>-8000.proxy.runpod.net`).
   - `VOLUME_AUTOPOPULATE` (`true` by default; downloads missing models into `/workspace/models`).
3. **Endpoints exposed in Pod mode**:
   - **ComfyUI UI & QwenVL chat**: `https://<pod-id>-8188.proxy.runpod.net`
   - **ForgeHub / RunPod-compatible API**: `https://<pod-id>-8000.proxy.runpod.net` (`POST /run`, `POST /runsync`, `GET /status/{id}`, `POST /cancel/{id}`, `GET /health`). Outputs larger than `OUTPUT_INLINE_MAX_MB` (10MB) are automatically offloaded to S3 (if configured) or served via signed URLs (`/files/{job_id}/{filename}?token=...`).

## Updating Models & Cleaning Outputs via CPU Pod

To keep GPU Serverless/Pod cold starts fast (`VOLUME_AUTOPOPULATE=false`), every container boot automatically publishes `update-models.sh` (and a fallback `models-manifest.txt`) to the root of the attached Network Volume (`/workspace/update-models.sh` in Pod mode, `/runpod-volume/update-models.sh` in Serverless).

1. **Spin up a cheap Ubuntu CPU Pod** on RunPod with your Network Volume attached at `/workspace`.
2. **Configure tokens in the CPU Pod environment** (recommended via [RunPod Secrets](https://docs.runpod.io/pods/templates/secrets)):
   - `HF_TOKEN={{ RUNPOD_SECRET_HF_TOKEN }}` — Hugging Face access token (used only for `huggingface.co` HEAD checks & downloads).
   - `GITHUB_TOKEN={{ RUNPOD_SECRET_GITHUB_TOKEN }}` — GitHub access token (used only for fetching the latest `models-manifest.txt` / script from GitHub).
3. **Run the updater** from the Pod terminal (Web Terminal or SSH):

```bash
# Preview changes (models to download/update, obsolete models, and output disk usage)
bash /workspace/update-models.sh --dry-run

# Sync latest manifest from GitHub, download missing models, and update changed/corrupt files
bash /workspace/update-models.sh

# Update models AND remove job outputs older than 7 days
bash /workspace/update-models.sh --clean-outputs --older-than 7

# Only clean all job outputs (outputs/, pod_outputs/, ComfyUI/output/) without touching models
bash /workspace/update-models.sh --clean-outputs-only

# Move obsolete models (removed from manifest) to models/.trash/ and clean caches
bash /workspace/update-models.sh --prune-models --clean-cache
```

Manual copy from a running GPU Pod/Serverless terminal (if needed):
```bash
cp -f /opt/serverless/update-models.sh /opt/serverless/models-manifest.txt "${VOL_ROOT:-/workspace}/"
```

[![Download ForgeHub](https://raw.githubusercontent.com/marcoscmonteiro/runpod-minimax-h3/main/media/forgehub-release.jpeg)](https://github.com/marcoscmonteiro/ForgeHub/releases/latest)

## Workflows included

| Workflow | Description |
| --- | --- |
| `MiniMaxH3-Turbo-T2VA.json` | Text → video + audio |
| `MiniMaxH3-Turbo-I2VA.json` | Image → video + audio |
| `MiniMaxH3-Turbo-FL2VA.json` | First/last frame → video + audio |
| `MiniMaxH3-Singularity-R2VA.json` | Reference images → video + audio (Singularity fusion — up to 3 ref images + ref video) |
| `MiniMaxH3-Director-Legacy.json` | **Director**: character sheet + one idea per line → multi-scene storyboard with audio; auto-analyzes subject + expands ideas via built-in QwenVL |
| `MiniMaxH3-Image-Txt2Img.json` | **H3-Image T2I**: text → still (6-step CFG-1, QwenVL enhancer presets, wildcards, native res up to 16MP) |
| `MiniMaxH3-Image-Edit.json` | **H3-Image Edit**: source image(s) + instruction → edited still |
| `RelayVSR-x2.json` | **Video x2 upscale**: RelayVSR 1-step DiT + Flash VAE — any clip, exact 2x, audio passthrough |

## Requirements

- **GPU**: 96GB class (`BLACKWELL_96` pool). The 32B text encoder + two video DiTs + TensorRT engines need the headroom.
- **Network volume**: ≥160GB at `/runpod-volume`. Models auto-download from `models-manifest.txt` (~120GB). Disable with `VOLUME_AUTOPOPULATE=false`.
- **CUDA**: 13.0+ hosts.

## Model stack (auto-provisioned)

- DiTs: `PRISM_DMAD_PDMD_int8` (PRISM DMAD/PDMD, benchmark winner) + `Sulphur3_10ErosMax_SingularityV2_TriPRISM_dmad_pdmd_realism_int8_convrot` (TriPRISM DMAD/PDMD + Realism baked) — 8-step distilled, no external turbo LoRAs
- H3-Image: `minimax_h3_image_pruned_int8_convrot` DiT + `minimax_h3_image_vae_fp16` VAE (`Comfy-Org/MiniMax-H3-Image`)
- Text encoder: `qwen3vl_32b_heretic_minimax_h3_nvfp4` (Momoking)
- Style LoRAs: `h3_character_swap_v1.5` (akatz), `mmh3-cinematic-lora-v2` (realism is baked into TriPRISM DiTs)
- VAEs: video fp16 + audio fp32, `taeh3` preview · Face detailer: `face_yolov8m` + `sam_vit_b`
- Enhancer LLM: Qwen3.5-9B Defiant-Fable NEO-MAX Q6_K GGUF + mmproj (also drives the Director's auto-Analyze/Enhance)

## Job input

```json
{
  "input": {
    "workflow": "MiniMaxH3-Director-Legacy.json",
    "prompt": "she turns from the window, hair catching the golden light\nshe walks toward the camera, playful smile",
    "global_prompt": "warm cinematic realism; her look stays the same in every shot",
    "seconds": 10,
    "images": ["<character sheet>"],
    "enhance": true,
    "video_size": "1344x768 (16:9)",
    "upscale": true,
    "rife": true
  }
}
```

- **Director Legacy**: `prompt` = one idea per line (each = a segment, `seconds` split evenly); `global_prompt` = style prose; `subject_description` optional (auto-Analyze when empty); `enhance` = per-segment QwenVL autoprompting (default true)
- Classic: `config` presets — `prism_dmad_fl2va_r2va` (default) or `triprism_dmad_fl2va_r2va` / `triprism_fl2va` — swap DiT/sampler/shift (legacy preset names still alias); `lora` = style LoRA on Singularity/Director-Legacy (`none`/`char_swap`/`cinematic`; `realism` maps to `none`), `lora_strength` = its strength (0–2, default 1.0)
- `video_size` — `auto` (follows the image/stills) or an explicit MMH3 native preset (`1344x768 (16:9)`, `1184x864 (4:3)`, …)
- **H3-Image** (`MiniMaxH3-Image-Txt2Img.json` / `MiniMaxH3-Image-Edit.json`): `image_size` picks a native still resolution (`2048x2048`, `3840x2176`, `5472x3072`, …); Edit takes `images` as source; `enhance`/`vl_preset` drive the QwenVL caption expansion; output is a single image
- **RelayVSR** (`RelayVSR-x2.json`): `video` = input clip (required); output is exactly 2x, frames/audio pass through — no prompt needed
- `upscale` / `rife` — TensorRT post chain · `"action": "health"` — status + workflow list, no generation

## Custom nodes baked in

`ComfyUI-VideoHelperSuite` · `ComfyUI-Easy-Use` · `ComfyUI-Impact-Pack` · `ComfyUI-Impact-Subpack` · `ComfyUI-QwenVL-Mod` · `ComfyUI-MiniMaxH3-Director-Enhanced` · `ComfyUI-RIFE-TensorRT-Auto` · `ComfyUI-Upscaler-TensorRT-Auto` · `ComfyUI-TagForge` · `ComfyUI-PerfectVideoResolution` · `ComfyUI-Pixaroma` · `ComfyUI-KJNodes`

## Companion stack

- 🖼 Image sibling: [huchukato/runpod-qwen21](https://github.com/huchukato/runpod-qwen21) (Qwen Image 2.1 T2I/Edit + Pony)
- 🎬 Video sibling: [huchukato/runpod-ltx-25](https://github.com/huchukato/runpod-ltx-25) (LTX-2.5 + Director)
- 🏠 App: [ForgeHub](https://github.com/marcoscmonteiro/ForgeHub) — one UI for all endpoints
- 📦 Templates + provisioning: [ComfyUI-Garage](https://github.com/huchukato/ComfyUI-Garage)
- 🤗 QwenVL presets + wildcards sync from Garage at boot

*MIT licensed — MiniMax H3 weights are subject to their own license.*
