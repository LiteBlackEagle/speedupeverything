---
name: speedupeverything
description: Universal bare-metal acceleration framework to speed up ANY AI model of ANY scale (10MB to 100GB-1TB+ Dense/MoE LLMs, VLMs, Diffusion/DiT, Vision/YOLO/SAM/OCR, Audio/TTS, RL/Sim) on ANY hardware (single/multi-GPU, CPU, Web). Treats every checkpoint (.safetensors, .gguf, .onnx, .bin, .lit, .tflite, .pt, .npz, sharded archives) as raw binary tensors + math graph without Python, PyTorch, ONNXRuntime, LiteRT, ComfyUI, or llama.cpp. Covers 5-Regime Scale-Agnostic Memory Hierarchy (VRAM/Pinned RAM/Direct Async NVMe/Multi-GPU), Elastic VRAM Governors, sub-layer/expert/tile streaming, MoE LRU caching + GPU/CPU split, speculative NVMe amortization + watchdogs, zero-barrier PTX/WGSL/AVX2 fusion, cuBLAS/cuDNN auto-tuning, RAM-BUS Studios, and roofline telemetry (speedupeverything, tang toc moi thu, chay model 100GB 1TB tren GPU nho, safetensors onnx bin lit gguf).
---

# SpeedUpEverything

## Summary

Every AI checkpoint—whether `.safetensors`, `.gguf`, `.onnx`, `.bin`, `.lit`/`.tflite`, `.pt`/`.pth`, `.npz`, or a 256-shard 1 TB+ archive—is fundamentally **raw binary tensor payloads plus a deterministic math graph**. Never assume `ModelSize < GPU_VRAM` or even `ModelSize < System_RAM`.

This skill provides a universal, scale-agnostic, domain-agnostic methodology to run **any AI model family at any scale (10 MB to 1 TB+)** across single-GPU, multi-GPU, CPU, and Web hardware—outperforming PyTorch, ComfyUI, ONNXRuntime, LiteRT, and llama.cpp by combining zero-dependency binary execution, 5-regime elastic memory streaming, speculative algorithmic shortcuts with invariant watchdogs, and bare-metal kernel fusion.

## When to Use

- Accelerating any AI model of any size (10 MB to 1 TB+ Dense/MoE LLM, VLM, Diffusion/Flow/VAE, Vision/YOLO/SAM/OCR, Audio/ASR/TTS, SSM/Mamba, RL/World Models) or heavy compute/media pipeline.
- Running models **larger than GPU VRAM or larger than System RAM** (e.g., 70B/235B/671B/1T+ checkpoints on consumer 8–24 GB GPUs + 32–128 GB RAM + NVMe, or across multi-GPU rigs).
- Executing raw binary checkpoints (`.safetensors`, `.gguf`, `.onnx`, `.bin`, `.lit`, `.tflite`, `.pt`, `.pth`, `.ckpt`, `.npz`, sharded indexes) directly without Python, PyTorch, ONNXRuntime, TensorFlow/LiteRT, ComfyUI, or llama.cpp.
- Building clean, zero-artifact standalone runners (`.bat` in-memory C#/PTX, `.sh`/C/Zig/ELF64, or single-file `.html` WebGPU/WASM) and single-process Local Web Studios.
- Fixing VRAM OOM, Windows WDDM silent paging, OS page-cache thrashing, PCIe/NVMe streaming stalls, long-context KV-cache blowups, kernel launch overhead, NaN/precision drift, or media I/O bottlenecks.

## Core Principles

1. **Universal Binary & Multi-Shard Independence**: Never install a multi-GB runtime to read weights. Parse any container or multi-shard index directly (JSON, GGUF, Protobuf, FlatBuffers, ZIP/Pickle, raw C-structs) into a uniform virtual descriptor `{ShardId, Name, Shape, Dtype/Quant, ByteOffset, ByteLength}` operable via `mmap` OR sector-aligned Direct NVMe I/O.
2. **Scale-Agnostic Memory Decoupling (`ModelSize ⋛ VRAM ⋛ RAM ⋛ NVMe`)**: **NEVER assume `ModelSize < GPU_VRAM` or `ModelSize < System_RAM`.** Automatically classify the workload into 1 of 5 capacity regimes (Full VRAM -> Elastic VRAM+RAM -> Out-of-VRAM RAM Stream -> Out-of-Core Direct NVMe Stream -> Multi-GPU Parallel) and auto-scale streaming granularity (`Model -> Layer -> Projection -> MoE Expert -> Matrix Tile`).
3. **Math Parity Before Speed**: Lock down exact quantization grids, orthogonal rotations, activations, norms, layouts (NCHW vs NHWC), and positional encodings against a reference before fusing kernels. Fast wrong math is useless.
4. **Algorithmic Shortcuts + Arithmetic Intensity Amplification**: Attack complexity *before* saturating silicon (Multigrid, Terminal Closure, Warp Block Sparsity, MoE On-Demand Expert Routing, Speculative Multi-Token Amortization over NVMe/PCIe loads), guarded by `<5%`-overhead invariant watchdogs, localized exact fallbacks, and 4-field deterministic counterexample logs.
5. **Zero-Artifact Modular Studio Architecture**: Keep autonomous standalone nodes (`01_*`, `02_*`, `03_*`) as the single source of truth, orchestrated by one persistent host (`00_run_pipeline`) with Zero-Copy RAM-BUS handoffs, Atomic Async Disk persistence, Fast Media I/O, and background-sampled hardware roofline telemetry.

## Steps

### Phase 1: Universal Binary / Multi-Shard Forensics & Math Parity

Read `references/universal-binary-formats.md` for zero-dependency binary parsing recipes (single-file and multi-shard 100 GB–1 TB+ archives) and domain-specific math parity checklists.

1. **Index the binary container(s) without loading weights**:
   - Parse headers/indexes (`*.safetensors.index.json`, split `.gguf`, `.onnx` + external `.onnx.data`, `.lit`/`.tflite`/`.task`, `.pt`/`.bin`, `.npz`) into a virtual `ShardTable` + `TensorDesc[]`.
   - Compute `TotalWeightBytes`, `MaxLayerBytes`, `MaxProjBytes`, and `ActiveBytesPerStep` (critical for MoE where active bytes are only 3–10% of total checkpoint size!).
2. **Extract and normalize the compute graph**:
   - Fold constants (`Conv+BN+Act`, `MatMul+Add`, `Q/DQ`), canonicalize layouts (`NHWC/KRSC` for Conv, `Head-Major` for Attention, `[Out, In]` for GEMM), and prune dead/training-only branches.
3. **Audit high-risk math invariants before optimizing**:
   - **Rotations & Quantization**: Regular Hadamard ($H_4^{\otimes 4}/16$) vs Sylvester FWHT ($H_2^{\otimes 8}/16$); symmetric `[-127, 127]` vs asymmetric zero-point; super-block scales (`GGUF Q4_K/IQ4`, `W4A8`, `INT4/INT8`, `FP8 E4M3/E5M2`, `QDQ ONNX`).
   - **Domain Operators**: Causal vs bidirectional masks, RoPE/YaRN/2D-3D-4D RoPE split-half vs interleaved pairs, RMSNorm `(1+w)` vs `w`, MoE router softmax before/after Top-K + shared expert scaling, SiLU/GeLU/SiTU/SwiGLU, asymmetric conv padding, and color/DSP normalization.
4. **Verify node-by-node parity**: Isolate downstream stages (empty/synthetic inputs), compare GPU vs FP32 CPU reference on a minimal slice/resolution, and require `NaN == 0`, matching `Mean/Std`, and `cosSim >= 0.9995` (or exact token/box/mask parity).

### Phase 2: Scale-Agnostic 5-Regime Memory Architecture & Elastic Governance

Read `references/pipeline-and-portability-spec.md` for the 5-Regime decision matrix, Elastic VRAM Governor state machine, 4-Stage Direct NVMe Pipeline, Multi-GPU partitioning, and Arena Lease Contract.

1. **Probe ALL hardware tiers first**:
   - Enumerate **all GPUs** (VRAM free/total, SM arch, P2P/PCIe), **System RAM** (total/available), **Storage** (NVMe throughput & sector alignment), and **CPU** (cores/CCX/AVX2/AVX-512/AMX).
   - Compute `WddmGuard = clamp(560 MiB, 1280 MiB, 11.5% TotalVRAM)` per GPU. Never allocate one `>4 GiB` contiguous VRAM slab on Windows WDDM; allocate per-layer/per-block chunks.
2. **Select the exact Capacity Regime (NEVER hardcode `Model < VRAM`)**:
   - **Regime 0 (`Model <= SafeVRAM`)**: 100% VRAM resident + CUDA Graphs, zero streaming slots.
   - **Regime 1 (`SafeVRAM < Model <= SafeVRAM + 0.65 * AvailRAM`)**: **Elastic VRAM Governor** keeps hot layers/shared weights in VRAM (Evict `<1 ms` / Grow dynamically) + Pinned RAM tail (`PinTail`) streamed via 3-stage PCIe Async DMA.
   - **Regime 2 (`Model <= 0.65 * AvailRAM`, `Model >> SafeVRAM`)**: Pure Ring Streaming from RAM -> Pinned Host -> GPU VRAM (`2-3` reusable weight ring slots). Auto-drop granularity from **Layer** to **Projection** or **Matrix Tile** if `LayerBytes > 0.15 * SafeVRAM`.
   - **Regime 3 (`Model > 0.65 * AvailRAM`, e.g., 100 GB – 1 TB+ Out-of-Core)**:
     - **FORBIDDEN**: Never pre-warm the whole file into OS RAM (`SequentialScan` is strictly gated to `Model <= 0.60 * AvailRAM`!).
     - **Direct Unbuffered Async NVMe (`FILE_FLAG_NO_BUFFERING | FILE_FLAG_OVERLAPPED` / `O_DIRECT + io_uring` / GPUDirect `cuFileRead`)**: Bypass OS page cache with `4096B`-aligned reads into a **4-Stage Ring Pipeline** (`Async NVMe Read [S+2] || CPU Unpack [S+1] || PCIe HtoD DMA [S] || GPU Compute [S-1]`).
     - **MoE 3-Tier Expert Cache (100B–1T+ MoE)**: Pin always-active weights (Embeddings, Norms, Attention/MLA, Routers, Shared Experts) in VRAM; cache hot/warm experts via LRU/LFU across VRAM -> Pinned RAM; fetch cold experts on-demand from NVMe only for routed Top-K IDs.
     - **Hybrid GPU + CPU Split**: Execute dense Attention/Shared layers on GPU while running sparse cold MoE experts directly on multi-core SIMD CPU from RAM when `T_pcie_transfer > T_cpu_gemv`.
   - **Regime 4 (`N_GPUs > 1` & `Model > SingleGPU_VRAM`)**: Partition contiguous layer ranges across GPUs (**Pipeline Parallelism** over PCIe) or split heads/experts (**Tensor/Expert Parallelism** over NVLink/P2P).
3. **Bound Activations & KV-Cache at Arbitrary Scale**:
   - Use **Chunked Prefill**, **Tiled Feathered Decoding** (for high-res VAE/Vision), and **Tiered Paged KV-Cache (VRAM -> Pinned RAM -> NVMe)** with INT8/FP8/MLA compression so peak activation memory never explodes.
4. **Share Context & Arena via Lease Contract + 0.00s Hot-Swap**:
   - Share one Primary GPU Context and one reusable `SHARED_CUDA_ARENA` across nodes under an explicit **Arena Lease Contract** (GPU event sync or isolated micro-buffer for live previews).
   - Keep persistent `mmap` / unbuffered file handles in a pool for `0.00s` multi-model hot-swap (Base <-> Refiner, Draft <-> Target).

### Phase 3: Algorithmic Shortcuts, Micro-Arch Fusion & Auto-Tuning

Read `references/microarch-and-kernel-playbook.md` for PTX/WGSL/AVX2 templates, Out-of-Core Matrix-Tile GEMM, Speculative NVMe Amortization, and Runtime Auto-Tuners.

1. **Amplify Arithmetic Intensity & Apply Speculative Shortcuts (with `<5%` Watchdog)**:
   - **Out-of-Core Amortization (Crucial for 100 GB–1 TB Dense Models)**: Never stream 1 TB from NVMe/RAM just to compute 1 token (`B=1`). Amortize every loaded weight tile across **Speculative Draft Verification (`K=4..16` tokens per single weight pass)**, **micro-batching**, or **chunked prefill**—boosting effective `FLOPs/Byte` by `8x-64x`.
   - **Diffusion / Flow**: Progressive Multigrid (variance-preserving `0.5 * sum` coarse noise pooling, $L_2$-normalized bilinear noise resampling at non-integer scales), Terminal Closure ($\sigma_{N-1} \le 0.02$), and Warp-Level Attention Block Sparsity (`vote.sync.all.pred` when logit delta `>14.0`).
   - **Vision / Audio / Simulation**: Dynamic ROI/mask cropping, feathered spatial/temporal tiling, early-exit confidence gating, spatial cutoff/mean-field solvers.
   - **Mandatory Watchdog**: Validate output invariants (`NaN/Inf`, `Std/Min/Max` bounds, flat-image check on FP16-accum Conv, logit margin). On trip -> localize exact fallback + log 4-field deterministic replay record (`algo_version`, `input_state`, `random_seed`, `violation_metric`).
2. **Eliminate CPU-GPU Roundtrips & Barriers**:
   - Keep 100% of forward ops on GPU; use **Zero-Barrier, Zero-Smem Warp-Resident Kernels** (Radix-4 FWHT256 in 32 lanes × 8 regs, 1-Warp Causal GQA) and **Register-Resident SSM/GDN Recurrences**.
   - **Cross-Layer Boundary Fusion**: Consume raw `INT32` GEMM outputs directly in the next kernel; defer layer $L-1$ residual add into layer $L$'s prologue (`pendingRes`); pack wide FFN smem buffers as FP16; fuse post-Conv `Bias + GroupNorm Stats`, `Bias + Residual`, and `Final Conv + Media Format`.
3. **Saturate Hardware & Auto-Tune at Runtime**:
   - **Runtime Micro-Benchmark Auto-Tuner**: Benchmark candidate `cublasGemmEx` algos (`{99, 104, 106, 108, 109, 112}` per shape) and `cudnnConvolutionForward` `(ComputeType × Algo)` tuples within workspace limits, then cache winners in RAM.
   - **Tensor Cores & CUDA Graphs**: Use IMMA/HMMA + `ldmatrix` + `cp.async`, SageAttention mixed precision ($QK^T$ INT8 IMMA, $PV$ FP16-accum HMMA with `log2` shift), and **CUDA Graphs** for resident layers.
   - **Bare-Metal CPU / Browser**: Q15 AVX2 kernels, L3 victim-cache pinning (`prefetcht0`/`prefetchnta`), THP HugePages, CCX affinity, WebGPU `f16`/subgroups (zero unsafe flags), and WASM SIMD128 + `SharedArrayBuffer`.

### Phase 4: Zero-Copy Modular Studio, Fast I/O & Roofline Telemetry

1. **Single-Source-of-Truth Polyglot Orchestrator**: Extract and compile standalone node classes (`01_*`, `02_*`, `03_*`) once in RAM inside `00_run_pipeline` (`0.00s` warm startup, zero workspace artifacts).
2. **Zero-Copy RAM-BUS & Atomic Async Disk**: Pass intermediate tensors over RAM (`0.0 ms`); write disk mirrors asynchronously via `*.tmp -> atomic rename` and flush pending tasks on shutdown. Cache binary tokenizers/metadata in OS user cache and SHA-256 prompt/input caches.
3. **Zero-Framework Fast Media & Live Preview**: Format media directly on GPU (e.g., PNG scanlines -> Pinned Host -> Parallel Adler32 + Stored/Fastest Deflate PNG) and stream live previews via Lock-Free Single-Slot Conflation Queue + off-main-thread `createImageBitmap`.
4. **True Hardware Roofline Telemetry (Background Sampler)**: Sample `nvml.dll`/`libnvidia-ml.so`, PCIe/NVMe throughput, and OS counters on a `25-50 ms` background thread *during* execution to report true Avg/Peak GPU%, Clocks, Power, Throttle Reasons, achieved `% of Peak TOPS/TFLOPS`, and actual **Storage/PCIe Bandwidth Utilization** (identifying whether a 100 GB–1 TB run is Compute-bound, VRAM-bound, PCIe-bound, or NVMe-bound).

## Verification Criteria

Confirm all five gates before concluding any optimization pass:

1. **Numerical & Functional Parity**: `NaN == 0`, verified against FP32 CPU/framework reference (`cosSim >= 0.9995`, exact token/box/mask parity), with zero visual seams or quant noise.
2. **Scale & Regime Matrix**: Verify exact regime selection (`Regime 0..4`), confirm streaming works cleanly when forced below model size (`MAX_RESIDENT_LAYERS=0` / out-of-core tiled/projection streaming), and verify instant mid-layer cancellation.
3. **Memory Safety & Fallbacks**: Peak VRAM obeys `WddmGuard`; RAM never thrashes on `Model > RAM` workloads; `FORCE_OPENCL=1` / `FORCE_CPU=1` fallbacks succeed cleanly.
4. **True Roofline Telemetry**: Unified `pipeline.log` proves per-node latencies, background-sampled GPU/PCIe/NVMe utilization, bottleneck classification, and `~0.00s` warm startup.
5. **Workspace Hygiene**: Zero stray build artifacts, temp files, or truncated async-write outputs.

## Gotchas

- **Assuming `ModelSize < GPU_VRAM` or `ModelSize < System_RAM`**: Hardcoding full-model or even full-layer VRAM residency crashes instantly on 70B/100GB/1TB+ models. Always decouple model size from GPU/RAM size via the 5-Regime Cascade and sub-layer/expert/tile ring buffers.
- **Pre-warming a 100 GB–1 TB checkpoint into OS RAM**: Running a full-file `SequentialScan` when `ModelSize > 0.60 * AvailRAM` evicts the OS and causes severe swap thrashing. Gate pre-warming strictly on `ModelSize <= 0.60 * AvailRAM`; above that, use unbuffered Direct Async NVMe I/O (`FILE_FLAG_NO_BUFFERING` / `O_DIRECT`).
- **NVMe/PCIe starvation at `Batch=1` on 100 GB+ Dense models**: Streaming 100 GB from disk for 1 token wastes 99% of GPU compute. Always pair out-of-core dense streaming with **Speculative Draft Verification (`K=4..16` tokens)** or batching/chunked prefill.
- **End-of-run telemetry illusion**: Polling NVML once *after* kernels finish measures idle ramp-down states. Always sample on a `25-50 ms` background thread during execution.
- **Unleased Shared Arena & Non-Atomic Async Writes**: Enforce an Arena Lease before auxiliary/preview passes borrow `SHARED_CUDA_ARENA`, and write `ASYNC_DISK` files via `*.tmp -> atomic rename` with shutdown flush.
- **Windows WDDM `>4 GiB` silent paging & `UnmapViewOfFile` latency**: Allocate per-layer/per-block VRAM (never one `>4 GiB` slab), and keep persistent `mmap`/file handles open across turns.
- **Ampere+ ITS warp deadlocks & unverified binary math**: Match exact active masks in `shfl.sync`/`vote.sync`, synchronize before reusing shared memory unions, and verify container quirks (sharded offsets, `4096B` Direct I/O alignment, ONNX external data, TFLite NHWC, Hadamard parity) before optimizing.
