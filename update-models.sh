#!/usr/bin/env bash
# update-models.sh — Sync MiniMax H3 models & clean job outputs on a RunPod Network Volume.
#
# Designed to run from a cheap Ubuntu CPU Pod with the Network Volume attached
# (typically at /workspace), keeping GPU Serverless/Pod cold starts fast with
# VOLUME_AUTOPOPULATE=false.
#
# Usage:
#   bash /workspace/update-models.sh [options]
#
# Environment variables (can be configured via RunPod Secrets / Pod Template):
#   HF_TOKEN       Hugging Face access token (also checks HUGGINGFACE_TOKEN / HUGGING_FACE_HUB_TOKEN)
#   GITHUB_TOKEN   GitHub access token (also checks GH_TOKEN)
#   VOL_ROOT       Network volume mount point (auto-detected)
#   MANIFEST_REPO  GitHub repo (default: marcoscmonteiro/runpod-minimax-h3)
#   MANIFEST_BRANCH GitHub branch or tag (default: main)
set -uo pipefail

REPO="${MANIFEST_REPO:-marcoscmonteiro/runpod-minimax-h3}"
BRANCH="${MANIFEST_BRANCH:-main}"
SCRIPT_PATH="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/$(basename "${BASH_SOURCE[0]}")"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

DRY_RUN=0
MISSING_ONLY=0
USE_LOCAL=0
NO_INSTALL=0
SELF_UPDATE=0
PRUNE_MODELS=0
NO_GC=0
CLEAN_OUTPUTS=0
CLEAN_OUTPUTS_ONLY=0
CLEAN_CACHE=0
OLDER_THAN_DAYS=0
VOL_ROOT_ARG=""

usage() {
    cat <<'EOF'
Usage: bash update-models.sh [OPTIONS]

Model sync options:
  --dry-run                Show what would be downloaded, updated, or removed without making changes
  --missing-only           Only download missing models (skip HEAD update/integrity checks)
  --local                  Use local models-manifest.txt on the volume instead of fetching from GitHub
  --branch <ref>           GitHub branch or tag for models-manifest.txt (default: main)
  --repo <owner/repo>      GitHub repository (default: marcoscmonteiro/runpod-minimax-h3)
  --self-update            Update this script from GitHub before running
  --prune-models           Move obsolete models (not in manifest) to models/.trash/
  --no-gc                  Skip pre-download removal of models listed in models-deprecated.txt
  --no-install             Do not auto-install aria2/curl via apt-get

Output & cache cleanup options:
  --clean-outputs          Clean job output directories on the volume after model sync
  --clean-outputs-only     Only clean job outputs (skip model sync completely)
  --older-than <days>      With --clean-outputs*, only delete files older than N days (default: 0 = all)
  --clean-cache            Also remove models/.trash/, .xet_cache/, and partial .tmp_hf_* dirs

General options:
  --vol-root <path>        Override Network Volume mount path (auto-detected)
  -h, --help               Show this help message

Environment variables (RunPod Secrets / Pod env):
  HF_TOKEN                 Hugging Face token (for gated repos & higher rate limits)
  GITHUB_TOKEN             GitHub token (for private repos & avoiding rate limits)
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run)            DRY_RUN=1 ;;
        --missing-only)       MISSING_ONLY=1 ;;
        --local)              USE_LOCAL=1 ;;
        --no-install)         NO_INSTALL=1 ;;
        --self-update)        SELF_UPDATE=1 ;;
        --prune-models)       PRUNE_MODELS=1 ;;
        --no-gc)              NO_GC=1 ;;
        --clean-outputs)      CLEAN_OUTPUTS=1 ;;
        --clean-outputs-only) CLEAN_OUTPUTS=1; CLEAN_OUTPUTS_ONLY=1 ;;
        --clean-cache)        CLEAN_CACHE=1 ;;
        --older-than)
            shift
            OLDER_THAN_DAYS="${1:-0}"
            if ! [[ "$OLDER_THAN_DAYS" =~ ^[0-9]+$ ]]; then
                echo "error: --older-than requires a non-negative integer" >&2
                exit 2
            fi
            ;;
        --branch)
            shift
            BRANCH="${1:-main}"
            ;;
        --repo)
            shift
            REPO="${1:-$REPO}"
            ;;
        --vol-root)
            shift
            VOL_ROOT_ARG="${1:-}"
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "error: unknown option '$1' (use --help)" >&2
            exit 2
            ;;
    esac
    shift
done

# ── Recover RunPod Pod env vars in SSH sessions (PID 1 environ fallback) ─────
load_pid1_env() {
    local var="$1"
    [ -n "${!var:-}" ] && return 0
    [ -r /proc/1/environ ] || return 0
    local val
    val=$(tr '\0' '\n' < /proc/1/environ 2>/dev/null | awk -F= -v k="$var" '$1 == k { sub(/^[^=]*=/, ""); print; exit }')
    if [ -n "$val" ]; then
        printf -v "$var" '%s' "$val"
        export "${var?}"
    fi
}

for _v in HF_TOKEN HUGGINGFACE_TOKEN HUGGING_FACE_HUB_TOKEN GITHUB_TOKEN GH_TOKEN VOL_ROOT; do
    load_pid1_env "$_v"
done

HF_TOKEN="${HF_TOKEN:-${HUGGINGFACE_TOKEN:-${HUGGING_FACE_HUB_TOKEN:-}}}"
GITHUB_TOKEN="${GITHUB_TOKEN:-${GH_TOKEN:-}}"

# ── Resolve Network Volume root ──────────────────────────────────────────────
if [ -n "$VOL_ROOT_ARG" ]; then
    VOL_ROOT="$VOL_ROOT_ARG"
elif [ -n "${VOL_ROOT:-}" ] && [ -d "$VOL_ROOT" ]; then
    :
elif [ -d "$SCRIPT_DIR/models" ] || [ "$SCRIPT_DIR" = "/workspace" ] || [ "$SCRIPT_DIR" = "/runpod-volume" ]; then
    VOL_ROOT="$SCRIPT_DIR"
elif [ -d /workspace ]; then
    VOL_ROOT="/workspace"
elif [ -d /runpod-volume ]; then
    VOL_ROOT="/runpod-volume"
else
    VOL_ROOT="$SCRIPT_DIR"
fi

if [ ! -d "$VOL_ROOT" ]; then
    echo "error: volume root '$VOL_ROOT' does not exist" >&2
    exit 1
fi

M="$VOL_ROOT/models"
ETAG_DB="$M/.manifest.etags"

echo "=================================================================="
echo " MiniMax H3 — Network Volume Model Updater & Output Cleaner"
echo "=================================================================="
echo " Volume root : $VOL_ROOT"
echo " Free space  : $(df -h "$VOL_ROOT" | awk 'NR==2{print $4" free of "$2" ("$5" used)"}')"
echo " HF_TOKEN    : $([ -n "$HF_TOKEN" ] && echo "configured" || echo "not set")"
echo " GITHUB_TOKEN: $([ -n "$GITHUB_TOKEN" ] && echo "configured" || echo "not set")"
echo " Mode        : $([ "$DRY_RUN" = 1 ] && echo "DRY-RUN" || echo "LIVE")$([ "$CLEAN_OUTPUTS_ONLY" = 1 ] && echo " (outputs-only)" || true)"
echo "=================================================================="

# ── Helper: bootstrap curl & aria2c on fresh Ubuntu CPU pods ─────────────────
bootstrap_tools() {
    local need_pkgs=()
    command -v curl >/dev/null 2>&1 || need_pkgs+=(curl ca-certificates)
    if [ "$CLEAN_OUTPUTS_ONLY" = 0 ] && [ "$DRY_RUN" = 0 ]; then
        command -v aria2c >/dev/null 2>&1 || need_pkgs+=(aria2)
    fi
    if [ "${#need_pkgs[@]}" -eq 0 ]; then
        return 0
    fi
    if [ "$NO_INSTALL" = 1 ]; then
        echo "[tools] missing ${need_pkgs[*]} (--no-install set; using available fallbacks)"
        return 0
    fi
    if [ "$(id -u)" = "0" ] && command -v apt-get >/dev/null 2>&1; then
        echo "[tools] installing missing packages: ${need_pkgs[*]}"
        DEBIAN_FRONTEND=noninteractive apt-get update -qq && \
            DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends "${need_pkgs[@]}" || \
            echo "[tools] apt-get install failed; continuing with available tools" >&2
    else
        echo "[tools] missing ${need_pkgs[*]} (not root or no apt-get; using fallbacks)"
    fi
}

# ── Helper: GitHub fetch (host-scoped GITHUB_TOKEN) ──────────────────────────
gh_fetch() {
    local url="$1" dest="$2"
    local hdr=()
    [ -n "$GITHUB_TOKEN" ] && hdr=(-H "Authorization: Bearer $GITHUB_TOKEN")
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL --max-time 60 -H "User-Agent: runpod-minimax-h3-updater" "${hdr[@]}" -o "$dest" "$url"
    elif command -v wget >/dev/null 2>&1; then
        local whdr=()
        [ -n "$GITHUB_TOKEN" ] && whdr=(--header="Authorization: Bearer $GITHUB_TOKEN")
        wget -q --timeout=60 "${whdr[@]}" -O "$dest" "$url"
    else
        return 1
    fi
}

# ── Helper: ETag cache lookup/update ─────────────────────────────────────────
get_saved_etag() {
    local rel="$1"
    [ -f "$ETAG_DB" ] || return 0
    awk -F'\t' -v k="$rel" '$1 == k { print $2; exit }' "$ETAG_DB"
}

save_etag() {
    local rel="$1" etag="$2" size="$3"
    [ -z "$etag" ] && return 0
    mkdir -p "$M"
    local tmp="$ETAG_DB.tmp.$$"
    if [ -f "$ETAG_DB" ]; then
        awk -F'\t' -v k="$rel" '$1 != k' "$ETAG_DB" > "$tmp" 2>/dev/null || true
    else
        : > "$tmp"
    fi
    printf '%s\t%s\t%s\n' "$rel" "$etag" "$size" >> "$tmp"
    mv -f "$tmp" "$ETAG_DB"
}

# ── Helper: HEAD inspection on Hugging Face (host-scoped HF_TOKEN) ───────────
# Sets global variables: REMOTE_SIZE, REMOTE_ETAG
probe_remote() {
    local url="$1"
    REMOTE_SIZE=""
    REMOTE_ETAG=""
    command -v curl >/dev/null 2>&1 || return 1

    local hdr=()
    if [[ "$url" =~ ^https://huggingface\.co/ ]] && [ -n "$HF_TOKEN" ]; then
        hdr=(-H "Authorization: Bearer $HF_TOKEN")
    fi

    # First HEAD without following redirect: Hugging Face returns X-Linked-Size
    # and X-Linked-Etag (the LFS SHA256) directly on the 302 response.
    local raw
    raw=$(curl -sS -I --max-time 30 "${hdr[@]}" "$url" 2>/dev/null | tr -d '\r') || return 1

    REMOTE_SIZE=$(printf '%s\n' "$raw" | awk -F': *' 'tolower($1)=="x-linked-size" {print $2; exit}')
    REMOTE_ETAG=$(printf '%s\n' "$raw" | awk -F': *' 'tolower($1)=="x-linked-etag" {gsub(/"/, "", $2); print $2; exit}')

    if [ -z "$REMOTE_SIZE" ]; then
        REMOTE_SIZE=$(printf '%s\n' "$raw" | awk -F': *' 'tolower($1)=="content-length" {print $2; exit}')
    fi
    if [ -z "$REMOTE_ETAG" ]; then
        REMOTE_ETAG=$(printf '%s\n' "$raw" | awk -F': *' 'tolower($1)=="etag" {gsub(/"/, "", $2); print $2; exit}')
    fi

    # Non-LFS redirect fallback (do not send HF_TOKEN across redirects to external CDNs)
    if [ -z "$REMOTE_SIZE" ] || [ "$REMOTE_SIZE" = "0" ]; then
        raw=$(curl -sS -I -L --max-time 30 "$url" 2>/dev/null | tr -d '\r') || true
        REMOTE_SIZE=$(printf '%s\n' "$raw" | awk -F': *' 'tolower($1)=="content-length" {val=$2} END{print val}')
        if [ -z "$REMOTE_ETAG" ]; then
            REMOTE_ETAG=$(printf '%s\n' "$raw" | awk -F': *' 'tolower($1)=="etag" {gsub(/"/, "", $2); val=$2} END{print val}')
        fi
    fi

    # Validate numeric size
    [[ "$REMOTE_SIZE" =~ ^[0-9]+$ ]] || REMOTE_SIZE=""
    return 0
}

# ── Helper: download single file atomically to $dest ─────────────────────────
download_model() {
    local url="$1" dest="$2" expected_size="${3:-}"
    local dir name ok=0
    dir="$(dirname "$dest")"
    name="$(basename "$dest")"
    mkdir -p "$dir"

    local is_hf=0
    [[ "$url" =~ ^https://huggingface\.co/ ]] && is_hf=1

    if command -v aria2c >/dev/null 2>&1; then
        local aria_hdr=()
        [ "$is_hf" = 1 ] && [ -n "$HF_TOKEN" ] && aria_hdr=(--header="Authorization: Bearer $HF_TOKEN")
        if aria2c -x 16 -s 16 -k 1M --continue=true --file-allocation=none \
            --allow-overwrite=true --auto-file-renaming=false --max-tries=5 --retry-wait=3 --timeout=60 \
            --summary-interval=15 --console-log-level=warn \
            "${aria_hdr[@]}" -d "$dir" -o "$name.tmp" "$url" && [ -f "$dest.tmp" ]; then
            ok=1
        fi
    fi

    if [ "$ok" = 0 ] && command -v curl >/dev/null 2>&1; then
        local curl_hdr=()
        [ "$is_hf" = 1 ] && [ -n "$HF_TOKEN" ] && curl_hdr=(-H "Authorization: Bearer $HF_TOKEN")
        if curl -fSL -C - --retry 5 --retry-delay 3 --connect-timeout 30 \
            "${curl_hdr[@]}" -o "$dest.tmp" "$url" && [ -f "$dest.tmp" ]; then
            ok=1
        fi
    fi

    if [ "$ok" = 0 ] && command -v wget >/dev/null 2>&1; then
        local wget_hdr=()
        [ "$is_hf" = 1 ] && [ -n "$HF_TOKEN" ] && wget_hdr=(--header="Authorization: Bearer $HF_TOKEN")
        if wget --continue --tries=5 --timeout=60 "${wget_hdr[@]}" -O "$dest.tmp" "$url" && [ -f "$dest.tmp" ]; then
            ok=1
        fi
    fi

    if [ "$ok" = 0 ]; then
        echo "  FAILED: $name (kept .tmp for resume)" >&2
        return 1
    fi

    if [ -n "$expected_size" ]; then
        local got_size
        got_size=$(stat -c%s "$dest.tmp" 2>/dev/null || echo 0)
        if [ "$got_size" != "$expected_size" ]; then
            echo "  FAILED: $name size mismatch (got $got_size, expected $expected_size; kept .tmp)" >&2
            return 1
        fi
    fi

    mv -f "$dest.tmp" "$dest"
    return 0
}

# ── Helper: human-readable bytes ─────────────────────────────────────────────
human_bytes() {
    awk -v b="${1:-0}" 'BEGIN {
        split("B KB MB GB TB", u, " ")
        i = 1
        while (b >= 1024 && i < 5) { b /= 1024; i++ }
        printf "%.2f %s", b, u[i]
    }'
}

# ── Self-update (optional) ───────────────────────────────────────────────────
bootstrap_tools

if [ "$SELF_UPDATE" = 1 ] && [ "$USE_LOCAL" = 0 ]; then
    self_url="https://raw.githubusercontent.com/${REPO}/${BRANCH}/update-models.sh"
    echo "[self-update] checking $self_url"
    tmp_self="/tmp/update-models.sh.$$"
    if gh_fetch "$self_url" "$tmp_self" && [ -s "$tmp_self" ]; then
        sed -i 's/\r$//' "$tmp_self" 2>/dev/null || true
        if ! cmp -s "$tmp_self" "$SCRIPT_PATH" 2>/dev/null; then
            if [ "$DRY_RUN" = 1 ]; then
                echo "[self-update] (dry-run) newer update-models.sh available"
                rm -f "$tmp_self"
            else
                mv -f "$tmp_self" "$SCRIPT_PATH"
                chmod +x "$SCRIPT_PATH" 2>/dev/null || true
                echo "[self-update] updated $SCRIPT_PATH — re-executing..."
                exec bash "$SCRIPT_PATH" \
                    $([ "$DRY_RUN" = 1 ] && echo "--dry-run") \
                    $([ "$MISSING_ONLY" = 1 ] && echo "--missing-only") \
                    $([ "$NO_INSTALL" = 1 ] && echo "--no-install") \
                    $([ "$PRUNE_MODELS" = 1 ] && echo "--prune-models") \
                    $([ "$NO_GC" = 1 ] && echo "--no-gc") \
                    $([ "$CLEAN_OUTPUTS" = 1 ] && [ "$CLEAN_OUTPUTS_ONLY" = 0 ] && echo "--clean-outputs") \
                    $([ "$CLEAN_OUTPUTS_ONLY" = 1 ] && echo "--clean-outputs-only") \
                    $([ "$CLEAN_CACHE" = 1 ] && echo "--clean-cache") \
                    --older-than "$OLDER_THAN_DAYS" \
                    --branch "$BRANCH" --repo "$REPO" --vol-root "$VOL_ROOT"
            fi
        else
            echo "[self-update] already up to date"
            rm -f "$tmp_self"
        fi
    else
        echo "[self-update] warning: failed to fetch latest script; continuing with current version" >&2
        rm -f "$tmp_self"
    fi
fi

# ══════════════════════════════════════════════════════════════════════════════
# MODULE 1: MODEL SYNC
# ══════════════════════════════════════════════════════════════════════════════
sync_models() {
    local manifest_local="$VOL_ROOT/models-manifest.txt"
    local manifest_active=""
    local manifest_tmp="/tmp/models-manifest.txt.$$"

    if [ "$USE_LOCAL" = 0 ]; then
        local manifest_url="https://raw.githubusercontent.com/${REPO}/${BRANCH}/models-manifest.txt"
        echo "[manifest] fetching $manifest_url"
        if gh_fetch "$manifest_url" "$manifest_tmp" && [ -s "$manifest_tmp" ]; then
            sed -i 's/\r$//' "$manifest_tmp" 2>/dev/null || true
            manifest_active="$manifest_tmp"
            if [ "$DRY_RUN" = 0 ]; then
                cp -f "$manifest_tmp" "$manifest_local" 2>/dev/null || true
            fi
        else
            echo "[manifest] warning: GitHub fetch failed — falling back to $manifest_local" >&2
        fi
    fi

    if [ -z "$manifest_active" ]; then
        if [ -f "$manifest_local" ]; then
            manifest_active="$manifest_local"
            echo "[manifest] using local manifest: $manifest_local"
        else
            echo "error: no manifest found at $manifest_local and GitHub fetch failed" >&2
            return 1
        fi
    fi

    # Serialize with populate-volume.sh if a GPU worker is attached to the same volume
    if [ "$DRY_RUN" = 0 ] && command -v flock >/dev/null 2>&1; then
        exec 9>"$VOL_ROOT/.populate.lock"
        echo "[sync] acquiring volume lock ($VOL_ROOT/.populate.lock)..."
        flock 9
    fi

    mkdir -p "$M"

    # ── Pre-download GC: remove deprecated models listed in models-deprecated.txt ──
    # Runs BEFORE downloads so a tight volume frees space from replaced models
    # before pulling their successors.
    if [ "$NO_GC" = 0 ]; then
        local deprecated_local="$VOL_ROOT/models-deprecated.txt"
        local deprecated_active=""
        local deprecated_tmp="/tmp/models-deprecated.txt.$$"
        if [ "$USE_LOCAL" = 0 ]; then
            local deprecated_url="https://raw.githubusercontent.com/${REPO}/${BRANCH}/models-deprecated.txt"
            if gh_fetch "$deprecated_url" "$deprecated_tmp" && [ -s "$deprecated_tmp" ]; then
                sed -i 's/\r$//' "$deprecated_tmp" 2>/dev/null || true
                deprecated_active="$deprecated_tmp"
                if [ "$DRY_RUN" = 0 ]; then
                    cp -f "$deprecated_tmp" "$deprecated_local" 2>/dev/null || true
                fi
            fi
        fi
        if [ -z "$deprecated_active" ]; then
            if [ -f "$deprecated_local" ]; then
                deprecated_active="$deprecated_local"
            elif [ -f "$SCRIPT_DIR/models-deprecated.txt" ]; then
                deprecated_active="$SCRIPT_DIR/models-deprecated.txt"
            fi
        fi
        if [ -n "$deprecated_active" ] && [ -f "$deprecated_active" ]; then
            local gc_removed=0
            while IFS=$'\t' read -r sub name; do
                case "$sub" in ''|\#*) continue;; esac
                local gc_dest="$M/$sub/$name"
                if [ -f "$gc_dest" ]; then
                    local gc_sz
                    gc_sz=$(stat -c%s "$gc_dest" 2>/dev/null || echo 0)
                    if [ "$DRY_RUN" = 1 ]; then
                        echo "[gc] (dry-run) would remove deprecated $sub/$name ($(human_bytes "$gc_sz"))"
                    else
                        rm -f "$gc_dest"
                        echo "[gc] removed deprecated $sub/$name (freed $(human_bytes "$gc_sz"))"
                        gc_removed=$((gc_removed + 1))
                    fi
                fi
            done < "$deprecated_active"
            if [ "$gc_removed" -gt 0 ]; then
                echo "[gc] free space after GC: $(df -h "$VOL_ROOT" | awk 'NR==2{print $4" free of "$2" ("$5" used)"}')"
            fi
        fi
        rm -f "$deprecated_tmp"
    fi

    local total done_n=0 c_dl=0 c_upd=0 c_ok=0 c_fail=0
    total=$(grep -vc '^\s*\(#\|$\)' "$manifest_active")
    declare -A expected_files=()

    while IFS=$'\t' read -r sub name url; do
        case "$sub" in ''|\#*) continue;; esac
        done_n=$((done_n + 1))
        local rel="$sub/$name"
        local dest="$M/$rel"
        expected_files["$rel"]=1

        if [ ! -f "$dest" ]; then
            echo "[$done_n/$total] MISSING  $rel"
            if [ "$DRY_RUN" = 1 ]; then
                c_dl=$((c_dl + 1))
                continue
            fi
            probe_remote "$url" || true
            if download_model "$url" "$dest" "$REMOTE_SIZE"; then
                save_etag "$rel" "$REMOTE_ETAG" "${REMOTE_SIZE:-$(stat -c%s "$dest" 2>/dev/null || echo 0)}"
                c_dl=$((c_dl + 1))
            else
                c_fail=$((c_fail + 1))
            fi
            continue
        fi

        if [ "$MISSING_ONLY" = 1 ]; then
            echo "[$done_n/$total] OK       $rel (present)"
            c_ok=$((c_ok + 1))
            continue
        fi

        local local_size saved_etag reason=""
        local_size=$(stat -c%s "$dest" 2>/dev/null || echo 0)
        saved_etag=$(get_saved_etag "$rel")

        if probe_remote "$url"; then
            if [ -n "$REMOTE_SIZE" ] && [ "$local_size" != "$REMOTE_SIZE" ]; then
                reason="size mismatch (local=${local_size}, remote=${REMOTE_SIZE})"
            elif [ -n "$REMOTE_ETAG" ] && [ -n "$saved_etag" ] && [ "$saved_etag" != "$REMOTE_ETAG" ]; then
                reason="remote etag changed"
            fi

            if [ -n "$reason" ]; then
                echo "[$done_n/$total] UPDATE   $rel — $reason"
                if [ "$DRY_RUN" = 1 ]; then
                    c_upd=$((c_upd + 1))
                    continue
                fi
                if download_model "$url" "$dest" "$REMOTE_SIZE"; then
                    save_etag "$rel" "$REMOTE_ETAG" "${REMOTE_SIZE:-$(stat -c%s "$dest" 2>/dev/null || echo 0)}"
                    c_upd=$((c_upd + 1))
                else
                    c_fail=$((c_fail + 1))
                fi
            else
                # First run on an existing volume with matching size: seed ETag DB
                if [ "$DRY_RUN" = 0 ] && [ -n "$REMOTE_ETAG" ] && [ -z "$saved_etag" ]; then
                    save_etag "$rel" "$REMOTE_ETAG" "$local_size"
                fi
                echo "[$done_n/$total] OK       $rel"
                c_ok=$((c_ok + 1))
            fi
        else
            echo "[$done_n/$total] WARN     $rel (HEAD check failed; keeping existing file)"
            c_ok=$((c_ok + 1))
        fi
    done < "$manifest_active"

    rm -f "$manifest_tmp"

    echo ""
    echo "── Model Sync Summary ────────────────────────────────────────────"
    echo " Up-to-date : $c_ok"
    echo " Downloaded : $c_dl"
    echo " Updated    : $c_upd"
    echo " Failed     : $c_fail"

    # ── Detect obsolete / orphaned models ────────────────────────────────────
    local orphan_count=0 orphan_bytes=0
    local orphan_list=()
    if [ -d "$M" ]; then
        while IFS= read -r -d '' f; do
            local rel="${f#"$M/"}"
            case "$rel" in
                tensorrt/*|.trash/*|.manifest.etags|*.tmp|*.aria2|*/.tmp_hf_*/*|.tmp_hf_*/*) continue ;;
            esac
            if [ -z "${expected_files["$rel"]:-}" ]; then
                local sz
                sz=$(stat -c%s "$f" 2>/dev/null || echo 0)
                orphan_list+=("$rel")
                orphan_count=$((orphan_count + 1))
                orphan_bytes=$((orphan_bytes + sz))
            fi
        done < <(find "$M" -type f -print0 2>/dev/null)
    fi

    if [ "$orphan_count" -gt 0 ]; then
        echo ""
        echo "── Obsolete Models Not in Manifest ($orphan_count file(s), $(human_bytes "$orphan_bytes")) ──"
        local trash_dir="$M/.trash/$(date +%Y%m%d-%H%M%S)"
        for rel in "${orphan_list[@]}"; do
            local sz
            sz=$(stat -c%s "$M/$rel" 2>/dev/null || echo 0)
            if [ "$PRUNE_MODELS" = 1 ]; then
                if [ "$DRY_RUN" = 1 ]; then
                    echo " [dry-run] would move to .trash/: $rel ($(human_bytes "$sz"))"
                else
                    mkdir -p "$trash_dir/$(dirname "$rel")"
                    mv -f "$M/$rel" "$trash_dir/$rel"
                    echo " moved to .trash/: $rel ($(human_bytes "$sz"))"
                fi
            else
                echo " orphan: $rel ($(human_bytes "$sz"))"
            fi
        done
        if [ "$PRUNE_MODELS" = 0 ]; then
            echo " Tip: run with --prune-models to move these to models/.trash/"
        fi
    fi

    [ "$c_fail" -eq 0 ]
}

# ══════════════════════════════════════════════════════════════════════════════
# MODULE 2: OUTPUTS & CACHE CLEANUP
# ══════════════════════════════════════════════════════════════════════════════
clean_dir_contents() {
    local dir="$1" label="$2" days="$3"
    [ -d "$dir" ] || return 0

    local count=0 bytes=0
    local find_args=(-mindepth 1 -type f)
    if [ "$days" -gt 0 ]; then
        find_args+=(-mtime +"$days")
    fi

    while IFS= read -r -d '' f; do
        local sz
        sz=$(stat -c%s "$f" 2>/dev/null || echo 0)
        count=$((count + 1))
        bytes=$((bytes + sz))
    done < <(find "$dir" "${find_args[@]}" -print0 2>/dev/null)

    if [ "$count" -eq 0 ]; then
        echo " $label ($dir): 0 matching files"
        return 0
    fi

    if [ "$DRY_RUN" = 1 ]; then
        echo " [dry-run] $label ($dir): would remove $count file(s) ($(human_bytes "$bytes"))"
        return 0
    fi

    if [ "$days" -eq 0 ]; then
        find "$dir" -mindepth 1 -delete 2>/dev/null || true
    else
        find "$dir" -mindepth 1 -type f -mtime +"$days" -delete 2>/dev/null || true
        find "$dir" -mindepth 1 -type d -empty -delete 2>/dev/null || true
    fi
    echo " cleaned $label ($dir): removed $count file(s) ($(human_bytes "$bytes"))"
}

report_and_clean_outputs() {
    local output_dirs=(
        "$VOL_ROOT/outputs|Serverless/S3 outputs"
        "$VOL_ROOT/pod_outputs|Pod API outputs"
        "$VOL_ROOT/runpod-slim/ComfyUI/output|ComfyUI output (runpod-slim)"
        "$VOL_ROOT/ComfyUI/output|ComfyUI output"
    )
    local cache_dirs=(
        "$VOL_ROOT/models/.trash|Model trash"
        "$VOL_ROOT/.xet_cache|HF Xet cache"
    )

    echo ""
    echo "── Job Outputs & Cache on Volume ─────────────────────────────────"

    if [ "$CLEAN_OUTPUTS" = 1 ]; then
        local age_desc="all files"
        [ "$OLDER_THAN_DAYS" -gt 0 ] && age_desc="files older than ${OLDER_THAN_DAYS} day(s)"
        echo " Cleaning outputs ($age_desc):"
        for entry in "${output_dirs[@]}"; do
            IFS='|' read -r d label <<< "$entry"
            clean_dir_contents "$d" "$label" "$OLDER_THAN_DAYS"
        done
    else
        local any_out=0
        for entry in "${output_dirs[@]}"; do
            IFS='|' read -r d label <<< "$entry"
            if [ -d "$d" ]; then
                local sz
                sz=$(du -sh "$d" 2>/dev/null | awk '{print $1}')
                local cnt
                cnt=$(find "$d" -type f 2>/dev/null | wc -l)
                echo " $label ($d): $cnt file(s), $sz"
                any_out=1
            fi
        done
        if [ "$any_out" = 1 ]; then
            echo " Tip: run with --clean-outputs [--older-than N] to free this space"
        else
            echo " No output directories found on $VOL_ROOT"
        fi
    fi

    local tmp_hf_dirs=()
    if [ -d "$M" ]; then
        while IFS= read -r -d '' d; do
            tmp_hf_dirs+=("$d")
        done < <(find "$M" -type d -name '.tmp_hf_*' -print0 2>/dev/null)
    fi

    if [ "$CLEAN_CACHE" = 1 ]; then
        echo " Cleaning caches:"
        for entry in "${cache_dirs[@]}"; do
            IFS='|' read -r d label <<< "$entry"
            clean_dir_contents "$d" "$label" 0
        done
        for d in "${tmp_hf_dirs[@]}"; do
            local sz cnt=0
            cnt=$(find "$d" -type f 2>/dev/null | wc -l)
            sz=$(du -sh "$d" 2>/dev/null | awk '{print $1}')
            if [ "$DRY_RUN" = 1 ]; then
                echo " [dry-run] HF partial cache ($d): would remove ($cnt file(s), $sz)"
            else
                rm -rf "$d"
                echo " cleaned HF partial cache ($d): removed ($cnt file(s), $sz)"
            fi
        done
    else
        for entry in "${cache_dirs[@]}"; do
            IFS='|' read -r d label <<< "$entry"
            if [ -d "$d" ]; then
                local sz
                sz=$(du -sh "$d" 2>/dev/null | awk '{print $1}')
                echo " $label ($d): $sz (use --clean-cache to remove)"
            fi
        done
        for d in "${tmp_hf_dirs[@]}"; do
            local sz
            sz=$(du -sh "$d" 2>/dev/null | awk '{print $1}')
            echo " HF partial cache ($d): $sz (use --clean-cache to remove)"
        done
    fi
}

# ── Main execution ───────────────────────────────────────────────────────────
rc=0
if [ "$CLEAN_OUTPUTS_ONLY" = 0 ]; then
    sync_models || rc=$?
fi

report_and_clean_outputs

echo ""
echo "=================================================================="
echo " Done! Free space on $VOL_ROOT: $(df -h "$VOL_ROOT" | awk 'NR==2{print $4" free of "$2" ("$5" used)"}')"
echo "=================================================================="
exit "$rc"
