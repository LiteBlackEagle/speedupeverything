# SpeedUpEverything

**An extreme bare-metal acceleration skill and engineering methodology for running any AI model or compute pipeline directly on raw binary weights and hardware primitives.**

Every AI checkpoint (`.safetensors`, `.gguf`, `.bin`) is fundamentally a binary tensor archive paired with a deterministic mathematical graph. `speedupeverything` eliminates Python, PyTorch, ComfyUI, and framework abstraction tax by pairing strict math parity with raw hardware execution across GPU, CPU, and browser targets.

## Core Capabilities

- **Zero-Dependency Binary Execution**: Parse raw tensor headers, offsets, and quantization scales directly. Compile wrappers in memory (`.bat` + in-memory C#/PTX on Windows, `.sh`/ELF64 on Linux, single-file `.html` WebGPU/WASM on Web) with zero stray build artifacts (`.exe`, `.obj`, `.asm`, `.bin`).
- **Math Parity First**: Audit Regular Hadamard ($H_4^{\otimes 4}/16$) vs Sylvester FWHT ($H_2^{\otimes 8}/16$), quantization rounding bounds (`[-127, 127]` vs `[-128, 127]`), activation conventions (SiLU vs SiTU), and 2D/3D RoPE layouts before fusing kernels.
- **Multi-Tier Hardware Cascade**: Auto-detect devices and VRAM budgets at runtime (`Vendor DLLs -> Raw CUDA PTX Tensor Cores -> OpenCL/Vulkan/WebGPU -> AVX2/Q15/SIMD128 CPU`) with automatic OOM protection and feathered tiled decoding.
- **Singularity Optimization Ladder**:
  - 100% GPU-resident forward passes with zero inter-layer CPU synchronization.
  - Tiled INT8 IMMA (`m16n8k32`) and FP16 HMMA (`m16n8k16`) with `cp.async` double buffering.
  - Mixed-precision SageAttention (INT8 $QK^T$ + FP16-accum $PV$ with `log2` scaling) for consumer GPUs.
  - Register-resident recurrences for Linear-Attention / Gated DeltaNet / SSM layers.
  - Shared Primary CUDA Context + unified activation arena + per-layer VRAM blocks (avoiding Windows WDDM >4 GB silent paging) + 3-Stage Ring Async DMA + `PinTail`.
  - CPU bare-metal tactics: Q15 (`int16`) AVX2 dot kernels, L3 victim cache pinning (`prefetcht0`/`prefetchnta`), Transparent Hugepages, and CCX core pinning.

## Repository Layout

```text
speedupeverything/
├── README.md
├── SKILL.md
└── references/
    ├── microarch-and-kernel-playbook.md
    └── pipeline-and-portability-spec.md
```

Drop SKILL.md and references/ into your agent's skills directory (Claude Code, Antigravity, Gemini Skills, Cursor, etc.) and prompt:
```text
"Use the speedupeverything skill to build a zero-Python, clean-directory 4-node bare-metal inference pipeline for <model>.safetensors with Tensor Core PTX, VRAM-safe adaptive tiling, and unified logging."
```

```text
============================================================================
[PIPELINE][DONE ] Run #1 | Total: 6.78s (Node1=1.83s | Node2=4.34s | Node3=0.58s)
[PIPELINE][OUT  ] Image: moss_out.png (2,217,311 bytes) | Unified Log: pipeline.log
============================================================================

============================================================================
  MOSS-IMAGE 1024x1024 EXTREME v6 PIPELINE  [Run #2]
  Latent : 1x128x64x64 | Steps: 4 | Seed: random | PersistVRAM: 1 | Enhance: OFF
  Engine : Auto 100% GPU Qwen-v6 / cuBLAS INT8 / SageAttn-v5 / cuDNN9 -> OpenCL -> CPU
============================================================================
...
============================================================================
[PIPELINE][DONE ] Run #2 | Total: 3.44s (Node1=0.00s | Node2=3.07s | Node3=0.36s)
[PIPELINE][OUT  ] Image: moss_out.png (2,248,671 bytes) | Unified Log: pipeline.log
============================================================================
...
============================================================================
[PIPELINE][DONE ] Run #3 | Total: 3.43s (Node1=0.00s | Node2=3.03s | Node3=0.36s)
[PIPELINE][OUT  ] Image: moss_out.png (2,145,276 bytes) | Unified Log: pipeline.log
============================================================================
...
============================================================================
[PIPELINE][DONE ] Run #4 | Total: 3.46s (Node1=0.00s | Node2=3.10s | Node3=0.35s)
[PIPELINE][OUT  ] Image: moss_out.png (2,146,556 bytes) | Unified Log: pipeline.log
============================================================================
...
============================================================================
[PIPELINE][DONE ] Run #5 | Total: 3.43s (Node1=0.00s | Node2=3.07s | Node3=0.35s)
[PIPELINE][OUT  ] Image: moss_out.png (2,231,014 bytes) | Unified Log: pipeline.log
============================================================================
...

[PIPELINE][BOOT ] Pre-compiling 3 node engines in memory (once per session)...
[PIPELINE][BOOT ] Ready in 1.20s (subsequent runs have 0.00s startup overhead!)

============================================================================
  MOSS-IMAGE 1024x1024 EXTREME v6 PIPELINE  [Run #1]
  Latent : 1x128x64x64 | Steps: 4 | Seed: random | PersistVRAM: 1 | Enhance: OFF
  Engine : Auto 100% GPU Qwen-v6 / cuBLAS INT8 / SageAttn-v5 / cuDNN9 -> OpenCL -> CPU
============================================================================
Enter prompt (paste multiline/spaces OK | 'empty' = uncond | 'exit' = quit): Cinematic wide shot of a rainy Cyberpunk Night City street in Tokyo at midnight, wet black asphalt reflecting vibrant pink and cyan neon signs, a lone figure walking away holding a clear transparent umbrella, dense atmospheric mist and volumetric fog, intricate futuristic architecture, puddles, photorealistic, 8k, ultra-detailed, sharp focus.
============================================================================
[PIPELINE][TURN ] Run #1 | Timestamp: 2026-11-28 18:37:31
[PIPELINE][CFG  ] Resolution: 1024x1024 | Latent: [1,128,64,64] | Steps: 4 | Seed: random
[PIPELINE][HOST ] OS: Microsoft Windows NT 10.0.26200.0 | CPU: 12 logical cores | Dir: F:\ZASI5\New folder (3)
[PIPELINE][INP  ] Mode: TEXT-COND | Enhanced: OFF | Length: 344 chars | Lines: 1
[PIPELINE][TEXT ] --- PROMPT BEGIN ---
Cinematic wide shot of a rainy Cyberpunk Night City street in Tokyo at midnight, wet black asphalt reflecting vibrant pink and cyan neon signs, a lone figure walking away holding a clear transparent umbrella, dense atmospheric mist and volumetric fog, intricate futuristic architecture, puddles, photorealistic, 8k, ultra-detailed, sharp focus.
[PIPELINE][TEXT ] --- PROMPT END ---
============================================================================
[000.001s][QWEN][INIT ] ================================================================
[000.001s][QWEN][INIT ] NODE 1: QWEN3.5-9B W4A8 32-LAYER TEXT ENCODER (EXTREME v6)
[000.002s][QWEN][INIT ] WorkDir : F:\ZASI5\New folder (3)
[000.002s][QWEN][INIT ] Prompt  : (344 chars, 1 line(s)) "Cinematic wide shot of a rainy Cyberpunk Night City street in Tokyo at midnight, wet black asphalt reflecting vibrant pink and cyan neon sig..."
[000.002s][QWEN][INIT ] ================================================================
[000.008s][QWEN][TOK  ] Loading BPE tokenizer from cache: C:\Users\...\AppData\Local\MOSS_Pipeline\qwen_tokenizer.json
[000.727s][QWEN][TOK  ] BPE vocabulary loaded (248044 tokens, 247587 merges) in 719 ms
[000.737s][QWEN][TOK  ] Encoded 80 tokens (first 12: [248045, 846, 198, 34, 258, 11890, 6669, 6349, 314, 264, 60643, 32499])
[000.751s][QWEN][MMAP ] Parsed 1579 tensors from safetensors header (dataStart=199352)
[000.854s][QWEN][AUTO ] Detected CUDA GPU: NVIDIA GeForce RTX 3070 (sm_86) | Free=7114 MiB / Total=8191 MiB | SafeAvail=6858 MiB
[000.941s][QWEN][GPU  ] CUDA EXTREME v6 ACTIVE (W4->FP16 cublas64_13.dll + 100% GPU GDN/GQA/FWHT + 3-Slot Async DMA + SharedArena=ON) | Persist=ON
[000.979s][QWEN][EMBED] Token embeddings ready in 36.9 ms (H[0]=-0.00707)
[001.795s][QWEN][NORM ] All 32 layers + final norm (100% GPU Zero-Sync) finished in 0.82 s (25.5 ms/layer)
[001.814s][QWEN][DONE ] Saved qwen_context.safetensors | Shape=[80, 4096] F32 | Size=1,311,616 bytes
[001.814s][QWEN][STAT ] Mean=-0.00438 | Std=2.02007 | Min=-49.505 | Max=48.827 | Elapsed=1.81s
[000.001s][MOSS][INIT ] ================================================================
[000.002s][MOSS][INIT ] NODE 2: MOSS-IMAGE-SFT 5B INT8 DIFFUSION ENGINE (EXTREME v5)
[000.002s][MOSS][INIT ] Latent  : 1x128x64x64 (Target PNG: 1024x1024)
[000.002s][MOSS][INIT ] Steps   : 4 | Shift: 5.0 | Seed: 0x04d382a2c0b26ffd (random)
[000.002s][MOSS][INIT ] CPU     : 12 logical cores
[000.002s][MOSS][INIT ] ================================================================
[000.007s][MOSS][COND ] Loaded qwen_context.safetensors | Shape=[80, 4096] F32
[000.007s][MOSS][CFG  ] Tokens: nImg=4096 + nText=80 = nTok=4176
[000.013s][MOSS][MMAP ] Parsed 756 tensors from safetensors header
[000.018s][MOSS][AUTO ] Detected CUDA GPU: NVIDIA GeForce RTX 3070 (sm_86) | Free=6124 MiB / Total=8191 MiB | SafeAvail=4074 MiB
[000.111s][MOSS][GPU  ] CUDA EXTREME v5 ACTIVE (cuBLAS INT8 cublas64_13.dll + SageAttn-v5 + SharedArena=960MiB) | Cached=26/42 (PinTail=0) | Persist=ON | FreeVRAM=2118 MiB
[000.168s][MOSS][SCHED] Sigmas: [1.000, 0.909, 0.715, 0.005, 0.000]
[000.582s][MOSS][TXT  ] Precomputed text_embedder (2 blocks, T=80, GPU) once in 323.4 ms
[000.582s][MOSS][STEP ] ---- Step 1/4 | sigma=1.000 -> 0.909 (t=1000.0) ----
[002.137s][MOSS][STEP ] Step 1/4 completed in 1.55 s | Lat[0]=0.57528
[002.137s][MOSS][STEP ] ---- Step 2/4 | sigma=0.909 -> 0.715 (t=909.0) ----
[002.857s][MOSS][STEP ] Step 2/4 completed in 0.72 s | Lat[0]=0.44101
[002.857s][MOSS][STEP ] ---- Step 3/4 | sigma=0.715 -> 0.005 (t=715.0) ----
[003.578s][MOSS][STEP ] Step 3/4 completed in 0.72 s | Lat[0]=-0.26050
[003.578s][MOSS][STEP ] ---- Step 4/4 | sigma=0.005 -> 0.000 (t=5.0) ----
[004.312s][MOSS][STEP ] Step 4/4 completed in 0.73 s | Lat[0]=-0.26189
[004.319s][MOSS][DONE ] Saved moss_latent.safetensors | Shape=[1, 128, 64, 64] F32 | Size=2,097,376 bytes
[004.319s][MOSS][STAT ] Mean=0.0031 | Std=0.9260 | Min=-4.996 | Max=5.538 | NaN=0 | Elapsed=4.32s
[000.000s][VAE ][INIT ] ================================================================
[000.001s][VAE ][INIT ] NODE 3: FLUX.2 SMALL VAE DECODER -> PNG (EXTREME v5 cuDNN9-FP16)
[000.001s][VAE ][INIT ] WorkDir : F:\ZASI5\New folder (3)
[000.001s][VAE ][INIT ] OutImg  : moss_out.png
[000.001s][VAE ][INIT ] CPU     : 12 logical cores
[000.001s][VAE ][INIT ] ================================================================
[000.006s][VAE ][LOAD ] Loaded moss_latent.safetensors | Shape=[1, 128, 64, 64] -> Target PNG: 1024x1024
[000.008s][VAE ][MMAP ] Parsed 251 tensors from flux2-vae_small.safetensors
[000.013s][VAE ][AUTO ] Detected CUDA GPU: NVIDIA GeForce RTX 3070 (sm_86) | Free=886 MiB / Total=8191 MiB | SafeAvail=746 MiB (rc=0)
[000.028s][VAE ][GPU  ] CUDA EXTREME v5 cuDNN9-FP16-NHWC FULL-FRAME ACTIVE | SHARED-ARENA (0 MiB new) (384+384+192 MiB) | Persist=ON | FreeVRAM=874 MiB
[000.070s][VAE ][GPU  ] Pre-packed & uploaded all VAE FP16 weights (53.4 MiB | Layout=cuDNN-KRSC) in 38.8 ms
[000.474s][VAE ][STAGE] Full FP16-NHWC Decode [128->3, 1024x1024] finished in 400.3 ms
[000.567s][VAE ][DONE ] Saved moss_out.png (1024x1024 RGB PNG | 2,217,311 bytes | Elapsed=0.57s)
============================================================================
[PIPELINE][DONE ] Run #1 | Total: 6.78s (Node1=1.83s | Node2=4.34s | Node3=0.58s)
[PIPELINE][OUT  ] Image: moss_out.png (2,217,311 bytes) | Unified Log: pipeline.log
============================================================================
<img width="1024" height="1024" alt="moss_out" src="https://github.com/user-attachments/assets/d3c634ce-bb99-4996-93a6-8fcc066ca991" />

```

