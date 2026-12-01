# Micro-Architecture, Out-of-Core Streaming & Speculative Shortcuts Playbook

Concrete GPU (PTX/cuBLAS/cuDNN/CUDA Graphs/OpenCL/WebGPU), Out-of-Core (100 GB–1 TB+ NVMe/RAM streaming), and CPU (AVX2/Q15/ELF64/WASM SIMD128) optimization patterns applicable across all AI models and compute workloads.

## 1. Out-of-Core Arithmetic Intensity & Streaming Kernels (ModelSize >> VRAM / RAM)

When `ModelSize >> GPU_VRAM` (e.g., 30 GB, 100 GB, or 1 TB+ model on an 8–24 GB GPU), raw compute is NO LONGER the bottleneck—**PCIe (`12–50 GB/s`) or NVMe (`5–14 GB/s`) weight bandwidth is the bottleneck**. Naive token-by-token `B=1` execution runs at `<1%` GPU utilization. Fix the roofline first:

### A. Speculative Multi-Token Amortization (8x–16x Effective Speedup for Out-of-Core LLMs)
- Streaming 100 GB of weights from NVMe/RAM to verify **1 token** costs the exact same I/O time as verifying **8–16 tokens in parallel**!
- Keep a tiny draft model (e.g., 0.5B–3B, `<1.5 GB`, 100% resident in VRAM, running at 200+ tok/s) or self-draft/MTP heads to propose `K = 8..16` candidate tokens.
- Stream each target layer/expert **once** from RAM/NVMe into GPU ring slots and verify all `K+1` tokens in a single Tensor Core GEMM pass (`M = K+1` still sits squarely inside the memory-bound knee!).
- **Exactness**: Standard speculative rejection sampling guarantees **mathematically identical** output distribution to the 100B–1T target model, while multiplying tokens/sec by the average accepted length (`4x–10x`).

### B. Adaptive Sub-Layer & Matrix-Tile Streaming (Arbitrary Weight Dimensions)
Never assume an entire layer fits inside a VRAM streaming slot. Auto-select the streaming unit so `2 * SlotBytes <= 0.30 * SafeVRAM`:
1. **Layer Slot**: When `LayerBytes <= 0.15 * SafeVRAM` (pack QKV + O + Gate/Up + Down contiguously).
2. **Projection Slot**: Stream one matrix at a time (`QKV`, then `O`, then `Gate/Up`, then `Down`), overlapping the next projection's PCIe/NVMe fetch with the current GEMM.
3. **MoE Expert Slot**: Fetch ONLY the Top-K routed expert matrices (`[Out_e, In_e]`) for the current token/batch; group tokens by expert ID first so each loaded expert runs across all assigned tokens in one batched GEMM.
4. **Row-Tile Out-of-Core GEMM (`O_tile` chunking)**: For giant matrices (e.g., `256k` vocab `lm_head` or `65536 × 16384` dense FFN where even one projection exceeds slot budget), partition the output rows into fixed `64–128 MiB` tiles (`W[o0 : o0+tile, K]`), double-buffer two GPU tile slots, and write partial outputs directly to `Y[B, o0 : o0+tile]` with zero accumulation overhead.

### C. Hybrid GPU + CPU Split Execution Rule (Sparse MoE / Cold Weights)
Do NOT blindly ship cold sparse weights across PCIe for a single token:
- Compute transfer vs CPU compute cost per matrix of `Bytes` at batch size `B`:
  - `T_pcie = Bytes / PCIe_BW` (e.g., `16 MiB / 24 GB/s = 0.67 ms`)
  - `T_cpu  = (2 * B * Params) / CPU_Eff_OPs` (for `B=1` on a quantized 4-bit/8-bit expert, CPU RAM bandwidth `60–100 GB/s` is often **2x–4x faster** than PCIe Gen4 `24 GB/s`!).
- **Rule**: Pin Attention, Shared Experts, and Hot Routed Experts on GPU; execute Cold Routed Experts directly on multi-core AVX2/AVX-512/AMX CPU in System RAM whenever `B <= B_crossover` (typically `B <= 4`), returning only the tiny `[B, Hidden]` partial vector (`~16 KB`) back to GPU!

## 2. Speculative Algorithmic Shortcuts + Watchdog Patterns

Apply algorithmic complexity reduction *before* micro-optimizing kernels. Every speculative shortcut MUST follow the 4-layer contract: **Fast Path -> Cheap Watchdog (`<5%` overhead) -> Localized Fallback -> 4-Field Deterministic Log** (`algo_version`, `input_state`, `random_seed`, `violation_metric`).

### Progressive Multigrid & Variance-Preserving Resampling (Diffusion / Video / PDE Solvers)
- **Coarse Early Steps (`1/2` resolution)**: Average-pool Gaussian noise with variance preservation:
  $$\epsilon_c = \frac{1}{2}(\epsilon_{00} + \epsilon_{01} + \epsilon_{10} + \epsilon_{11}) \sim \mathcal{N}(0, I)$$
  Run the full network on $1/4$ the spatial tokens (4x-8x faster due to quadratic attention), estimate $\hat{x}_0 = x_t - \sigma_t v_t$, bilinear-upsample $\hat{x}_0$, and re-inject target-resolution noise along the flow trajectory: $x_{t_1} = t_1 \epsilon_{\text{full}} + (1 - t_1)\text{Up}(\hat{x}_0)$.
- **Non-Integer Intermediate Grids (`3/4` resolution)**: When resampling initial noise $\epsilon_{\text{full}}$ with bilinear weights $(w_{00}, w_{01}, w_{10}, w_{11})$, renormalize by the $L_2$ norm $w'_{ij} = w_{ij} / \sqrt{\sum w^2}$ so noise variance stays strictly $1.0$ (prevents blurred/over-smoothed textures).
- **Terminal Closure**: If the final schedule step satisfies $\sigma_{N-1} \le 0.02$, merge its delta directly into step $N-2$ ($\Delta t = 0 - \sigma_{N-2}$), cutting an entire forward pass with negligible error.

### Warp-Level Dynamic Attention Block Sparsity (SageAttention / FlashAttention)
- After computing the INT8 IMMA score tile $S = Q K^T$ (e.g., 64 keys) and finding the tile's row maxima `nm0, nm1`:
  - Check per thread whether `(m_running - nm) > 14.0` (attention weight $< 2^{-14} \approx 6\times 10^{-5}$).
  - Issue `vote.sync.all.pred %pSkip, %pRowSkip, 0xffffffff;` across the warp.
  - If `%pSkip` is true (all 32 lanes agree the tile contributes zero mass), branch directly past `ex2`, FP16 packing, `ldmatrix` V, and all `P*V` Tensor Core `mma` instructions.

### Domain-Specific Watchdogs & Auto-Fallback
- **Diffusion / Latent Watchdog**: Scan output tensor once for `NaN/Inf`, `Std < 0.05 || Std > 10.0`, or `|Min|,|Max| > 100.0`. On trip -> restore initial noise, disable speculative attention/multigrid, and re-run Exact FlashAttention.
- **FP16-Accum Conv / VAE Watchdog**: Sample 256 strided pixels of the decoded output; if dynamic range `max - min < 3` -> disable FP16-accum (`_allowFp16Accum = false`), clear cuDNN algo cache, and re-decode in FP32-accum.
- **LLM / Quantization Margin Watchdog**: If INT8 top-1 vs top-2 logit margin falls below threshold (or KV-cache quantization drift exceeds bound), re-evaluate only the ambiguous step/head in Q15/FP16.

## 3. Zero-Barrier Micro-Architecture & Cross-Layer Kernel Fusion

### Zero-Barrier, Zero-Smem Warp-Resident Radix-4 FWHT256
Many quantized checkpoints (INT8/W4A8 ConvRot) use a 256-point Regular Hadamard rotation ($H_4^{\otimes 4}/16$):
```text
H4(a0,a1,a2,a3): s = a0+a1+a2+a3; out = (s - 2*a3, s - 2*a2, s - 2*a1, s - 2*a0)
```
- Map 256 elements onto **1 warp (32 lanes × 8 registers `%v0..%v7`)** with coalesced `ld.global.v4.f32`.
- Stage 1: Local Radix-4 on `(%v0..%v3)` and `(%v4..%v7)` in registers.
- Stage 2: `shfl.sync.bfly` with deltas `{1, 2, 3}`.
- Stage 3: `shfl.sync.bfly` with deltas `{4, 8, 12}`.
- Stage 4: `shfl.sync.bfly` with delta `16` combining `%v0..%v3` with `%v4..%v7`, multiplying by `1/16` (`0f3D800000`).
- **Result**: **0 bytes shared memory, 0 `bar.sync`**, maximum ILP.

### 1-Warp-Per-Head Causal GQA / FlashAttention (Short-to-Medium Context)
- When `HeadDim <= 256`, assign 1 warp per `(head, query_token)` holding the full query vector (and optional output gate) in registers (`8 regs/lane` via `v4.f32`).
- Stream K/V tokens linearly, reduce dot-product via 5 `shfl.sync.bfly` ops, update online softmax `(m, l, o0..o7)` purely in registers, and apply output gating in the epilogue. Zero shared memory, zero `bar.sync`.

### Cross-Layer Boundary Fusion (Eliminating Global VRAM Roundtrips)
1. **Direct INT32 GEMM Consumption**: Feed raw `INT32` accumulators (`CUDA_R_32I`) from `cublasGemmEx` directly into the next kernel (`res_gate_rmsnorm_fwht_i8`, `qk_norm_rope_sage`, `situ_fwht256_quant_i8`) and multiply `cvt.rn.f32.s32(y) * xsc * wsc` in registers.
2. **Deferred Cross-Layer Residual Add (`pendingRes`)**: Fold Layer `L-1`'s residual add into Layer `L`'s fused `RMSNorm + Mod + FWHT + Quant` prologue so `X` is updated, normalized, rotated, and quantized in a single global memory pass.
3. **FP16 Shared-Memory Packing for Wide FFN Fusion**: Store wide rotated intermediates (e.g., `K = 8192`) as **FP16 (`sRot16[8192]`, 16 KB)** in shared memory between amax reduction and INT8 quant to double occupancy with zero INT8 loss.
4. **Post-cuDNN Epilogue Fusion (ConvNets / Vision / VAE)**:
   - Fuse `Conv1 Bias Add + GroupNorm2 (sum, sumSq)` into one pass (`add_bias_gn32_sum_nhwc_f16`).
   - Fuse `Conv2 Bias Add + Shortcut Residual Add` into one `add_bias_res_nhwc_f16` kernel.
   - Fuse `Final Conv + Clamp/Quantize + Media Format` directly on GPU (`conv_out_png_raw_f16` with leading `0x00` PNG filter byte, or raw RGB24 byte input normalization directly inside `conv3x3_in3_nhwc_f16`).

## 4. Tensor Core Saturation, Runtime Auto-Tuning & CUDA Graphs

### Runtime Micro-Benchmark Auto-Tuner (Tier 0 Vendor DLLs)
- **cuBLAS INT8/FP16/BF16 Auto-Tuner**: On first encounter of a padded token count `nCu`, time 4 iterations of candidate algorithms (`{99, 104, 106, 108, 109, 112}` for INT8 `cublasGemmEx`) per unique `(O, K)` projection shape (`QKV`, `O`, `UP`, `DN`) and cache winners in RAM.
- **cuDNN9 Dual-Axis Auto-Tuner**: Keyed by `(Cin, Cout, H, W, pad, stride, accumMode)`, probe `(ComputeType: FP16_ACCUM vs FP32_ACCUM) × (Algo: IMPLICIT_PRECOMP_GEMM, WINOGRAD, WINOGRAD_NONFUSED)` within `ws <= wsLimit`, benchmark, and cache `(bestAlgo, bestComp, bestWs)`.
- **W4A8 / INT4 Smart Dispatch**: For `T > 16` (prefill/diffusion), unpack 4-bit weights once per layer at 400+ GB/s (`w4_unpack_f16`) into a shared FP16 scratch buffer and invoke `cublasGemmEx` FP16 Tensor Cores; for `T == 1` (LLM decode), use fused dequant-GEMV directly in registers.

### GPU Tensor Core PTX Primitives (sm_80+)
- **Tiled INT8 IMMA GEMM (`128x128x64`)**: `mma.sync.aligned.m16n8k32.row.col.s32.s8.s8.s32` + `cp.async.cg.shared.global` 16B bypass + stride-padded double-buffered shared memory.
- **SageAttention Mixed-Precision FlashAttention**: Head-Major `[H, N, D]` INT8 Q/K -> $S = Q K^T$ in INT8 IMMA (`m16n8k32`, 4x) -> online softmax + Warp Block Sparsity -> $O = P V$ in FP16-accum HMMA (`m16n8k16.f16.f16.f16.f16`, 2x) with `+3.0` `log2` shift.
- **Register-Resident Recurrences (SSM / Mamba / Linear-GDN / RWKV)**: Keep the entire `128x128` hidden state matrix across thread registers (`128 regs/thread`, 0 local spill) inside one block per head.
- **CUDA Graphs for Resident Layers**: Capture fixed-shape resident layer sequences (`cuStreamBeginCapture` -> `cuGraphLaunch`) to eliminate CPU kernel-launch overhead.

## 5. Multi-Stage Async DMA Pipelines & Bare-Metal CPU / Web Tactics

### 3-Stage (RAM -> VRAM) & 4-Stage (NVMe -> RAM -> VRAM) Ring Pipelines
Overlap independent hardware queues using per-slot CUDA events and OS async I/O handles:
- **Stage 0 (Regime 3 Out-of-Core only — Async NVMe Thread/IOCP/`io_uring`)**: Sector-aligned (`4096B`) unbuffered read of Unit `U+2` into Pinned Host Ring Slot `(U+2) % 3`.
- **Stage 1 (CPU Multi-Thread Pack/Decompress — if needed)**: Pack/align Unit `U+1` into Pinned Host Slot `(U+1) % 3` (0.0 ms when pre-packed in `PinTail` or aligned on NVMe).
- **Stage 2 (PCIe Copy Stream `_cuStreamCopy`)**: `cuMemcpyHtoDAsync` Unit `U` into GPU Weight Slot `U % 2` -> `cuEventRecord(evCopy)`.
- **Stage 3 (GPU Compute Stream `_cuStreamComp`)**: `cuStreamWaitEvent(evCopy)` -> compute Unit `U` -> `cuEventRecord(evComp)` to recycle the GPU slot.

### Bare-Metal CPU (x86-64 / AVX2 / ELF64) & Browser (WebGPU / WASM SIMD128)
- **CPU Q15 (`int16`) AVX2**: Use `vpmaddwd` Q15 block kernels when INT8 dot products lose accuracy on tight margins.
- **L3 Victim-Cache Pinning**: Use `prefetcht0` for hot/reused layers and `prefetchnta` for streaming layers so cold weights never evict hot layers from L3. Enable Transparent Hugepages (THP) and pin threads strictly to physical CCX/NUMA cores.
- **WebGPU WGSL**: Mirror PTX patterns with `f16` storage buffers, `var<workgroup>` shared tiling, `subgroupAdd`/`subgroup_matrix` (with portable fallbacks requiring zero unsafe flags), and 1-submit command batching.
- **WASM SIMD128**: `SharedArrayBuffer` + Web Workers + zero-allocation ring buffers + `i16x8.extmul`/`i32x4.dot_i16x8_s` INT8 kernels + OPFS/IndexedDB chunked streaming (for models larger than browser JS heap!).
