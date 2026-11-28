Windows Bare-Metal Example: MOSS-Image 1024x1024 (4-File .bat Pipeline)
A complete, zero-Python, zero-artifact reference implementation of the `speedupeverything` methodology running Qwen3.5-9B (W4A8) + MOSS-Image 5B (INT8) + FLUX.2 Small VAE directly from raw `.safetensors` weights on Windows.
Zero dependencies: No Python, PyTorch, ComfyUI, C++ toolchain, or external `.exe` binaries.
Clean workspace: C# hosts compile strictly in RAM (`GenerateInMemory = true`); CUDA PTX kernels JIT-compile via `nvcuda.dll`; tokenizers auto-cache outside the project folder in `%LOCALAPPDATA%\MOSS_Pipeline\`.
Adaptive hardware cascade: Automatically selects the fastest safe backend (`cuDNN9/cuBLAS -> Raw CUDA PTX Tensor Cores -> OpenCL -> Multi-Threaded CPU`), scaling cleanly from 8GB+ GPUs down to 2GB/4GB/6GB GPUs and pure CPU.
1. Required Model Files
Place these three `.safetensors` checkpoints in the same folder as the 4 `.bat` scripts (weights are excluded from Git):
Node	Expected Filename	Architecture
Node 1	`qwen3.5_9b_w4a8_gptq.safetensors`	Qwen3.5-9B W4A8 Text Encoder (32L: Linear-GDN + GQA)
Node 2	`TEST_MOSS_INT8_Model_00001_.safetensors`	MOSS-IMAGE-SFT 5B INT8 DiT (42L, ConvRot Radix-4 Hadamard)
Node 3	`flux2-vae_small.safetensors`	FLUX.2 Small VAE Decoder
> **Tokenizer:** `qwen_tokenizer.json` is automatically downloaded and cached on first launch at `%LOCALAPPDATA%\MOSS_Pipeline\`.
2. Quick Start
If you downloaded the scripts via a browser ZIP instead of `git clone`, unblock them once in PowerShell so Windows SmartScreen does not prompt:
```powershell
Unblock-File *.bat
```
Double-click `00_run_pipeline.bat` (or launch it from Windows Terminal / CMD).
Wait ~1.2s for one-time in-memory compilation, then paste any single-line or multiline prompt and press Enter.
The generated 1024x1024 image is saved to `moss_out.png` and full per-turn telemetry is written to `pipeline.log`.
Interactive Commands
Multiline and special characters: Quotes, `&`, `%`, `|`, spaces, and Unicode are handled natively via UTF-8 console ingestion.
`empty`: Skip Node 1 and run unconditional (`[1, 4096]` zeros) generation.
`exit` or `quit`: Release persistent VRAM allocations cleanly and close.
Seed behavior: Defaults to a fresh 64-bit random seed every turn. Re-entering the same prompt triggers Smart Prompt Cache (`0.000s` Node 1) for rapid seed exploration.
3. Modular 4-Node Architecture
File	Role	Input -> Output
`00_run_pipeline.bat`	Persistent session orchestrator (0.00s warm startup, unified `pipeline.log`)	Interactive prompt / CLI -> runs Nodes 1 to 3 sequentially
`01_qwen_encode.bat`	Node 1: 100% GPU-resident W4A8 Text Encoder + SHA-256 Prompt Cache	Prompt / `PROMPT_B64` -> `qwen_context.safetensors`
`02_moss_4step.bat`	Node 2: 4-step DiT with cuBLAS INT8, SageAttention-v5, Async DMA, Shared Arena	`qwen_context.safetensors` (optional) -> `moss_latent.safetensors`
`03_vae_decode.bat`	Node 3: cuDNN9 FP16-NHWC / PTX Implicit-GEMM VAE with Adaptive Tiling	`moss_latent.safetensors` -> `moss_out.png`
4. Standalone Testing and Environment Overrides
Each node can be executed independently for debugging or parity checks:
```bat
:: Run Node 1 standalone with spaces/special characters
01_qwen_encode.bat Cinematic rainy night street in Tokyo, neon reflections

:: Run Node 2 standalone (delete qwen_context.safetensors to test Empty Conditioning)
02_moss_4step.bat 64 64 4

:: Run Node 3 standalone
03_vae_decode.bat
```
Supported Environment Variables
Variable	Effect
`RUN_ONCE=1`	Execute a single prompt via `00_run_pipeline.bat "your prompt"` and exit
`FORCE_QWEN=1`	Bypass Smart Prompt Cache and force full 32-layer Qwen re-encoding
`VAE_TILE=32`	Force Adaptive Tiled VAE Decode (feathered tile blending) to simulate low-VRAM GPUs
`FORCE_OPENCL=1`	Bypass CUDA/PTX and run on portable OpenCL GPU kernels (AMD / Intel / older NVIDIA)
`FORCE_CPU=1`	Force multi-threaded CPU execution (slower by ~20x to 50x, zero GPU required)
5. Hardware Compatibility and Benchmark
High/Mid VRAM (8GB+): Retains hot DiT layers in per-layer VRAM blocks (avoiding Windows WDDM >4GB silent paging), shares a single 960 MiB activation arena across all 3 nodes, and runs full-frame FP16-NHWC VAE decode with 0 MiB extra feature allocation.
Low VRAM (2GB / 4GB / 6GB): Automatically streams DiT weights via async PCIe DMA and steps down VAE tile size (`64 -> 48 -> 32 -> 24 -> 16`) with feathered border blending to prevent OOM.
CPU Only: Automatically falls back to multi-threaded CPU kernels and tiled VAE decoding.
Verified Numbers (RTX 3070 8GB, Windows 11, 1024x1024, 4 Steps)
Scenario	Node 1 (Qwen 9B)	Node 2 (MOSS 5B, 4 Steps)	Node 3 (VAE -> PNG)	Total Wall-Clock
Cold Run #1 (New Prompt)	1.83s (incl. BPE load)	4.34s (incl. VRAM warm-up)	0.58s	6.78s
Warm Run #2+ (Cached Prompt, New Seed)	0.00s (SHA-256 hit)	3.03s - 3.13s	0.35s - 0.36s	3.43s - 3.49s
ComfyUI (PyTorch Reference)	-	-	-	5.45s - 6.13s
