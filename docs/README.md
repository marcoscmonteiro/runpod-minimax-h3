# Documentação — `runpod-minimax-h3`

Esta pasta reúne a documentação técnica do worker **MiniMax H3 (`runpod-minimax-h3`)**, abrangendo sua arquitetura dual-mode no RunPod (**Serverless** e **Pod**), a integração com o **ForgeHub**, a anatomia dos workflows ComfyUI suportados e o catálogo completo de modelos provisionados com base nos arquivos do projeto e na documentação oficial do Hugging Face.

## Índice da Documentação

| Documento | Descrição |
| --- | --- |
| [Workflow: MiniMax H3 Image T2I (`MiniMaxH3-Image-Txt2Img`)](./workflows/minimax-h3-image-txt2img.md) | Explicação ponta a ponta do workflow `MiniMaxH3-Image-Txt2Img.json` e do arquivo `.meta.json` associado: parâmetros do ForgeHub, wildcards de estilo, expansor Qwen3.5-9B, grafo ComfyUI (14 nós), atenção esparsa `sol-attn`, patch em tempo de execução no `handler.py` e entrega de saídas. |
| [Catálogo Técnico de Modelos (`models-manifest.txt`)](./models.md) | Detalhamento dos 19 arquivos provisionados no Network Volume: arquiteturas, quantizações (`INT8 ConvRot`, `NVFP4`, `GGUF Q6_K`), parâmetros oficiais do Hugging Face, requisitos de VRAM/disco e matriz de licenciamento. |

---

## Visão Geral da Arquitetura do Worker

O `runpod-minimax-h3` é uma imagem Docker baseada em `huchukato/comfyui-base:cu130` (CUDA 13.0+) que executa o **ComfyUI** com 12 pacotes de *custom nodes* embarcados e um conjunto de scripts de inicialização e orquestração em `/opt/serverless/`:

- **Entrypoint Dual-Mode (`serverless-entrypoint.sh`)**: detecta automaticamente o modo via `RUN_MODE` (`auto` por padrão):
  - **Serverless (`RUNPOD_ENDPOINT_ID` definido)**: inicia imediatamente `handler.py` (ComfyUI em `127.0.0.1:8188`) para registrar o worker rapidamente, enquanto a materialização e o provisionamento rodam em subshell em segundo plano até sinalizar `/tmp/comfy-prep.done`.
  - **Pod (`RUNPOD_POD_ID` sem `RUNPOD_ENDPOINT_ID`, ou `RUN_MODE=pod`)**: executa o ComfyUI direto do disco local do container (`/opt/comfyui-baked`) para evitar lentidão de FUSE em `/workspace`, expõe a interface Web e `/qwenvl/chat` em `0.0.0.0:8188`, inicia o `sshd` (se disponível) e sobe `pod_server.py` na porta `8000` com API compatível com RunPod v2 (`/run`, `/runsync`, `/status/{id}`, `/cancel/{id}`, `/health` e `/files/{job_id}/{filename}`).
- **Sincronização de Workflows (`_sync_workflows`)**: no boot do worker (em thread paralela), consulta a árvore do repositório `FORGEHUB_REPO` (`marcoscmonteiro/ForgeHub`, branch `main`), filtra os arquivos `workflows/*.meta.json` cujo `endpoint_name` seja `"MiniMax H3"` e baixa os JSONs correspondentes para `/tmp/forgehub-workflows`. Caso o GitHub falhe ou atinja rate limit (sem `GITHUB_TOKEN`), o worker recorre ao fallback embutido na imagem em `/opt/workflows` (gerado durante o `docker build`). Quando acionado pelo ForgeHub, o próprio `executor.py` envia o grafo já parametrizado em `input.prompt_graph`.
- **Inicialização do ComfyUI (`_boot_comfy`)**: lança `python3 main.py --listen ... --port ... --disable-auto-launch --enable-triton-backend`. Flags como `--fast`, `--use-sage-attention` e `--async-offload` são mantidas fora por corromperem pesos quantizados `int8_convrot`.

```mermaid
flowchart LR
    Client["Cliente API / ForgeHub"] -->|"/run ou prompt_graph"| Mode{"Modo de Execução"}
    Mode -->|"Serverless"| Handler["handler.py (RunPod SDK)"]
    Mode -->|"Pod (:8000)"| PodSrv["pod_server.py (HTTP v2)"]
    PodSrv --> Handler

    Handler -->|"_sync_workflows()"| WFCache["/tmp/forgehub-workflows ou /opt/workflows"]
    Handler -->|"_patch() + /upload/image + /prompt"| Comfy["ComfyUI (:8188, --enable-triton-backend)"]

    Vol["Network Volume (/runpod-volume ou /workspace)"] -->|"extra_model_paths.yaml + symlinks tensorrt/onnx"| Comfy
    Comfy -->|"/history + /view"| Handler

    Handler -->|"<= 10 MB"| Inline["Base64 inline (outputs[].b64)"]
    Handler -->|"> 10 MB (Serverless + s3Config/S3_*)"| S3["S3 Presigned URL (outputs[].url)"]
    Handler -->|"> 10 MB (Pod)"| PodURL["URL assinada HMAC (/files/{job_id}/{filename})"]
```

---

## Requisitos Operacionais Resumidos

| Recurso | Requisito / Recomendação | Observação |
| --- | --- | --- |
| **GPU** | Classe 96 GB VRAM (`BLACKWELL_96`) | Necessário para comportar o text encoder 32B, os DiTs de 33B e as engines TensorRT com folga. |
| **CUDA** | `13.0` (`13.0`, `13.1`, `13.2` no `hub.json`) | Exigido pelos kernels `int8_convrot` (`comfy-kitchen` / Triton backend) e imagem base `cu130`. |
| **Network Volume** | **≥ 160 GB** (200 GB recomendado) | Os 19 arquivos do manifesto ocupam **~93,1 GiB (~100 GB)** em disco; espaço adicional evita falta de espaço durante downloads `.tmp`, cache `.xet_cache` e rebuild de engines TensorRT. |
| **Container Disk** | **≥ 30 GB** | Contém a imagem base, custom nodes em `/opt/comfyui-baked` e workflows em `/opt/workflows`. |
| **Concorrência / Timeout** | `Max workers = 1` · `JOB_TIMEOUT_S = 1800` | Recomendado manter 1 worker aquecido devido ao peso do cold start e do carregamento dos modelos. |
| **Prep Timeout** | `COMFY_PREP_TIMEOUT_S = 900` (padrão) | Aumentar (ex.: `3600`) no primeiro boot com volume vazio para baixar os ~100 GB via `populate-volume.sh`. |
