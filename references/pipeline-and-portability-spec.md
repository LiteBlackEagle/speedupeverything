# Scale-Agnostic Memory Hierarchy, Zero-Copy Modular Studio & Cross-Platform Spec

System architecture blueprint for transforming **any AI model of any size (10 MB to 1 TB+)** into a zero-dependency, WDDM-safe, out-of-core capable runtime and optional Local Web Studio.

## 1. Scale-Agnostic 5-Regime Memory Cascade (`ModelSize ⋛ VRAM ⋛ RAM ⋛ NVMe`)

**Core Rule**: NEVER hardcode `ModelSize < GPU_VRAM` or `ModelSize < System_RAM`. At startup, probe ALL GPUs (`N_GPUs`, `FreeVRAM`, `TotalVRAM`), System RAM (`AvailRAM`, `TotalRAM`), and Storage (`NVMe/SSD`), then compute `WddmGuard = clamp(560 MiB, 1280 MiB, 0.115 * TotalVRAM)` and select the optimal regime automatically:

| Regime | Condition | Weight Residency | Streaming Granularity | Pipeline & Critical Rules |
| :--- | :--- | :--- | :--- | :--- |
| **R0: Full VRAM** | `ModelSize <= SafeVRAM` | 100% VRAM (per-layer blocks) | None (0 streaming slots) | Enable CUDA Graphs; max throughput, zero PCIe weight traffic. |
| **R1: Elastic Hybrid** | `SafeVRAM < ModelSize <= SafeVRAM + 0.65*AvailRAM` | Hot layers in VRAM + tail in Pinned RAM (`PinTail`) | Layer-level (`2` VRAM ring slots) | Elastic VRAM Governor (Evict `<1ms` / Grow); 3-Stage PCIe Async DMA; `SequentialScan` pre-warm allowed. |
| **R2: RAM Ring Stream** | `ModelSize <= 0.65*AvailRAM` and `ModelSize >> SafeVRAM` (e.g., 32–64 GB on 8 GB GPU) | Embeddings/Norms/Small ops in VRAM; heavy weights streamed from RAM | **Layer -> Projection -> Matrix Tile** (`2*Slot <= 0.30*SafeVRAM`) | 3-Stage Async DMA; never allocate >1 full layer if `LayerBytes > 0.15*SafeVRAM`. |
| **R3: Out-of-Core NVMe (100 GB – 1 TB+)** | `ModelSize > 0.65*AvailRAM` | Always-active weights (Attention/MLA/Routers/Shared Experts) in VRAM; Warm LRU cache in Pinned RAM; Cold weights on NVMe | **Projection / MoE Expert / 64–128 MiB Matrix Tile** | **NO full-file OS pre-warm!** Use `4096B`-aligned Unbuffered Direct Async NVMe (`FILE_FLAG_NO_BUFFERING` / `O_DIRECT` + `io_uring` / GPUDirect) in a **4-Stage Ring Pipeline** + Speculative Multi-Token Amortization (`K=8..16`) + Hybrid GPU/CPU cold-expert split. |
| **R4: Multi-GPU Parallel** | `N_GPUs > 1` and `ModelSize > SingleGPU_SafeVRAM` | Partitioned across GPUs (plus R1/R3 overflow if `ModelSize > Sum(SafeVRAM)`) | Pipeline Parallel (contiguous layer ranges over PCIe) or Tensor/Expert Parallel (NVLink/P2P) | Auto-enumerate all devices (`cuDeviceGetCount`), respect per-GPU `WddmGuard`, overlap micro-batches across pipeline stages. |

### Adaptive Granularity Formula
Always verify the streaming unit fits comfortably inside the active GPU's remaining scratchpad:
```text
MaxSlotBytes = floor(0.15 * SafeVRAM)
if      (ModelBytes <= SafeVRAM)      -> Residency = FULL_VRAM (R0)
else if (LayerBytes <= MaxSlotBytes)  -> StreamUnit = LAYER
else if (ProjBytes  <= MaxSlotBytes)  -> StreamUnit = PROJECTION (QKV / O / Gate / Up / Down)
else if (IsMoE)                       -> StreamUnit = EXPERT_SLICE (Top-K routed only)
else                                  -> StreamUnit = ROW_TILE (64..128 MiB chunks)
```

### MoE 3-Tier Expert Cache (Essential for 100B – 1T+ Sparse Models)
A 1 TB MoE model typically activates only 3–8% of parameters per token:
1. **Tier A (Pinned in VRAM)**: Token embeddings, RMSNorms, Attention / MLA projections, Router gates, and Shared Experts (always active every token).
2. **Tier B (2-Level LRU/LFU Expert Cache)**: Keep the hottest routed experts resident in remaining VRAM; spill warm experts into Pinned Host RAM.
3. **Tier C (Direct Async NVMe Fetch or CPU Hybrid)**: For cache-miss cold experts:
   - If `BatchSize` is large (prefill / speculative verification), fetch expert slice via Direct Async NVMe -> GPU ring slot and run batched Tensor Core GEMM.
   - If `BatchSize <= 4` and expert resides in RAM, evaluate on multi-core SIMD CPU (`T_cpu_gemv < T_pcie`) and send only the tiny `[B, Hidden]` output back to GPU.

### Tiered Paged KV-Cache & Activation Ceiling
For 100B–1T models or `128k–1M` context, activations and KV-cache can outgrow VRAM independently of weights:
- **Chunked Prefill**: Process long prompts in bounded chunks (e.g., `512–2048` tokens/chunk) so peak MLP/QKV scratchpad stays constant (`O(ChunkSize)` instead of `O(SeqLen)`).
- **Paged KV-Cache (VRAM -> Pinned RAM -> NVMe)**: Allocate KV blocks in fixed pages (e.g., 16–64 tokens/page) quantized to INT8/FP8 (or compressed via MLA). Evict coldest pages to Pinned RAM / NVMe and prefetch ahead of attention layers.
- **High-Res Spatial Tiling**: For VAEs/Vision, auto-step tile sizes (`64 -> 48 -> 32 -> 24 -> 16`) with feathered overlap blending whenever `3 * FeatBuf > SafeVRAM`.

## 2. Elastic VRAM Governor, Arena Lease & Multi-Model Hot-Swap

Static startup VRAM budgets break on real desktop machines whenever browsers or other apps consume VRAM mid-session.

### Dynamic WDDM Guard & Evict/Grow State Machine (Regimes R0/R1/R2)
1. **Per-Block Allocation**: Never allocate one `>4 GiB` contiguous VRAM slab on Windows WDDM. Allocate per-layer/per-expert VRAM blocks (`_cdLayerW[i]`).
2. **EVICT (`<1 ms`, before every turn and via `EnsureHeadroomMiB` before another node runs)**:
   - Query live `FreeVRAM`. If `FreeVRAM < LowGuard` and `residentUnits > 0`:
     - Sync GPU streams; ensure 2 streaming ring slots (`_cdWSlot[0..1]`) are allocated before dropping below 100% residency.
     - Free tail layers/cold experts (`residentUnits--`) until `FreeVRAM >= LowGuard + 96 MiB`.
3. **GROW (before heavy backbone turns)**:
   - If `FreeVRAM > LowGuard + 280 MiB + UnitSize` and `residentUnits < MaxCapUnits`:
     - Allocate additional blocks while maintaining `LowGuard + 160 MiB` margin; release ring slots once 100% resident.

### Shared Primary Context & Arena Lease Contract
- Retain one primary GPU context across all nodes (`cuDevicePrimaryCtxRetain`) and allocate one reusable activation slab (`SHARED_CUDA_ARENA`, scaled dynamically to `min(1024 MiB, 0.20 * SafeVRAM)`).
- **Arena Lease Rule**: Only **one** owner may write into `SHARED_CUDA_ARENA` at a time. Before any secondary consumer (e.g., Live Micro-VAE Preview, auxiliary encoder) borrows the arena, synchronize via GPU events (`cuStreamWaitEvent`) and ensure no live state resides in the borrowed range—or allocate a small isolated preview buffer (`16–32 MiB`).

### Multi-Model Hot-Swap & Storage Hygiene
- **Persistent Handle Pool**: Keep `mmap` views (for `ModelSize <= 0.60 * AvailRAM`) or LRU unbuffered file handles (for `ModelSize > 0.60 * AvailRAM`) open across turns to avoid `0.7–1.5s` OS `UnmapViewOfFile` teardown stalls.
- **Gated Sequential Page-Cache Pre-Warming**: Only run the `4 MiB` `SequentialScan` pre-warm pass when `ModelSize <= 0.60 * AvailRAM`. **Strictly skip** pre-warming on Out-of-Core (100 GB–1 TB+) models to prevent OS OOM/swap thrashing.
- **0.00s Hot-Swap**: When switching models (Base <-> Refiner, Draft <-> Target, Detector <-> Segmenter), keep CUDA context, arena, compiled kernels, and cuBLAS/cuDNN handles intact; only reset weight-loaded flags and swap per-model caches.

## 3. Modular Node Layout & Single-Source-of-Truth Polyglot Studio

Keep every project directory strictly clean and self-contained:

| File | Role | Standalone Mode | Orchestrated Studio Mode |
| :--- | :--- | :--- | :--- |
| `00_run_pipeline.<ext>` | Persistent Orchestrator & Local Studio | CLI / Env batch mode | Extracts node classes in RAM (`0.00s` warm startup), hosts zero-dep HTTP UI + RAM-BUS + Roofline Telemetry |
| `01_<stage1>.<ext>` | Encoder / Preprocessor / Tokenizer | Input -> `stage1.safetensors` | Runs directly in-process via RAM-BUS + atomic async disk mirror |
| `02_<stage2>.<ext>` | Core Backbone (LLM / MoE / DiT / Vision / Policy) | Optional `stage1` (supports `empty`) -> `stage2.safetensors` | Supports Regimes R0–R4, multi-model hot-swap, live step callbacks, mid-layer cancel |
| `03_<stage3>.<ext>` | Decoder / Postprocessor / Media Encoder | `stage2.safetensors` -> final output (`.png`, `.mp4`, `.wav`, `.json`, text) | Direct GPU-to-Fast-Media encoding + Micro-Preview decoder |
| `index.html` *(optional)* | Zero-Dependency Web Studio UI | Opened automatically by `00_run_pipeline` | Non-blocking client job queue, live preview canvas, masking/tools, live debug console |

- **Zero-Artifact Rule**: Compile host wrappers in RAM (`GenerateInMemory = true` on Windows; in-memory/tempfs JIT on Linux) and cache external tokenizers/BPE tables in `%LOCALAPPDATA%` / `$XDG_CACHE_HOME` / OPFS.

## 4. Zero-Copy RAM-BUS, Atomic Async Disk, Fast Media & Live Preview

- **RAM-BUS + Atomic Async Disk (`ASYNC_DISK=1`)**: Pass tensors between nodes over RAM (`0.0 ms`). Persist disk mirrors on a background worker using **Atomic Write** (`write <file>.tmp -> File.Replace/rename`) and `WaitAll` pending I/O tasks cleanly before shutdown.
- **Smart Input / Prompt Cache**: Store input hash/text in `.safetensors` `__metadata__` + hot RAM cache (`<1 ms` hit).
- **GPU-to-Fast-PNG**: Final GPU kernel writes quantized RGB scanlines with leading `0x00` filter byte -> DtoH to Pinned Host -> Parallel Adler32 across CPU cores -> Stored/Fastest Deflate + CRC32 (`<15 ms` for `1024x1024`).
- **Zero-Lag Live Preview**: Compute intermediate estimates on GPU ($\hat{x}_0 = x_t - \sigma_t v_t$), downsample via **RMS-Matched Area Pooling**, decode on an isolated stream, push via **Lock-Free Single-Slot Conflation Queue** (`Interlocked.Exchange`), and render off-main-thread (`createImageBitmap`).
- **Layer-Level Cooperative Cancellation**: Poll `CancelRequested` at every outer layer/tile loop so Stop halts execution in `<50 ms` cleanly without leaking memory.

## 5. True Hardware Roofline Telemetry (Background Sampler)

Spawn a `25–50 ms` background sampler thread between `BeginRun()` and `EndRun()` (never a single post-run snapshot) querying `nvml.dll`/`libnvidia-ml.so` + OS I/O/RAM/CPU counters:
- **Compute & GPU**: Avg/Peak GPU Core%, MemCtrl%, SM/Mem Clocks, Power/Limit, Temp, Fan, P-State, PCIe Gen × Width, active Throttle bitmask, and achieved `% of Hardware Peak TOPS/TFLOPS`.
- **Out-of-Core I/O Roofline (Regimes R1–R4)**: Report actual **PCIe DMA GB/s**, **Direct NVMe Read GB/s**, **Expert/Layer Cache Hit Rate (%)**, and **Bottleneck Tag** (`COMPUTE-BOUND`, `VRAM-BW-BOUND`, `PCIE-BOUND`, `NVME-BOUND`) so optimization targets the real constraint immediately.
- **4-Field Deterministic Counterexample Log**: Log `{algo_version, input_state, random_seed, violation_metric}` on any watchdog trip.

## 6. Cross-Platform Adaptation Matrix

| Platform | Zero-Artifact Host | Tier 0 / 1 GPU | Tier 2 Portable GPU | Tier 3 CPU | Out-of-Core Storage (100 GB – 1 TB+) |
| :--- | :--- | :--- | :--- | :--- | :--- |
| **Windows** | `.bat` polyglot + PowerShell + in-memory C# (`Add-Type`) + `HttpListener` | Dynamic `cublas`/`cudnn` + raw PTX (`nvcuda.dll`) + CUDA Graphs + `nvml.dll` | `OpenCL.dll` | Unsafe C# multi-thread SIMD / P/Invoke | `CreateFile` (`FILE_FLAG_NO_BUFFERING \| FILE_FLAG_OVERLAPPED`) + IOCP / Pinned Ring; `MemoryMappedFile` when `<= 60% RAM` |
| **Linux / macOS** | `.sh` polyglot + tiny C/Zig/ELF64 (`xxd -r -p`) + POSIX socket server | Dynamic `libcublas`/`libcudnn` + `libcuda.so` PTX + GPUDirect `cuFile` + `libnvidia-ml.so` (or Metal) | Vulkan Compute / OpenCL | AVX2/AVX-512/Q15 + THP HugePages + `prefetcht0`/`prefetchnta` + CCX affinity | `open(O_DIRECT)` + `io_uring` async ring (or `mmap` + `MADV_DONTNEED` sliding window); `posix_fadvise` when `<= 60% RAM` |
| **Web / Browser** | Single-file `.html` (zero CDN, zero external libs) | WebGPU WGSL Compute (`f16`, subgroups, 1-submit batching) | WebGL2 / WebGPU fallback | WASM SIMD128 + `SharedArrayBuffer` + Worker ring buffers | Chunked `Range` fetch + OPFS `createSyncAccessHandle()` streaming slices into reusable typed arrays |
