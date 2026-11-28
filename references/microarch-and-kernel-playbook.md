# Micro-Architecture and Kernel Optimization Playbook

Reference patterns for writing high-throughput GPU (PTX/cuBLAS/cuDNN/OpenCL/WebGPU) and CPU (AVX2/Q15/ELF64/WASM SIMD128) kernels directly from binary AI weights and compute graphs.

## 1. Binary Quantization and Transform Forensics

Verify these exact details from the binary checkpoint and reference equations before coding fast kernels:

### Regular Hadamard vs Sylvester FWHT (ConvRot)

Many INT8 and W4A8 checkpoints apply a 256-point blockwise orthogonal rotation (`ConvRot`) prior to quantization.

- **Sylvester FWHT ($H_2^{\otimes 8}/16$)**: Recursive $2 \times 2$ butterflies `(a + b, a - b)`.
- **Regular Hadamard ($H_4^{\otimes 4}/16$)**: 4 stages of Radix-4 butterflies with:

```text
H4 = [ 1,  1,  1, -1 ]
     [ 1,  1, -1,  1 ]
     [ 1, -1,  1,  1 ]
     [-1,  1,  1,  1 ]
```

- **Warp-Level Execution**: Run a 256-point Radix-4 transform inside a single 32-thread warp (8 values/thread) via register butterflies + `shfl.sync.bfly` with zero shared-memory bank conflicts.
- **Fusion Rule**: Always fuse `RMSNorm + AdaLN Modulation + Radix-4 FWHT256 + Per-Token INT8 Quant` (and `SiTU/SiLU + FWHT256 + INT8 Quant`) into one kernel so rotated FP32/FP16 activations never hit global VRAM.

### W4A8 and INT8 Scaling

- Match exact symmetric rounding clamps (`[-127, 127]` vs `[-128, 127]`) used by the checkpoint quantizer.
- For W4A8 with prompt length $T > 32$, avoid unpacking 4-bit weights repeatedly per token tile inside a custom scalar kernel. Unpack W4 weights once per layer into a temporary FP16 workspace and invoke `cublasGemmEx` FP16 Tensor Cores (or tiled HMMA PTX).

## 2. GPU Tensor Core Kernel Patterns (Ampere sm_80+ PTX)

### Tiled INT8 IMMA GEMM (128x128x64, 8 Warps)

- Target `mma.sync.aligned.m16n8k32.row.col.s32.s8.s8.s32` to saturate INT8 Tensor Cores (e.g., ~162.6 TOPS on RTX 3070 vs ~1-3 TOPS scalar OpenCL).
- Use `cp.async.cg.shared.global` (16-byte L1 bypass) with a **2-stage double buffer** in shared memory so tile `kt + 64` loads via hardware DMA in parallel with Tensor Core execution on tile `kt`.
- Keep bounds-checking outside the inner K-loop via padding or boundary predication.

### SageAttention Mixed-Precision FlashAttention (Consumer GPU Breakthrough)

Consumer NVIDIA GPUs (e.g., GA104) often halve FP16-accum-FP32 Tensor Core throughput (40.6 TFLOPS) compared to FP16-accum-FP16 (81.3 TFLOPS) and INT8 IMMA (162.6 TOPS).

1. **Fused QK-Norm + RoPE + INT8 Quant**: Write Head-Major `[Heads, nTok, HeadDim]` buffers so each head fits inside GPU L2 cache (~2 MB/head inside 4 MB L2). Quantize Q and K to INT8 directly inside the RoPE epilogue.
2. **Stage 1 ($S = Q K^T$)**: Execute with INT8 IMMA (`m16n8k32`), `ldmatrix.x4`, and `ldmatrix.trans` for 4x throughput.
3. **Register Online Softmax**: Track running max/sum via `shfl.sync.bfly` in warp registers; union shared memory (`sQ`, `sKV`) to eliminate register spills.
4. **Stage 2 ($O = P V$)**: Execute with FP16-accum HMMA (`m16n8k16` FP16 accum) for 2x throughput. Apply a `log2` shift (e.g., `+3.0` on probabilities before FP16 cast, undone on final rescale) to avoid underflow/overflow while maintaining `cosSim > 0.99998`.
5. **128-Bit Coalesced Loads**: Load 8 FP16 values per instruction via `ld.global.v4.u32` with zero scalar `cvt` overhead.

### Register-Resident Recurrences (Linear-GDN / SSM / Mamba)

When architectures combine Linear Attention / Gated DeltaNet with Full Attention:

- Running a $128 \times 128$ recurrence loop on CPU for $T = 256$ tokens burns billions of scalar ops (~4-5s).
- Partition each head/row across GPU threads so the entire $128 \times 128$ state matrix stays inside thread registers (128 regs/thread, zero local spill).
- Keep the entire encoder/SSM forward pass (Conv1D+SiLU, GDN recurrence, GQA+RoPE, MLP, ResAdd) on GPU with zero CPU syncs (compresses 24 layers at $T=256$ from ~5s to ~13 ms with `maxErr < 1e-6`).

### High-Speed VAE / ConvNet Decoding

- **Tier-0 cuDNN 9 FP16-NHWC**: Dynamically load `cudnn64_9.dll` / `libcudnn.so.9`. Pre-pack Conv3x3 weights once into KRSC (`[Cout, 3, 3, Cin]`) FP16 layout and retain them in VRAM across turns.
- **Tier-1 Implicit-GEMM PTX**: Fall back to Implicit-GEMM Conv3x3 on `m16n8k16` Tensor Cores without allocating an `im2col` workspace buffer.
- **1-Pass Coalesced GroupNorm32 + SiLU**: Replace strided channel-major multi-pass reductions with a single coalesced `f16x2` pass accumulating `sum` and `sumSq` in shared memory.
- **Strip Redundant Syncs**: Remove `cuCtxSynchronize` between sequential ResNet blocks; rely on default stream ordering.

## 3. Memory Architecture, WDDM Rules, and Async DMA

### Shared Primary CUDA Context and Unified Arena

- Retain one shared context across all nodes via `cuDevicePrimaryCtxRetain`.
- Allocate one reusable activation arena (`SHARED_CUDA_ARENA`, e.g., 960 MiB) shared sequentially across Encoder -> Generator -> Decoder so downstream high-res decoding costs ~0 MiB extra feature VRAM.

### Windows WDDM >4 GB Paging Trap

- On Windows 10/11 WDDM, requesting one contiguous VRAM allocation over ~4 GB silently migrates the buffer into shared system RAM over PCIe without throwing OOM, slashing speed 3x-5x.
- **Fix**: Allocate VRAM in per-layer blocks (~100-150 MiB each) up to `SafeBudget`, routing tail layers to PinTail DMA.

### 3-Stage Ring Async DMA + PinTail (Models Larger Than VRAM)

When a model (e.g., 22 GB DiT) exceeds physical VRAM (e.g., 8 GB):

1. Pin hot early/repeated layers in dedicated VRAM blocks.
2. If tail layers fit in Host RAM, pack them once into Pinned Host RAM (`PinTail`) so later steps stream via pure hardware PCIe DMA with zero CPU copy.
3. For giant disk/mmap-streamed models, overlap three parallel stages:

   - **CPU Worker Pool (4-6 threads)**: Copies Layer `L+2` from persistent read-only `mmap` into Pinned Host Slot `(L+2) % 3`.
   - **DMA Stream**: Copies Layer `L+1` asynchronously (`cuMemcpyHtoDAsync`) from Pinned Host Slot into GPU Weight Slot `(L+1) % 2`.
   - **Compute Stream**: Executes Layer `L` on GPU Tensor Cores.
   - Sync strictly per slot with `cuEventSynchronize`. Whenever `DMA_time < Compute_time`, PCIe latency disappears completely.

### Eliminating OS Ghost Latency

- Keep multi-GB memory-mapped weight files (`MemoryMappedFile` / `mmap`) open across turns inside persistent sessions. Calling `UnmapViewOfFile` on 5-10 GB files burns 0.7s-1.1s of hidden kernel TLB teardown every turn.

## 4. Bare-Metal CPU, Raw Machine-Code, and Browser Tactics

### x86-64 / ELF64 / AVX2 CPU Acceleration

- **Q15 (`int16`) AVX2 Block Kernels**: When INT8 activations drift on tight logit margins (e.g., `0.0005`), switch inner dot products to Q15 (`int16`) AVX2 (`vpmaddwd`) per block for exact token parity at peak speed.
- **L3 Victim Cache Pinning**: On large-L3 CPUs (e.g., 256 MiB EPYC L3), pin hot weight layers in L3 via hybrid prefetching: `prefetcht0` for cache-resident layers and `prefetchnta` for streaming layers so transient weights do not evict hot layers.
- **Memory and Core Topology**: Enable Transparent Hugepages (THP) to eliminate TLB misses and parse CCX/NUMA topology to pin workers strictly to online physical cores, routing around offline cores and SMT contention.

### WebGPU WGSL and WASM SIMD128 (Browser Acceleration)

- **WebGPU Compute**: Use `f16` storage buffers, subgroup operations, and workgroup-shared tiling (`var<workgroup>`) to mirror PTX shared-memory GEMM and FlashAttention patterns with zero external CDN libraries.
- **WASM SIMD128**: Combine `SharedArrayBuffer` + Web Workers with zero-allocation ring buffers, per-channel symmetric INT8 GEMM (`i16x8.extmul` / `i32x4.dot_i16x8_s`), and OPFS/IndexedDB binary weight caching.
