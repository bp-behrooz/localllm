# Preset notes

Per-model notes for the presets in `setup.sh`'s `PRESET` table. The format
itself is in the [README](../README.md#presets).

## The radiance presets

All presets run on the
[radiance](https://codeberg.org/StillDeadcode/radiance) engine, C++/HIP with
RDNA4 kernels and speculative decoding:

- `qwen4-35b` (preloaded): Qwen4-35B-A3B in IQ8R-RTN (data-free RTN int8 with
  scale search, Hadamard-rotated; 54.19 GiB incl. the bf16 vision tower and the
  19.07 GiB PLE n-gram table) with incoai's DFlash2 block-diffusion drafter
  merged into the one container (`qwen4-35b-a3b-iq8r-df2-1215.rad`). The same
  `qwen4exp` architecture as Flash-Next, but the weights fit both 32 GB cards
  without a host pool. 16 sequences on the `i8` KV pool and 32 checkpoint slots
  in pinned host memory (the card's two-R9700 serve), at 512K context rather
  than the card's 200K: it's trained up to 1M, and only 10 of the 40 layers
  keep full-attention KV (~10 KiB a token at i8), so a full-length sequence is
  ~5 GiB across the pair, ~2.8 GiB a card beside ~17.5 GiB of weights. The
  repo is named `-rtn` after the recipe while the file is `-df2` after the
  drafter merge, so the preset names it with `RAD_REPO`. Needs Radiance 2.5.0,
  which added the model.
- `qwen3.8-flash-next`: Qwen3.8-Flash-Next in IQR-V4 (int8 shared
  path, IQ4R-V4 routed experts, vocabulary-weighted head; 113.3 GiB), 256K
  context. The experts that don't fit VRAM stream from a pinned host pool
  (`--host-pool-mib 24576` total across both GPUs, so 12 GiB per card), and idle
  sessions move to RAM (up to 4 GiB). The 47.7 GiB n-gram table is read from the
  `.rad` on disk (`--ngram-placement disk`) instead of the locked RAM copy
  `auto` would make on a roomy host: ~48 GiB less RAM held, a few percent of
  speed on a local NVMe (rows come through a small row cache, prefetched a
  step ahead). Needs a local O_DIRECT filesystem under the models dir; on
  btrfs, store the `.rad` uncompressed (`chattr +C`). Sized for 2× 32 GB cards
  and the 114 GiB model on the `/opt` disk.
- `qwen3.8-flash-next-uncensored`: the same Qwen3.8-Flash-Next in IQR-V4 as an
  uncensored fine-tune ([`StillDeadcode/qwen3.8-next-flash-uncensored-iqr-v4`](https://huggingface.co/StillDeadcode/qwen3.8-next-flash-uncensored-iqr-v4)),
  same size and engine flags, so it needs another 114 GiB on the `/opt` disk to
  sit next to `qwen3.8-flash-next`. Not preloaded; both cards, first request
  pays the cold start.
- `qwen3.8-radiance`: Qwen3.8-27B in IQ8R (Hadamard-rotated int8, 28.8 GiB,
  KL 0.00039 vs 0.00363 for block FP8) with its DFlash2 drafter, 256K context.
- `qwen3.8-iq4r`: Qwen3.8-27B in IQR-V4 (`qwen3.8-27b-iq4r-l-v4.rad`, 17.4 GiB,
  4.79 bits a weight): every trunk linear rotated by a 128-wide Hadamard and
  fitted by GPTQ against calibration Hessians, with a vocabulary-weighted head
  and its DFlash2 drafter and vision tower merged in. One card, up to 8
  sequences sharing the `i8` KV pool (~380K tokens on one 32 GB card). KL
  0.00297 and 98.07% top-1 against the bf16 model.
- `gemma4-heretic`: Gemma 4 31B heretic-ara (refusals removed) with a GPTQ
  int4 trunk, int8 activations and MTP, 256K context at 8 sequences
  (upstream's flags at the trained context: the card measures a 1M-token
  KV pool on 2 cards at 8 sequences, so ~4 full-length ones at once).
- `nanbeige4.3` and `nanbeige4.3-int4`: Nanbeige4.3-33B (a 52-layer
  Llama-shaped dense model with 56 query heads over 8 KV heads at `head_dim`
  128, GQA 7) with `ProCreations/Nanbeige4.3-33B-DFlash2` merged in, served
  natively by `arch/llama_fp8` + `libr4d`'s `gqa7` paged attention (needs
  Radiance 2.9.0). Both are
  [converted locally](#converting-nanbeige43): `nanbeige4.3` is IQ8R + DFlash2
  (`nanbeige4.3-33b-iq8r-df2.rad`, ~34 GiB, ~43–80 tok/s on 2 GPUs), and
  `nanbeige4.3-int4` is 4-bit `w4nl` IQR + DFlash2
  (`nanbeige4.3-33b-w4nl-df2.rad`, ~20 GiB, ~55–110 tok/s on 2 GPUs at 262K
  context; also fits 1 GPU at `MAXLEN=131072`, ~32–63 tok/s, if changed to
  `1|`).
- `inkling-2-mini`: Thinking Machines' Inkling 2 Mini (a 24-layer loop run
  three passes, 128 sigmoid-routed experts top-8) in IQR-V4 with incoai's
  DFlash2 drafter and the bf16 vision tower (`inkling-2-mini-iq4r-v4.rad`,
  14.43 GiB; KL 0.00663, 97.60% top-1 against the release). One card, text and
  images, up to 8 sequences on the `i8` KV pool. The model card says up to
  1M context, but one 1M sequence's `i8` KV alone is ~16 GiB (8 full-attention
  applications × 8 KV heads × 128 × 2), which with the weights fills a 32 GB
  card; 256K like the rest leaves room for several. The serve-time
  `--max-model-len` is the bound the engine declares at (the container's
  `--max-ctx 200000` only sized the conversion's declare), so raising it later
  is just a preset edit. Served with `--draft-window adaptive --num-speculative-tokens 7`,
  as upstream recommends. Needs Radiance 2.3.0, which added the model.
- `flint`: Recursive Flint 1.1 (`RecursiveSI/flint-v1.1`, 39.8B total / ~2.5B
  active: 2 dense layers + 47 sigmoid-routed MoE layers with 256 experts top-6,
  sink attention, 35 sliding layers at window 513 and 14 full NoPE layers) in
  IQ8R with `incoai/Flint-DFlash2` merged in (`asf0/flint-1.1-IQ8R-DFlash2-rad`,
  `flint-1.1-iq8r-df2.rad`, 38.69 GiB, Radiance PR #1441), 2 GPUs, 256K context,
  up to 8 sequences on `i8` KV. Served with `--num-speculative-tokens 3`
  (~220–239 tok/s on two R9700s vs ~133 tok/s without DFlash2 and ~117–126 tok/s
  at the drafter's default depth 7, where an 8-row verify fans out across all
  256 experts). Always-on reasoning (`high`). Needs Radiance 2.12.0.
- `mistral-5-nano`: Mistral 5 Nano (95B-A7B, `NemoChonk-Nano-95B-A7B-Preview`)
  in IQ8R-RTN (`mistral-5-nano-iq8r-rtn.rad`, 55.16 GiB: Hadamard-rotated int8
  trunk and MTP linears, unrotated int8 `lm_head`, native OCP MXFP4 routed
  experts, coupled 2-bit MTP draft head, bf16 Pixtral vision tower). Two cards
  with `expert_tiered` placement and a 6 GiB pinned host pool (`--host-pool-mib
  6144`) for overflow experts, vision tower and embeddings in RAM, native
  528-byte FP8 KV cache (`--kv-cache-dtype fp8`) at 512K context (trained to 1M) and up to 8
  sequences, spanned prefills (`--prefill-span 4`, `bf16` checkpoints), and
  coupled traversal-verified adaptive-depth MTP drafting (`--num-speculative-tokens
  7`, `--draft-hybrid on`). Reasoning effort is `low`, `high` (default), or `max`
  (no off level). Needs Radiance 2.11.0.
- `minicpm5`: MiniCPM5-15B-A2.5B (`openbmb/MiniCPM5-15B-A2.5B`) with
  `openbmb/MiniCPM5-15B-A2.5B-DSpark` merged in, served by `arch/minicpm5moe`
  (28 layers: dense L0 + 27 sigmoid-routed 160-expert top-16 MoE layers +
  ungated shared expert, 32Q/2KV gated attention without QK norm; Radiance PR
  #1424, needs Radiance 2.12.0). [Converted locally](#converting-minicpm5) in
  IQ8R + DSpark (`minicpm5-15b-a2.5b-iq8r-dspark.rad`, 14.98 GiB, ~206 tok/s on
  1 R9700 or ~308 tok/s if changed to `2|`), 512K native context at `i8` KV
  (~14 KiB/tok), up to 8 sequences, served with `--draft-window adaptive`.
- `muse-glimmer-1.5`: Meta Muse Glimmer 1.5 30B
  (`meta-models/Muse-Glimmer-1.5-30B` + `meta-models/Muse-Glimmer-1.5-30B-assistant`)
  via `Danielkgr/Muse-Glimmer-1.5-30B-IQ8R-Radiance`
  (`Muse-Glimmer-1.5-30B-IQ8R.rad`, 34.04 GiB: IQ8R trunk, unrotated int8
  `lm_head`, IQ8R DFlash2 drafter with u2 head, bf16 ViT-G/14 vision tower; KL
  0.01616, 97.67% top-1; can also be converted locally with Radiance 2.12.0's
  `museglimmer-1.5-30b-iq8r.recipe`). 52 layers (39 SWA-2048 + 13 global NoPE),
  32Q/2KV gated attention, 2 GPUs, 262K context (trained to 1M), up to 8
  sequences, `--num-speculative-tokens 15`, `--mm-max-patches 16384`,
  `temp=1.0`, `top-p=0.95`, `top-k=64`. Reasoning effort is `low`, `medium`,
  `high`, or `xhigh` (default `xhigh`, no off level). Needs Radiance 2.12.0
  (PR #1565: RDNA4 chaining, Glimmer 1.5 video spatial pooling, chat parsing,
  and Jinja `sameas`).

A preset whose `.rad` isn't in a `StillDeadcode/<name>` repo names its repo
with `RAD_REPO=<owner/repo>` in the cmd, as `gemma4-heretic` does;
`RAD_REPO=-` marks one converted locally, which `download` skips.

### Install

They're `cmd` presets: `setup.sh` installs their launcher
(`/opt/localllm/serve-radiance.sh <model.rad> [engine flags]`); the image and
models are a one-time manual install, as the `localllm` user. Run `setup.sh`
first, as it gives `localllm` the subuid range and lingering user manager
rootless podman needs:

```bash
sudo pacman -S podman crun
sudo ./setup.sh
(cd /opt/localllm && sudo -u localllm env HOME=/opt/localllm XDG_RUNTIME_DIR=/run/user/$(id -u localllm) \
  podman pull docker.io/stilldeadcode/radiance@sha256:0e00ca2f8243da7e35f79df0eb0a57f76e0d1370034456f96bfada9d5ca0c328)
sudo ./setup.sh download qwen4-35b qwen3.8-flash-next qwen3.8-radiance gemma4-heretic   # 54 + 114 + 29 + 20 GiB
sudo systemctl restart localllm
```

`download` and `remove` fetch and delete a preset's `.rad`. Skip a model you
don't want, and delete its preset from the table (and `PRELOAD`). Cold start is slower than a llama-server preset: engine init plus
loading the model, several minutes for Flash-Next.

`prune` deletes what `download` fetched that no preset names any more, and
only that: every fetch is recorded in `models/.managed`, so a `.rad` built
here with `rad-convert` — or one old enough to predate the record — has no
line and is never removed, only listed. It prints the plan and deletes
nothing until `--yes`. Re-running `download` on a preset that is already
local records it, which backfills the record.

`serve-radiance.sh` pins the image by digest, and the comment beside the pin
names its release. Radiance releases rename and drop engine flags, so move
that pin and the presets' flags together. Its ROCm 10.1 userspace needs an
amdgpu driver of interface 3.64 or later (Linux 6.16+): on an older kernel it
starts, but without GPU virtual memory, so Flash-Next's KV cache can't lend
VRAM to the experts.

### Converting nanbeige4.3

Both `nanbeige4.3` (`nanbeige4.3-33b-iq8r-df2.rad`, ~34 GiB) and `nanbeige4.3-int4`
(`nanbeige4.3-33b-w4nl-df2.rad`, ~20 GiB) are converted from the official bf16
checkpoint (`Nanbeige/Nanbeige4.3-33B`) with `ProCreations/Nanbeige4.3-33B-DFlash2`
merged in (needs Radiance 2.9.0):

```bash
SRC=/opt/localllm/hf-src; sudo install -d -o localllm -g localllm $SRC
for r in Nanbeige/Nanbeige4.3-33B ProCreations/Nanbeige4.3-33B-DFlash2; do
  sudo -u localllm bash -c 'source /opt/localllm/env && HF_TOKEN=$HF_TOKEN HF_XET_HIGH_PERFORMANCE=1 \
    /opt/localllm/venv/bin/hf download "$1" --local-dir "$2"' _ "$r" "$SRC/$r"
done

# 1. IQ8R + DFlash2 (~34 GiB, 2 GPUs, ~43-80 tok/s):
(cd /opt/localllm && sudo -u localllm env HOME=/opt/localllm XDG_RUNTIME_DIR=/run/user/$(id -u localllm) \
  podman run --rm --log-driver k8s-file \
    -v $SRC:/src:ro -v /opt/localllm/models:/models --entrypoint rad-convert \
    docker.io/stilldeadcode/radiance@sha256:0e00ca2f8243da7e35f79df0eb0a57f76e0d1370034456f96bfada9d5ca0c328 \
    /src/Nanbeige/Nanbeige4.3-33B \
    --draft-model /src/ProCreations/Nanbeige4.3-33B-DFlash2 \
    --recipe /opt/radiance/share/radiance/recipes/nanbeige4.3-33b-iq8r-df2.recipe \
    -o /models/nanbeige4.3-33b-iq8r-df2.rad)

# 2. 4-bit w4nl IQR + DFlash2 (~20 GiB, 2 GPUs at 262K / ~55-110 tok/s, or 1 GPU at 131K / ~32-63 tok/s):
(cd /opt/localllm && sudo -u localllm env HOME=/opt/localllm XDG_RUNTIME_DIR=/run/user/$(id -u localllm) \
  podman run --rm --log-driver k8s-file \
    -v $SRC:/src:ro -v /opt/localllm/models:/models --entrypoint rad-convert \
    docker.io/stilldeadcode/radiance@sha256:0e00ca2f8243da7e35f79df0eb0a57f76e0d1370034456f96bfada9d5ca0c328 \
    /src/Nanbeige/Nanbeige4.3-33B \
    --draft-model /src/ProCreations/Nanbeige4.3-33B-DFlash2 \
    --recipe /opt/radiance/share/radiance/recipes/nanbeige4.3-33b-w4nl-df2.recipe \
    -o /models/nanbeige4.3-33b-w4nl-df2.rad)
sudo rm -rf $SRC   # once the .rads serve well
```

### Converting minicpm5

`minicpm5` (`minicpm5-15b-a2.5b-iq8r-dspark.rad`, 14.98 GiB) is converted from
the official bf16 checkpoint (`openbmb/MiniCPM5-15B-A2.5B`) with
`openbmb/MiniCPM5-15B-A2.5B-DSpark` merged in (needs Radiance 2.12.0):

```bash
SRC=/opt/localllm/hf-src; sudo install -d -o localllm -g localllm $SRC
for r in openbmb/MiniCPM5-15B-A2.5B openbmb/MiniCPM5-15B-A2.5B-DSpark; do
  sudo -u localllm bash -c 'source /opt/localllm/env && HF_TOKEN=$HF_TOKEN HF_XET_HIGH_PERFORMANCE=1 \
    /opt/localllm/venv/bin/hf download "$1" --local-dir "$2"' _ "$r" "$SRC/$r"
done

# IQ8R + DSpark (14.98 GiB, 1 GPU at 512K / ~206 tok/s, or 2 GPUs / ~308 tok/s):
(cd /opt/localllm && sudo -u localllm env HOME=/opt/localllm XDG_RUNTIME_DIR=/run/user/$(id -u localllm) \
  podman run --rm --log-driver k8s-file \
    -v $SRC:/src:ro -v /opt/localllm/models:/models --entrypoint rad-convert \
    docker.io/stilldeadcode/radiance@sha256:0e00ca2f8243da7e35f79df0eb0a57f76e0d1370034456f96bfada9d5ca0c328 \
    /src/openbmb/MiniCPM5-15B-A2.5B \
    --draft-model /src/openbmb/MiniCPM5-15B-A2.5B-DSpark \
    --recipe /opt/radiance/share/radiance/recipes/minicpm5-15b-a2.5b-iq8r.recipe \
    -o /models/minicpm5-15b-a2.5b-iq8r-dspark.rad)
sudo rm -rf $SRC   # once the .rad serves well
```
