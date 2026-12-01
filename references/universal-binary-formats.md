# Universal Binary Format Forensics & Cross-Domain Parity Reference

Every AI model—from a 10 MB edge detector to a 1 TB+ 256-shard frontier LLM/MoE—is a **binary tensor container** paired with a **deterministic mathematical graph**. This reference provides zero-dependency parsing blueprints for single-file and multi-shard formats, plus parity checklists across all AI domains.

## 1. Universal Binary Container Parsing (Zero Framework Dependencies)

All single-file and multi-shard containers map into one unified virtual descriptor table:
`TensorDesc { ShardId, Name, Shape[], Dtype/QuantType, ByteOffset, ByteLength, Scale/ZeroPoint? }`
`ShardEntry { ShardId, FilePath, FileSize, MmapBase?, DirectHandle? }`

| Format | Binary Layout | Zero-Dependency Parsing Strategy | Key Pitfalls |
| :--- | :--- | :--- | :--- |
| **`.safetensors` (Single & Sharded)** | `[u64 LE hdr_len][UTF-8 JSON header][raw aligned tensor data]`. Sharded sets include `model.safetensors.index.json` (`weight_map: tensor -> shard_file`). | Read 8 bytes per shard -> parse JSON -> `abs_offset = 8 + hdr_len + data_offsets[0]`. For 100 GB–1 TB+ archives, index all shard headers (a few MB total) in `<50 ms` without reading tensor bodies! | Mixes `BF16`, `F16`, `F32`, `I8`, `U8` (packed W4), `F8_E4M3`. On `ModelSize > 0.60 * AvailRAM`, open shards with unbuffered Direct I/O instead of faulting all shards into RAM. |
| **`.gguf` / `.ggml` (Single & Split)** | `[Magic "GGUF"][u32 ver][u64 n_tensors][u64 n_kv][KV metadata...][Tensor info...][align pad][raw blocks]`. Split files named `*-00001-of-00016.gguf`. | Stream binary headers linearly across split files; align data section to `general.alignment` (default 32B); map each tensor to `(ShardId, abs_offset)` and compute block byte size from `ggml_type` (`Q4_0`, `Q4_K`, `Q6_K`, `IQ4_XS`, `Q8_0`). | K-quant super-blocks (`d`, `dmin`, 6-bit packed scales) have strict bit layouts; verify dequant on 1 block before writing GEMM. |
| **`.onnx` (+ Multi-File `.onnx.data`)** | Wire-format **Protobuf** (`ModelProto` -> `GraphProto` -> `node[]`, `initializer[]`, `input[]`, `output[]`). | Write a ~120-line zero-dep Protobuf varint/length-delimited reader: extract `TensorProto` (`dims`, `data_type`, `raw_data` or `external_data` `{location, offset, length}`) and `NodeProto` (`op_type`, `input`, `output`, `attribute`). | Models `>2 GiB` (up to 100 GB+) store raw weights across external binary blobs (`external_data`). Resolve `QLinearConv` / `QuantizeLinear` + `DequantizeLinear` into fused INT8 ops. |
| **`.tflite` / `.lit` / `.litertlm` / `.task`** | **FlatBuffers** binary (`[u32 root_offset][Magic "TFL3" or container TOC][vtables & tables][buffers[]]`). `.task`/`.litertlm` are ZIP/container bundles wrapping `.tflite` + tokenizer/metadata. | Parse FlatBuffers directly via little-endian `u32`/`i32` relative offsets (no schema compiler): read `Model -> buffers[]` for raw payload offsets/lengths and `subgraphs[0] -> tensors[] / operators[]`. | Default tensor layout is **NHWC** (unlike PyTorch/ONNX NCHW). Per-channel affine quantization uses `quantization.scale[]` + `zero_point[]` along `quantized_dimension`. |
| **`.pt` / `.pth` / `.ckpt`** | Standard **ZIP** archive (`archive/data.pkl` + uncompressed `archive/data/0`, `data/1`, ...). | Parse ZIP Central Directory (zero-dep) to get exact file offsets of `data/*` blobs inside `.pt`—most are stored uncompressed (`method == 0`) for direct `mmap` or Direct I/O! Run a tiny safe-opcode Pickle scanner (no Python, zero arbitrary execution) to map `storage_key -> name, shape, stride, dtype`. | Never execute arbitrary pickle opcodes. Handle `storage_offset` and non-contiguous strides when slices share one storage blob. |
| **`.bin` (Raw / HF / Whisper / Custom)** | Either ZIP-based PyTorch `.bin` (see `.pt`), or raw header + contiguous tensor dumps (`[Magic/Config struct][raw weights...]`). | Inspect first 4 bytes: `50 4B 03 04` -> ZIP/PyTorch; `67 67 6D 6C`/`67 67 75 66` -> GGML/GGUF; otherwise parse fixed C-struct config header and compute cumulative byte offsets sequentially. | Verify endianness, padding alignment, and whether embeddings are tied with `lm_head`. |
| **`.npz` / `.npy` / `.mlpackage`** | `.npz`: ZIP of `.npy` (`\x93NUMPY` + header dict + raw bytes). `.mlpackage`: directory/bundle containing MIL graph + `weight.bin` blob (`[blob_hdr][chunk_hdr][raw weights]`). | Parse ZIP/directory -> read `.npy` header shape/dtype or CoreML `weight.bin` chunk offset table -> map directly into `TensorDesc`. | Check Fortran (`'fortran_order': True`) vs C-order in `.npy` and FP16/INT8 LUT blocks in CoreML blobs. |

## 2. Sector-Aligned Access Rules for 100 GB – 1 TB+ Archives

When `TotalWeightBytes > 0.60 * AvailRAM`, standard `mmap` or buffered file I/O causes OS page-cache thrashing and memory starvation:

1. **Lazy Multi-Shard Handle Pool**: Open shard files with unbuffered direct flags (`FILE_FLAG_NO_BUFFERING | FILE_FLAG_OVERLAPPED` on Windows; `O_DIRECT` + `io_uring` on Linux) and bound active OS file descriptors (e.g., LRU pool of 32 open handles for 256-shard 1 TB models).
2. **4096-Byte Sector Alignment Math**: Unbuffered NVMe reads require file offset, buffer pointer, and transfer length to be multiples of the physical sector size (`SECTOR = 4096`):
   ```text
   aligned_off   = abs_offset & ~(4096 - 1)
   lead_pad      = abs_offset - aligned_off
   aligned_len   = ((lead_pad + byte_len) + 4095) & ~4095
   tensor_ptr    = aligned_pinned_buf + lead_pad
   ```
3. **Sub-Tensor / Row-Slice Direct Addressing**: For giant matrices (`[65536, 16384]`) or packed MoE expert tensors (`[256, Out, In]`), compute exact slice byte offsets (`tensor.ByteOffset + expert_id * expert_stride` or `+ tile_row * row_bytes`) so only the required bytes are ever read from NVMe.

## 3. Universal Static Graph Normalization (Pre-Execution Compiler Pass)

When loading a graph-bearing binary (`.onnx`, `.tflite`/`.lit`, `.mlpackage`) or coding a known architecture:

1. **Constant Folding**: Precompute static `Shape`, `Gather`, `Unsqueeze`, `Cast`, `Transpose`, and `BatchNorm` folding (`W_fused = W * gamma / sqrt(var + eps)`, `b_fused = (b - mean) * gamma / sqrt(var + eps) + beta`) once at load time.
2. **Layout Canonicalization**:
   - **ConvNets / VAEs / Vision**: Canonicalize to **NHWC** activations and **KRSC** (`[Cout, Kh, Kw, Cin]`) FP16 weights for Tensor Core / cuDNN alignment.
   - **Attention**: Canonicalize Q/K/V to **Head-Major** (`[Heads, SeqLen, HeadDim]`) so each head stays L2-resident with coalesced `128-bit` loads.
   - **Linear / GEMM**: Keep weights transposed `[Out, In]` (row-major) so `W * X^T` maps directly to `opA=T, opB=N` Tensor Core layouts with coalesced K-dimension streaming.
3. **Dead Branch & Training Op Elimination**: Strip `Dropout`, `Identity`, unused auxiliary heads, and inactive routing gates before allocating buffers.

## 4. Cross-Domain Mathematical Parity Checklists

Verify these exact details against a reference before enabling fused or speculative fast paths:

### A. LLMs, SLMs, MoE & Reasoning Models (1B to 1T+)
- **Tokenization**: Byte-level BPE vs SentencePiece Unigram vs WordPiece; exact special token IDs (`<|im_start|>`, BOS/EOS, `<think>`), chat template newlines, and NFC/NFKC normalization. Cache parsed vocab/merges into a compact binary file in user AppData (`0 ms` warm load).
- **Norms & RoPE**: RMSNorm weight `w` vs `(1 + w)` (Qwen/Gemma variants); RoPE `theta` (10k, 500k, 1M, 10M), partial rotary factor, split-half (`[0..D/2-1, D/2..D-1]`) vs interleaved pairs (`[2i, 2i+1]`), YaRN/NTK scaling factors.
- **Attention & Recurrence**: GQA head repeat ratio (`n_q / n_kv`), MLA (Multi-Head Latent Attention) low-rank KV compression + decoupled RoPE, QK-Norm placement (before RoPE!), Attention sink/sliding window, Logit soft-capping (`cap * tanh(x / cap)`), and Hybrid SSM/Linear-GDN/Mamba decay/softplus/beta formulas.
- **MoE**: Top-K router softmax/sigmoid *before* vs *after* top-k selection, routed scaling factor, router bias terms (DeepSeek-V3 auxiliary-loss-free bias), and shared expert residual addition.
- **Parity Gate**: Greedy argmax token parity over 32+ generated tokens and Layer-0/final logit `cosSim >= 0.9998` (use Q15 AVX2 or FP16/FP32 accum when top-2 logit margin `< 1e-3`).

### B. Diffusion, Flow-Matching, DiT & Image/Video VAEs
- **Noise Schedule & Velocity**: Flow Matching (`x_t = sigma * eps + (1 - sigma) * x_0`, Euler `x += (sigma_next - sigma) * v`) vs DDPM/EDM (`eps` / `v` / `x_0` prediction), time-shift formula `s*t / (1 + (s-1)*t)`, and exact timestep scaling (`sigma * 1000`).
- **Positional Embeddings**: 2D/3D/4D RoPE coordinate centering (`y - (H-1)/2`, text offset `nText`), sinusoidal time embedding `cos`/`sin` ordering (`[cos, sin]` vs `[sin, cos]`).
- **Quantization & Rotations**: Regular Hadamard ($H_4^{\otimes 4}/16$) vs Sylvester FWHT ($H_2^{\otimes 8}/16$); `SiTU` vs `SiLU` vs `GeLU`; AdaLN shift/scale/gate slice offsets (`(1 + scale) * norm(x) + shift`).
- **VAE Conventions**: Latent patchify/unpatchify channel interleaving, BatchNorm/Channel-Norm denormalization (`z * sqrt(var + eps) + mean`) vs scalar `scaling_factor`/`shift_factor`, asymmetric Conv2D stride-2 padding (`pad_right=1, pad_bottom=1` in encoders).
- **Parity Gate**: Empty-conditioning standalone check, `NaN == 0`, matching latent Mean/Std, `cosSim >= 0.9995`, zero tile seams.

### C. Vision (ViT, Swin, ConvNeXt, YOLO, DETR, SAM, Depth, OCR)
- **Preprocessing**: Exact resize interpolation (bilinear align_corners=false vs bicubic vs letterbox pad value `114`), color order (RGB vs BGR), normalization (`(x/255 - mean) / std` vs `x/127.5 - 1`). Fuse preprocessing directly into the first GPU kernel (`conv3x3_in3` reading raw RGB24 bytes!).
- **Spatial Operators**: Window shift/masking in Swin, deformable attention grid sampling bounds, anchor/stride decoding and DFL softmax in YOLO, and prompt/mask encoder alignment in SAM.
- **Post-Processing**: Run confidence filtering, box decoding, and NMS on GPU to avoid transferring massive `[8400, 84]` raw logit tensors back to CPU.
- **Parity Gate**: Top-K class/box IoU `>= 0.99`, mask Dice/IoU `>= 0.995`, max feature map error `< 1e-3` (FP16).

### D. Audio, Speech & Multimodal (Whisper, Conformer, EnCodec, TTS)
- **Frontend DSP**: Exact STFT window (Hann periodic vs symmetric), FFT length, hop length, Slaney vs HTK Mel filterbank, and `log10`/clamping floor (`max(x, max_val - 8.0)`). Execute STFT/Mel directly on GPU or SIMD CPU.
- **Streaming & Causality**: Causal Conv1D ring-buffer state carry-over across chunks, exact lookahead frames, and vocoder phase/overlap-add boundaries.
- **Parity Gate**: Mel spectrogram `maxErr < 1e-4`, audio waveform SNR `>= 40 dB` (FP16) or exact transcript match.

### E. RL Policies, World Models & Physics/Swarm Simulations
- **Numerical Stability**: Exact action-space squashing (`tanh`), observation running mean/var clipping, and conservation invariants (energy, mass, momentum, topology).
- **Zero-Copy Loop**: Fuse environment state update + neural policy forward + action application in one GPU compute pass or WASM SIMD128 worker loop so CPU-GPU sync happens only for rendering/logging.
