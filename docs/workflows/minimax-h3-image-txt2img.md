# Workflow: MiniMax H3 Image Text-to-Image (`MiniMaxH3-Image-Txt2Img`)

> **Nota de nomenclatura:** No repositório **ForgeHub**, os arquivos deste workflow chamam-se `workflows/MiniMaxH3-Image-Txt2Img.json` e `workflows/MiniMaxH3-Image-Txt2Img.meta.json` (com `Txt2Img`, e não `Tx2Img`). Este documento consolida a análise completa de ambos os arquivos, da execução em tempo real no worker `runpod-minimax-h3` e da documentação oficial dos modelos no Hugging Face.

---

## 1. Visão Geral e Origem dos Arquivos

O workflow **MiniMax H3 Image T2I** (`id: "mmh3-image-t2i"`) gera imagens estáticas em ultra-alta resolução (de ~1 MP até ~16,8 MP nativos, sem *upscaler*) a partir de texto, combinando:

- **Expansão semântica de prompt (opcional, ativa por padrão)** via **Qwen3.5-9B GGUF** no nó `QwenVL_Unified` (`ComfyUI-QwenVL-Mod`), convertendo instruções curtas ou listas de tags em descrições detalhadas em inglês.
- **Condicionamento e difusão** via **MiniMax-H3-Image** (`minimax_h3_image_pruned_int8_convrot.safetensors`), um Diffusion Transformer (DiT) de 33,1 bilhões de parâmetros destilado para **6 passos fixos (`steps = 6`)** com **CFG = 1** (sem *negative prompt*).
- **Otimização de atenção em blocos** com `BlockSparseAttention` (`sol-attn`), acelerando gerações na faixa de 16 MP e preservando atenção 100% densa em resoluções menores ou no início da amostragem.

### Como os arquivos chegam ao worker

1. **Fonte canônica (`ForgeHub/workflows/`):**
   - `MiniMaxH3-Image-Txt2Img.json`: grafo ComfyUI exportado no formato **API (`Export API`)**, contendo 14 nós identificados por ID e widgets nomeados.
   - `MiniMaxH3-Image-Txt2Img.meta.json`: metadados de UI e roteamento lidos pelo ForgeHub (`workflow_catalog.py`) e pelo sincronizador do worker (`handler.py`).
2. **Sincronização no boot (`_sync_workflows` em `handler.py`):** ao iniciar, o worker consulta a árvore de `FORGEHUB_REPO` (`marcoscmonteiro/ForgeHub`, branch `main`), lê todos os `workflows/*.meta.json`, seleciona os que possuem `"endpoint_name": "MiniMax H3"` e baixa o arquivo definido em `remote_file` (`MiniMaxH3-Image-Txt2Img.json`) para `/tmp/forgehub-workflows`.
3. **Fallback embutido na imagem (`Dockerfile`):** durante o `docker build`, `_sync_workflows()` grava uma cópia em `/opt/workflows` caso a API do GitHub esteja inacessível ou sofra *rate limit* no boot.
4. **Envio direto pelo ForgeHub (`executor.py`):** quando executado pela interface do ForgeHub, o backend aplica wildcards/parâmetros localmente e envia o grafo completo dentro de `input.prompt_graph`, dispensando até a leitura do template no disco do worker.

### Comparação com o workflow irmão (`MiniMaxH3-Image-Edit.json`)

| Característica | `MiniMaxH3-Image-Txt2Img.json` (T2I) | `MiniMaxH3-Image-Edit.json` (Edit) |
| --- | --- | --- |
| **Entrada visual** | Nenhuma | Até 3 imagens via `PixaromaLoadImageMini` (nós `34`, `35`, `36`) |
| **Preset do QwenVL** | `"MiniMax › H3-Image T2I"` | `"MiniMax › H3-Image Edit"` |
| **Ligação visual no QwenVL (`23:31`)** | Apenas texto (`23:24`) | Texto + `image`, `image2`, `image3` |
| **Condicionamento (`23:5`)** | Somente `prompt`, `width`, `height`, `clip`, `vae` | Inclui `images.image_0..2` ancorados via VAE e Qwen3-VL |

---

## 2. Diagrama do Fluxo Ponta a Ponta

```mermaid
flowchart TD
    subgraph Entrada["1. Entrada (ForgeHub / API RunPod)"]
        UserIn["Payload: prompt, style, enhance, vl_preset, image_size, seed"]
        WC["Expansão de Wildcards e Style (ForgeHub main.py + style.yaml)"]
        Patch["handler._patch(): injeta prompt, passthrough, preset, WxH e seed"]
        UserIn --> WC --> Patch
    end

    subgraph Expansao["2. Expansão de Prompt (Opcional / Default ON)"]
        N24["23:24 PrimitiveStringMultiline (Text / user_prompt)"]
        N31["23:31 QwenVL_Unified (Qwen3.5-9B Q6_K GGUF / preset H3-Image T2I)"]
        N18["23:18 PreviewAny (retorna em output.texts)"]
        Patch -->|"value"| N24
        Patch -->|"passthrough / preset / seed"| N31
        N24 -->|"prompt"| N31
        N31 -->|"RESPONSE"| N18
    end

    subgraph Modelos["3. Carga de Modelos e Condicionamento"]
        N1["23:1 UNETLoader (minimax_h3_image_pruned_int8_convrot.safetensors)"]
        N29["23:29 ModelAttentionBackend (pytorch attention)"]
        N30["23:30 BlockSparseAttention (sol-attn, tau=1.3, min_tokens=12288)"]
        N1 --> N29 --> N30

        N2["23:2 CLIPLoader (qwen3vl_32b_heretic_minimax_h3_nvfp4.safetensors, type=minimax)"]
        N3["23:3 VAELoader (minimax_h3_image_vae_fp16.safetensors)"]
        N32["32 PixaromaSizes (SizesState: w, h)"]
        Patch -->|"SizesState w,h"| N32

        N5["23:5 MiniMaxH3ImageConditioning"]
        N6["23:6 ConditioningZeroOut"]
        N18 -->|"prompt"| N5
        N32 -->|"width / height"| N5
        N2 -->|"clip"| N5
        N3 -->|"vae"| N5
        N5 -->|"positive (conditioning)"| N6
    end

    subgraph Geracao["4. Amostragem, Decodificação e Entrega"]
        N7["23:7 KSampler (steps=6, cfg=1, euler, simple, denoise=1)"]
        N8["23:8 VAEDecode"]
        N33["33 PixaromaSaveImage (PNG, quality=100, embedWorkflow=true)"]
        Emit["handler._collect_outputs() / _emit_file()"]

        N30 -->|"model"| N7
        N5 -->|"positive + latent 24ch"| N7
        N6 -->|"negative (zeroed)"| N7
        N7 -->|"LATENT"| N8
        N3 -->|"vae"| N8
        N8 -->|"IMAGE"| N33 --> Emit
        N18 -.->|"Final prompt (QwenVL)"| Emit
    end
```

---

## 3. Análise do Arquivo de Metadados (`MiniMaxH3-Image-Txt2Img.meta.json`)

O arquivo `.meta.json` define como o workflow aparece no catálogo do ForgeHub, quais campos o formulário exibe e como os parâmetros são roteados para o worker.

### Campos raiz

| Campo | Valor | Papel no sistema |
| --- | --- | --- |
| `id` | `"mmh3-image-t2i"` | Identificador único do workflow no catálogo do ForgeHub e prefixo de `job_name`. |
| `name` | `"MiniMax H3 Image T2I"` | Nome exibido na interface do ForgeHub. |
| `category` | `"MiniMax H3"` | Categoria de agrupamento na UI. |
| `description` | `"Text→image stills (MiniMax H3 Image INT8, 6 step, CFG 1, serverless) con enhancer QwenVL"` | Resumo técnico exibido no cartão do workflow. |
| `handler` | `"mmh3"` | Identificador lógico do handler de família MiniMax H3. |
| `remote_file` | `"MiniMaxH3-Image-Txt2Img.json"` | Nome exato do template ComfyUI baixado por `_sync_workflows()` e enviado como `input.workflow`. |
| `endpoint_id` | `""` | Vazio para resolução automática pelo `endpoint_name`. |
| `endpoint_name` | `"MiniMax H3"` | Usado tanto pelo ForgeHub (`_resolve_endpoint_id`) quanto pelo `handler.py` (`FORGEHUB_ENDPOINT_NAME`) para filtrar os workflows deste worker. |
| `outputs` | `["image"]` | Declara que a saída esperada é imagem. |

### Parâmetros declarados (`parameters`)

| `key` | `label` | `type` | `target` | `default` | Comportamento |
| --- | --- | --- | --- | --- | --- |
| `prompt` | `"Prompt (wildcard __name__ o tag)"` | `text` | `job` | — | Texto base ou tags do usuário. O `wildcard_prefix: "mmh3/"` auxilia o autocomplete de wildcards do ForgeHub. |
| `style` | `"Style"` | `select` | `prompt` (`prepend: true`) | `"None"` | Seleciona um estilo pré-definido com wildcard `__mmh3/style/<estilo>__` para prefixar ao `prompt`. |
| `enhance` | `"Enhancer QwenVL"` | `bool` | `job` | `true` | Ativa ou desativa o nó `23:31` (`QwenVL_Unified`) via `passthrough`. |
| `vl_preset` | `"Enhancer preset"` | `select` | `job` (`parent: "enhance"`) | `"MiniMax › H3-Image T2I"` | Define o `preset_prompt` usado no `QwenVL_Unified`. Exibido apenas quando `enhance` é `true`. |
| `image_size` | `"Resolution"` | `select` | `job` | `"2048x2048 (1:1)"` | Seleciona a resolução de saída (`WxH (ratio)`), aplicada em `32` (`PixaromaSizes`). |

#### Como funciona o parâmetro `style` e os Wildcards

1. No ForgeHub (`forgehub_backend/main.py`, `_expand_wildcards`), antes de enviar o job, toda string contendo `__chave__` ou `{a|b}` passa pelo motor `WildcardLoader` (`wildcards.py`, portado do `ComfyUI-TagForge`).
2. As opções de `style` usam entradas de `ForgeHub/wildcards/mmh3/style.yaml`:
   - `None`
   - `[CINEMATIC] - STYLE: __mmh3/style/cinematic__`
   - `[PHOTOREAL] - STYLE: __mmh3/style/photoreal__`
   - `[ANIME2D] - STYLE: __mmh3/style/anime2d__`
   - `[CG3D] - STYLE: __mmh3/style/cg3d__`
   - `[CLAYMATION] - STYLE: __mmh3/style/claymation__`
   - `[WATERCOLOR] - STYLE: __mmh3/style/watercolor__`
   - `[VINTAGE] - STYLE: __mmh3/style/vintage__`
   - `[PAPERCRAFT] - STYLE: __mmh3/style/papercraft__`
   - `[COLLAGE] - STYLE: __mmh3/style/collage__`
   - `[HANDDRAWN] - STYLE: __mmh3/style/handdrawn__`
3. Depois da expansão aleatória do wildcard (por exemplo, `__mmh3/style/photoreal__` expande para um dos descritores de `style.yaml`), `_split_parameters()` identifica `target == "prompt"` com `prepend == true`, remove o prefixo `[TAG] - ` usando a regex `^\[[^\]]*\]\s*-\s*` e concatena ao `prompt` com `\n\n`, resultando em algo como:
   ```text
   STYLE: [PHOTOREAL] photorealistic photography, natural skin textures, realistic lighting, sharp detail, true-to-life colors

   <prompt do usuário>
   ```

> **Atenção para chamadas diretas à API RunPod (sem ForgeHub):** o `handler.py` só lê `job["style"]` dentro de `_job_style_text()` para os workflows do **Director** (`_director_timeline` e `StringConcatenate`). Em chamadas diretas sem ForgeHub para `MiniMaxH3-Image-Txt2Img.json`, envie a diretiva de estilo diretamente dentro do campo `prompt`.

#### Tabela completa das 19 resoluções (`image_size`) e impacto na atenção

No **MiniMax-H3-Image**, o VAE realiza downsampling espacial **16×** e o DiT aplica patchify **2×2**, portanto **cada token do Transformer corresponde a um bloco de 32 × 32 pixels**. O nó `23:30` (`BlockSparseAttention`) define `min_tokens = 12288`: sempre que `(W / 32) × (H / 32) < 12288`, a atenção roda **100% densa**.

| Opção no `.meta.json` | Largura × Altura | Proporção | Megapixels | Grid de Tokens (`W/32 × H/32`) | Total de Tokens Visuais | Modo de Atenção (`min_tokens = 12288`) |
| --- | --- | --- | --- | --- | --- | --- |
| `1024x1024 (1:1)` | 1024 × 1024 | 1:1 | 1,05 MP | 32 × 32 | 1.024 | Denso (100%) |
| `1344x768 (16:9)` | 1344 × 768 | 16:9 | 1,03 MP | 42 × 24 | 1.008 | Denso (100%) |
| `768x1344 (9:16)` | 768 × 1344 | 9:16 | 1,03 MP | 24 × 42 | 1.008 | Denso (100%) |
| `1536x864 (16:9)` | 1536 × 864 | 16:9 | 1,33 MP | 48 × 27 | 1.296 | Denso (100%) |
| `864x1536 (9:16)` | 864 × 1536 | 9:16 | 1,33 MP | 27 × 48 | 1.296 | Denso (100%) |
| `2048x2048 (1:1)` *(padrão UI)* | 2048 × 2048 | 1:1 | 4,19 MP | 64 × 64 | 4.096 | Denso (100%) |
| `2304x1728 (4:3)` | 2304 × 1728 | 4:3 | 3,98 MP | 72 × 54 | 3.888 | Denso (100%) |
| `2720x1536 (16:9)` | 2720 × 1536 | 16:9 | 4,18 MP | 85 × 48 | 4.080 | Denso (100%) |
| `2912x2912 (1:1)` | 2912 × 2912 | 1:1 | 8,48 MP | 91 × 91 | 8.281 | Denso (100%) |
| `3360x2496 (4:3)` | 3360 × 2496 | 4:3 | 8,39 MP | 105 × 78 | 8.190 | Denso (100%) |
| `3840x2176 (16:9)` | 3840 × 2176 | 16:9 | 8,36 MP | 120 × 68 | 8.160 | Denso (100%) |
| `4096x4096 (1:1)` | 4096 × 4096 | 1:1 | 16,78 MP | 128 × 128 | 16.384 | `sol-attn` esparso (passos 2–6) |
| `4736x3552 (4:3)` | 4736 × 3552 | 4:3 | 16,82 MP | 148 × 111 | 16.428 | `sol-attn` esparso (passos 2–6) |
| `3552x4736 (3:4)` *(padrão JSON)* | 3552 × 4736 | 3:4 | 16,82 MP | 111 × 148 | 16.428 | `sol-attn` esparso (passos 2–6) |
| `5024x3360 (3:2)` | 5024 × 3360 | 3:2 | 16,88 MP | 157 × 105 | 16.485 | `sol-attn` esparso (passos 2–6) |
| `3360x5024 (2:3)` | 3360 × 5024 | 2:3 | 16,88 MP | 105 × 157 | 16.485 | `sol-attn` esparso (passos 2–6) |
| `5472x3072 (16:9)` | 5472 × 3072 | 16:9 | 16,81 MP | 171 × 96 | 16.416 | `sol-attn` esparso (passos 2–6) |
| `3072x5472 (9:16)` | 3072 × 5472 | 9:16 | 16,81 MP | 96 × 171 | 16.416 | `sol-attn` esparso (passos 2–6) |
| `6272x2688 (21:9)` | 6272 × 2688 | 21:9 | 16,86 MP | 196 × 84 | 16.464 | `sol-attn` esparso (passos 2–6) |

---

## 4. Anatomia Completa do Grafo ComfyUI (`MiniMaxH3-Image-Txt2Img.json`)

O JSON possui **14 nós** no formato `Export API`. Os nós prefixados com `23:*` originam-se de um subgrafo expandido (títulos internos em italiano na versão `comfy-core 0.46.0`), enquanto os nós `32` e `33` pertencem ao pacote `ComfyUI-Pixaroma` e o nó `23:31` ao pacote `ComfyUI-QwenVL-Mod`.

### Inventário dos 14 nós

| ID | `class_type` | Pacote (`cnr_id`) | Principais Entradas / Links | Papel no Fluxo |
| --- | --- | --- | --- | --- |
| `23:24` | `PrimitiveStringMultiline` | `comfy-core` | `value` (texto do usuário) | Armazena o prompt bruto do usuário (ponto de injeção de `job.prompt`). |
| `23:31` | `QwenVL_Unified` | `ComfyUI-QwenVL-Mod` | `prompt` ← `23:24[0]`, `model_name`, `preset_prompt`, `passthrough`, `max_tokens`, `keep_model_loaded`, `seed` | Expande o prompt curto em uma descrição visual detalhada em inglês usando Qwen3.5-9B GGUF (ou repassa direto se `passthrough=true`). |
| `23:18` | `PreviewAny` | `comfy-core` | `source` ← `23:31[0]` | Exibe o texto final no ComfyUI e permite que `handler.py` capture o prompt expandido em `texts`. |
| `32` | `PixaromaSizes` | `ComfyUI-Pixaroma` | `SizesState` (JSON com lista de 11 tamanhos, `w`, `h`, `snap: 32`) | Fornece largura (`out[0]`) e altura (`out[1]`) múltiplas de 32 px. |
| `23:1` | `UNETLoader` | `comfy-core` | `unet_name: "minimax_h3_image_pruned_int8_convrot.safetensors"`, `weight_dtype: "default"` | Carrega o DiT de imagem (33,1B parâmetros, INT8 ConvRot). |
| `23:29` | `ModelAttentionBackend` | `comfy-core` | `model` ← `23:1[0]`, `attention: "pytorch attention"` | Define o backend de atenção do modelo como PyTorch SDPA compatível com `int8_convrot` e kernels Triton. |
| `23:30` | `BlockSparseAttention` | `comfy-core` | `model` ← `23:29[0]`, `selection: "sol-attn"`, `selection.tau: 1.3`, `start_percent: 0.2`, `end_percent: 1`, `min_tokens: 12288`, `extra_tokens: 256`, `sink_conditioning: "exact_kv_and_rows"` | Aplica atenção esparsa adaptativa em blocos para sequências ≥ 12.288 tokens após os 20% iniciais do processo de difusão. |
| `23:2` | `CLIPLoader` | `comfy-core` | `clip_name: "qwen3vl_32b_heretic_minimax_h3_nvfp4.safetensors"`, `type: "minimax"`, `device: "default"` | Carrega o text encoder Qwen3-VL-32B NVFP4 compartilhado da família MiniMax H3. |
| `23:3` | `VAELoader` | `comfy-core` | `vae_name: "minimax_h3_image_vae_fp16.safetensors"` | Carrega o Image VAE específico do H3-Image (16× downsampling, 24 canais latentes). |
| `23:5` | `MiniMaxH3ImageConditioning` | `comfy-core` | `prompt` ← `23:18[0]`, `width` ← `32[0]`, `height` ← `32[1]`, `clip` ← `23:2[0]`, `vae` ← `23:3[0]` | Codifica o prompt via Qwen3-VL (`type: minimax`) e cria o tensor latente vazio `[1, 24, 1, H/16, W/16]`. |
| `23:6` | `ConditioningZeroOut` | `comfy-core` | `conditioning` ← `23:5[0]` | Zera o condicionamento negativo (exigido pelo pipeline destilado sem CFG). |
| `23:7` | `KSampler` | `comfy-core` | `model` ← `23:30[0]`, `positive` ← `23:5[0]`, `negative` ← `23:6[0]`, `latent_image` ← `23:5[1]`, `steps: 6`, `cfg: 1`, `sampler_name: "euler"`, `scheduler: "simple"`, `denoise: 1` | Executa exatamente 6 passos de amostragem Euler sem CFG. |
| `23:8` | `VAEDecode` | `comfy-core` | `samples` ← `23:7[0]`, `vae` ← `23:3[0]` | Decodifica o latente final de 24 canais em imagem RGB no espaço de pixels. |
| `33` | `PixaromaSaveImage` | `ComfyUI-Pixaroma` | `images` ← `23:8[0]`, `SaveImageState` (PNG, `quality: 100`, `embedWorkflow: true`) | Salva a imagem final em disco como PNG lossless com metadados do workflow embutidos. |

---

### Detalhamento técnico por etapa

#### Etapa 1 — Expansão de Prompt (`23:24` → `23:31` → `23:18`)

Conforme documentado no repositório oficial `MiniMaxAI/MiniMax-H3-Image` no Hugging Face, o modelo **espera uma descrição detalhada em inglês cobrindo toda a imagem**. Prompts curtos funcionam melhor quando passam por um expansor (*Prompt Expander*).

- **Modelo local no workflow:** `GGUF: Qwen3.5-9B-The-Defiant-Fable-Uncnr-Heretic-NEO-MAX-Q6_K.gguf` (executado via `llama-cpp-python` dentro do `ComfyUI-QwenVL-Mod`).
- **Preset `"MiniMax › H3-Image T2I"`:**
  - Originado das diretrizes oficiais de `MiniMaxAI/MiniMax-H3-Image-PE`, esse preset instrui o modelo a atuar como designer visual e ilustrador técnico, diferenciando **cenas/fotografias** (identidade, pose, contato, escala, iluminação, lente) de **artefatos de comunicação** (infográficos, diagramas, UI, pôsteres — preservando texto literal entre aspas e arquitetura de informação).
  - **Sincronização ao vivo via Garage:** ao importar o `ComfyUI-QwenVL-Mod`, `qwenvl_presets.py` sincroniza `presets/*.json` de `huchukato/ComfyUI-Garage`. Na versão atual do Garage, o preset `"MiniMax › H3-Image T2I"` orienta o modelo a raciocinar no bloco `<think>...</think>` e produzir na saída visível **um único parágrafo em texto plano em inglês** (a versão offline embarcada no `ComfyUI-QwenVL-Mod` pedia um JSON com `expanded_caption` e `aspect_ratio`, razão pela qual o sync do Garage no boot é importante).
  - Em `AILab_QwenVL_GGUF.py`, quando `"H3-Image"` está no nome do preset, o código omite o `prompt_output_guard()` genérico para não conflitar com as instruções específicas do preset, e `AILab_OutputCleaner.py` remove tags `<think>...</think>`, *code fences* e preâmbulos.
- **Gestão de VRAM e parâmetros do nó `23:31`:**
  - `keep_model_loaded: false`: descarrega o Qwen3.5-9B da VRAM imediatamente após gerar o prompt, liberando ~8–9 GB antes de carregar o text encoder 32B e o DiT de 33,1B.
  - `max_tokens: 8192`: permite saídas longas (especialmente quando o modelo usa tokens internos de raciocínio `<think>` antes do parágrafo final).
  - `passthrough: false`: quando alterado para `true` (`enhance: false`), o nó pula totalmente o carregamento do GGUF e repassa `23:24` diretamente.
  - `frame_count: 16` e `duration: "5s"`: widgets do nó unificado ignorados por presets de imagem estática.
- **Captura do texto final (`23:18 PreviewAny`):** o `handler.py` (`_collect_outputs`) lê entradas do tipo `text` de nós cuja entrada `source` seja um link e devolve o conteúdo em `output.texts["Final prompt (QwenVL)"]`.

#### Etapa 2 — Carga de Modelos Base (`23:1`, `23:2`, `23:3`)

- **`23:1 UNETLoader`:** carrega `minimax_h3_image_pruned_int8_convrot.safetensors` (~19,54 GiB / 20,98 GB). Trata-se do DiT H3-Image sem a ramificação de áudio (`pruned`) e quantizado em **INT8 com rotação de Hadamard (`ConvRot`)**.
- **`23:2 CLIPLoader`:** carrega `qwen3vl_32b_heretic_minimax_h3_nvfp4.safetensors` (~14,61 GiB / 15,68 GB) com `type: "minimax"`. Segundo o repositório `MiniMaxAI/MiniMax-H3-Image`, a versão imagem usa exatamente o mesmo text encoder Qwen3-VL do MiniMax-H3 de vídeo, lendo os *hidden states* da 50ª camada.
- **`23:3 VAELoader`:** carrega `minimax_h3_image_vae_fp16.safetensors` (~1,09 GiB / 1,17 GB), que é o VAE dedicado para imagens estáticas (distinto do `minimax_h3_video_vae_fp16.safetensors`).

#### Etapa 3 — Backend de Atenção e `BlockSparseAttention` (`23:29`, `23:30`)

1. **`23:29 ModelAttentionBackend` (`attention: "pytorch attention"`):** força o backend de atenção nativo do PyTorch, combinado com a flag `--enable-triton-backend` usada pelo worker ao iniciar o ComfyUI (`comfy-kitchen`). Flags como `--fast`, `--use-sage-attention` e `--async-offload` são explicitamente evitadas pelo worker pois corrompem pesos `int8_convrot` gerando imagens sem coerência.
2. **`23:30 BlockSparseAttention` (`comfy_extras/nodes_sparse_attention.py`):**
   - **`selection: "sol-attn"` (*Sparsifying Online Attention*):** método adaptativo sem necessidade de retreino que calcula um limiar dinâmico por cabeça e bloco usando `comfy_kitchen.sol_attn_chunked`, reutilizando estatísticas (`kmean`, `vscale`) medidas no passo anterior.
   - **`selection.tau: 1.3`:** limiar em desvios-padrão (sigmas) da distribuição de scores. Valores de referência documentados: `tau = 1.0` mantém ~16% dos blocos de chave exatos; `tau = 1.3` (padrão) mantém ~11–12%; `tau = 2.0` reduz para ~2,7% (mais rápido, porém pode suavizar detalhes).
   - **`start_percent: 0.2`, `end_percent: 1`:** em um schedule de 6 passos, `start_percent = 0.2` mantém a etapa inicial de alto ruído (onde a estrutura global é definida) totalmente **densa**, ativando a esparsidade apenas nos passos restantes (20%–100%).
   - **`min_tokens: 12288`:** limiar de proteção verificado por `SparseAttnPatch.dense_reason()`. Se o número de tokens for menor que `12288`, o nó ignora a esparsidade e executa atenção densa completa — por isso resoluções até `3840×2176` (8.160 tokens) rodam 100% densas e apenas o tier de **16 MP** (≥ 16.384 tokens) ativa `sol-attn`.
   - **`extra_tokens: 256`:** repassado como `token_aug` em `sol_attn_chunked`.
   - **`sink_conditioning: "exact_kv_and_rows"`:** força precisão exata para os tokens de condicionamento (texto/referências) e âncoras de sequência.

#### Etapa 4 — Dimensões, Condicionamento e Latente (`32`, `23:5`, `23:6`)

- **`32 PixaromaSizes`:** contém uma lista pré-configurada de 11 tamanhos nativos com `snap: 32` (múltiplos de 32 pixels). No JSON salvo como template, `selected: 7` e `orientation: "portrait"` resultam em `w = 3552`, `h = 4736` (16,82 MP em 3:4). Em execução via API/ForgeHub, `handler.py` sobrescreve `w` e `h` com base em `image_size`.
- **`23:5 MiniMaxH3ImageConditioning` (`comfy_extras/nodes_minimax_h3.py`):**
  - Tokeniza e codifica o prompt expandido com `clip.tokenize(prompt, images=vision_images, picture_label="Picture %d: ")` e `clip.encode_from_tokens_scheduled(...)`.
  - No T2I não há imagens de referência conectadas (`images=None`), logo não injeta `minimax_refs`.
  - Aloca o latente inicial zerado: `torch.zeros([1, 24, 1, height // 16, width // 16])` (**24 canais latentes**, downsampling espacial **16×**).
- **`23:6 ConditioningZeroOut`:** zera os tensores do condicionamento positivo para gerar uma entrada `negative` neutra exigida pelo `KSampler`. Como o modelo é destilado sem CFG, prompts negativos não são suportados.

#### Etapa 5 — Amostragem, Decodificação e Saída (`23:7`, `23:8`, `33`)

- **`23:7 KSampler`:**
  - `steps: 6`, `cfg: 1`, `sampler_name: "euler"`, `scheduler: "simple"`, `denoise: 1`.
  - De acordo com o Hugging Face (`MiniMaxAI/MiniMax-H3-Image`), o checkpoint foi destilado para **exatamente 6 passos (6 NFEs)** usando cabeças de saída por passo (`pdd_fused_heads.safetensors` / `pdd_config.json`) e **sem CFG (`guidance_scale = 1`)**. A API oficial da MiniMax inclusive retorna erro HTTP 400 para outros valores.
  - A seed estática do template (`430492181461262`) é substituída automaticamente em tempo de execução por `handler.py` para evitar imagens repetidas.
- **`23:8 VAEDecode`:** reconstrói a imagem RGB usando o decoder 2D ViT de 24 camadas do `minimax_h3_image_vae_fp16.safetensors`.
- **`33 PixaromaSaveImage`:** grava o arquivo final em PNG (`format: "png"`, `quality: 100`, `embedWorkflow: true`, `pattern: "MiniMax H3 Image Idea/image_%counter%"`).

---

## 5. Integração em Tempo de Execução (`handler.py` e `pod_server.py`)

Quando um job chega ao worker (seja via RunPod Serverless em `handler.py` ou via RunPod Pod em `pod_server.py` na porta `8000`), a função `_patch(prompt, job)` adapta o grafo antes de enviá-lo para `POST /prompt` do ComfyUI:

| Campo no `input` do Job | Ação no `handler.py` | Nó / Widget Afetado |
| --- | --- | --- |
| `workflow` | Carrega `MiniMaxH3-Image-Txt2Img.json` de `/tmp/forgehub-workflows` (ou `/opt/workflows`). Ignorado se `prompt_graph` for enviado pelo ForgeHub. | Grafo inteiro |
| `prompt` | Se presente (`is not None`), grava em nós `PrimitiveStringMultiline` com `value` literal (adicionado na v1.1.9). | `23:24.inputs.value` |
| `enhance` | Define `passthrough = (job.get("enhance") is False)`. | `23:31.inputs.passthrough` |
| `vl_preset` | Atualiza `preset_prompt` se informado. | `23:31.inputs.preset_prompt` |
| `image_size` | Extrai `(\d+)\s*x\s*(\d+)` e atualiza `w` e `h` dentro do JSON `SizesState`. | `32.inputs.SizesState` |
| `seed` | Se omitido, gera `random.randrange(0, 2**32)`; aplica `job_seed % 2**32` em todos os campos inteiros `seed` / `noise_seed`. | `23:7.inputs.seed`, `23:31.inputs.seed` |
| `params` | Dicionário `{"<node_id>:<widget>": valor}` aplicado por `_apply_node_params()` após o `_patch()`. | Qualquer nó/widget do grafo |

### Coleta e Entrega das Saídas (`_collect_outputs` e `_emit_file`)

1. O `handler.py` monitora `GET /history/{prompt_id}` a cada 3 segundos até `completed: true` (timeout padrão `JOB_TIMEOUT_S = 1800s`).
2. Lê as imagens geradas pelo nó `33` via `GET /view?...` e lê o texto de `23:18` (`PreviewAny`) populando `texts["Final prompt (QwenVL)"]`.
3. **Regra de entrega conforme tamanho do arquivo:**
   - **Até `OUTPUT_INLINE_MAX_MB` (10 MB por arquivo, orçamento total `OUTPUT_INLINE_BUDGET_MB = 15 MB`):** retorna embutido em `outputs[].b64`.
   - **Acima de 10 MB (comum em PNGs de 16 MP, que frequentemente passam de 15–30 MB):**
     - **Com `s3Config` no payload ou variáveis `S3_*` configuradas:** faz upload para S3 e retorna URL pré-assinada (`outputs[].url`, TTL padrão `3600s`).
     - **Em modo Pod (`pod_server.py`) sem S3:** salva em `${VOL_ROOT}/pod_outputs/{job_id}/` e retorna URL assinada com HMAC-SHA256 (`https://<pod-id>-8000.proxy.runpod.net/files/{job_id}/{filename}?token=...`).
     - **Em modo Serverless sem S3:** registra aviso no log (`result may be dropped by RunPod`, pois o gateway do RunPod descarta payloads acima de ~20 MB).

---

## 6. Exemplos de Uso via API RunPod

### Exemplo 1: Chamada padrão (16 MP Portrait com QwenVL Enhancer ativo)

```json
{
  "input": {
    "workflow": "MiniMaxH3-Image-Txt2Img.json",
    "prompt": "STYLE: [PHOTOREAL] photorealistic photography, natural skin textures, realistic lighting\n\nA senior watchmaker repairing a mechanical brass pocket watch at a wooden workbench lit by a warm desk lamp, shallow depth of field",
    "enhance": true,
    "vl_preset": "MiniMax › H3-Image T2I",
    "image_size": "3552x4736 (3:4)"
  }
}
```

### Exemplo 2: Prompt já pronto (`enhance: false`), seed fixa e override via `params`

Útil quando o usuário já tem um prompt detalhado em inglês e quer economizar o tempo de inferência do Qwen3.5-9B, ajustando também o threshold `tau` da atenção esparsa:

```json
{
  "input": {
    "workflow": "MiniMaxH3-Image-Txt2Img.json",
    "prompt": "Clean flat vector scientific infographic titled \"Il Ciclo dell'Acqua\" on a crisp white background, deep blue and cyan palette, four labeled stages arranged vertically with curved directional arrows...",
    "enhance": false,
    "image_size": "4096x4096 (1:1)",
    "seed": 123456789,
    "params": {
      "23:30:selection.tau": 1.0,
      "23:30:min_tokens": 12288
    }
  }
}
```

### Estrutura da resposta JSON do worker

```json
{
  "outputs": [
    {
      "filename": "image_001.png",
      "url": "https://s3-endpoint/.../image_001.png?X-Amz-Signature=..."
    }
  ],
  "texts": {
    "Final prompt (QwenVL)": "A warm, candid close-up photograph of a senior watchmaker..."
  }
}
```
*(Para imagens até 10 MB, o objeto em `outputs` traz `"b64": "..."` em vez de `"url"`).*

---

## 7. Boas Práticas, Limitações e Troubleshooting

1. **Mantenha `steps = 6` e `cfg = 1`:** o `minimax_h3_image_pruned_int8_convrot.safetensors` usa destilação com cabeças fundidas por passo para 6 NFEs. Alterar `steps` ou aumentar `cfg` degrada severamente a imagem.
2. **Prefira resoluções entre 4 MP e 16,8 MP (múltiplos de 32 px):** o model card oficial do Hugging Face informa que a faixa efetiva é de **4 MP a 20 MP**, atingindo o melhor nível de detalhe e tipografia na faixa de **~16 MP** (`4096×4096`, `4736×3552`, `5024×3360`, `5472×3072`, `6272×2688`). Dimensões devem sempre ser múltiplas de 32 (bloco `32×32` do patchify 2×2 sobre VAE 16×).
3. **Configure S3 ao gerar em 16 MP no Serverless:** arquivos PNG lossless de 16 MP frequentemente ultrapassam o limite de 10 MB inline / ~20 MB do callback do RunPod. Configure `S3_ENDPOINT_URL`, `S3_BUCKET_NAME`, `S3_ACCESS_KEY_ID` e `S3_SECRET_ACCESS_KEY` (ou `s3Config` no job), ou use o modo Pod que faz offload automático via `/files/`.
4. **Não adicione `--fast`, `--use-sage-attention` ou `--async-offload` em `COMFYUI_EXTRA_ARGS`:** essas flags corrompem a execução dos modelos `int8_convrot`, produzindo imagens chapadas ou ruído sem sentido.
5. **Enhancer local 9B vs. oficial 27B:** este workflow usa o `Qwen3.5-9B-The-Defiant-Fable` (GGUF `Q6_K`, ~8 GB, sem censura) em vez do `MiniMax-H3-Image-PE` oficial (`Qwen3.8-27B` NVFP4, 17,9 GB), priorizando menor consumo de disco/VRAM e ausência de recusas. Se preferir controle literal absoluto sobre prompts já redigidos em inglês, defina `"enhance": false`.
6. **Atenção esparsa em 16 MP:** se notar leve suavização de microtexturas ou texto pequeno em 16 MP, reduza `23:30:selection.tau` de `1.3` para `1.0` ou force atenção 100% densa via `params: {"23:30:min_tokens": 99999}` (com maior custo de tempo por imagem).
