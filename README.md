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
