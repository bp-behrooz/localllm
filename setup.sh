#!/usr/bin/env bash
# Usage: ./setup.sh                     install/apply config; all presets served on demand
#        ./setup.sh download [preset]…  pre-fetch models (all of them if none named;
#                                       else the pool downloads on first request, slower)
#        ./setup.sh remove <preset>     delete a preset's downloaded files
#        ./setup.sh prune [--yes]       delete .rads `download` fetched that no preset
#                                       names; a .rad built by hand is never touched
#        ./setup.sh key add|rm <name>   issue (printed once) or revoke an API key
#        ./setup.sh key list            name every key; changes apply within KEYS_RECHECK (5 min)
# First run ever: HF_TOKEN=hf_xxx ./setup.sh   (token is stored, not needed again)
# Requires pool/pool.py next to this script.
set -euo pipefail

# HIP device indices of the two R9700s — verify with `rocm-smi --showid`
GPUS=(0 1)

# name -> "gpus|model|extra llama-server args"
#   gpus: how many GPUs the model needs. 1 = pool places it on whichever is
#   free; 2 = spans both (pool evicts everything else first)
# Custom engine form: "gpus|cmd|<command>". The pool runs the command via
# bash -c with PORT, GPUS and NAME in the environment; it must serve /health
# and /v1 on PORT. A cmd running serve-radiance.sh is a radiance preset: its
# .rad file is fetched by `download` from StillDeadcode/<name minus .rad> (or
# the repo a RAD_REPO=<owner/repo> in the cmd names; RAD_REPO=- for one
# converted locally) into /opt/localllm/models and `remove` deletes it again.
declare -A PRESET=(
  [qwen3.8-radiance]="2|cmd|MAXLEN=262144 /opt/localllm/serve-radiance.sh qwen3.8-27b-iq8r-dflash.rad --max-num-seqs 32 --kv-cache-dtype i8"
  [gemma4-heretic]="2|cmd|RAD_REPO=keptn/gemma4-31b-heretic-ara-a4 MAXLEN=262144 /opt/localllm/serve-radiance.sh gemma4-31b-heretic-ara-a4.rad --max-num-seqs 8 --kv-cache-dtype i8 --vision-tower-placement ram --num-speculative-tokens 3 --max-num-batched-tokens 2048 --temp 1.0 --top-p 0.95 --top-k 64"
  # Nanbeige4.3-33B with ProCreations/Nanbeige4.3-33B-DFlash2 merged in; needs
  # Radiance 2.9.0 (llama_fp8 DFlash2).
  [nanbeige4.3]="2|cmd|RAD_REPO=- MAXLEN=262144 /opt/localllm/serve-radiance.sh nanbeige4.3-33b-iq8r-df2.rad --max-num-seqs 8 --kv-cache-dtype i8 --temp 0.6 --top-p 0.95"
  [nanbeige4.3-int4]="2|cmd|RAD_REPO=- MAXLEN=262144 /opt/localllm/serve-radiance.sh nanbeige4.3-33b-w4nl-df2.rad --max-num-seqs 8 --kv-cache-dtype i8 --temp 0.6 --top-p 0.95"
  # Qwen4-35B-A3B in IQ8R-RTN with incoai's DFlash2 drafter merged in
  # (54.19 GiB incl. vision and the 19 GiB PLE n-gram table); the card's
  # two-R9700 serve: 16 sequences on i8 KV, 32 checkpoint slots. 512K context
  # (trained to 1M), not the card's 200K: only 10 of the 40 layers keep
  # full-attn KV, ~10 KiB a token at i8, so a full sequence is ~2.8 GiB a card
  # beside ~17.5 GiB of weights. Needs Radiance 2.5.0. The repo is named -rtn
  # after the recipe, the file -df2 after the merge, hence RAD_REPO.
  [qwen4-35b]="2|cmd|RAD_REPO=StillDeadcode/qwen4-35b-a3b-iq8r-rtn MAXLEN=524288 /opt/localllm/serve-radiance.sh qwen4-35b-a3b-iq8r-df2-1215.rad --max-num-seqs 16 --kv-cache-dtype i8 --checkpoint-slots 32"
  # ngram-placement disk: the 47.7 GiB n-gram table streams rows from the
  # .rad instead of a locked RAM copy auto would make (on top of the host
  # pool). ~48 GiB of RAM back for a few percent of speed on a local NVMe.
  [qwen3.8-flash-next]="2|cmd|MAXLEN=262144 /opt/localllm/serve-radiance.sh qwen3.8-next-flash-iqr-v4.rad --tp-wire wht6 --max-num-seqs 8 --placement expert_tiered --host-pool-mib 24576 --gpu-headroom-mib 96 --kv-cache-dtype i8 --ngram-placement disk --prefix-cache-mib 4096 --num-speculative-tokens 3 --max-num-batched-tokens 2048"
  # The same model, uncensored fine-tune, same IQR-V4 size and layout, so the
  # same flags. Takes another 114 GiB on the /opt disk next to the one above.
  [qwen3.8-flash-next-uncensored]="2|cmd|MAXLEN=262144 /opt/localllm/serve-radiance.sh qwen3.8-next-flash-uncensored-iqr-v4.rad --tp-wire wht6 --max-num-seqs 8 --placement expert_tiered --host-pool-mib 24576 --gpu-headroom-mib 96 --kv-cache-dtype i8 --ngram-placement disk --prefix-cache-mib 4096 --num-speculative-tokens 3 --max-num-batched-tokens 2048"
  # IQR-V4 on one card: 17.4 GiB of weights at 4.79 bpw (KL 0.00297), up to 8
  # sequences sharing the i8 KV pool (~380K tokens on one 32 GB card). The repo
  # holds all IQR-V4 sizes, not just this file, hence RAD_REPO.
  [qwen3.8-iq4r]="1|cmd|RAD_REPO=StillDeadcode/qwen3.8-27b-iqr-v4 MAXLEN=262144 /opt/localllm/serve-radiance.sh qwen3.8-27b-iq4r-l-v4.rad --max-num-seqs 8 --kv-cache-dtype i8"
  # Thinking Machines' Inkling 2 Mini: IQR-V4 experts, int8 trunk, DFlash2
  # drafter, vision tower (14.4 GiB), one card. The card says up to 1M ctx,
  # but a 1M sequence's i8 KV alone is ~16 GiB (8 full-attn applications),
  # so 262144 like the rest; --max-model-len is the bound declare uses (the
  # container's --max-ctx 200000 only sized the convert), so this is free.
  # Upstream says serve it with the adaptive draft window at 7 spec tokens.
  [inkling-2-mini]="1|cmd|MAXLEN=262144 /opt/localllm/serve-radiance.sh inkling-2-mini-iq4r-v4.rad --max-num-seqs 8 --kv-cache-dtype i8 --num-speculative-tokens 7 --draft-window adaptive"
  # Recursive Flint 1.1 (39.8B-A2.5B) in IQ8R with incoai's DFlash2 drafter
  # merged in (38.69 GiB, Radiance PR #1441). Trained at block 8 (default depth
  # 7), which fans out across the 256 experts and runs slower than plain decode;
  # --num-speculative-tokens 3 hits ~220-239 tok/s on two R9700s (+49-75%).
  # Needs Radiance 2.12.0.
  [flint]="2|cmd|RAD_REPO=asf0/flint-1.1-IQ8R-DFlash2-rad MAXLEN=262144 /opt/localllm/serve-radiance.sh flint-1.1-iq8r-df2.rad --max-num-seqs 8 --kv-cache-dtype i8 --num-speculative-tokens 3"
  # Mistral 5 Nano (95B-A7B, NemoChonk-Nano-95B-A7B-Preview) in IQ8R-RTN trunk +
  # native OCP MXFP4 routed experts + coupled 2-bit MTP drafter + bf16 Pixtral
  # vision tower (55.16 GiB). The card's two-R9700 serve: expert_tiered with a
  # 6 GiB pinned host pool for overflow experts, vision tower and embeddings in
  # RAM, native 528-byte FP8 sparse MQA KV at 512K context (trained to 1M), spanned prefills, and
  # coupled traversal-verified adaptive-depth MTP drafting. Needs Radiance 2.11.0.
  [mistral-5-nano]="2|cmd|MAXLEN=524288 /opt/localllm/serve-radiance.sh mistral-5-nano-iq8r-rtn.rad --tp-wire exact --placement expert_tiered --host-pool-mib 6144 --kv-cache-dtype fp8 --vision-tower-placement ram --embedding-placement ram --max-num-seqs 8 --max-num-batched-tokens 4096 --prefill-span 4 --prefill-span-min 0 --prefill-span-pass step --prefill-span-first on --prefill-tail-snapshot off --checkpoint-dtype bf16 --num-speculative-tokens 7 --draft-coupling on --draft-verify traversal --draft-window fixed --draft-depth adaptive --draft-depth-stop 0.90 --draft-depth-lag 1 --draft-depth-load on --draft-depth-load-from 4 --draft-hybrid on"
  # MiniCPM5-15B-A2.5B (28 layers: dense L0 + 27 sigmoid-routed MoE layers,
  # 160 experts top-16 + shared expert, gated Q attention) in IQ8R with its
  # DSpark drafter merged in (14.98 GiB, Radiance PR #1424; needs Radiance
  # 2.12.0). Fits one R9700 at 512K context (~14 KiB/tok at i8 KV) with
  # --draft-window adaptive (~206 tok/s; switch to 2| for ~308 tok/s).
  [minicpm5]="1|cmd|RAD_REPO=- MAXLEN=524288 /opt/localllm/serve-radiance.sh minicpm5-15b-a2.5b-iq8r-dspark.rad --max-num-seqs 8 --kv-cache-dtype i8 --draft-window adaptive"
  # Meta Muse Glimmer 1.5 30B in IQ8R + DFlash2 assistant + bf16 ViT-G/14 vision
  # tower (34.04 GiB). 52 layers (39 SWA-2048 + 13 global NoPE), 32Q/2KV gated
  # attention, 262K context (trained to 1M) on two R9700s. Needs Radiance 2.12.0
  # (PR #1565: RDNA4 chaining, Glimmer 1.5 video pooling and chat parsing).
  [muse-glimmer-1.5]="2|cmd|RAD_REPO=Danielkgr/Muse-Glimmer-1.5-30B-IQ8R-Radiance MAXLEN=262144 /opt/localllm/serve-radiance.sh Muse-Glimmer-1.5-30B-IQ8R.rad --tp-wire exact --max-num-seqs 8 --max-num-batched-tokens 2048 --kv-cache-dtype i8 --num-speculative-tokens 15 --prefix-cache-mib 4096 --checkpoint-slots 32 --mm-max-patches 16384 --temp 1.0 --top-p 0.95 --top-k 64"
)

# Optional per-preset thinking/reasoning capabilities, published via /model/info:
#   "levels|default"
#   levels:  comma-separated levels from {off,minimal,low,medium,high,xhigh,max}
#   default: the model's default level (must be in levels; omit preset for non-thinking)
# Radiance maps reasoning_effort="none" to enable_thinking=false on templates
# that read enable_thinking, and passes "none"/"minimal" through on ladder
# templates (Inkling 2). A single non-off level (flint) means always-on reasoning.
declare -A PRESET_THINKING=(
  [qwen3.8-radiance]="off,low,medium,xhigh|xhigh"
  [qwen3.8-iq4r]="off,low,medium,xhigh|xhigh"
  [qwen3.8-flash-next]="off,low,medium,xhigh|xhigh"
  [qwen3.8-flash-next-uncensored]="off,low,medium,xhigh|xhigh"
  [gemma4-heretic]="off,high|high"
  [nanbeige4.3]="off,high|high"
  [nanbeige4.3-int4]="off,high|high"
  [qwen4-35b]="off,low,high,xhigh|high"
  [inkling-2-mini]="off,minimal,low,medium,high,xhigh|high"
  [flint]="high|high"
  [mistral-5-nano]="low,high,max|high"
  [minicpm5]="off,high|high"
  [muse-glimmer-1.5]="low,medium,high,xhigh|xhigh"
)

# Presets with a vision tower, published as supports_vision via /model/info.
declare -A PRESET_VISION=(
  [qwen3.8-radiance]=1
  [qwen3.8-iq4r]=1
  [qwen3.8-flash-next]=1
  [qwen3.8-flash-next-uncensored]=1
  [gemma4-heretic]=1
  [qwen4-35b]=1
  [inkling-2-mini]=1
  [mistral-5-nano]=1
  [muse-glimmer-1.5]=1
)

# preloaded by the pool at startup (space-separated preset names)
PRELOAD="mistral-5-nano"

usage() {
  echo "usage: $0                     apply config (all presets served on demand)"
  echo "       $0 download [preset]…  pre-fetch model files (no preset: all of them)"
  echo "       $0 remove <preset>     delete a preset's downloaded files"
  echo "       $0 prune [--yes]       delete downloaded .rads no preset names"
  echo "       $0 key add|rm <name>   issue (printed once) or revoke an API key"
  echo "       $0 key list            name every key"
  echo "presets: ${!PRESET[*]}"
  exit 1
}

# Radiance presets are cmd presets running serve-radiance.sh with exactly one
# .rad file, served from /opt/localllm/models; that file is the whole download
# to fetch, from the HF repo RAD_REPO=<owner/repo> in the cmd names, else the
# StillDeadcode repo named after the file (minus .rad).
RAD= RAD_REPO=  # out: the .rad name and its HF repo, set by is_radiance
is_radiance() { # <preset>: 0 = radiance (sets RAD, RAD_REPO), 1 = not one; dies on an ambiguous cmd
  local m cmd
  RAD= RAD_REPO=
  IFS='|' read -r _ m cmd <<<"${PRESET[$1]}"
  [[ "$m" == cmd && "$cmd" == *serve-radiance.sh* ]] || return 1
  RAD=$(grep -oE '[^ /]+\.rad\b' <<<"$cmd" | sort -u || true)
  [[ -n "$RAD" ]] || return 1
  [[ "$RAD" != *$'\n'* ]] \
    || { echo "$1: its cmd names more than one .rad; download/remove can't pick one" >&2
         exit 1; }
  RAD_REPO=$(sed -nE 's/^(.*[[:space:]])?RAD_REPO=([^[:space:]]+).*/\2/p' <<<"$cmd")
  RAD_REPO=${RAD_REPO:-StillDeadcode/${RAD%.rad}}
}

hf_fetch() { # <preset>
  if is_radiance "$1"; then
    # .rads land flat by file name, so two repos can't share one name
    local p rad=$RAD repo=$RAD_REPO
    for p in "${!PRESET[@]}"; do
      # the subshell first: a malformed other preset makes is_radiance exit,
      # and that's for its own download to report, not this one's
      if [[ "$p" != "$1" ]] && (is_radiance "$p") 2>/dev/null && is_radiance "$p" \
          && [[ "$RAD" == "$rad" && "$RAD_REPO" != "$repo" ]]; then
        echo "$1 and $p both name $rad, from $repo and $RAD_REPO; rename one" >&2
        exit 1
      fi
    done
    RAD=$rad RAD_REPO=$repo
    [[ "$RAD_REPO" == - ]] && { echo "skipping $1: $RAD is converted locally (see docs/presets.md)"; return 0; }
    install -d -o localllm -g localllm /opt/localllm/models
    sudo -u localllm env HF_TOKEN="${HF_TOKEN}" HF_XET_HIGH_PERFORMANCE=1 \
      /opt/localllm/venv/bin/hf download "$RAD_REPO" "$RAD" \
      --local-dir /opt/localllm/models
    manifest_add "$RAD" "$RAD_REPO"   # already local counts too: it backfills the record
    return
  fi
  IFS='|' read -r _ m _ <<<"${PRESET[$1]}"
  [[ "$m" == cmd ]] && { echo "skipping $1: custom engine manages its own files"; return 0; }
  local repo="${m%%:*}" tag="${m#*:}" inc=()
  # multimodal repos keep the vision tower in a separate mmproj gguf the tag filter would miss
  [[ "$tag" != "$m" ]] && inc=(--include "*${tag}*" --include "*mmproj*")
  sudo -u localllm env HF_TOKEN="${HF_TOKEN}" HF_XET_HIGH_PERFORMANCE=1 \
    HF_HUB_CACHE=/opt/localllm/.cache/huggingface/hub \
    /opt/localllm/venv/bin/hf download "$repo" "${inc[@]}"
}

# Which .rads `download` fetched, so `prune` can tell one from a build by hand:
# "<file> <repo>" a line in $MANIFEST. A file with no line is never deleted,
# only reported — a container converted here with rad-convert has no line.
MODELS=/opt/localllm/models
MANIFEST=$MODELS/.managed

manifest_write() { # stdin -> $MANIFEST, in one rename; stays localllm's
  local tmp
  [[ -d $MODELS ]] || return 0
  tmp=$(mktemp "$MODELS/.managed.XXXXXX")
  cat >"$tmp"
  chown localllm:localllm "$tmp"
  chmod 644 "$tmp"
  mv "$tmp" "$MANIFEST"
}

manifest_add() { # <file> <repo>
  { awk -v f="$1" '$1 != f' "$MANIFEST" 2>/dev/null || true
    printf '%s %s\n' "$1" "$2"; } | manifest_write
}

manifest_drop() { # <file>
  [[ -f $MANIFEST ]] || return 0
  awk -v f="$1" '$1 != f' "$MANIFEST" | manifest_write
}

prune_models() { # [--yes]: delete downloaded .rads no preset names; never a build by hand
  local p f repo
  local -A used=() rec=() stale=() manual=()
  local -a stale_list=() manual_list=()
  for p in "${!PRESET[@]}"; do
    if is_radiance "$p"; then used[$RAD]=$p; fi
  done
  if [[ -f $MANIFEST ]]; then
    while read -r f repo; do
      [[ -n ${f:-} && $f != \#* ]] || continue
      rec[$f]=${repo:--}
    done <"$MANIFEST"
  fi
  for f in "${!rec[@]}"; do
    [[ -n ${used[$f]:-} ]] && continue
    if [[ -f "$MODELS/$f" ]]; then stale[$f]=${rec[$f]}; fi
  done
  for f in "$MODELS"/*.rad; do
    [[ -e $f ]] || continue
    f=${f##*/}
    if [[ -z ${used[$f]:-} && -z ${rec[$f]:-} ]]; then manual[$f]=1; fi
  done
  mapfile -t stale_list < <(for f in "${!stale[@]}"; do echo "$f"; done | sort)
  mapfile -t manual_list < <(for f in "${!manual[@]}"; do echo "$f"; done | sort)
  echo "models: $MODELS (${#used[@]} .rad(s) named by a preset)"
  if ((${#stale_list[@]})); then
    echo "downloaded by setup.sh, no preset names them:"
    for f in "${stale_list[@]}"; do
      printf '  %6s  %s  (from %s)\n' "$(du -h "$MODELS/$f" | cut -f1)" "$f" "${stale[$f]}"
    done
  fi
  if ((${#manual_list[@]})); then
    echo "left alone, no download record (built by hand, or older than the record):"
    for f in "${manual_list[@]}"; do
      printf '  %6s  %s\n' "$(du -h "$MODELS/$f" | cut -f1)" "$f"
    done
  fi
  ((${#stale_list[@]})) || { echo "nothing to prune"; return 0; }
  [[ ${1:-} == --yes ]] || { echo "add --yes to delete those ${#stale_list[@]}"; return 0; }
  for f in "${stale_list[@]}"; do
    rm -f -- "$MODELS/$f"
    echo "removed $f"
  done
  for f in "${!rec[@]}"; do # drop the lines of what is gone now
    if [[ -f "$MODELS/$f" ]]; then printf '%s %s\n' "$f" "${rec[$f]}"; fi
  done | manifest_write
}

# API keys: /opt/localllm/keys, "name sha256" per line. Only the hash is kept,
# so a key is shown once, when issued. The pool checks the file every
# KEYS_RECHECK seconds (default 300), so a change needs no restart.
KEYS=/opt/localllm/keys

keys_save() { # stdin -> $KEYS, in one rename so the pool never reads half of it
  local tmp
  tmp=$(mktemp /opt/localllm/.keys.XXXXXX)
  cat >"$tmp"
  chown localllm:localllm "$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$KEYS"
}

key_recheck() { # how long the pool takes to see a change: KEYS_RECHECK, as words
  local s
  s=$(sed -n 's/^KEYS_RECHECK=//p' /opt/localllm/env 2>/dev/null | tail -1)
  s=${s//[\"\']/}  # systemd allows the value quoted
  s=${s:-300}
  if [[ ! $s =~ ^[0-9]+$ ]]; then echo "KEYS_RECHECK=$s"
  elif ((s % 60)); then echo "$s seconds"
  elif ((s == 60)); then echo "a minute"
  else echo "$((s / 60)) minutes"; fi
}

key_names() { awk '$1 !~ /^#/ && NF { print $1 }' "$KEYS" 2>/dev/null || true; }

key_add() { # <name>: prints the new key
  local key
  key="sk-$(openssl rand -hex 16)"
  { cat "$KEYS" 2>/dev/null || true
    echo "$1 $(printf '%s' "$key" | sha256sum | cut -d' ' -f1)"; } | keys_save
  echo "$key"
}

preset_thinking_json() { # <preset>: prints ', "thinking": {...}' or empty; exits 1 on invalid spec
  local spec="${PRESET_THINKING[$1]:-}"
  [[ -n $spec ]] || return 0
  local levels_csv def_level extra
  IFS='|' read -r levels_csv def_level extra <<<"$spec"
  if [[ -n $extra || -z $levels_csv || -z $def_level ]]; then
    echo "$1: PRESET_THINKING must be 'levels|default' (got '$spec')" >&2
    exit 1
  fi
  local -a lvls=()
  local -A seen=()
  local l json_lvls="" sep=""
  IFS=',' read -ra lvls <<<"$levels_csv"
  for l in "${lvls[@]}"; do
    case "$l" in
    off|minimal|low|medium|high|xhigh|max) ;;
    *)
      echo "$1: PRESET_THINKING invalid level '$l'" >&2
      exit 1
      ;;
    esac
    if [[ -n ${seen[$l]:-} ]]; then
      echo "$1: PRESET_THINKING duplicate level '$l'" >&2
      exit 1
    fi
    seen[$l]=1
    json_lvls+="$sep\"$l\""
    sep=", "
  done
  if [[ -z ${seen[$def_level]:-} ]]; then
    echo "$1: PRESET_THINKING default '$def_level' is not in '$levels_csv'" >&2
    exit 1
  fi
  printf ', "thinking": {"levels": [%s], "default": "%s"}' "$json_lvls" "$def_level"
}

validate_preset_thinking() {
  local name
  for name in "${!PRESET_THINKING[@]}"; do
    [[ -n ${PRESET[$name]:-} ]] || {
      echo "PRESET_THINKING names unknown preset '$name'" >&2
      exit 1
    }
    preset_thinking_json "$name" >/dev/null
  done
}

preset_vision_json() { # <preset>: prints ', "vision": true' or empty
  [[ -n ${PRESET_VISION[$1]:-} ]] && printf ', "vision": true' || true
}

validate_preset_vision() {
  local name
  for name in "${!PRESET_VISION[@]}"; do
    [[ -n ${PRESET[$name]:-} ]] || {
      echo "PRESET_VISION names unknown preset '$name'" >&2
      exit 1
    }
  done
}

case "${1:-apply}" in
key)
  id localllm &>/dev/null || { echo "run $0 first: no localllm user yet"; exit 1; }
  case "${2:-}:$#" in
  add:3)
    [[ $3 =~ ^[A-Za-z0-9_.@-]+$ ]] || { echo "key name: letters, digits, _ . @ -"; exit 1; }
    key_names | grep -qxF "$3" && { echo "$3 already has a key; rm it first"; exit 1; }
    echo "$3: $(key_add "$3")"
    echo "(shown once: only its hash is stored; works within $(key_recheck))"
    ;;
  rm:3)
    key_names | grep -qxF "$3" || { echo "no key named $3"; exit 1; }
    awk -v n="$3" '$1 != n' "$KEYS" | keys_save
    echo "revoked $3 (applies within $(key_recheck))"
    ;;
  list:2) key_names ;;
  *) usage ;;
  esac
  exit 0
  ;;
apply) [[ $# -eq 0 ]] || usage ;;
download)
  shift
  [[ $# -ge 1 ]] || set -- "${!PRESET[@]}"   # no presets named: download them all
  for p in "$@"; do [[ -n "${PRESET[$p]:-}" ]] || { echo "unknown preset: $p"; usage; }; done
  source /opt/localllm/env
  for p in "$@"; do hf_fetch "$p"; done
  exit 0
  ;;
remove)
  [[ $# -eq 2 && -n "${PRESET[$2]:-}" ]] || usage
  IFS='|' read -r _ m _ <<<"${PRESET[$2]}"
  if is_radiance "$2"; then
    for p in "${!PRESET[@]}"; do # don't unlink a .rad another preset still names
      if [[ "$p" != "$2" && ${PRESET[$p]} =~ (^|[[:space:]/])"$RAD"([[:space:]]|$) ]]; then
        echo "$RAD is still used by $p; left it in place"; exit 1
      fi
    done
    rm -f "/opt/localllm/models/$RAD"
    manifest_drop "$RAD"
    echo "removed $2's /opt/localllm/models/$RAD"
    [[ "$RAD_REPO" == - ]] && echo "it was converted locally: download can't bring it back, the one in docs/presets.md can"
    echo "still yours to delete: the $2 entry in PRESET (and PRELOAD if listed)"
    exit 0
  fi
  [[ "$m" == cmd ]] && { echo "$2 is a custom engine; remove its files where it keeps them"; exit 1; }
  repo="${m%%:*}" tag="${m#*:}"
  dir="/opt/localllm/.cache/huggingface/hub/models--${repo//\//--}"
  if [[ "$tag" == "$m" ]]; then
    rm -rf "$dir"   # untagged preset owns the whole repo
  else
    # tagged: delete only this quant's files (blob + symlink); other presets
    # sharing the repo (and the mmproj) stay intact
    for f in "$dir"/snapshots/*/*"$tag"*; do
      [[ -e "$f" ]] || continue
      rm -f "$(realpath "$f")" "$f"
    done
  fi
  du -sh "$dir" 2>/dev/null || echo "repo fully removed"
  exit 0
  ;;
prune)
  [[ $# -eq 1 || ( $# -eq 2 && $2 == --yes ) ]] || usage
  prune_models "${2:-}"
  exit 0
  ;;
*) usage ;;
esac

# llama-server runs from the ggml-org ROCm image (pinned in serve-llama.sh)
LLAMA_BIN=/opt/localllm/serve-llama.sh
[[ -f "$(dirname "$0")/pool/pool.py" ]] || { echo "pool/pool.py not found next to $0"; exit 1; }

# ---------- one-time provisioning (idempotent, skipped when done) ----------
id localllm &>/dev/null || useradd -r -m -d /opt/localllm -s "$(command -v nologin)" localllm
usermod -aG render,video localllm
# every preset runs its container under rootless podman as this user: no daemon,
# no root-equivalent docker group, and what a container writes stays localllm-owned.
# It needs its own subuid/subgid range (placed after every existing one) and a
# lingering user manager for /run/user/<uid>.
for c in podman crun; do
  command -v "$c" >/dev/null || echo "warning: $c not found; every preset needs it (pacman -S $c)"
done
id -nG localllm | grep -qw docker && gpasswd -d localllm docker
for f in subuid subgid; do # podman needs both; check each on its own
  grep -q '^localllm:' "/etc/$f" 2>/dev/null && continue
  sub=$({ cat /etc/subuid /etc/subgid 2>/dev/null || true; } |
    awk -F: '$2+$3>m{m=$2+$3} END{print (m>100000?m:100000)}')
  usermod "--add-${f}s" "$sub-$((sub + 65535))" localllm
done
loginctl enable-linger localllm
# docker resolves a short image name (radiance's stilldeadcode/radiance) to
# Docker Hub; podman only does with a search registry set. Per-user drop-in, so
# the host's own registries.conf stays as it is.
mkdir -p /opt/localllm/.config/containers/registries.conf.d
echo 'unqualified-search-registries = ["docker.io"]' \
  >/opt/localllm/.config/containers/registries.conf.d/50-dockerhub.conf
# Make a container's output and lifetime belong to localllm.service: the
# passthrough log driver writes it straight to the pool's stdout, and without a
# cgroup of its own it stays in the unit's cgroup (journald files lines by the
# writer's cgroup, and stopping the unit stops it). Costs: no `podman logs`, no
# `podman run -d`, no per-container limits. runc can't go cgroup-less; crun can.
mkdir -p /opt/localllm/.config/containers/containers.conf.d
printf '[containers]\nlog_driver = "passthrough"\n' \
  >/opt/localllm/.config/containers/containers.conf.d/50-logs.conf
printf '[containers]\ncgroups = "disabled"\n[engine]\nruntime = "crun"\n' \
  >/opt/localllm/.config/containers/containers.conf.d/50-cgroups.conf
[[ -x /opt/localllm/venv/bin/uvicorn ]] || {
  [[ -d /opt/localllm/venv ]] || python3 -m venv /opt/localllm/venv
  /opt/localllm/venv/bin/pip install -q --upgrade pip -r "$(dirname "$0")/pool/requirements.txt"
}
[[ -x /opt/localllm/venv/bin/hf ]] \
  || /opt/localllm/venv/bin/pip install -q 'huggingface_hub[hf_xet]'
touch /opt/localllm/env
# A fresh install's first key is named after whoever ran sudo.
first_key= first_name="${SUDO_USER:-$USER}"
[[ -n "$(key_names)" ]] || first_key=$(key_add "$first_name")
grep -q '^HF_TOKEN=' /opt/localllm/env \
  || echo "HF_TOKEN=${HF_TOKEN:?no HF_TOKEN stored yet - run as HF_TOKEN=hf_xxx $0}" >>/opt/localllm/env
chmod 600 /opt/localllm/env

# ---------- pool config: every preset, placed on demand ----------
validate_preset_thinking
validate_preset_vision
{
  echo '{'
  echo "  \"llama_bin\": \"${LLAMA_BIN}\","
  echo "  \"gpus\": [$(IFS=,; echo "${GPUS[*]}")],"
  printf '  "preload": [%s],\n' \
    "$(sep=""; for p in $PRELOAD; do printf '%s"%s"' "$sep" "$p"; sep=", "; done)"
  echo '  "presets": {'
  sep=""
  for name in "${!PRESET[@]}"; do
    IFS='|' read -r ngpus model args <<<"${PRESET[$name]}"
    [[ "$ngpus" =~ ^[12]$ ]] || { echo "preset $name: bad gpu count '$ngpus'"; exit 1; }
    thinking_json=$(preset_thinking_json "$name")
    vision_json=$(preset_vision_json "$name")
    if [[ "$model" == cmd ]]; then
      printf '%s    "%s": {"cmd": "%s", "gpus": %d%s%s}' "$sep" "$name" "$args" "$ngpus" "$thinking_json" "$vision_json"
    else
      printf '%s    "%s": {"hf": "%s", "gpus": %d, "args": "%s"%s%s}' \
        "$sep" "$name" "$model" "$ngpus" "$args" "$thinking_json" "$vision_json"
    fi
    sep=$',\n'
  done
  printf '\n  }\n}\n'
} >/opt/localllm/pool.json
install -m 644 "$(dirname "$0")/pool/pool.py" /opt/localllm/pool.py
install -m 755 "$(dirname "$0")/pool/serve-radiance.sh" /opt/localllm/serve-radiance.sh
install -m 755 "$(dirname "$0")/pool/serve-llama.sh" /opt/localllm/serve-llama.sh

# not podman's storage: its image layers are owned by localllm's subuids
find /opt/localllm -path /opt/localllm/.local/share/containers -prune \
  -o -exec chown -h localllm:localllm {} +
chmod 600 /opt/localllm/env

# ---------- systemd units ----------
systemctl stop localllm 2>/dev/null || true

uid=$(id -u localllm)
cat >/etc/systemd/system/localllm.service <<EOF
[Unit]
Description=localllm GPU pool server
# rootless podman wants the user's runtime dir and systemd bus
Wants=user@$uid.service
After=user@$uid.service

[Service]
User=localllm
EnvironmentFile=/opt/localllm/env
Environment=XDG_RUNTIME_DIR=/run/user/$uid
WorkingDirectory=/opt/localllm
ExecStart=/opt/localllm/venv/bin/python /opt/localllm/pool.py
Restart=on-failure
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now localllm

echo
echo "Pool up. All presets are live model names on :4000; first request to a"
echo "preset loads it (downloads it too, if you skipped '$0 download <preset>')."
if [[ -n $first_key ]]; then
  echo "API key ($first_name, shown once): $first_key"
else
  echo "API keys ($0 key add|rm|list):"
  key_names | sed 's/^/  /'
fi
echo "Loaded models: curl -s localhost:4000/health | python3 -m json.tool"
