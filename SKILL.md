---
name: speedupeverything
description: Extreme bare-metal acceleration framework to speed up any AI model, compute workload, simulation, or media pipeline by stripping framework overhead and executing directly on raw binary weights and hardware primitives. Use when the user asks to speed up everything, run AI models (.safetensors, .gguf, .bin) without Python/PyTorch/ComfyUI/llama.cpp, build self-contained .bat/.sh/ELF64/WebGPU/WASM runners, write raw CUDA PTX/Tensor Core/SageAttention/AVX2/SIMD128 kernels, fix VRAM/PCIe DMA bottlenecks, eliminate startup or OS latency, debug quantization/math parity, or refactor multi-stage workflows into ultra-fast clean-directory modular nodes (tang toc moi thu, speedupeverything, xay dung engine suy luan AI thuan nhi phan, chay truc tiep safetensors khong can Python, toi uu toc do vuot ComfyUI/llama.cpp).
---

# SpeedUpEverything

## Summary

Eliminate software abstraction tax and run any AI model or heavy compute workload at raw silicon speed. Every AI checkpoint is fundamentally a binary tensor archive plus a deterministic math graph; every slow pipeline is bottlenecked by redundant data movement, scalar compute, or OS/runtime overhead. This skill enforces exact math parity first, clean zero-artifact modular execution second, and a systematic hardware optimization ladder (PTX Tensor Cores, SageAttention, Async DMA, dynamic vendor DLLs, AVX2/Q15/ELF64, WebGPU/WASM SIMD128) to outperform heavy frameworks like ComfyUI, PyTorch, and llama.cpp on consumer hardware.

## When to Use

- The user wants to massively accelerate an AI model (LLM, VLM, DiT, Diffusion, Image/Video/Audio VAE, SSM/Linear-Attention) or any compute-heavy pipeline, simulation, or rendering engine.
- The user wants to execute raw `.safetensors`, `.gguf`, or `.bin` weights directly without Python, PyTorch, ComfyUI, or heavy runtimes.
- The user wants clean, self-contained, zero-artifact runners (`.bat` in-memory C#/PTX on Windows, `.sh`/ELF64 on Linux, or single-file `.html` WebGPU/WASM on Web).
- The user wants to diagnose slow throughput, PCIe/VRAM stalls, WDDM paging, long-prompt latency, NaN divergence, or quantization/rotation artifacts.

## Core Principles

1. **Binary-First Independence**: Parse tensor headers, offsets, scales, and metadata directly from raw binary files. Compile host/device code in RAM or emit raw machine code with zero compiler or Python runtime dependencies.
2. **Math Parity Before Speed**: Lock down exact quantization grids, orthogonal rotations, activations, and positional encodings against a reference before fusing kernels. Fast wrong math is useless.
3. **Clean-Directory Modular Nodes**: Split multi-stage pipelines into autonomous nodes (`01_encode`, `02_infer`, `03_decode`, plus `00_run_pipeline`) communicating via standard `.safetensors` intermediates. Never leave `.exe`, `.obj`, `.asm`, `.bin`, or temp scripts in the workspace.
4. **Adaptive Multi-Tier Hardware Cascade**: Auto-detect hardware at startup and cascade cleanly (`Vendor DLLs -> Raw PTX/Driver JIT -> OpenCL/Vulkan/WebGPU -> Multi-Threaded SIMD/AVX2 CPU`) within strict VRAM budgets so OOM never happens.
5. **Optimistic Fast Path + Invariant Watchdog**: Combine aggressive numerical shortcuts (INT8 IMMA, FP16-accum attention, W4A8 unpack, tiled feathering) with cheap invariant checks (`NaN == 0`, Mean/Std bounds, parity cosine checks) and localized fallback.

## Steps

### Phase 1: Binary Forensics and Mathematical Parity

1. **Inspect raw binary layouts**: Parse `.safetensors` JSON headers (or `.gguf` / custom binary metadata) to map every tensor name, shape, dtype, scale/zero-point, and block size.
2. **Audit subtle math conventions** before writing fast kernels:

   - **Orthogonal rotation matrices**: Verify Regular Hadamard ($H_4^{\otimes 4}/16$) vs standard Sylvester FWHT ($H_2^{\otimes 8}/16$). Mixing them silently corrupts every dot product.
   - **Quantization grids and clamping**: Match exact symmetric/asymmetric rounding bounds (e.g., INT8 `[-127, 127]` vs `[-128, 127]`, W4A8 unpack bit order, group scale layout).
   - **Activations, norms, and positional math**: Confirm SiLU vs SiTU, RMSNorm/GroupNorm epsilon and weight ordering, QK-Norm placement, partial/split-half 2D/3D RoPE dims, and AdaLN basis curves.
   - **Dead branches**: Identify tensors unused in dense forward passes (e.g., compression gates) and skip loading/computing them completely.

3. **Verify parity node-by-node**:

   - Support **Empty/Unconditional Conditioning** in downstream generator nodes so each stage can be isolated and debugged independently.
   - Compare GPU output against a simple FP32 CPU reference on identical inputs. Require `NaN == 0`, matching Layer-0 and final Mean/Std, and `cosSim >= 0.9995` (or `maxErr < 1e-5` for FP32 kernels) before optimizing.

### Phase 2: Zero-Overhead Clean Modular Architecture

Read `references/pipeline-and-portability-spec.md` for full node contracts, UTF-8 multiline CLI handling, unified logging, and Windows/Linux/Web adaptation matrices.

1. **Build autonomous nodes**: Create one standalone runner per stage (`01_*`, `02_*`, `03_*`) plus one persistent session orchestrator (`00_run_pipeline`).
2. **Enforce zero-artifact hygiene**:

   - Compile host wrappers purely in RAM (e.g., C# `GenerateInMemory = true` on Windows, JIT/mmap on Linux/Web) and JIT-compile GPU kernels via driver APIs (`nvcuda.dll`, `libcuda.so`, OpenCL, WGSL).
   - Cache external assets (tokenizers, binary BPE tables) in `%LOCALAPPDATA%` / `$XDG_CACHE_HOME` / IndexedDB, keeping the project folder strictly clean.
   - Open binary weight files with shared read flags (`FileShare.ReadWrite` / read-only `mmap`) to avoid multi-instance lock errors.

3. **Eliminate per-turn startup tax (`00_run_pipeline`)**:

   - Compile all node engines once inside a single persistent host process for 0.00s startup overhead from Run #2 onward.
   - Ingest UTF-8 multiline prompts safely (direct console read + short paste-burst merge, strip UTF-8 BOM, pass via `PROMPT_B64`) so quotes, spaces, and shell symbols (`&`, `%`, `|`) never break execution.
   - Clear the prompt after every run, default to a fresh 64-bit random seed per turn, support `empty` and `exit`/`quit`, and consolidate all node logs per turn into one `pipeline.log`.

### Phase 3: Adaptive Hardware Auto-Detection and Memory Safety

1. **Probe devices and enforce safe VRAM budget**: Query live free VRAM (`cuMemGetInfo_v2`, OpenCL, or WebGPU limits) and reserve OS headroom: `SafeBudget = min(65% TotalVRAM, FreeVRAM - Reserve)`.
2. **Cascade compute tiers automatically**:

   - **Tier 0**: Dynamically probe installed vendor accelerators (`cudnn64_9.dll`, `cublas64_12.dll`) via `LoadLibrary`/`dlopen` with zero build-time dependencies.
   - **Tier 1**: Raw CUDA PTX via `nvcuda.dll` / `libcuda.so` targeting Tensor Core IMMA/HMMA (sm_80+).
   - **Tier 2**: OpenCL / Vulkan / WebGPU compute kernels for AMD, Intel, older NVIDIA, or browsers.
   - **Tier 3**: Multi-threaded SIMD/AVX2 CPU (or WASM SIMD128 / raw ELF64 machine code) fallback.

3. **Guard against OOM and driver timeouts**:

   - Auto-select Full VRAM Residency, Hybrid Hot-VRAM + Pinned-RAM Tail (`PinTail`), or 3-Stage Ring Streaming from `SafeBudget`.
   - For high-resolution VAEs/decoders, verify `3 * FeatBuf <= SafeBudget` and `FeatBuf <= MaxAlloc`. Automatically step down tile size (`64 -> 48 -> 32 -> 24 -> 16`) with feathered border blending when VRAM is constrained.
   - Chunk large GEMMs on slower GPU tiers to stay below Windows WDDM 2-second TDR limits.

### Phase 4: The Singularity Optimization Ladder

Read `references/microarch-and-kernel-playbook.md` for concrete PTX, cuBLAS/cuDNN, Async DMA, AVX2/Q15, and WebGPU/WASM kernel patterns. Execute optimizations in strict order of impact:

1. **Kill CPU-GPU PCIe roundtrips (100% GPU-Resident Forward)**: Keep every norm, Hadamard/ConvRot rotation, RoPE, activation, recurrence, and residual add on GPU. Zero CPU sync between layers.
2. **Saturate hardware Tensor Cores and micro-architecture shortcuts**:

   - Replace scalar GEMMs with tiled IMMA (`mma.sync.aligned.m16n8k32` INT8) and HMMA (`m16n8k16` FP16) using `ldmatrix` and `cp.async.cg.shared.global` 2-stage double buffering.
   - Exploit consumer GPU throughput ratios with SageAttention-style mixed precision: $Q K^T$ in INT8 IMMA (4x throughput) and $P V$ in FP16-accum HMMA (2x throughput) with a `log2` scale shift to prevent FP16 overflow.
   - Keep Linear-Attention / SSM / DeltaNet state matrices completely inside thread registers (zero local spill) to destroy quadratic or CPU recurrence bottlenecks on long prompts.
   - On CPU / raw ELF64 targets, use Q15 (`int16`) AVX2 dot-product kernels when INT8 logit margins are narrow, pin hot layers in L3 victim cache via hybrid `prefetcht0`/`prefetchnta`, enable Transparent Hugepages (THP), and bind threads around offline CCX cores.

3. **Fuse memory-bound passes and align memory layouts**:

   - Fuse `RMSNorm + Modulation + ConvRot FWHT + INT8 Quant` (and `Activation + FWHT + Quant`) into single kernels to erase tens of GBs of intermediate VRAM traffic.
   - Pack Attention Q/K/V as Head-Major FP16 (`[Heads, Tokens, HeadDim]`) so each head stays L2-resident and loads via 128-bit coalesced vector loads (`ld.global.v4.u32`).
   - Implement GroupNorm+SiLU as 1-pass coalesced `f16x2` shared-memory reductions; pre-pack Conv3x3 weights once into NHWC/KRSC `[Cout, 3, 3, Cin]` FP16 for cuDNN or Implicit-GEMM Tensor Cores.

4. **Unify VRAM across nodes and overlap PCIe DMA**:

   - Share one Primary CUDA Context (`cuDevicePrimaryCtxRetain`) and one reusable activation slab (`SHARED_CUDA_ARENA`) across Encoder, Generator, and Decoder so downstream nodes spend ~0 MiB extra VRAM on feature maps.
   - On Windows WDDM, allocate per-layer VRAM blocks (~100-150 MiB each) instead of a single >4 GB slab so the OS never silently pages VRAM to system RAM.
   - For models larger than VRAM, run a 3-Stage Ring Async DMA pipeline (`Multi-thread CPU copy [Slot S] || PCIe Async DMA [Slot S-1] || GPU Compute [Slot S-2]`) synchronized per slot via `cuEventSynchronize`.
   - Keep read-only `mmap` handles persistent across turns (removing ~1s hidden OS `UnmapViewOfFile` teardown latency), hoist step-invariant embeddings outside loops, and add SHA-256 Smart Prompt Caching (`<1 ms` hit) plus binary BPE tokenizer caching.

## Verification Criteria

Confirm all five gates before concluding any optimization pass:

1. **Numerical and Visual Parity**: `NaN == 0`, reference Layer-0 and final stats match, `cosSim >= 0.9995` on verified tensors, and decoded media/text exhibits zero patch artifacts, tile seams, or quantization noise.
2. **Standalone and End-to-End Matrix**: Pass downstream empty-conditioning test, standalone long multiline special-char prompt test, cold Run #1, warm cached Run #2 (new random seed), and warm new-prompt Run #3.
3. **VRAM Safety and Fallbacks**: Peak VRAM remains inside `SafeBudget`, forced tiled mode blends seamlessly, and `FORCE_OPENCL=1` / `FORCE_CPU=1` fallbacks succeed cleanly.
4. **Telemetry Breakdown**: `pipeline.log` proves per-node/per-step latencies, overlapped DMA, and ~0.00s warm startup overhead.
5. **Workspace Hygiene**: Zero stray `.exe`, `.obj`, `.asm`, `.bin`, or temp files remain in the project folder.

## Gotchas

- **Warp-shuffle deadlocks on Ampere+ ITS**: Independent Thread Scheduling (sm_70+) requires exact active masks in `shfl.sync` and explicit `bar.sync 0` before reusing shared memory unions; missing barriers cause silent hangs at Step 1.
- **Windows WDDM >4 GB silent paging**: Requesting a single >4 GB contiguous VRAM buffer on Windows 11 silently spills into system RAM over PCIe, cutting speed 3x-5x without throwing OOM. Always allocate per-layer blocks.
- **Hidden OS `UnmapViewOfFile` latency**: Disposing a multi-GB memory-mapped weight file after every turn burns 0.7s-1.5s of invisible kernel TLB teardown. Keep read-only mmaps alive for the session.
- **Optimizing unverified math**: Writing PTX Tensor Core kernels on top of Sylvester FWHT when the checkpoint uses Regular Hadamard generates ultra-fast noise. Verify exact math on CPU/small resolution first.
- **Shared memory register spill in FlashAttention**: Materializing large score tables or overflowing thread register budgets causes local memory spills. Union Q/K/V shared buffers and keep online softmax state strictly in warp registers.
