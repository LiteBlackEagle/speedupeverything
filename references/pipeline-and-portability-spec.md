# Modular Pipeline Contract and Cross-Platform Portability Spec

Blueprint for turning any multi-stage AI model family (Text-to-Image, Text-to-Video, Audio-Video, VLM-to-Action, LLM Chains) or compute workflow into a clean, self-contained, cross-platform node system.

## 1. Standard 4-File Modular Node Layout

Keep every project workspace strictly minimal and auditable:

| File | Role | Inputs -> Outputs |
| :--- | :--- | :--- |
| `00_run_pipeline.<ext>` | Persistent session orchestrator | Interactive CLI / Env vars -> runs Nodes 1..N in one process, writes `pipeline.log` |
| `01_<encoder>.<ext>` | Node 1: Text / Vision Encoder | Prompt (or `PROMPT_B64`) -> `context.safetensors` |
| `02_<backbone>.<ext>` | Node 2: DiT / Diffusion / Core LLM | `context.safetensors` (optional; falls back to Empty/Uncond if missing) -> `latent.safetensors` |
| `03_<decoder>.<ext>` | Node 3: Image / Video / Audio VAE or Detokenizer | `latent.safetensors` -> final artifact (`out.png`, `out.mp4`, `out.wav`, or text) |

### Clean Workspace Policy

- **Allowed in workspace**: Node scripts (`.bat` / `.sh` / `.html`), binary model weights (`.safetensors` / `.gguf` / `.bin`), intermediate tensors (`.safetensors`), unified `pipeline.log`, and final output media.
- **Forbidden in workspace**: Compiled `.exe`, `.dll`, `.obj`, `.asm`, `.bin` scratch artifacts, temp `.ps1`, or downloaded `.json` clutter. Keeping executables purely in-memory prevents antivirus false positives and makes deployment copy-paste portable.
- **External asset cache**: Store auto-downloaded tokenizers (`tokenizer.json`, binary BPE cache) in `%LOCALAPPDATA%\<PipelineName>\` (Windows), `$XDG_CACHE_HOME/<PipelineName>/` (Linux/macOS), or IndexedDB/OPFS (Web).

## 2. Persistent Orchestrator and Input Protocol

Design `00_run_pipeline` to behave like an autonomous interactive server with zero external dependencies:

1. **Compile Once, Run Forever**: Inside one persistent host session (PowerShell hosting in-memory C# on Windows; persistent daemon/binary on Linux; single Worker pool in Web), compile all node engines once at launch (~1-2s). Subsequent turns incur 0.00s compile overhead and retain warm tokenizer caches, persistent mmaps, and persistent VRAM weights.
2. **Multiline and Special-Character Safe Prompt Ingestion**:

   - Read UTF-8 directly from `[Console]::ReadLine()` (with short ~45 ms `KeyAvailable` burst collection to merge pasted multiline prompts) instead of legacy `set /p`, which breaks on quotes, `&`, `%`, `|`, and newlines.
   - Strip leading UTF-8 BOM (`\uFEFF`) if present.
   - Pass prompts to standalone Node 1 either via `PROMPT_B64` (UTF-8 Base64 env var) or full unquoted `%*` / `"$@"`.

3. **Turn Lifecycle UX**:

   - Clear the prompt variable immediately after each turn finishes; never silently re-submit the previous prompt on Enter unless explicitly requested.
   - Support reserved commands: `empty` (skip encoder / run unconditional latent), `exit` or `quit` (release VRAM cleanly in reverse order and close), and env overrides (`RUN_ONCE=1`, `SEED`, `STEPS`, `W`, `H`, `FRAMES`, `FORCE_OPENCL=1`, `FORCE_CPU=1`, `FORCE_ENCODE=1`).
   - Default `SEED=random` (fresh 64-bit random seed each turn) so repeating the same prompt with Smart Prompt Cache instantly produces diverse variations.

## 3. Smart Prompt Cache and Binary Tokenizer Cache

- **Smart Prompt Cache**: Write `__metadata__` into `context.safetensors` containing `prompt` (or `prompt_sha256`), `model_id`, and token count. At Node 1 start, read only the JSON header (<1 ms). If the hash matches the current prompt and `FORCE_ENCODE != 1`, log `[CACHE] HIT!` and exit in ~0.00s.
- **Binary BPE Cache**: Parsing a 250k-token JSON tokenizer takes ~650 ms. On first load, serialize parsed vocab and merges to a compact binary cache in AppData (~100 ms cold load) and keep it resident in RAM (0 ms from Run #2).

## 4. Unified Single-Turn Logging (`pipeline.log`)

Refresh `pipeline.log` at the start of every turn and mirror lines live in English to the console:

```text
============================================================================
[PIPELINE][TURN ] Run #2 | 2026-11-28 17:10:00 | 1024x1024 | Steps=4 | Seed=84920194812
[PIPELINE][HW   ] GPU=RTX 3070 (sm_86) | FreeVRAM=6120 MiB | Budget=5324 MiB | Arena=960 MiB
[PIPELINE][TEXT ] (248 chars, 3 lines) "..."
[000.001s][NODE1][CACHE] HIT! SHA256 match (256 tokens) -> skipped in 0.00s
[002.710s][NODE2][STAT ] Step 4/4 (0.63s/step) | Cached=35/42 + PinTail=7 | Mean=-0.052 | Std=0.914 | NaN=0
[003.160s][NODE3][VAE  ] Tier-0 cuDNN9 FP16-NHWC FULL-FRAME | 314 ms | out.png (2,048,922 bytes)
[PIPELINE][DONE ] Total: 3.16s (N1=0.00s | N2=2.71s | N3=0.45s) | Status=OK
============================================================================
```

Always record `algo_version` / active tier, exact `seed`, VRAM budget/mode (`FULL-FRAME` vs `TILED`), tensor `Mean/Std/NaN`, and per-node wall-clock time so any anomaly or regression can be reproduced deterministically.

## 5. Adaptive VRAM Safety and Tiled Decoding Math

Apply this decision tree at every GPU node startup:

1. Query `TotalVRAM`, `FreeVRAM`, and `MaxAlloc`.
2. Compute `Reserve = clamp(256 MiB, 1024 MiB, 15% TotalVRAM)` and `SafeBudget = min(0.65 * TotalVRAM, FreeVRAM - Reserve)`.
3. **Transformer/DiT Layers**:

   - Compute `MaxResidentLayers = floor((SafeBudget - ArenaMiB - StaticMiB) / LayerMiB)`.
   - Allocate each resident layer separately (never one >4 GB monolith on Windows WDDM).
   - Route remaining layers to `PinTail` (if Host RAM allows) or 3-Slot Ring Async DMA.

4. **Spatial/Temporal VAE Decoding**:

   - Compute single feature buffer size `FeatBuf` for full frame.
   - If `3 * FeatBuf <= SafeBudget` and `FeatBuf <= MaxAlloc`: run **FULL-FRAME GPU**.
   - Else: step down `TileLat` (`64 -> 48 -> 32 -> 24 -> 16`) until within budget; run **TILED-DECODE** with overlapping margins and linear/cosine feathered blending across tile borders so seams are invisible.
   - For video VAEs, combine spatial tiling with temporal chunking and overlap blending, then pipe raw RGB frames directly to an H.264 encoder/muxer without writing uncompressed frame sequences to disk.

5. **Dimension Alignment**: Automatically snap user-requested resolutions (`W`, `H`, `Frames`) to model patch and VAE stride multiples (e.g., multiple of 16 or 32 spatially, `4k+1` or `8k+1` temporally) and log the snapped size clearly.

## 6. Cross-Platform Adaptation Matrix

The exact same binary-first node contract adapts cleanly across operating systems and browsers:

| Target Platform | Wrapper / Zero-Artifact Host | Tier 0/1 GPU Backend | Tier 2 Portable GPU | Tier 3 CPU Backend | Weight Storage / Cache |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Windows** | `.bat` polyglot + PowerShell + in-memory C# (`Add-Type`) | Dynamic `cudnn`/`cublas` + raw CUDA PTX via `nvcuda.dll` | `OpenCL.dll` | Multi-thread C# unsafe SIMD / P/Invoke intrinsics | Persistent `MemoryMappedFile` (`FileShare.ReadWrite`) + `%LOCALAPPDATA%` |
| **Linux / macOS** | `.sh` polyglot + tiny compiled C/Zig or raw ELF64 (`xxd -r -p`) | Dynamic `libcudnn`/`libcublas` + `libcuda.so` PTX (or Metal on macOS) | Vulkan Compute / OpenCL | AVX2/Q15 + THP HugePages + `prefetcht0`/`prefetchnta` + CCX affinity | Read-only `mmap` (`MAP_SHARED`) + `$XDG_CACHE_HOME` |
| **Web / Browser** | Single-file `.html` (zero CDN, zero external imports) | WebGPU WGSL Compute (`f16` + subgroups) | WebGL2 / WebGPU fallback | WASM SIMD128 + `SharedArrayBuffer` + Worker ring buffers | Automated fetch + OPFS / IndexedDB chunk cache |
