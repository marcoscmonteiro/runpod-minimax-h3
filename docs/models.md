# Catálogo Técnico de Modelos — `runpod-minimax-h3`

Este documento consolida todos os **19 arquivos de modelos e engines** provisionados pelo projeto `runpod-minimax-h3` por meio de [`models-manifest.txt`](../models-manifest.txt), detalhando como são armazenados no Network Volume, como operam no worker e quais são suas especificações técnicas e licenças segundo a documentação oficial do **Hugging Face**.

---

## 1. Provisionamento e Armazenamento no Network Volume

Os modelos não são embutidos na imagem Docker. No boot do container (`serverless-entrypoint.sh`), o worker:

1. Gera `$COMFYUI_DIR/extra_model_paths.yaml` apontando todos os diretórios de modelos para `${VOL_ROOT}/models` (`/runpod-volume/models` em Serverless ou `/workspace/models` em Pod).
2. Cria symlinks de `$COMFYUI_DIR/models/tensorrt` e `$COMFYUI_DIR/models/onnx` para `${VOL_ROOT}/models/{tensorrt,onnx}` para persistir engines compiladas.
3. Copia `update-models.sh` e `models-manifest.txt` para a raiz de `$VOL_ROOT` para permitir manutenção via CPU Pod barata (`VOLUME_AUTOPOPULATE=false` após o volume populado).
4. Se `VOLUME_AUTOPOPULATE=true` (padrão), verifica a integridade de `sam_vit_b_01ec64.pth` (`375042383` bytes) e executa `populate-volume.sh`:
   - Serializa workers concorrentes usando `flock` em `$VOL_ROOT/.populate.lock`.
   - Baixa arquivos ausentes com `aria2c` (`-x 16 -s 16`) direto para `$VOL_ROOT/models/...`, com fallback para `hf download` (redirecionando `HF_XET_CACHE` para `$VOL_ROOT/.xet_cache` para não estourar os 30 GB de container disk) e `wget`.

### Contabilização de espaço em disco

| Escopo | Quantidade de Arquivos | Tamanho Total (GiB / GB) |
| --- | --- | --- |
| **Manifesto completo (`models-manifest.txt`)** | 19 arquivos | **~93,1 GiB (~100,0 GB)** |
| **Subconjunto usado pelo `MiniMaxH3-Image-Txt2Img.json`** | 4 arquivos (+1 opcional `mmproj`) | **~43,2 GiB** (~44,1 GiB com `mmproj-BF16.gguf`) |
| **Network Volume recomendado** | — | **≥ 160 GB** (200 GB recomendados para caches, `.tmp` e rebuilds TensorRT) |

---

## 2. Tabela Master de Modelos (`models-manifest.txt`)

| # | Categoria | Subpasta (`models/...`) | Arquivo | Tamanho Exato | Formato / Precisão | Repositório Hugging Face | Workflows que Consomem |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 1 | DiT Vídeo (R2VA/Director) | `diffusion_models/` | `PRISM_DMAD_PDMD_int8.safetensors` | 18,89 GiB (20.284.678.584 B) | INT8 ConvRot (merge PRISM + DMAD/PDMD) | [`OliviaRossi/Minimax-h3_Singularity-x-10Eros-Max_PRISM`](https://huggingface.co/OliviaRossi/Minimax-h3_Singularity-x-10Eros-Max_PRISM) | `Singularity-R2VA`, `Director-Native` |
| 2 | DiT Vídeo (T2VA/I2VA/FL2VA) | `diffusion_models/` | `Minimax-H3-Hybrid-DMAD-PDMD_int8.safetensors` | 18,89 GiB (20.287.453.240 B) | INT8 ConvRot (Hybrid AdaLN + DMAD/PDMD) | [`OliviaRossi/Minimax-H3-Hybrid-DMAD-PDMD`](https://huggingface.co/OliviaRossi/Minimax-H3-Hybrid-DMAD-PDMD) | `Turbo-T2VA`, `Turbo-I2VA`, `Turbo-FL2VA`, `Director-Native` |
| 3 | DiT Imagem (Stills) | `diffusion_models/` | `minimax_h3_image_pruned_int8_convrot.safetensors` | 19,54 GiB (20.979.314.802 B) | INT8 ConvRot (`pruned`, 33,1B DiT) | [`Comfy-Org/MiniMax-H3-Image`](https://huggingface.co/Comfy-Org/MiniMax-H3-Image) | `Image-Txt2Img`, `Image-Edit` |
| 4 | DiT Upscale Vídeo | `diffusion_models/` | `relayvsr_x2_lightx2v_int8_convrot.safetensors` | 4,81 GiB (5.163.295.248 B) | INT8 ConvRot (1-step LightX2V) | [`Comfy-Org/RelayVSR`](https://huggingface.co/Comfy-Org/RelayVSR) | `RelayVSR-x2` |
| 5 | Text Encoder Compartilhado | `text_encoders/` | `qwen3vl_32b_heretic_minimax_h3_nvfp4.safetensors` | 14,61 GiB (15.683.129.587 B) | NVFP4 (mixed-precision, uncensored) | [`Momoking/Qwen3-VL-32B-Heretic-MiniMax-H3-NVFP4`](https://huggingface.co/Momoking/Qwen3-VL-32B-Heretic-MiniMax-H3-NVFP4) | **Todos** os workflows MiniMax H3 (Vídeo + Imagem) |
| 6 | VAE Imagem | `vae/` | `minimax_h3_image_vae_fp16.safetensors` | 1,09 GiB (1.168.505.312 B) | FP16 (CNN Enc + 24L ViT Dec, 16×, 24ch) | [`Comfy-Org/MiniMax-H3-Image`](https://huggingface.co/Comfy-Org/MiniMax-H3-Image) | `Image-Txt2Img`, `Image-Edit` |
| 7 | VAE Vídeo | `vae/` | `minimax_h3_video_vae_fp16.safetensors` | 4,85 GiB (5.207.808.496 B) | FP16 | [`Comfy-Org/MiniMax-H3`](https://huggingface.co/Comfy-Org/MiniMax-H3) | Workflows de vídeo H3 |
| 8 | VAE Áudio | `vae/` | `minimax_h3_audio_vae_fp32.safetensors` | 577,2 MiB (605.254.808 B) | FP32 | [`Comfy-Org/MiniMax-H3`](https://huggingface.co/Comfy-Org/MiniMax-H3) | Workflows de vídeo H3 com áudio |
| 9 | VAE RelayVSR | `vae/` | `relayvsr_flash_vae_x2_fp32.safetensors` | 121,8 MiB (127.759.464 B) | FP32 (Flash VAE 2×) | [`Comfy-Org/RelayVSR`](https://huggingface.co/Comfy-Org/RelayVSR) | `RelayVSR-x2` |
| 10 | LoRA Estilo (Realismo) | `loras/` | `h3-realism-people-t2v-i2v-r2v.safetensors` | 125,2 MiB (131.229.656 B) | LoRA Safetensors (`r34l1sm`) | [`fal/MiniMax-H3-Realism-People-LoRA`](https://huggingface.co/fal/MiniMax-H3-Realism-People-LoRA) | `Singularity-R2VA`, `Director-Native` (`lora=realism`) |
| 11 | LoRA Troca de Personagem | `loras/` | `h3_character_swap_v1.5.safetensors` | 147,9 MiB (155.110.792 B) | LoRA Safetensors (V1.5) | [`akatz-ai/MiniMax-H3-Character-Swap-LoRA`](https://huggingface.co/akatz-ai/MiniMax-H3-Character-Swap-LoRA) | `Singularity-R2VA`, `Director-Native` (`lora=char_swap`) |
| 12 | LoRA Estilo (Cinematográfico) | `loras/` | `mmh3-cinematic-lora-v2.safetensors` | 147,9 MiB (155.110.296 B) | LoRA Safetensors | [`huchukato/garage`](https://huggingface.co/huchukato/garage) | `Singularity-R2VA`, `Director-Native` (`lora=cinematic`) |
| 13 | Enhancer LLM / VLM | `LLM/GGUF/` | `Qwen3.5-9B-The-Defiant-Fable-Uncnr-Heretic-NEO-MAX-Q6_K.gguf` | 7,97 GiB (8.559.144.224 B) | GGUF `Q6_K` NEO-IMATRIX-MAX (Heretic) | [`DavidAU/Qwen3.5-9B-The-Defiant-Fable-Uncensored-Heretic-NEO-IMATRIX-MAX-MTP-GGUF`](https://huggingface.co/DavidAU/Qwen3.5-9B-The-Defiant-Fable-Uncensored-Heretic-NEO-IMATRIX-MAX-MTP-GGUF) | Todos os workflows com `QwenVL_Unified` e Director |
| 14 | Projetor Multimodal VLM | `LLM/GGUF/` | `mmproj-BF16.gguf` | 879,0 MiB (921.705.024 B) | GGUF BF16 vision projector | [`DavidAU/Qwen3.5-9B-The-Defiant-Fable-Uncensored-Heretic-NEO-IMATRIX-MAX-MTP-GGUF`](https://huggingface.co/DavidAU/Qwen3.5-9B-The-Defiant-Fable-Uncensored-Heretic-NEO-IMATRIX-MAX-MTP-GGUF) | Obrigatório no catálogo `QwenVL_Unified` (entrada visual em Edit/I2VA/R2VA/Director) |
| 15 | Interpolação ONNX | `onnx/` | `rife425_ensemble_False_scale_1_sim.onnx` | 21,7 MiB (22.777.748 B) | ONNX (RIFE 4.25) | [`huchukato/garage`](https://huggingface.co/huchukato/garage) | Rebuild automático de engine RIFE TRT |
| 16 | Engine TRT RIFE | `tensorrt/rife/` | `rife425_..._10.15.1.29.trt` | 48,5 MiB (50.880.436 B) | TensorRT 10.15.1.29 FP16 | [`huchukato/garage`](https://huggingface.co/huchukato/garage) | Pós-processamento `rife=true` |
| 17 | Engine TRT Upscaler | `tensorrt/upscaler/` | `2xLexicaRRDBNet_fp16_..._10.15.1.29.trt` | 37,6 MiB (39.453.124 B) | TensorRT 10.15.1.29 FP16 | [`huchukato/garage`](https://huggingface.co/huchukato/garage) | Pós-processamento `upscale=true` |
| 18 | Detector de Rosto | `ultralytics/bbox/` | `face_yolov8m.pt` | 49,6 MiB (52.028.566 B) | PyTorch YOLOv8m | [`huchukato/garage`](https://huggingface.co/huchukato/garage) | Face Detailer (`Impact-Pack`) |
| 19 | Segmentação SAM | `sams/` | `sam_vit_b_01ec64.pth` | 357,7 MiB (375.042.383 B) | PyTorch ViT-B | [`huchukato/garage`](https://huggingface.co/huchukato/garage) | Face Detailer (`Impact-Pack`) |

---

## 3. Detalhamento Técnico por Família de Modelos

### 3.1 MiniMax-H3-Image (DiT + VAE)

Repositórios no Hugging Face: [`MiniMaxAI/MiniMax-H3-Image`](https://huggingface.co/MiniMaxAI/MiniMax-H3-Image) (oficial) e [`Comfy-Org/MiniMax-H3-Image`](https://huggingface.co/Comfy-Org/MiniMax-H3-Image) (empacotado para ComfyUI).

- **Arquitetura do DiT (`33,1B` parâmetros):**
  - Derivada do **H3-Base / H3-Omni-Transformer** com a ramificação de áudio removida (`pruned`).
  - Transformer denso *single-stream* com **50 camadas**, *hidden size* **5.376**, **56 cabeças de atenção**, FFN de dimensão **14.336** e **3D multimodal RoPE**.
  - Lê os *hidden states* da **50ª camada** do text encoder Qwen3-VL.
  - Embalado originalmente em BF16 (~66,28 GB no transformer + camadas de embedding, timestep e saída em FP32) com cabeças de saída fundidas por passo (`pdd_fused_heads.safetensors`), permitindo geração unificada de T2I e edição multi-referência (até 16 imagens na arquitetura base).
- **Quantização `int8_convrot` (`minimax_h3_image_pruned_int8_convrot.safetensors`, ~19,54 GiB):**
  - Aplica rotação ortogonal de Hadamard (`ConvRot`) antes da quantização INT8 para suavizar *outliers* de ativação e preservar detalhes finos e tipografia, reduzindo o peso de ~66,3 GB para ~19,54 GiB.
  - A própria **Comfy-Org** recomenda explicitamente `int8_convrot` quando o ambiente utiliza **PyTorch + CUDA 13.0 (`cu130`)** — exatamente a base de `runpod-minimax-h3`.
- **Image VAE (`minimax_h3_image_vae_fp16.safetensors`, ~1,09 GiB):**
  - Arquitetura híbrida composta por **encoder CNN** e **decoder 2D ViT de 24 camadas**.
  - Downsampling espacial de **16×** com **24 canais latentes**. Como o DiT aplica *patchify* **2×2**, cada token do transformer cobre **32 × 32 pixels**.
- **Parâmetros oficiais de amostragem e resolução:**
  - **Passos:** **6 NFEs fixos** (`steps = 6`).
  - **CFG:** **1.0 (desativado)** — *negative prompt* não é suportado.
  - **Faixa de trabalho efetiva:** **4 MP a 20 MP**, com qualidade ótima em **~16 MP** (tabela oficial do model card: `4096×4096` 1:1, `4736×3552` / `3552×4736` 4:3/3:4, `5024×3360` / `3360×5024` 3:2/2:3, `5472×3072` / `3072×5472` 16:9/9:16 e `6272×2688` 21:9).
- **Nota sobre o Prompt Expander oficial (`MiniMaxAI/MiniMax-H3-Image-PE`):**
  - A MiniMax disponibiliza um modelo oficial de expansão baseado em `Qwen3.8-27B` em NVFP4 (17,9 GB, ou `qwen3.8_27b_minimax_h3_image_pe_w4a8_gptq.safetensors` na `Comfy-Org`). O `runpod-minimax-h3` substitui esse modelo pelo GGUF `Qwen3.5-9B` descensurado (seção 3.3), mantendo os prompts de sistema derivados da documentação oficial via `ComfyUI-Garage`.

### 3.2 Text Encoder Compartilhado (`qwen3vl_32b_heretic_minimax_h3_nvfp4.safetensors`)

Repositório no Hugging Face: [`Momoking/Qwen3-VL-32B-Heretic-MiniMax-H3-NVFP4`](https://huggingface.co/Momoking/Qwen3-VL-32B-Heretic-MiniMax-H3-NVFP4).

- **Uso no projeto:** carregado via `CLIPLoader` (`type: "minimax"`) em **todos** os workflows da família MiniMax H3 — tanto nos fluxos de vídeo quanto nos fluxos `H3-Image` (conforme documentado pela MiniMax, o H3-Image usa o text encoder do MiniMax-H3 inalterado).
- **Origem e quantização:** requantização *mixed-precision* em **NVFP4** (~14,61 GiB / 15,7 GB) de `ethanfel/Qwen3-VL-32B-Ultra-Heretic-MiniMax-H3-ComfyUI-INT8-ConvRot` (26,4 GB), mantendo equivalência visual com o upstream sem recusas de conteúdo (*Heretic / abliterated*).
- **Detalhe crítico de engenharia (rotação ConvRot):** segundo o model card do Hugging Face, os pesos upstream estavam pré-rotacionados (`W_stored = W @ Hᵀ`, com `convrot_groupsize: 256`). Se fossem requantizados diretamente para NVFP4 sem desfazer a multiplicação pela matriz de Hadamard `H`, o encoder rodaria sem erros mas geraria condicionamento aleatório sem relação com o prompt. A versão do Momoking desfaz a rotação antes de aplicar NVFP4.
- **Compatibilidade:** conforme documentação de `Comfy-Org/MiniMax-H3`, o encoder `nvfp4` **não exige GPU Blackwell** para ser executado (embora o worker recomende `BLACKWELL_96` para comportar o stack completo com folga).

### 3.3 Enhancer LLM / VLM Local (`Qwen3.5-9B-The-Defiant-Fable` GGUF + `mmproj-BF16`)

Repositório no Hugging Face: [`DavidAU/Qwen3.5-9B-The-Defiant-Fable-Uncensored-Heretic-NEO-IMATRIX-MAX-MTP-GGUF`](https://huggingface.co/DavidAU/Qwen3.5-9B-The-Defiant-Fable-Uncensored-Heretic-NEO-IMATRIX-MAX-MTP-GGUF).

- **`Qwen3.5-9B-The-Defiant-Fable-Uncnr-Heretic-NEO-MAX-Q6_K.gguf` (~7,97 GiB):**
  - *Fine-tune* e *merge* multi-estágio sobre a arquitetura densa **Qwen 3.5 9B**, com quantização `Q6_K` otimizada por matriz de importância (`NEO-IMATRIX-MAX`), perfil **Heretic / Uncensored** (sem recusas) e bloco de raciocínio compactado.
  - Executado localmente dentro do ComfyUI pelo nó `QwenVL_Unified` (`ComfyUI-QwenVL-Mod`, backend `llama-cpp-python`), usando presets sincronizados de `huchukato/ComfyUI-Garage`.
- **`mmproj-BF16.gguf` (~879,0 MiB):**
  - Projetor multimodal de visão em BF16 que habilita entrada de imagens no modelo GGUF.
  - Mesmo que `MiniMaxH3-Image-Txt2Img.json` não envie imagens para `23:31`, o `QwenVL_Unified` só lista o modelo GGUF no catálogo multimodal quando há um `mmproj` associado; além disso, ele é usado ativamente em `MiniMaxH3-Image-Edit.json`, `I2VA`, `R2VA` e nas rotas `/minimax_director/analyze_character` e `/minimax_director/enhance_segment` do Director.

### 3.4 DiTs de Vídeo + Áudio (`PRISM` e `Hybrid-DMAD-PDMD`)

- **`PRISM_DMAD_PDMD_int8.safetensors` (~18,89 GiB)** — [`OliviaRossi/Minimax-h3_Singularity-x-10Eros-Max_PRISM`](https://huggingface.co/OliviaRossi/Minimax-h3_Singularity-x-10Eros-Max_PRISM):
  - Combina `WarmBloodAban/Minimax-h3_Singularity` (`ref2va_v2`) e `TenStrip/10Eros-Max` usando o algoritmo **PRISM** (*spectral denoise* via SVD, interpolação geodésica polar SLERP + média geométrica em log, mediação de conflito de sinal e re-ancoragem de norma) combinado com destilação **DMAD + PDMD** em INT8.
  - Configurado em `handler.py` pelo preset `prism_r2va_turbo`: **8 passos** sem Turbo LoRA externa, `euler` / `beta`, `shift_video = 12.0`, `shift_audio = 3.0`, e remoção física de `MiniMaxH3SigmaShift` (`sigma_off: True`).
- **`Minimax-H3-Hybrid-DMAD-PDMD_int8.safetensors` (~18,89 GiB)** — [`OliviaRossi/Minimax-H3-Hybrid-DMAD-PDMD`](https://huggingface.co/OliviaRossi/Minimax-H3-Hybrid-DMAD-PDMD):
  - Executa um *Smooth S-Curve Hybrid AdaLN Merge* unindo o backbone **FL2VA** (alcance dinâmico e movimento natural) com **Ref2VA** (aderência a referências), fundindo permanentemente as LoRAs de destilação **0,85× DMAD** + **0,333× PDMD** com *pruning* SVD de baixo rank em **INT8 ConvRot**.
  - Configurado em `handler.py` pelo preset `hybrid_fl2va_r2va_turbo`: **8 passos** (suporta 4–8 passos, CFG 1,0–1,5), `euler` / `simple`, `shift_video = 12.0`, `shift_audio = 3.0`.

### 3.5 VAEs de Vídeo e Áudio

Provenientes de [`Comfy-Org/MiniMax-H3`](https://huggingface.co/Comfy-Org/MiniMax-H3):
- **`minimax_h3_video_vae_fp16.safetensors` (~4,85 GiB):** codifica e decodifica frames de vídeo latentes nos fluxos T2VA, I2VA, FL2VA, R2VA e Director.
- **`minimax_h3_audio_vae_fp32.safetensors` (~577,2 MiB):** codifica e decodifica o fluxo de áudio nativo sincronizado do MiniMax H3 em precisão total FP32.

### 3.6 LoRAs de Estilo e Edição de Vídeo

Disponíveis nos fluxos **Singularity R2VA** e **Director Native** por meio do parâmetro `lora` em `handler.py` (com `lora_strength` ajustável de `0.0` a `2.0`, padrão `1.0`). Quando `lora = "none"`, o `handler.py` remove fisicamente o nó LoRA e religa os consumidores ao modelo base porque o ComfyUI valida `lora_name` mesmo com força `0`.

| Valor `job.lora` | Arquivo | Repositório Hugging Face | Uso e Detalhes Documentados |
| --- | --- | --- | --- |
| `realism` | `h3-realism-people-t2v-i2v-r2v.safetensors` | [`fal/MiniMax-H3-Realism-People-LoRA`](https://huggingface.co/fal/MiniMax-H3-Realism-People-LoRA) | Trigger word `r34l1sm`. Focado em rostos em close-up, textura natural de pele, microexpressões, iluminação de set e movimento sutil *handheld* mantendo áudio sincronizado. Força recomendada `1.0` (`0.6–0.8` suave). |
| `char_swap` | `h3_character_swap_v1.5.safetensors` | [`akatz-ai/MiniMax-H3-Character-Swap-LoRA`](https://huggingface.co/akatz-ai/MiniMax-H3-Character-Swap-LoRA) | Versão V1.5 recomendada (força `1.0`). Substitui uma pessoa em um vídeo fonte (`<Video 1>`) pelo personagem de `<Picture 1>`, preservando pose, movimento, cena e demais pessoas. |
| `cinematic` | `mmh3-cinematic-lora-v2.safetensors` | [`huchukato/garage`](https://huggingface.co/huchukato/garage) | Estética cinematográfica para gerações MiniMax H3. |

### 3.7 Super-Resolução de Vídeo 2× (`RelayVSR`)

Repositório no Hugging Face: [`Comfy-Org/RelayVSR`](https://huggingface.co/Comfy-Org/RelayVSR) (baseado em `kopper/RelayVSR` e `lightx2v/RelayVSR_X2`).

- **`relayvsr_x2_lightx2v_int8_convrot.safetensors` (~4,81 GiB)** + **`relayvsr_flash_vae_x2_fp32.safetensors` (~121,8 MiB):** usados pelo workflow `RelayVSR-x2.json` para ampliar qualquer clipe de vídeo em exatos **2×** em **1 único passo de difusão**, com *passthrough* de áudio.

### 3.8 Pós-processamento TensorRT, RIFE e Face Detailer

Hospedados em [`huchukato/garage`](https://huggingface.co/huchukato/garage):

- **Interpolação de quadros (`rife=true`):** `rife425_..._10.15.1.29.trt` (~48,5 MiB) + fonte `onnx/rife425_ensemble_False_scale_1_sim.onnx` (~21,7 MiB), que permite a `ComfyUI-RIFE-TensorRT-Auto` recompilar a engine automaticamente caso haja incompatibilidade de GPU/versão do TensorRT.
- **Upscaler espacial (`upscale=true`):** `2xLexicaRRDBNet_fp16_..._10.15.1.29.trt` (~37,6 MiB) via `ComfyUI-Upscaler-TensorRT-Auto`.
- **Face Detailer (`Impact-Pack`):** `face_yolov8m.pt` (~49,6 MiB) para detecção de faces e `sam_vit_b_01ec64.pth` (~357,7 MiB) para segmentação. O `Dockerfile` aplica patch em `segment_anything/build_sam.py` (`weights_only=False`) para compatibilidade com PyTorch ≥ 2.6, e `serverless-entrypoint.sh` valida o tamanho exato de `375042383` bytes no boot.

---

## 4. Matriz de Licenciamento e Compliance

As licenças abaixo refletem os *Model Cards* publicados no Hugging Face e os arquivos do repositório `runpod-minimax-h3`:

| Componente / Repositório | Licença | Observações e Restrições Críticas |
| --- | --- | --- |
| Código do worker `runpod-minimax-h3` | **MIT** | Código de orquestração (`handler.py`, `pod_server.py`, scripts Docker). Pesos de modelos seguem licenças próprias. |
| `MiniMaxAI/MiniMax-H3-Image`, `Comfy-Org/MiniMax-H3-Image`, `MiniMaxAI/MiniMax-H3-Image-PE` | **MiniMax-H3-Image Community License Agreement** | **Atenção à Seção IV:** exige **autorização prévia por escrito** da MiniMax (solicitada via [platform.minimax.io/license](https://platform.minimax.io/license)) caso a receita anualizada sua e/ou de suas afiliadas ultrapasse **US\$ 1 milhão**, **ou** caso você forneça **Hosted Service(s)** a terceiros. |
| `Comfy-Org/MiniMax-H3` (VAEs), `fal/MiniMax-H3-Realism-People-LoRA`, `akatz-ai/MiniMax-H3-Character-Swap-LoRA`, `OliviaRossi/*` | **MiniMax-H3 Community License Agreement** (e termos das derivações) | Distinta da licença do H3-Image; consultar o `LICENSE` de cada repositório base antes de uso comercial. |
| `Momoking/Qwen3-VL-32B-Heretic-MiniMax-H3-NVFP4` | **Apache-2.0** | Uso permissivo com atribuição e preservação de aviso de licença. |
| `DavidAU/Qwen3.5-9B-The-Defiant-Fable-Uncensored-Heretic-NEO-IMATRIX-MAX-MTP-GGUF` | **Apache-2.0** | Uso permissivo com atribuição e preservação de aviso de licença. |
| `Comfy-Org/RelayVSR` | **Apache-2.0** | Uso permissivo com atribuição e preservação de aviso de licença. |
