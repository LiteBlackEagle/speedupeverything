@echo off
chcp 65001 >nul
setlocal
cd /d "%~dp0"
title [NODE 1/3] QWEN3.5-9B W4A8 TEXT ENCODER

set "NODE_ARGS=%*"
powershell -NoProfile -ExecutionPolicy Bypass -Command "$lines=[IO.File]::ReadAllLines('%~f0'); $idx=[Array]::IndexOf($lines,'::PS_NODE_START::'); $code=($lines[($idx+1)..($lines.Length-1)] -join [Environment]::NewLine); $p=''; if($env:PROMPT_B64){$p=[Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($env:PROMPT_B64))} elseif($env:NODE_ARGS){$p=$env:NODE_ARGS.Trim(); if($p.Length -ge 2 -and $p.StartsWith('\"') -and $p.EndsWith('\"')){$p=$p.Substring(1,$p.Length-2)}}; if([string]::IsNullOrWhiteSpace($p)){$p='asian male handsome model'}; & ([ScriptBlock]::Create($code)) -Prompt $p"
exit /b %errorlevel%

::PS_NODE_START::
param([string]$Prompt = "asian male handsome model")
$ErrorActionPreference = 'Stop'

$csCode = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.MemoryMappedFiles;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading.Tasks;
using System.Web.Script.Serialization;

public unsafe class QwenNodeEngine {
    static StreamWriter _log;
    static Stopwatch _swAll;

    static void Log(string tag, string msg) {
        string line = string.Format("[{0:000.000}s][QWEN][{1,-5}] {2}", _swAll.Elapsed.TotalSeconds, tag, msg);
        Console.WriteLine(line);
        if (_log != null) { _log.WriteLine(line); _log.Flush(); }
    }

    // ==================== TIER 0/1: CUDA EXTREME v6 (100% GPU PIPELINE + W4->FP16 cuBLAS + 3-SLOT ASYNC DMA) ====================
    // - ALL 32 layers (RMSNorm, Warp-FWHT256, Conv1d, Linear-GDN in 128 regs, Full-GQA, SiLU*Up, ResAdd) execute 100% on GPU!
    // - ZERO activation PCIe roundtrips & ZERO mid-layer CPU stalls (constant ~0.6-0.8s even for 256-token long prompts!)
    // - Tier 0: Auto-detected cublas64_13/12.dll FP16 Tensor Core (W4->FP16 unpack + cuBLAS: 92ms @ T=23, 161ms @ T=256!)
    // - Tier 1: Pure PTX w4a8_linear_cu fallback when cuBLAS is unavailable -> Tier 2: OpenCL -> Tier 3: Multi-threaded CPU
    // - Shares 960 MiB SHARED_CUDA_ARENA with MOSS & VAE -> only ~14 MiB persistent VRAM overhead!
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr LoadLibrary(string path);
    [DllImport("kernel32.dll")] static extern IntPtr GetProcAddress(IntPtr hMod, string procName);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int D_CbCreate(out IntPtr handle);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int D_CbDestroy(IntPtr handle);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int D_CbSetStream(IntPtr handle, IntPtr stream);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int D_CbGemmEx(
        IntPtr handle, int opA, int opB, int m, int n, int k,
        IntPtr alpha, ulong A, int Atype, int lda,
        ulong B, int Btype, int ldb,
        IntPtr beta, ulong C, int Ctype, int ldc,
        int computeType, int algo);

    [DllImport("nvcuda.dll")] static extern int cuInit(uint flags);
    [DllImport("nvcuda.dll")] static extern int cuDeviceGetCount(out int count);
    [DllImport("nvcuda.dll")] static extern int cuDeviceGet(out int dev, int ord);
    [DllImport("nvcuda.dll")] static extern int cuDeviceGetName(byte[] name, int len, int dev);
    [DllImport("nvcuda.dll")] static extern int cuDeviceGetAttribute(out int pi, int attrib, int dev);
    [DllImport("nvcuda.dll")] static extern int cuDevicePrimaryCtxRetain(out IntPtr ctx, int dev);
    [DllImport("nvcuda.dll")] static extern int cuDevicePrimaryCtxRelease_v2(int dev);
    [DllImport("nvcuda.dll")] static extern int cuCtxSetCurrent(IntPtr ctx);
    [DllImport("nvcuda.dll")] static extern int cuMemGetInfo_v2(out ulong free, out ulong total);
    [DllImport("nvcuda.dll")] static extern int cuModuleLoadDataEx(out IntPtr mod, byte[] image, uint numOpts, int[] opts, IntPtr[] optVals);
    [DllImport("nvcuda.dll")] static extern int cuModuleUnload(IntPtr mod);
    [DllImport("nvcuda.dll")] static extern int cuModuleGetFunction(out IntPtr fn, IntPtr mod, string name);
    [DllImport("nvcuda.dll")] static extern int cuMemAlloc_v2(out ulong dptr, ulong bytes);
    [DllImport("nvcuda.dll")] static extern int cuMemFree_v2(ulong dptr);
    [DllImport("nvcuda.dll")] static extern int cuMemAllocHost_v2(out IntPtr pp, ulong bytes);
    [DllImport("nvcuda.dll")] static extern int cuMemFreeHost(IntPtr p);
    [DllImport("nvcuda.dll")] static extern int cuMemcpyHtoD_v2(ulong dst, IntPtr src, ulong bytes);
    [DllImport("nvcuda.dll")] static extern int cuMemcpyDtoH_v2(IntPtr dst, ulong src, ulong bytes);
    [DllImport("nvcuda.dll")] static extern int cuMemcpyHtoDAsync_v2(ulong dst, IntPtr src, ulong bytes, IntPtr stream);
    [DllImport("nvcuda.dll")] static extern int cuStreamCreate(out IntPtr stream, uint flags);
    [DllImport("nvcuda.dll")] static extern int cuStreamDestroy_v2(IntPtr stream);
    [DllImport("nvcuda.dll")] static extern int cuStreamSynchronize(IntPtr stream);
    [DllImport("nvcuda.dll")] static extern int cuEventCreate(out IntPtr ev, uint flags);
    [DllImport("nvcuda.dll")] static extern int cuEventDestroy_v2(IntPtr ev);
    [DllImport("nvcuda.dll")] static extern int cuEventRecord(IntPtr ev, IntPtr stream);
    [DllImport("nvcuda.dll")] static extern int cuEventSynchronize(IntPtr ev);
    [DllImport("nvcuda.dll")] static extern int cuStreamWaitEvent(IntPtr stream, IntPtr ev, uint flags);
    [DllImport("nvcuda.dll")] static extern int cuLaunchKernel(IntPtr f, uint gx, uint gy, uint gz, uint bx, uint by, uint bz, uint shmem, IntPtr stream, IntPtr[] kparams, IntPtr extra);

    const int NUM_SLOTS = 3;
    const ulong SHARED_ARENA_BYTES = 960UL << 20;

    static bool _useCuda = false, _useCublas = false, _cudaPersistent = false, _smallWeightsUploaded = false;
    static bool _ownsSharedArena = false, _usingSharedArena = false;
    static int _cuDev = -1;
    static IntPtr _cuCtx, _cuMod, _cuStreamComp, _cuStreamCopy;
    static IntPtr _cbHandle;
    static D_CbDestroy _cbDestroy;
    static D_CbGemmEx _cbGemmEx;
    static string _cbDllName = "";

    static IntPtr _fW4A8, _fUnpackF16, _fF32ToF16, _fScaleCols;
    static IntPtr _fRmsFwht, _fFwht, _fSiluFwht, _fBf16Lin32, _fConv1dSilu, _fLinGdn, _fGqaQkRope, _fGqaAttn, _fResAdd;

    static ulong _cdArena, _cdLut, _cdSmallSlab;
    static ulong _cdW16, _cdH, _cdY, _cdXrot, _cdX16, _cdQkv, _cdConv, _cdZ, _cdK, _cdV, _cdAttn, _cdA, _cdB, _cdMlpG, _cdMlpU, _cdRope;
    static ulong[] _cdW = new ulong[NUM_SLOTS], _cdSr = new ulong[NUM_SLOTS], _cdCb = new ulong[NUM_SLOTS], _cdSc = new ulong[NUM_SLOTS];
    static IntPtr[] _hPinW = new IntPtr[NUM_SLOTS], _hPinSr = new IntPtr[NUM_SLOTS], _hPinCb = new IntPtr[NUM_SLOTS], _hPinSc = new IntPtr[NUM_SLOTS];
    static IntPtr[] _evCopy = new IntPtr[NUM_SLOTS], _evComp = new IntPtr[NUM_SLOTS];
    static bool[] _slotUsed = new bool[NUM_SLOTS];
    static Dictionary<string, ulong> _gpuSmall = new Dictionary<string, ulong>();

    static Dictionary<string, TensorInfo> _cachedQwenTensors = null;
    static long _cachedQwenDS = 0;
    static string _cachedQwenPath = null;
    static MemoryMappedFile _persMmf = null;
    static MemoryMappedViewAccessor _persView = null;
    static byte* _persBase = null;
    static string _persMmfPath = null;

    static string BuildQwenPtx() {
        var sb = new StringBuilder(65536);
        sb.AppendLine(".version 7.5\n.target sm_80\n.address_size 64\n");

        // 1. w4_unpack_f16: Unpacks [N, K/2] 4-bit weights -> [N, K] FP16 at 400 GB/s (0.22ms for 12288x4096!)
        sb.AppendLine(@".visible .entry w4_unpack_f16(
    .param .u64 pW, .param .u64 pCB, .param .u64 pSR, .param .u64 pLUT, .param .u64 pW16,
    .param .u32 pTotalGroups
) {
    .shared .align 4 .f32 lCb[16];
    .reg .pred %p0;
    .reg .u64 %W, %CB, %SR, %LUT, %W16, %lCb0, %addr, %u64a, %pk64;
    .reg .u32 %totG, %lid, %g, %pk32, %lo, %hi, %uByte, %tmp;
    .reg .b16 %h0, %h1;
    .reg .b32 %v0, %v1, %v2, %v3;
    .reg .f32 %sr, %cb0, %cb1, %w0, %w1;
    ld.param.u64 %W, [pW]; ld.param.u64 %CB, [pCB]; ld.param.u64 %SR, [pSR];
    ld.param.u64 %LUT, [pLUT]; ld.param.u64 %W16, [pW16]; ld.param.u32 %totG, [pTotalGroups];
    mov.u32 %lid, %tid.x; mov.u64 %lCb0, lCb;
    setp.lt.u32 %p0, %lid, 16; @!%p0 bra L_U_CB;
    mul.wide.u32 %u64a, %lid, 4; add.u64 %addr, %CB, %u64a; ld.global.nc.f32 %w0, [%addr];
    add.u64 %addr, %lCb0, %u64a; st.shared.f32 [%addr], %w0;
L_U_CB:
    bar.sync 0;
    mov.u32 %tmp, %ctaid.x; shl.b32 %g, %tmp, 8; add.u32 %g, %g, %lid;
    setp.ge.u32 %p0, %g, %totG; @%p0 bra L_U_END;
    cvt.u64.u32 %u64a, %g; add.u64 %addr, %SR, %u64a; ld.global.nc.u8 %uByte, [%addr];
    mul.wide.u32 %u64a, %uByte, 4; add.u64 %addr, %LUT, %u64a; ld.global.nc.f32 %sr, [%addr];
    mul.wide.u32 %u64a, %g, 8; add.u64 %addr, %W, %u64a; ld.global.nc.u64 %pk64, [%addr];
    mul.wide.u32 %u64a, %g, 32; add.u64 %W16, %W16, %u64a;");
        for (int half = 0; half < 2; half++) {
            if (half == 0) sb.AppendLine("    cvt.u32.u64 %pk32, %pk64;");
            else           sb.AppendLine("    shr.u64 %u64a, %pk64, 32; cvt.u32.u64 %pk32, %u64a;");
            for (int b = 0; b < 4; b++) {
                if (b == 0) sb.AppendLine("    and.b32 %lo, %pk32, 15; shr.u32 %hi, %pk32, 4; and.b32 %hi, %hi, 15;");
                else        sb.AppendFormat("    shr.u32 %lo, %pk32, {0}; and.b32 %lo, %lo, 15; shr.u32 %hi, %pk32, {1}; and.b32 %hi, %hi, 15;\n", b*8, b*8+4);
                sb.AppendFormat(@"    mul.wide.u32 %u64a, %lo, 4; add.u64 %addr, %lCb0, %u64a; ld.shared.f32 %cb0, [%addr];
    mul.wide.u32 %u64a, %hi, 4; add.u64 %addr, %lCb0, %u64a; ld.shared.f32 %cb1, [%addr];
    mul.f32 %w0, %cb0, %sr; cvt.rni.f32.f32 %w0, %w0; max.f32 %w0, %w0, 0fC2FE0000; min.f32 %w0, %w0, 0f42FE0000; cvt.rn.f16.f32 %h0, %w0;
    mul.f32 %w1, %cb1, %sr; cvt.rni.f32.f32 %w1, %w1; max.f32 %w1, %w1, 0fC2FE0000; min.f32 %w1, %w1, 0f42FE0000; cvt.rn.f16.f32 %h1, %w1;
    mov.b32 %v{0}, {{%h0,%h1}};
", b);
            }
            sb.AppendFormat("    st.global.v4.b32 [%W16+{0}], {{%v0,%v1,%v2,%v3}};\n", half * 16);
        }
        sb.AppendLine("L_U_END:\n    ret;\n}\n");

        // 2. f32_to_f16_vec, scale_cols_f32, qwen_res_add
        sb.AppendLine(@".visible .entry f32_to_f16_vec(.param .u64 pIn, .param .u64 pOut, .param .u32 pN4) {
    .reg .pred %p0; .reg .u64 %IN, %OUT, %addr, %u64a; .reg .u32 %N4, %i, %tmp;
    .reg .f32 %f0,%f1,%f2,%f3; .reg .b16 %h0,%h1; .reg .b32 %p0v,%p1v;
    ld.param.u64 %IN, [pIn]; ld.param.u64 %OUT, [pOut]; ld.param.u32 %N4, [pN4];
    mov.u32 %tmp, %ctaid.x; shl.b32 %i, %tmp, 8; mov.u32 %tmp, %tid.x; add.u32 %i, %i, %tmp;
    setp.ge.u32 %p0, %i, %N4; @%p0 bra L_F2H_E;
    mul.wide.u32 %u64a, %i, 16; add.u64 %addr, %IN, %u64a; ld.global.v4.f32 {%f0,%f1,%f2,%f3}, [%addr];
    cvt.rn.f16.f32 %h0,%f0; cvt.rn.f16.f32 %h1,%f1; mov.b32 %p0v, {%h0,%h1};
    cvt.rn.f16.f32 %h0,%f2; cvt.rn.f16.f32 %h1,%f3; mov.b32 %p1v, {%h0,%h1};
    mul.wide.u32 %u64a, %i, 8; add.u64 %addr, %OUT, %u64a; st.global.v2.b32 [%addr], {%p0v,%p1v};
L_F2H_E:
    ret;
}

.visible .entry scale_cols_f32(.param .u64 pOUT, .param .u64 pSC, .param .u32 pT, .param .u32 pN) {
    .reg .pred %p0; .reg .u64 %OUT, %SC, %addr, %u64a; .reg .u32 %T, %N, %c4, %t, %tmp;
    .reg .f32 %y0,%y1,%y2,%y3, %s0,%s1,%s2,%s3;
    ld.param.u64 %OUT, [pOUT]; ld.param.u64 %SC, [pSC]; ld.param.u32 %T, [pT]; ld.param.u32 %N, [pN];
    mov.u32 %tmp, %ctaid.x; shl.b32 %c4, %tmp, 8; mov.u32 %tmp, %tid.x; add.u32 %c4, %c4, %tmp; shl.b32 %c4, %c4, 2;
    setp.ge.u32 %p0, %c4, %N; @%p0 bra L_SC_E;
    mov.u32 %t, %ctaid.y;
    mul.wide.u32 %u64a, %c4, 4; add.u64 %addr, %SC, %u64a; ld.global.nc.v4.f32 {%s0,%s1,%s2,%s3}, [%addr];
    mad.lo.u32 %tmp, %t, %N, %c4; mul.wide.u32 %u64a, %tmp, 4; add.u64 %addr, %OUT, %u64a;
    ld.global.v4.f32 {%y0,%y1,%y2,%y3}, [%addr];
    mul.f32 %y0,%y0,%s0; mul.f32 %y1,%y1,%s1; mul.f32 %y2,%y2,%s2; mul.f32 %y3,%y3,%s3;
    st.global.v4.f32 [%addr], {%y0,%y1,%y2,%y3};
L_SC_E:
    ret;
}

.visible .entry qwen_res_add(.param .u64 pH, .param .u64 pY, .param .u32 pN4) {
    .reg .pred %p0; .reg .u64 %H, %Y, %aH, %aY, %u64a; .reg .u32 %N4, %i, %tmp;
    .reg .f32 %h0,%h1,%h2,%h3, %y0,%y1,%y2,%y3;
    ld.param.u64 %H, [pH]; ld.param.u64 %Y, [pY]; ld.param.u32 %N4, [pN4];
    mov.u32 %tmp, %ctaid.x; shl.b32 %i, %tmp, 8; mov.u32 %tmp, %tid.x; add.u32 %i, %i, %tmp;
    setp.ge.u32 %p0, %i, %N4; @%p0 bra L_RA_E;
    mul.wide.u32 %u64a, %i, 16; add.u64 %aH, %H, %u64a; add.u64 %aY, %Y, %u64a;
    ld.global.v4.f32 {%h0,%h1,%h2,%h3}, [%aH]; ld.global.v4.f32 {%y0,%y1,%y2,%y3}, [%aY];
    add.f32 %h0,%h0,%y0; add.f32 %h1,%h1,%y1; add.f32 %h2,%h2,%y2; add.f32 %h3,%h3,%y3;
    st.global.v4.f32 [%aH], {%h0,%h1,%h2,%h3};
L_RA_E:
    ret;
}
");

        // Warp-Shuffle FWHT256 macro body (256 threads, %v -> %v)
        string warpFwht256 = @"    shfl.sync.bfly.b32 %t1, %v, 1, 31, 0xffffffff;
    shfl.sync.bfly.b32 %t2, %v, 2, 31, 0xffffffff;
    shfl.sync.bfly.b32 %t3, %v, 3, 31, 0xffffffff;
    add.f32 %sum, %v, %t1; add.f32 %t1, %t2, %t3; add.f32 %sum, %sum, %t1;
    fma.rn.f32 %v, %t3, 0fC0000000, %sum;
    shfl.sync.bfly.b32 %t1, %v, 4, 31, 0xffffffff;
    shfl.sync.bfly.b32 %t2, %v, 8, 31, 0xffffffff;
    shfl.sync.bfly.b32 %t3, %v, 12, 31, 0xffffffff;
    add.f32 %sum, %v, %t1; add.f32 %t1, %t2, %t3; add.f32 %sum, %sum, %t1;
    fma.rn.f32 %v, %t3, 0fC0000000, %sum;
    mul.wide.u32 %u64a, %rtid, 4; add.u64 %addr, %sb0, %u64a; st.shared.f32 [%addr], %v; bar.sync 0;
    and.b32 %base, %rtid, 0xCF; mul.wide.u32 %u64a, %base, 4; add.u64 %addr, %sb0, %u64a;
    ld.shared.f32 %a0, [%addr]; ld.shared.f32 %a1, [%addr+64]; ld.shared.f32 %a2, [%addr+128]; ld.shared.f32 %a3, [%addr+192];
    xor.b32 %tmp, %rtid, 48; mul.wide.u32 %u64a, %tmp, 4; add.u64 %addr, %sb0, %u64a; ld.shared.f32 %t3, [%addr];
    add.f32 %sum, %a0, %a1; add.f32 %t1, %a2, %a3; add.f32 %sum, %sum, %t1;
    fma.rn.f32 %v, %t3, 0fC0000000, %sum;
    bar.sync 0;
    mul.wide.u32 %u64a, %rtid, 4; add.u64 %addr, %sb0, %u64a; st.shared.f32 [%addr], %v; bar.sync 0;
    and.b32 %base, %rtid, 63; mul.wide.u32 %u64a, %base, 4; add.u64 %addr, %sb0, %u64a;
    ld.shared.f32 %a0, [%addr]; ld.shared.f32 %a1, [%addr+256]; ld.shared.f32 %a2, [%addr+512]; ld.shared.f32 %a3, [%addr+768];
    xor.b32 %tmp, %rtid, 192; mul.wide.u32 %u64a, %tmp, 4; add.u64 %addr, %sb0, %u64a; ld.shared.f32 %t3, [%addr];
    add.f32 %sum, %a0, %a1; add.f32 %t1, %a2, %a3; add.f32 %sum, %sum, %t1;
    fma.rn.f32 %v, %t3, 0fC0000000, %sum;
    mul.f32 %v, %v, 0f3D800000;
    bar.sync 0;";

        // 3. qwen_rmsnorm_fwht256: 1 block/token (256 threads), weight = 1 + Bf16(nw), writes Y and optionally Xrot!
        sb.AppendLine(@".visible .entry qwen_rmsnorm_fwht256(
    .param .u64 pH, .param .u64 pNW, .param .u64 pY, .param .u64 pXrot, .param .u32 pDoFwht
) {
    .shared .align 4 .f32 sBuf[256];
    .reg .pred %p0, %pFw;
    .reg .u64 %H, %NW, %Y, %XR, %sb0, %addr, %u64a;
    .reg .u32 %rtid, %wid, %lane, %tok, %doFw, %b, %idx, %base, %tmp, %u;
    .reg .f32 %ss, %v, %inv, %nw, %t, %t1, %t2, %t3, %a0, %a1, %a2, %a3, %sum;
    ld.param.u64 %H, [pH]; ld.param.u64 %NW, [pNW]; ld.param.u64 %Y, [pY]; ld.param.u64 %XR, [pXrot]; ld.param.u32 %doFw, [pDoFwht];
    mov.u32 %rtid, %tid.x; shr.u32 %wid, %rtid, 5; and.b32 %lane, %rtid, 31; mov.u32 %tok, %ctaid.x;
    mov.u64 %sb0, sBuf; setp.ne.u32 %pFw, %doFw, 0;
    mul.wide.u32 %u64a, %tok, 16384; add.u64 %H, %H, %u64a; add.u64 %Y, %Y, %u64a; add.u64 %XR, %XR, %u64a;
    mov.f32 %ss, 0f00000000; mov.u32 %b, 0;
L_QR1:
    shl.b32 %idx, %b, 8; add.u32 %idx, %idx, %rtid;
    mul.wide.u32 %u64a, %idx, 4; add.u64 %addr, %H, %u64a; ld.global.f32 %v, [%addr];
    fma.rn.f32 %ss, %v, %v, %ss;
    add.u32 %b, %b, 1; setp.lt.u32 %p0, %b, 16; @%p0 bra L_QR1;
    shfl.sync.bfly.b32 %t, %ss, 16, 31, 0xffffffff; add.f32 %ss, %ss, %t;
    shfl.sync.bfly.b32 %t, %ss, 8,  31, 0xffffffff; add.f32 %ss, %ss, %t;
    shfl.sync.bfly.b32 %t, %ss, 4,  31, 0xffffffff; add.f32 %ss, %ss, %t;
    shfl.sync.bfly.b32 %t, %ss, 2,  31, 0xffffffff; add.f32 %ss, %ss, %t;
    shfl.sync.bfly.b32 %t, %ss, 1,  31, 0xffffffff; add.f32 %ss, %ss, %t;
    setp.eq.u32 %p0, %lane, 0; @!%p0 bra L_QR_W1;
    mul.wide.u32 %u64a, %wid, 4; add.u64 %addr, %sb0, %u64a; st.shared.f32 [%addr], %ss;
L_QR_W1:
    bar.sync 0;
    setp.eq.u32 %p0, %wid, 0; @!%p0 bra L_QR_W2;
    mov.f32 %ss, 0f00000000;
    setp.lt.u32 %p0, %lane, 8; @!%p0 bra L_QR_WL;
    mul.wide.u32 %u64a, %lane, 4; add.u64 %addr, %sb0, %u64a; ld.shared.f32 %ss, [%addr];
L_QR_WL:
    shfl.sync.bfly.b32 %t, %ss, 4, 31, 0xffffffff; add.f32 %ss, %ss, %t;
    shfl.sync.bfly.b32 %t, %ss, 2, 31, 0xffffffff; add.f32 %ss, %ss, %t;
    shfl.sync.bfly.b32 %t, %ss, 1, 31, 0xffffffff; add.f32 %ss, %ss, %t;
    setp.eq.u32 %p0, %lane, 0; @%p0 st.shared.f32 [%sb0], %ss;
L_QR_W2:
    bar.sync 0;
    ld.shared.f32 %ss, [%sb0]; fma.rn.f32 %ss, %ss, 0f39800000, 0f358637BD; rsqrt.approx.f32 %inv, %ss; // 1/4096 = 0x39800000
    bar.sync 0;
    mov.u32 %b, 0;
L_QR2:
    shl.b32 %idx, %b, 8; add.u32 %idx, %idx, %rtid;
    mul.wide.u32 %u64a, %idx, 4; add.u64 %addr, %H, %u64a; ld.global.f32 %v, [%addr];
    mul.wide.u32 %u64a, %idx, 2; add.u64 %addr, %NW, %u64a; ld.global.nc.u16 %u, [%addr]; shl.b32 %u, %u, 16; mov.b32 %nw, %u;
    add.f32 %nw, %nw, 0f3F800000; mul.f32 %v, %v, %inv; mul.f32 %v, %v, %nw;
    mul.wide.u32 %u64a, %idx, 4; add.u64 %addr, %Y, %u64a; st.global.f32 [%addr], %v;
    @!%pFw bra L_QR_NF;");
        sb.AppendLine(warpFwht256);
        sb.AppendLine(@"    mul.wide.u32 %u64a, %idx, 4; add.u64 %addr, %XR, %u64a; st.global.f32 [%addr], %v;
L_QR_NF:
    add.u32 %b, %b, 1; setp.lt.u32 %p0, %b, 16; @%p0 bra L_QR2;
    ret;
}
");

        // 4. qwen_fwht256: grid=(T, K/256, 1), block=256 (all 256-blocks in parallel!)
        sb.AppendLine(@".visible .entry qwen_fwht256(.param .u64 pIN, .param .u64 pOUT, .param .u32 pK) {
    .shared .align 4 .f32 sBuf[256];
    .reg .u64 %IN, %OUT, %sb0, %addr, %u64a;
    .reg .u32 %K, %tok, %blk, %rtid, %idx, %base, %tmp;
    .reg .f32 %v, %t1, %t2, %t3, %a0, %a1, %a2, %a3, %sum;
    ld.param.u64 %IN, [pIN]; ld.param.u64 %OUT, [pOUT]; ld.param.u32 %K, [pK];
    mov.u32 %tok, %ctaid.x; mov.u32 %blk, %ctaid.y; mov.u32 %rtid, %tid.x; mov.u64 %sb0, sBuf;
    shl.b32 %idx, %blk, 8; add.u32 %idx, %idx, %rtid;
    mad.lo.u32 %tmp, %tok, %K, %idx; mul.wide.u32 %u64a, %tmp, 4;
    add.u64 %addr, %IN, %u64a; ld.global.f32 %v, [%addr];");
        sb.AppendLine(warpFwht256);
        sb.AppendLine(@"    mad.lo.u32 %tmp, %tok, %K, %idx; mul.wide.u32 %u64a, %tmp, 4;
    add.u64 %addr, %OUT, %u64a; st.global.f32 [%addr], %v;
    ret;
}
");

        // 5. qwen_silu_mul_fwht256: Fused SiLU(G) * U + FWHT256 (K=12288, grid=(T, 48, 1), block=256)
        sb.AppendLine(@".visible .entry qwen_silu_mul_fwht256(.param .u64 pG, .param .u64 pU, .param .u64 pOUT) {
    .shared .align 4 .f32 sBuf[256];
    .reg .u64 %G, %U, %OUT, %sb0, %addr, %u64a;
    .reg .u32 %tok, %blk, %rtid, %idx, %base, %tmp;
    .reg .f32 %g, %u, %v, %e, %r, %t1, %t2, %t3, %a0, %a1, %a2, %a3, %sum;
    ld.param.u64 %G, [pG]; ld.param.u64 %U, [pU]; ld.param.u64 %OUT, [pOUT];
    mov.u32 %tok, %ctaid.x; mov.u32 %blk, %ctaid.y; mov.u32 %rtid, %tid.x; mov.u64 %sb0, sBuf;
    shl.b32 %idx, %blk, 8; add.u32 %idx, %idx, %rtid;
    mad.lo.u32 %tmp, %tok, 12288, %idx; mul.wide.u32 %u64a, %tmp, 4;
    add.u64 %addr, %G, %u64a; ld.global.f32 %g, [%addr];
    add.u64 %addr, %U, %u64a; ld.global.f32 %u, [%addr];
    neg.f32 %v, %g; max.f32 %v, %v, 0fC2A00000; min.f32 %v, %v, 0f42A00000;
    mul.f32 %v, %v, 0f3FB8AA3B; ex2.approx.f32 %e, %v; add.f32 %e, %e, 0f3F800000; rcp.approx.f32 %r, %e;
    mul.f32 %v, %g, %r; mul.f32 %v, %v, %u;");
        sb.AppendLine(warpFwht256);
        sb.AppendLine(@"    mad.lo.u32 %tmp, %tok, 12288, %idx; mul.wide.u32 %u64a, %tmp, 4;
    add.u64 %addr, %OUT, %u64a; st.global.f32 [%addr], %v;
    ret;
}
");

        // 6. qwen_bf16_lin32: [T, 4096] F32 x [32, 4096] BF16 -> [T, 32] F32 (grid=(32, T, 1), block=64)
        sb.AppendLine(@".visible .entry qwen_bf16_lin32(.param .u64 pY, .param .u64 pW, .param .u64 pOUT) {
    .shared .align 4 .f32 sm[2];
    .reg .pred %p0; .reg .u64 %Y, %W, %OUT, %sm0, %addr, %u64a;
    .reg .u32 %row, %tok, %lid, %wid, %lane, %k, %u0, %u1, %pk, %tmp;
    .reg .f32 %s, %x0, %x1, %w0, %w1, %t;
    ld.param.u64 %Y, [pY]; ld.param.u64 %W, [pW]; ld.param.u64 %OUT, [pOUT];
    mov.u32 %row, %ctaid.x; mov.u32 %tok, %ctaid.y; mov.u32 %lid, %tid.x;
    shr.u32 %wid, %lid, 5; and.b32 %lane, %lid, 31; mov.u64 %sm0, sm;
    mul.wide.u32 %u64a, %tok, 16384; add.u64 %Y, %Y, %u64a;
    mul.wide.u32 %u64a, %row, 8192;  add.u64 %W, %W, %u64a;
    mov.f32 %s, 0f00000000; shl.b32 %k, %lid, 1;
L_B32_K:
    mul.wide.u32 %u64a, %k, 4; add.u64 %addr, %Y, %u64a; ld.global.nc.v2.f32 {%x0,%x1}, [%addr];
    mul.wide.u32 %u64a, %k, 2; add.u64 %addr, %W, %u64a; ld.global.nc.u32 %pk, [%addr];
    shl.b32 %u0, %pk, 16; mov.b32 %w0, %u0; and.b32 %u1, %pk, 0xFFFF0000; mov.b32 %w1, %u1;
    fma.rn.f32 %s, %x0, %w0, %s; fma.rn.f32 %s, %x1, %w1, %s;
    add.u32 %k, %k, 128; setp.lt.u32 %p0, %k, 4096; @%p0 bra L_B32_K;
    shfl.sync.bfly.b32 %t, %s, 16, 31, 0xffffffff; add.f32 %s, %s, %t;
    shfl.sync.bfly.b32 %t, %s, 8,  31, 0xffffffff; add.f32 %s, %s, %t;
    shfl.sync.bfly.b32 %t, %s, 4,  31, 0xffffffff; add.f32 %s, %s, %t;
    shfl.sync.bfly.b32 %t, %s, 2,  31, 0xffffffff; add.f32 %s, %s, %t;
    shfl.sync.bfly.b32 %t, %s, 1,  31, 0xffffffff; add.f32 %s, %s, %t;
    setp.eq.u32 %p0, %lane, 0; @!%p0 bra L_B32_W;
    mul.wide.u32 %u64a, %wid, 4; add.u64 %addr, %sm0, %u64a; st.shared.f32 [%addr], %s;
L_B32_W:
    bar.sync 0;
    setp.eq.u32 %p0, %lid, 0; @!%p0 bra L_B32_E;
    ld.shared.f32 %s, [%sm0]; ld.shared.f32 %t, [%sm0+4]; add.f32 %s, %s, %t;
    mad.lo.u32 %tmp, %tok, 32, %row; mul.wide.u32 %u64a, %tmp, 4; add.u64 %addr, %OUT, %u64a;
    st.global.f32 [%addr], %s;
L_B32_E:
    ret;
}

// 7. qwen_conv1d_silu: Causal depthwise Conv1d k=4 + SiLU on [T, 8192] (grid=(32, T, 1), block=256)
.visible .entry qwen_conv1d_silu(.param .u64 pQKV, .param .u64 pW, .param .u64 pCONV) {
    .reg .pred %p0; .reg .u64 %QKV, %W, %CONV, %addr, %u64a;
    .reg .u32 %c, %t, %tmp, %pk0, %pk1, %u;
    .reg .f32 %w0, %w1, %w2, %w3, %s, %v, %e, %r;
    ld.param.u64 %QKV, [pQKV]; ld.param.u64 %W, [pW]; ld.param.u64 %CONV, [pCONV];
    mov.u32 %tmp, %ctaid.x; shl.b32 %c, %tmp, 8; mov.u32 %tmp, %tid.x; add.u32 %c, %c, %tmp;
    mov.u32 %t, %ctaid.y;
    mul.wide.u32 %u64a, %c, 8; add.u64 %addr, %W, %u64a; ld.global.nc.v2.u32 {%pk0,%pk1}, [%addr];
    shl.b32 %u, %pk0, 16; mov.b32 %w0, %u; and.b32 %u, %pk0, 0xFFFF0000; mov.b32 %w1, %u;
    shl.b32 %u, %pk1, 16; mov.b32 %w2, %u; and.b32 %u, %pk1, 0xFFFF0000; mov.b32 %w3, %u;
    shl.b32 %tmp, %t, 13; add.u32 %tmp, %tmp, %c; mul.wide.u32 %u64a, %tmp, 4; add.u64 %addr, %QKV, %u64a;
    ld.global.nc.f32 %v, [%addr]; mul.f32 %s, %v, %w3;
    setp.ge.u32 %p0, %t, 1; @!%p0 bra L_CV_SILU;
    sub.u64 %addr, %addr, 32768; ld.global.nc.f32 %v, [%addr]; fma.rn.f32 %s, %v, %w2, %s;
    setp.ge.u32 %p0, %t, 2; @!%p0 bra L_CV_SILU;
    sub.u64 %addr, %addr, 32768; ld.global.nc.f32 %v, [%addr]; fma.rn.f32 %s, %v, %w1, %s;
    setp.ge.u32 %p0, %t, 3; @!%p0 bra L_CV_SILU;
    sub.u64 %addr, %addr, 32768; ld.global.nc.f32 %v, [%addr]; fma.rn.f32 %s, %v, %w0, %s;
L_CV_SILU:
    neg.f32 %v, %s; max.f32 %v, %v, 0fC2A00000; min.f32 %v, %v, 0f42A00000;
    mul.f32 %v, %v, 0f3FB8AA3B; ex2.approx.f32 %e, %v; add.f32 %e, %e, 0f3F800000; rcp.approx.f32 %r, %e;
    mul.f32 %s, %s, %r;
    add.u64 %addr, %CONV, %u64a; st.global.f32 [%addr], %s;
    ret;
}
");

        // 8. qwen_linear_gdn: 1 block/head (grid=32, block=128), 128x128 state S in 128 REGISTERS -> 12.8 ms for ALL 24 layers @ T=256!
        sb.AppendLine(@".visible .entry qwen_linear_gdn(
    .param .u64 pCONV, .param .u64 pZ, .param .u64 pA, .param .u64 pB,
    .param .u64 pAlog, .param .u64 pDtBias, .param .u64 pNormW, .param .u64 pATTN, .param .u32 pT
) {
    .shared .align 4 .f32 sQ[128];
    .shared .align 4 .f32 sK[128];
    .shared .align 4 .f32 sRed[4];
    .reg .pred %p0;
    .reg .u64 %CONV, %Z, %A, %B, %ALOG, %DTB, %NW, %ATTN, %sQ0, %sK0, %sR0, %addr, %u64a;
    .reg .u32 %T, %hv, %hk, %dv, %wid, %lane, %t, %tmp, %u;
    .reg .f32 %expAlog, %dtBias, %nw, %av, %sp, %decay, %beta, %qRaw, %kRaw, %vRaw, %zRaw;
    .reg .f32 %qss, %kss, %css, %qInv, %kInv, %cInv, %kvMem, %core, %tmpf, %e, %k0, %k1, %k2, %k3, %q0, %q1, %q2, %q3;");
        for (int dk = 0; dk < 128; dk++) sb.AppendFormat("    .reg .f32 %s{0};\n", dk);
        sb.AppendLine(@"    ld.param.u64 %CONV, [pCONV]; ld.param.u64 %Z, [pZ]; ld.param.u64 %A, [pA]; ld.param.u64 %B, [pB];
    ld.param.u64 %ALOG, [pAlog]; ld.param.u64 %DTB, [pDtBias]; ld.param.u64 %NW, [pNormW]; ld.param.u64 %ATTN, [pATTN];
    ld.param.u32 %T, [pT];
    mov.u32 %hv, %ctaid.x; shr.u32 %hk, %hv, 1;
    mov.u32 %dv, %tid.x; shr.u32 %wid, %dv, 5; and.b32 %lane, %dv, 31;
    mov.u64 %sQ0, sQ; mov.u64 %sK0, sK; mov.u64 %sR0, sRed;
    mul.wide.u32 %u64a, %hv, 4; add.u64 %addr, %ALOG, %u64a; ld.global.nc.f32 %tmpf, [%addr];
    mul.f32 %tmpf, %tmpf, 0f3FB8AA3B; ex2.approx.f32 %expAlog, %tmpf;
    mul.wide.u32 %u64a, %hv, 2; add.u64 %addr, %DTB, %u64a; ld.global.nc.u16 %u, [%addr]; shl.b32 %u, %u, 16; mov.b32 %dtBias, %u;
    mul.wide.u32 %u64a, %dv, 4; add.u64 %addr, %NW, %u64a; ld.global.nc.f32 %nw, [%addr];");
        for (int dk = 0; dk < 128; dk++) sb.AppendFormat("    mov.f32 %s{0}, 0f00000000;\n", dk);
        sb.AppendLine(@"    mov.u32 %t, 0;
L_GDN_T:
    setp.ge.u32 %p0, %t, %T; @%p0 bra L_GDN_END;
    mad.lo.u32 %tmp, %t, 32, %hv; mul.wide.u32 %u64a, %tmp, 4;
    add.u64 %addr, %A, %u64a; ld.global.nc.f32 %av, [%addr]; add.f32 %av, %av, %dtBias;
    setp.gt.f32 %p0, %av, 0f41A00000; @%p0 bra L_GDN_SPB;
    mul.f32 %tmpf, %av, 0f3FB8AA3B; ex2.approx.f32 %e, %tmpf; add.f32 %e, %e, 0f3F800000;
    lg2.approx.f32 %sp, %e; mul.f32 %sp, %sp, 0f3F317218;
    bra L_GDN_SPD;
L_GDN_SPB:
    mov.f32 %sp, %av;
L_GDN_SPD:
    neg.f32 %tmpf, %expAlog; mul.f32 %tmpf, %tmpf, %sp; mul.f32 %tmpf, %tmpf, 0f3FB8AA3B; ex2.approx.f32 %decay, %tmpf;
    add.u64 %addr, %B, %u64a; ld.global.nc.f32 %tmpf, [%addr];
    neg.f32 %tmpf, %tmpf; mul.f32 %tmpf, %tmpf, 0f3FB8AA3B; ex2.approx.f32 %e, %tmpf; add.f32 %e, %e, 0f3F800000; rcp.approx.f32 %beta, %e;
    shl.b32 %tmp, %t, 13; shl.b32 %u, %hk, 7; add.u32 %tmp, %tmp, %u; add.u32 %tmp, %tmp, %dv;
    mul.wide.u32 %u64a, %tmp, 4; add.u64 %addr, %CONV, %u64a;
    ld.global.nc.f32 %qRaw, [%addr]; ld.global.nc.f32 %kRaw, [%addr+8192];
    shl.b32 %tmp, %t, 13; shl.b32 %u, %hv, 7; add.u32 %tmp, %tmp, %u; add.u32 %tmp, %tmp, 4096; add.u32 %tmp, %tmp, %dv;
    mul.wide.u32 %u64a, %tmp, 4; add.u64 %addr, %CONV, %u64a; ld.global.nc.f32 %vRaw, [%addr];
    mul.f32 %qss, %qRaw, %qRaw;
    shfl.sync.bfly.b32 %tmpf, %qss, 16, 31, 0xffffffff; add.f32 %qss, %qss, %tmpf;
    shfl.sync.bfly.b32 %tmpf, %qss, 8,  31, 0xffffffff; add.f32 %qss, %qss, %tmpf;
    shfl.sync.bfly.b32 %tmpf, %qss, 4,  31, 0xffffffff; add.f32 %qss, %qss, %tmpf;
    shfl.sync.bfly.b32 %tmpf, %qss, 2,  31, 0xffffffff; add.f32 %qss, %qss, %tmpf;
    shfl.sync.bfly.b32 %tmpf, %qss, 1,  31, 0xffffffff; add.f32 %qss, %qss, %tmpf;
    setp.eq.u32 %p0, %lane, 0; @!%p0 bra L_GQ1;
    mul.wide.u32 %u64a, %wid, 4; add.u64 %addr, %sR0, %u64a; st.shared.f32 [%addr], %qss;
L_GQ1:
    bar.sync 0;
    ld.shared.f32 %qss, [%sR0]; ld.shared.f32 %tmpf, [%sR0+4]; add.f32 %qss, %qss, %tmpf;
    ld.shared.f32 %tmpf, [%sR0+8]; add.f32 %qss, %qss, %tmpf; ld.shared.f32 %tmpf, [%sR0+12]; add.f32 %qss, %qss, %tmpf;
    add.f32 %qss, %qss, 0f358637BD; rsqrt.approx.f32 %qInv, %qss; mul.f32 %qInv, %qInv, 0f3DB504F3;
    mul.f32 %qRaw, %qRaw, %qInv; mul.wide.u32 %u64a, %dv, 4; add.u64 %addr, %sQ0, %u64a; st.shared.f32 [%addr], %qRaw;
    mul.f32 %kss, %kRaw, %kRaw;
    shfl.sync.bfly.b32 %tmpf, %kss, 16, 31, 0xffffffff; add.f32 %kss, %kss, %tmpf;
    shfl.sync.bfly.b32 %tmpf, %kss, 8,  31, 0xffffffff; add.f32 %kss, %kss, %tmpf;
    shfl.sync.bfly.b32 %tmpf, %kss, 4,  31, 0xffffffff; add.f32 %kss, %kss, %tmpf;
    shfl.sync.bfly.b32 %tmpf, %kss, 2,  31, 0xffffffff; add.f32 %kss, %kss, %tmpf;
    shfl.sync.bfly.b32 %tmpf, %kss, 1,  31, 0xffffffff; add.f32 %kss, %kss, %tmpf;
    bar.sync 0;
    setp.eq.u32 %p0, %lane, 0; @!%p0 bra L_GK1;
    mul.wide.u32 %u64a, %wid, 4; add.u64 %addr, %sR0, %u64a; st.shared.f32 [%addr], %kss;
L_GK1:
    bar.sync 0;
    ld.shared.f32 %kss, [%sR0]; ld.shared.f32 %tmpf, [%sR0+4]; add.f32 %kss, %kss, %tmpf;
    ld.shared.f32 %tmpf, [%sR0+8]; add.f32 %kss, %kss, %tmpf; ld.shared.f32 %tmpf, [%sR0+12]; add.f32 %kss, %kss, %tmpf;
    add.f32 %kss, %kss, 0f358637BD; rsqrt.approx.f32 %kInv, %kss;
    mul.f32 %kRaw, %kRaw, %kInv; mul.wide.u32 %u64a, %dv, 4; add.u64 %addr, %sK0, %u64a; st.shared.f32 [%addr], %kRaw;
    bar.sync 0;
    mov.f32 %kvMem, 0f00000000;");
        for (int dk = 0; dk < 128; dk += 4) {
            sb.AppendFormat("    ld.shared.v4.f32 {{%k0,%k1,%k2,%k3}}, [%sK0+{4}];\n" +
                            "    mul.f32 %s{0},%s{0},%decay; fma.rn.f32 %kvMem,%s{0},%k0,%kvMem;\n" +
                            "    mul.f32 %s{1},%s{1},%decay; fma.rn.f32 %kvMem,%s{1},%k1,%kvMem;\n" +
                            "    mul.f32 %s{2},%s{2},%decay; fma.rn.f32 %kvMem,%s{2},%k2,%kvMem;\n" +
                            "    mul.f32 %s{3},%s{3},%decay; fma.rn.f32 %kvMem,%s{3},%k3,%kvMem;\n",
                            dk, dk+1, dk+2, dk+3, dk*4);
        }
        sb.AppendLine("    sub.f32 %kvMem, %vRaw, %kvMem; mul.f32 %kvMem, %kvMem, %beta;\n    mov.f32 %core, 0f00000000;");
        for (int dk = 0; dk < 128; dk += 4) {
            sb.AppendFormat("    ld.shared.v4.f32 {{%k0,%k1,%k2,%k3}}, [%sK0+{4}]; ld.shared.v4.f32 {{%q0,%q1,%q2,%q3}}, [%sQ0+{4}];\n" +
                            "    fma.rn.f32 %s{0},%k0,%kvMem,%s{0}; fma.rn.f32 %core,%s{0},%q0,%core;\n" +
                            "    fma.rn.f32 %s{1},%k1,%kvMem,%s{1}; fma.rn.f32 %core,%s{1},%q1,%core;\n" +
                            "    fma.rn.f32 %s{2},%k2,%kvMem,%s{2}; fma.rn.f32 %core,%s{2},%q2,%core;\n" +
                            "    fma.rn.f32 %s{3},%k3,%kvMem,%s{3}; fma.rn.f32 %core,%s{3},%q3,%core;\n",
                            dk, dk+1, dk+2, dk+3, dk*4);
        }
        sb.AppendLine(@"    mul.f32 %css, %core, %core;
    shfl.sync.bfly.b32 %tmpf, %css, 16, 31, 0xffffffff; add.f32 %css, %css, %tmpf;
    shfl.sync.bfly.b32 %tmpf, %css, 8,  31, 0xffffffff; add.f32 %css, %css, %tmpf;
    shfl.sync.bfly.b32 %tmpf, %css, 4,  31, 0xffffffff; add.f32 %css, %css, %tmpf;
    shfl.sync.bfly.b32 %tmpf, %css, 2,  31, 0xffffffff; add.f32 %css, %css, %tmpf;
    shfl.sync.bfly.b32 %tmpf, %css, 1,  31, 0xffffffff; add.f32 %css, %css, %tmpf;
    bar.sync 0;
    setp.eq.u32 %p0, %lane, 0; @!%p0 bra L_GC1;
    mul.wide.u32 %u64a, %wid, 4; add.u64 %addr, %sR0, %u64a; st.shared.f32 [%addr], %css;
L_GC1:
    bar.sync 0;
    ld.shared.f32 %css, [%sR0]; ld.shared.f32 %tmpf, [%sR0+4]; add.f32 %css, %css, %tmpf;
    ld.shared.f32 %tmpf, [%sR0+8]; add.f32 %css, %css, %tmpf; ld.shared.f32 %tmpf, [%sR0+12]; add.f32 %css, %css, %tmpf;
    fma.rn.f32 %css, %css, 0f3C000000, 0f358637BD; rsqrt.approx.f32 %cInv, %css;
    shl.b32 %tmp, %t, 12; shl.b32 %u, %hv, 7; add.u32 %tmp, %tmp, %u; add.u32 %tmp, %tmp, %dv;
    mul.wide.u32 %u64a, %tmp, 4;
    add.u64 %addr, %Z, %u64a; ld.global.nc.f32 %zRaw, [%addr];
    neg.f32 %tmpf, %zRaw; max.f32 %tmpf, %tmpf, 0fC2A00000; min.f32 %tmpf, %tmpf, 0f42A00000;
    mul.f32 %tmpf, %tmpf, 0f3FB8AA3B; ex2.approx.f32 %e, %tmpf; add.f32 %e, %e, 0f3F800000; rcp.approx.f32 %e, %e;
    mul.f32 %zRaw, %zRaw, %e;
    mul.f32 %core, %core, %cInv; mul.f32 %core, %core, %nw; mul.f32 %core, %core, %zRaw;
    add.u64 %addr, %ATTN, %u64a; st.global.f32 [%addr], %core;
    bar.sync 0;
    add.u32 %t, %t, 1; bra L_GDN_T;
L_GDN_END:
    ret;
}

// 9. qwen_gqa_qknorm_rope: grid=(20, T, 1) (0..15=Q, 16..19=K), block=256 (d=0..255)
.visible .entry qwen_gqa_qknorm_rope(
    .param .u64 pQKV, .param .u64 pK, .param .u64 pQnW, .param .u64 pKnW, .param .u64 pROPE
) {
    .shared .align 4 .f32 sVec[256];
    .shared .align 4 .f32 sRed[8];
    .reg .pred %p0, %pIsQ;
    .reg .u64 %QKV, %K, %QNW, %KNW, %ROPE, %PTR, %NW, %sV0, %sR0, %addr, %u64a;
    .reg .u32 %hIdx, %t, %d, %wid, %lane, %hk, %tmp, %u;
    .reg .f32 %v, %ss, %inv, %nw, %cs, %sn, %x0, %x1, %y0, %y1, %tf;
    ld.param.u64 %QKV, [pQKV]; ld.param.u64 %K, [pK]; ld.param.u64 %QNW, [pQnW]; ld.param.u64 %KNW, [pKnW]; ld.param.u64 %ROPE, [pROPE];
    mov.u32 %hIdx, %ctaid.x; mov.u32 %t, %ctaid.y; mov.u32 %d, %tid.x;
    shr.u32 %wid, %d, 5; and.b32 %lane, %d, 31; mov.u64 %sV0, sVec; mov.u64 %sR0, sRed;
    setp.lt.u32 %pIsQ, %hIdx, 16;
    @%pIsQ bra L_GQR_Q;
    sub.u32 %hk, %hIdx, 16;
    shl.b32 %tmp, %t, 10; shl.b32 %u, %hk, 8; add.u32 %tmp, %tmp, %u; mul.wide.u32 %u64a, %tmp, 4;
    add.u64 %PTR, %K, %u64a; mov.u64 %NW, %KNW;
    bra L_GQR_GO;
L_GQR_Q:
    shl.b32 %tmp, %t, 13; shl.b32 %u, %hIdx, 9; add.u32 %tmp, %tmp, %u; mul.wide.u32 %u64a, %tmp, 4;
    add.u64 %PTR, %QKV, %u64a; mov.u64 %NW, %QNW;
L_GQR_GO:
    mul.wide.u32 %u64a, %d, 4; add.u64 %addr, %PTR, %u64a; ld.global.f32 %v, [%addr];
    mul.f32 %ss, %v, %v;
    shfl.sync.bfly.b32 %tf, %ss, 16, 31, 0xffffffff; add.f32 %ss, %ss, %tf;
    shfl.sync.bfly.b32 %tf, %ss, 8,  31, 0xffffffff; add.f32 %ss, %ss, %tf;
    shfl.sync.bfly.b32 %tf, %ss, 4,  31, 0xffffffff; add.f32 %ss, %ss, %tf;
    shfl.sync.bfly.b32 %tf, %ss, 2,  31, 0xffffffff; add.f32 %ss, %ss, %tf;
    shfl.sync.bfly.b32 %tf, %ss, 1,  31, 0xffffffff; add.f32 %ss, %ss, %tf;
    setp.eq.u32 %p0, %lane, 0; @!%p0 bra L_GQR_W1;
    mul.wide.u32 %u64a, %wid, 4; add.u64 %addr, %sR0, %u64a; st.shared.f32 [%addr], %ss;
L_GQR_W1:
    bar.sync 0;
    setp.eq.u32 %p0, %wid, 0; @!%p0 bra L_GQR_W2;
    mov.f32 %ss, 0f00000000;
    setp.lt.u32 %p0, %lane, 8; @!%p0 bra L_GQR_WL;
    mul.wide.u32 %u64a, %lane, 4; add.u64 %addr, %sR0, %u64a; ld.shared.f32 %ss, [%addr];
L_GQR_WL:
    shfl.sync.bfly.b32 %tf, %ss, 4, 31, 0xffffffff; add.f32 %ss, %ss, %tf;
    shfl.sync.bfly.b32 %tf, %ss, 2, 31, 0xffffffff; add.f32 %ss, %ss, %tf;
    shfl.sync.bfly.b32 %tf, %ss, 1, 31, 0xffffffff; add.f32 %ss, %ss, %tf;
    setp.eq.u32 %p0, %lane, 0; @%p0 st.shared.f32 [%sR0], %ss;
L_GQR_W2:
    bar.sync 0;
    ld.shared.f32 %ss, [%sR0]; fma.rn.f32 %ss, %ss, 0f3B800000, 0f358637BD; rsqrt.approx.f32 %inv, %ss; // 1/256 = 0x3B800000
    mul.wide.u32 %u64a, %d, 2; add.u64 %addr, %NW, %u64a; ld.global.nc.u16 %u, [%addr]; shl.b32 %u, %u, 16; mov.b32 %nw, %u;
    add.f32 %nw, %nw, 0f3F800000; mul.f32 %v, %v, %inv; mul.f32 %v, %v, %nw;
    mul.wide.u32 %u64a, %d, 4; add.u64 %addr, %sV0, %u64a; st.shared.f32 [%addr], %v;
    bar.sync 0;
    setp.lt.u32 %p0, %d, 32; @!%p0 bra L_GQR_ST;
    mul.wide.u32 %u64a, %t, 256; add.u64 %addr, %ROPE, %u64a;
    mul.wide.u32 %u64a, %d, 4; add.u64 %addr, %addr, %u64a;
    ld.global.nc.f32 %cs, [%addr]; ld.global.nc.f32 %sn, [%addr+128];
    add.u64 %addr, %sV0, %u64a; ld.shared.f32 %x0, [%addr]; ld.shared.f32 %x1, [%addr+128];
    mul.f32 %y0, %x0, %cs; neg.f32 %tf, %x1; fma.rn.f32 %y0, %tf, %sn, %y0;
    mul.f32 %y1, %x1, %cs; fma.rn.f32 %y1, %x0, %sn, %y1;
    st.shared.f32 [%addr], %y0; st.shared.f32 [%addr+128], %y1;
L_GQR_ST:
    bar.sync 0;
    mul.wide.u32 %u64a, %d, 4; add.u64 %addr, %sV0, %u64a; ld.shared.f32 %v, [%addr];
    add.u64 %addr, %PTR, %u64a; st.global.f32 [%addr], %v;
    ret;
}

// 10. qwen_gqa_attn: Causal GQA + Output Gate (grid=(16, T, 1), block=256)
.visible .entry qwen_gqa_attn(.param .u64 pQKV, .param .u64 pK, .param .u64 pV, .param .u64 pATTN) {
    .shared .align 4 .f32 sRed[8];
    .reg .pred %p0; .reg .u64 %QKV, %K, %V, %ATTN, %sR0, %addr, %u64a;
    .reg .u32 %hq, %hk, %tq, %tk, %d, %wid, %lane, %tmp, %u;
    .reg .f32 %qv, %gv, %kv, %vv, %dot, %tf, %m, %nm, %l, %corr, %w, %acc, %e, %r;
    ld.param.u64 %QKV, [pQKV]; ld.param.u64 %K, [pK]; ld.param.u64 %V, [pV]; ld.param.u64 %ATTN, [pATTN];
    mov.u32 %hq, %ctaid.x; shr.u32 %hk, %hq, 2; mov.u32 %tq, %ctaid.y; mov.u32 %d, %tid.x;
    shr.u32 %wid, %d, 5; and.b32 %lane, %d, 31; mov.u64 %sR0, sRed;
    shl.b32 %tmp, %tq, 13; shl.b32 %u, %hq, 9; add.u32 %tmp, %tmp, %u; add.u32 %tmp, %tmp, %d;
    mul.wide.u32 %u64a, %tmp, 4; add.u64 %addr, %QKV, %u64a;
    ld.global.nc.f32 %qv, [%addr]; ld.global.nc.f32 %gv, [%addr+1024];
    mov.f32 %m, 0fFF7FFFFF; mov.f32 %l, 0f00000000; mov.f32 %acc, 0f00000000;
    mov.u32 %tk, 0;
L_GA_TK:
    setp.gt.u32 %p0, %tk, %tq; @%p0 bra L_GA_DONE;
    shl.b32 %tmp, %tk, 10; shl.b32 %u, %hk, 8; add.u32 %tmp, %tmp, %u; add.u32 %tmp, %tmp, %d;
    mul.wide.u32 %u64a, %tmp, 4;
    add.u64 %addr, %K, %u64a; ld.global.nc.f32 %kv, [%addr];
    add.u64 %addr, %V, %u64a; ld.global.nc.f32 %vv, [%addr];
    mul.f32 %dot, %qv, %kv;
    shfl.sync.bfly.b32 %tf, %dot, 16, 31, 0xffffffff; add.f32 %dot, %dot, %tf;
    shfl.sync.bfly.b32 %tf, %dot, 8,  31, 0xffffffff; add.f32 %dot, %dot, %tf;
    shfl.sync.bfly.b32 %tf, %dot, 4,  31, 0xffffffff; add.f32 %dot, %dot, %tf;
    shfl.sync.bfly.b32 %tf, %dot, 2,  31, 0xffffffff; add.f32 %dot, %dot, %tf;
    shfl.sync.bfly.b32 %tf, %dot, 1,  31, 0xffffffff; add.f32 %dot, %dot, %tf;
    setp.eq.u32 %p0, %lane, 0; @!%p0 bra L_GA_W1;
    mul.wide.u32 %u64a, %wid, 4; add.u64 %addr, %sR0, %u64a; st.shared.f32 [%addr], %dot;
L_GA_W1:
    bar.sync 0;
    setp.eq.u32 %p0, %wid, 0; @!%p0 bra L_GA_W2;
    mov.f32 %dot, 0f00000000;
    setp.lt.u32 %p0, %lane, 8; @!%p0 bra L_GA_WL;
    mul.wide.u32 %u64a, %lane, 4; add.u64 %addr, %sR0, %u64a; ld.shared.f32 %dot, [%addr];
L_GA_WL:
    shfl.sync.bfly.b32 %tf, %dot, 4, 31, 0xffffffff; add.f32 %dot, %dot, %tf;
    shfl.sync.bfly.b32 %tf, %dot, 2, 31, 0xffffffff; add.f32 %dot, %dot, %tf;
    shfl.sync.bfly.b32 %tf, %dot, 1, 31, 0xffffffff; add.f32 %dot, %dot, %tf;
    setp.eq.u32 %p0, %lane, 0; @%p0 st.shared.f32 [%sR0], %dot;
L_GA_W2:
    bar.sync 0;
    ld.shared.f32 %dot, [%sR0]; mul.f32 %dot, %dot, 0f3D800000; // * 0.0625
    max.f32 %nm, %m, %dot;
    sub.f32 %corr, %m, %nm; mul.f32 %corr, %corr, 0f3FB8AA3B; ex2.approx.f32 %corr, %corr;
    sub.f32 %w, %dot, %nm;  mul.f32 %w, %w, 0f3FB8AA3B;       ex2.approx.f32 %w, %w;
    mov.f32 %m, %nm;
    fma.rn.f32 %l, %l, %corr, %w;
    mul.f32 %acc, %acc, %corr; fma.rn.f32 %acc, %w, %vv, %acc;
    bar.sync 0;
    add.u32 %tk, %tk, 1; bra L_GA_TK;
L_GA_DONE:
    rcp.approx.f32 %r, %l; mul.f32 %acc, %acc, %r;
    neg.f32 %tf, %gv; max.f32 %tf, %tf, 0fC2A00000; min.f32 %tf, %tf, 0f42A00000;
    mul.f32 %tf, %tf, 0f3FB8AA3B; ex2.approx.f32 %e, %tf; add.f32 %e, %e, 0f3F800000; rcp.approx.f32 %r, %e;
    mul.f32 %acc, %acc, %r;
    shl.b32 %tmp, %tq, 12; shl.b32 %u, %hq, 8; add.u32 %tmp, %tmp, %u; add.u32 %tmp, %tmp, %d;
    mul.wide.u32 %u64a, %tmp, 4; add.u64 %addr, %ATTN, %u64a; st.global.f32 [%addr], %acc;
    ret;
}

// 11. w4a8_linear_cu (Tier-1 Pure PTX fallback when cuBLAS unavailable)
.visible .entry w4a8_linear_cu(
    .param .u64 pX, .param .u64 pW, .param .u64 pCB, .param .u64 pSC,
    .param .u64 pSR, .param .u64 pLUT, .param .u64 pOUT,
    .param .u32 pT, .param .u32 pK, .param .u32 pN
) {
    .shared .align 4 .f32 lCb[16];
    .shared .align 4 .f32 sm[2048];
    .reg .pred %p0, %p1;
    .reg .u64 %X, %W, %CB, %SC, %SR, %LUT, %OUT, %lCb0, %sm0, %addr, %u64a, %u64b, %wRow, %srRow, %pk64;
    .reg .u32 %T, %K, %N, %n, %tb0, %lid, %kGrp, %tRem, %g, %pk32, %lo, %hi, %kOff, %tb, %st, %tmp, %uByte, %i;
    .reg .f32 %sr, %cb0, %cb1, %w0, %w1, %x0, %x1, %x2, %x3, %sc, %v, %s;");
        for (int wi = 0; wi < 16; wi++) sb.AppendFormat("    .reg .f32 %wv{0};\n", wi);
        sb.AppendLine(@"    ld.param.u64 %X, [pX]; ld.param.u64 %W, [pW]; ld.param.u64 %CB, [pCB];
    ld.param.u64 %SC, [pSC]; ld.param.u64 %SR, [pSR]; ld.param.u64 %LUT, [pLUT]; ld.param.u64 %OUT, [pOUT];
    ld.param.u32 %T, [pT]; ld.param.u32 %K, [pK]; ld.param.u32 %N, [pN];
    mov.u32 %n, %ctaid.x; setp.ge.u32 %p0, %n, %N; @%p0 bra L_END;
    mov.u32 %tmp, %ctaid.y; shl.b32 %tb0, %tmp, 5; mov.u32 %lid, %tid.x;
    mov.u64 %lCb0, lCb; mov.u64 %sm0, sm;
    setp.lt.u32 %p0, %lid, 16; @!%p0 bra L_CB_DONE;
    mul.wide.u32 %u64a, %lid, 4; add.u64 %addr, %CB, %u64a; ld.global.f32 %v, [%addr];
    add.u64 %addr, %lCb0, %u64a; st.shared.f32 [%addr], %v;
L_CB_DONE:
    sub.u32 %tRem, %T, %tb0; min.u32 %tRem, %tRem, 32; mov.u32 %tb, 0;
L_ZSM:
    setp.ge.u32 %p0, %tb, %tRem; @%p0 bra L_ZSM_DONE;
    shl.b32 %tmp, %tb, 6; add.u32 %tmp, %tmp, %lid; mul.wide.u32 %u64a, %tmp, 4; add.u64 %addr, %sm0, %u64a;
    st.shared.f32 [%addr], 0f00000000; add.u32 %tb, %tb, 1; bra L_ZSM;
L_ZSM_DONE:
    bar.sync 0;
    shr.u32 %kGrp, %K, 4; shr.u32 %tmp, %K, 1; mul.wide.u32 %wRow, %n, %tmp; mul.wide.u32 %srRow, %n, %kGrp;
    mov.u32 %g, %lid;
L_GLOOP:
    setp.ge.u32 %p0, %g, %kGrp; @%p0 bra L_GDONE;
    cvt.u64.u32 %u64a, %g; add.u64 %addr, %SR, %srRow; add.u64 %addr, %addr, %u64a; ld.global.u8 %uByte, [%addr];
    mul.wide.u32 %u64a, %uByte, 4; add.u64 %addr, %LUT, %u64a; ld.global.f32 %sr, [%addr];
    cvt.u64.u32 %u64a, %g; shl.b64 %u64a, %u64a, 3; add.u64 %addr, %W, %wRow; add.u64 %addr, %addr, %u64a; ld.global.u64 %pk64, [%addr];");
        for (int half = 0; half < 2; half++) {
            if (half == 0) sb.AppendLine("    cvt.u32.u64 %pk32, %pk64;");
            else           sb.AppendLine("    shr.u64 %u64a, %pk64, 32; cvt.u32.u64 %pk32, %u64a;");
            for (int b = 0; b < 4; b++) {
                int wIdx = half * 8 + b * 2;
                if (b == 0) sb.AppendLine("    and.b32 %lo, %pk32, 15; shr.u32 %hi, %pk32, 4; and.b32 %hi, %hi, 15;");
                else        sb.AppendFormat("    shr.u32 %lo, %pk32, {0}; and.b32 %lo, %lo, 15; shr.u32 %hi, %pk32, {1}; and.b32 %hi, %hi, 15;\n", b*8, b*8+4);
                sb.AppendFormat(@"    mul.wide.u32 %u64a, %lo, 4; add.u64 %addr, %lCb0, %u64a; ld.shared.f32 %cb0, [%addr];
    mul.wide.u32 %u64a, %hi, 4; add.u64 %addr, %lCb0, %u64a; ld.shared.f32 %cb1, [%addr];
    mul.f32 %w0, %cb0, %sr; cvt.rni.f32.f32 %w0, %w0; max.f32 %w0, %w0, 0fC2FE0000; min.f32 %wv{0}, %w0, 0f42FE0000;
    mul.f32 %w1, %cb1, %sr; cvt.rni.f32.f32 %w1, %w1; max.f32 %w1, %w1, 0fC2FE0000; min.f32 %wv{1}, %w1, 0f42FE0000;
", wIdx, wIdx + 1);
            }
        }
        sb.AppendLine(@"    shl.b32 %kOff, %g, 4; mov.u32 %tb, 0;
L_TLOOP:
    setp.ge.u32 %p0, %tb, %tRem; @%p0 bra L_TDONE;
    add.u32 %tmp, %tb0, %tb; mul.wide.u32 %u64a, %tmp, %K; cvt.u64.u32 %u64b, %kOff;
    add.u64 %u64a, %u64a, %u64b; shl.b64 %u64a, %u64a, 2; add.u64 %addr, %X, %u64a;
    mov.f32 %s, 0f00000000;
    ld.global.v4.f32 {%x0,%x1,%x2,%x3}, [%addr]; fma.rn.f32 %s,%wv0,%x0,%s; fma.rn.f32 %s,%wv1,%x1,%s; fma.rn.f32 %s,%wv2,%x2,%s; fma.rn.f32 %s,%wv3,%x3,%s;
    ld.global.v4.f32 {%x0,%x1,%x2,%x3}, [%addr+16]; fma.rn.f32 %s,%wv4,%x0,%s; fma.rn.f32 %s,%wv5,%x1,%s; fma.rn.f32 %s,%wv6,%x2,%s; fma.rn.f32 %s,%wv7,%x3,%s;
    ld.global.v4.f32 {%x0,%x1,%x2,%x3}, [%addr+32]; fma.rn.f32 %s,%wv8,%x0,%s; fma.rn.f32 %s,%wv9,%x1,%s; fma.rn.f32 %s,%wv10,%x2,%s; fma.rn.f32 %s,%wv11,%x3,%s;
    ld.global.v4.f32 {%x0,%x1,%x2,%x3}, [%addr+48]; fma.rn.f32 %s,%wv12,%x0,%s; fma.rn.f32 %s,%wv13,%x1,%s; fma.rn.f32 %s,%wv14,%x2,%s; fma.rn.f32 %s,%wv15,%x3,%s;
    shl.b32 %tmp, %tb, 6; add.u32 %tmp, %tmp, %lid; mul.wide.u32 %u64a, %tmp, 4; add.u64 %addr, %sm0, %u64a;
    ld.shared.f32 %v, [%addr]; add.f32 %v, %v, %s; st.shared.f32 [%addr], %v;
    add.u32 %tb, %tb, 1; bra L_TLOOP;
L_TDONE:
    add.u32 %g, %g, 64; bra L_GLOOP;
L_GDONE:
    bar.sync 0; mov.u32 %st, 32;
L_RED:
    setp.lt.u32 %p0, %lid, %st; @!%p0 bra L_REDS; mov.u32 %tb, 0;
L_REDTB:
    setp.ge.u32 %p1, %tb, %tRem; @%p1 bra L_REDS;
    shl.b32 %tmp, %tb, 6; add.u32 %tmp, %tmp, %lid; mul.wide.u32 %u64a, %tmp, 4; add.u64 %addr, %sm0, %u64a; ld.shared.f32 %s, [%addr];
    add.u32 %i, %tmp, %st; mul.wide.u32 %u64a, %i, 4; add.u64 %u64b, %sm0, %u64a; ld.shared.f32 %v, [%u64b];
    add.f32 %s, %s, %v; st.shared.f32 [%addr], %s; add.u32 %tb, %tb, 1; bra L_REDTB;
L_REDS:
    bar.sync 0; shr.u32 %st, %st, 1; setp.gt.u32 %p0, %st, 0; @%p0 bra L_RED;
    setp.lt.u32 %p0, %lid, %tRem; @!%p0 bra L_END;
    shl.b32 %tmp, %lid, 6; mul.wide.u32 %u64a, %tmp, 4; add.u64 %addr, %sm0, %u64a; ld.shared.f32 %s, [%addr];
    mul.wide.u32 %u64a, %n, 4; add.u64 %addr, %SC, %u64a; ld.global.f32 %sc, [%addr]; mul.f32 %s, %s, %sc;
    add.u32 %tmp, %tb0, %lid; mul.wide.u32 %u64a, %tmp, %N; cvt.u64.u32 %u64b, %n; add.u64 %u64a, %u64a, %u64b; shl.b64 %u64a, %u64a, 2; add.u64 %addr, %OUT, %u64a;
    st.global.f32 [%addr], %s;
L_END:
    ret;
}");
        return sb.ToString();
    }

    static bool TryInitCublas() {
        _useCublas = false; _cbHandle = IntPtr.Zero; _cbDllName = "";
        if (Environment.GetEnvironmentVariable("DISABLE_CUBLAS") == "1") return false;
        try {
            var dirs = new List<string>();
            string envDir = Environment.GetEnvironmentVariable("CUBLAS_DIR");
            if (!string.IsNullOrEmpty(envDir) && Directory.Exists(envDir)) dirs.Add(envDir);
            string cudaPath = Environment.GetEnvironmentVariable("CUDA_PATH");
            if (!string.IsNullOrEmpty(cudaPath) && Directory.Exists(Path.Combine(cudaPath, "bin"))) dirs.Add(Path.Combine(cudaPath, "bin"));
            string[] staticDirs = new[] {
                @"C:\Program Files\NVIDIA GPU Computing Toolkit\CUDA\v13.0\bin",
                @"C:\Program Files\NVIDIA GPU Computing Toolkit\CUDA\v12.8\bin",
                @"C:\Program Files\NVIDIA GPU Computing Toolkit\CUDA\v12.6\bin",
                @"C:\Program Files\NVIDIA GPU Computing Toolkit\CUDA\v12.4\bin",
                ""
            };
            foreach (var d in staticDirs) if (d == "" || Directory.Exists(d)) dirs.Add(d);
            string[] vers = new[] { "13", "12" };
            IntPtr hCb = IntPtr.Zero; string foundName = "";
            foreach (var d in dirs) {
                foreach (var v in vers) {
                    string ltPath = string.IsNullOrEmpty(d) ? ("cublasLt64_" + v + ".dll") : Path.Combine(d, "cublasLt64_" + v + ".dll");
                    string cbPath = string.IsNullOrEmpty(d) ? ("cublas64_" + v + ".dll") : Path.Combine(d, "cublas64_" + v + ".dll");
                    if (!string.IsNullOrEmpty(d) && !File.Exists(cbPath)) continue;
                    LoadLibrary(ltPath); hCb = LoadLibrary(cbPath);
                    if (hCb != IntPtr.Zero) { foundName = "cublas64_" + v + ".dll"; break; }
                }
                if (hCb != IntPtr.Zero) break;
            }
            if (hCb == IntPtr.Zero) return false;
            var fnCreate    = (D_CbCreate)Marshal.GetDelegateForFunctionPointer(GetProcAddress(hCb, "cublasCreate_v2"), typeof(D_CbCreate));
            var fnSetStream = (D_CbSetStream)Marshal.GetDelegateForFunctionPointer(GetProcAddress(hCb, "cublasSetStream_v2"), typeof(D_CbSetStream));
            _cbDestroy = (D_CbDestroy)Marshal.GetDelegateForFunctionPointer(GetProcAddress(hCb, "cublasDestroy_v2"), typeof(D_CbDestroy));
            _cbGemmEx  = (D_CbGemmEx)Marshal.GetDelegateForFunctionPointer(GetProcAddress(hCb, "cublasGemmEx"), typeof(D_CbGemmEx));
            if (fnCreate(out _cbHandle) != 0 || _cbHandle == IntPtr.Zero) return false;
            if (fnSetStream(_cbHandle, _cuStreamComp) != 0) { _cbDestroy(_cbHandle); _cbHandle = IntPtr.Zero; return false; }
            _useCublas = true; _cbDllName = foundName;
            return true;
        } catch { _useCublas = false; _cbHandle = IntPtr.Zero; return false; }
    }

    static void ReleasePersistentMmap() {
        if (_persBase != null && _persView != null) { try { _persView.SafeMemoryMappedViewHandle.ReleasePointer(); } catch { } _persBase = null; }
        if (_persView != null) { try { _persView.Dispose(); } catch { } _persView = null; }
        if (_persMmf  != null) { try { _persMmf.Dispose();  } catch { } _persMmf  = null; }
        _persMmfPath = null;
    }

    public static void CleanupPersistent() {
        _cudaPersistent = false;
        ReleaseCuda();
        ReleaseOpenCL();
        ReleasePersistentMmap();
    }

    static void ReleaseCuda() {
        if (_cuCtx != IntPtr.Zero) cuCtxSetCurrent(_cuCtx);
        if (_cbHandle != IntPtr.Zero && _cbDestroy != null) { try { _cbDestroy(_cbHandle); } catch { } _cbHandle = IntPtr.Zero; }
        _useCublas = false;
        for (int s = 0; s < NUM_SLOTS; s++) {
            if (_hPinW[s]  != IntPtr.Zero) { cuMemFreeHost(_hPinW[s]);  _hPinW[s]  = IntPtr.Zero; }
            if (_hPinSr[s] != IntPtr.Zero) { cuMemFreeHost(_hPinSr[s]); _hPinSr[s] = IntPtr.Zero; }
            if (_hPinCb[s] != IntPtr.Zero) { cuMemFreeHost(_hPinCb[s]); _hPinCb[s] = IntPtr.Zero; }
            if (_hPinSc[s] != IntPtr.Zero) { cuMemFreeHost(_hPinSc[s]); _hPinSc[s] = IntPtr.Zero; }
            if (_evCopy[s] != IntPtr.Zero) { cuEventDestroy_v2(_evCopy[s]); _evCopy[s] = IntPtr.Zero; }
            if (_evComp[s] != IntPtr.Zero) { cuEventDestroy_v2(_evComp[s]); _evComp[s] = IntPtr.Zero; }
            _slotUsed[s] = false;
        }
        if (_cdArena != 0) {
            if (!_usingSharedArena || _ownsSharedArena) {
                cuMemFree_v2(_cdArena);
                if (_ownsSharedArena) Environment.SetEnvironmentVariable("SHARED_CUDA_ARENA", null);
            }
            _cdArena = 0;
        }
        _ownsSharedArena = false; _usingSharedArena = false;
        if (_cdSmallSlab != 0) { cuMemFree_v2(_cdSmallSlab); _cdSmallSlab = 0; }
        if (_cdLut != 0) { cuMemFree_v2(_cdLut); _cdLut = 0; }
        _gpuSmall.Clear(); _smallWeightsUploaded = false;
        if (_cuStreamComp != IntPtr.Zero) { cuStreamDestroy_v2(_cuStreamComp); _cuStreamComp = IntPtr.Zero; }
        if (_cuStreamCopy != IntPtr.Zero) { cuStreamDestroy_v2(_cuStreamCopy); _cuStreamCopy = IntPtr.Zero; }
        if (_cuMod != IntPtr.Zero) { cuModuleUnload(_cuMod); _cuMod = IntPtr.Zero; }
        if (_cuCtx != IntPtr.Zero) { if (_cuDev >= 0) cuDevicePrimaryCtxRelease_v2(_cuDev); _cuCtx = IntPtr.Zero; _cuDev = -1; }
        _useCuda = false;
    }

    static ulong Carve(ref ulong cur, ulong bytes) { ulong r = cur; cur += (bytes + 255UL) & ~255UL; return r; }

    static bool InitCuda(float[] fp8Lut, int T) {
        if (Environment.GetEnvironmentVariable("FORCE_CPU") == "1" || Environment.GetEnvironmentVariable("FORCE_OPENCL") == "1") return false;
        bool wantPersist = Environment.GetEnvironmentVariable("PERSIST_VRAM") == "1";
        if (_useCuda && _cuCtx != IntPtr.Zero) {
            if (cuCtxSetCurrent(_cuCtx) == 0 && _chunkT >= Math.Min(Math.Max(T, 1), 256)) {
                for (int s = 0; s < NUM_SLOTS; s++) _slotUsed[s] = false;
                Log("GPU", string.Format("PERSISTENT CUDA EXTREME v6 HOT-HIT ({0} | 100% GPU-Resident) | 0.00s init",
                    _useCublas ? ("W4->FP16 " + _cbDllName) : "Pure PTX W4A8"));
                return true;
            }
            ReleaseCuda();
        }
        try {
            if (cuInit(0) != 0) return false;
            int cnt; if (cuDeviceGetCount(out cnt) != 0 || cnt <= 0) return false;
            int bestDev = -1, bestMaj = 0, bestMin = 0; string bestName = "";
            for (int d = 0; d < cnt; d++) {
                int dev, maj, min; if (cuDeviceGet(out dev, d) != 0) continue;
                cuDeviceGetAttribute(out maj, 75, dev); cuDeviceGetAttribute(out min, 76, dev);
                if (maj < 8) continue;
                byte[] nb = new byte[256]; cuDeviceGetName(nb, 256, dev);
                string nm = Encoding.ASCII.GetString(nb).TrimEnd('\0').Trim();
                if (maj > bestMaj || (maj == bestMaj && min >= bestMin)) { bestDev = dev; bestMaj = maj; bestMin = min; bestName = nm; }
            }
            if (bestDev < 0) return false;
            if (cuDevicePrimaryCtxRetain(out _cuCtx, bestDev) != 0) return false;
            _cuDev = bestDev;
            if (cuCtxSetCurrent(_cuCtx) != 0) { ReleaseCuda(); return false; }

            ulong freeB, totB; cuMemGetInfo_v2(out freeB, out totB);
            ulong reserveB = wantPersist ? (256UL << 20) : Math.Max(480UL << 20, totB / 10UL);
            ulong safeFreeMiB = freeB > reserveB ? ((freeB - reserveB) >> 20) : 0UL;
            Log("AUTO", string.Format("Detected CUDA GPU: {0} (sm_{1}{2}) | Free={3} MiB / Total={4} MiB | SafeAvail={5} MiB",
                bestName, bestMaj, bestMin, freeB >> 20, totB >> 20, safeFreeMiB));
            if (safeFreeMiB < 280) { ReleaseCuda(); return false; }

            byte[] ptxBytes = Encoding.ASCII.GetBytes(BuildQwenPtx() + "\0");
            byte[] errLog = new byte[8192]; int mr;
            fixed (byte* pErr = errLog) {
                int[] opts = new[] { 5, 6 }; IntPtr[] vals = new[] { (IntPtr)pErr, (IntPtr)errLog.Length };
                mr = cuModuleLoadDataEx(out _cuMod, ptxBytes, 2, opts, vals);
            }
            if (mr != 0) { Log("WARN", "CUDA Qwen PTX JIT failed: " + Encoding.ASCII.GetString(errLog).TrimEnd('\0')); ReleaseCuda(); return false; }
            int fk = 0;
            fk |= cuModuleGetFunction(out _fW4A8,       _cuMod, "w4a8_linear_cu");
            fk |= cuModuleGetFunction(out _fUnpackF16,  _cuMod, "w4_unpack_f16");
            fk |= cuModuleGetFunction(out _fF32ToF16,   _cuMod, "f32_to_f16_vec");
            fk |= cuModuleGetFunction(out _fScaleCols,  _cuMod, "scale_cols_f32");
            fk |= cuModuleGetFunction(out _fRmsFwht,    _cuMod, "qwen_rmsnorm_fwht256");
            fk |= cuModuleGetFunction(out _fFwht,       _cuMod, "qwen_fwht256");
            fk |= cuModuleGetFunction(out _fSiluFwht,   _cuMod, "qwen_silu_mul_fwht256");
            fk |= cuModuleGetFunction(out _fBf16Lin32,  _cuMod, "qwen_bf16_lin32");
            fk |= cuModuleGetFunction(out _fConv1dSilu, _cuMod, "qwen_conv1d_silu");
            fk |= cuModuleGetFunction(out _fLinGdn,     _cuMod, "qwen_linear_gdn");
            fk |= cuModuleGetFunction(out _fGqaQkRope,  _cuMod, "qwen_gqa_qknorm_rope");
            fk |= cuModuleGetFunction(out _fGqaAttn,    _cuMod, "qwen_gqa_attn");
            fk |= cuModuleGetFunction(out _fResAdd,     _cuMod, "qwen_res_add");
            if (fk != 0) { ReleaseCuda(); return false; }

            int ea = 0;
            ea |= cuStreamCreate(out _cuStreamComp, 0);
            ea |= cuStreamCreate(out _cuStreamCopy, 1);
            ea |= cuMemAlloc_v2(out _cdLut, 256UL * 4UL);
            if (ea != 0) { ReleaseCuda(); return false; }

            // Compute Qwen working slab (~258 MiB); when PERSIST_VRAM=1 on >=7.5GiB GPU, share 960 MiB SHARED_CUDA_ARENA with MOSS & VAE!
            int maxT = 256;
            ulong wBytes = 12288UL * 2048UL, srBytes = 12288UL * 256UL;
            ulong qwenWorkBytes = 270UL << 20;
            ulong extPtr = 0, extBytes = 0;
            string envArena = Environment.GetEnvironmentVariable("SHARED_CUDA_ARENA");
            if (!string.IsNullOrEmpty(envArena)) {
                string[] parts = envArena.Split(':');
                if (parts.Length == 2) { ulong.TryParse(parts[0], out extPtr); ulong.TryParse(parts[1], out extBytes); }
            }
            if (wantPersist && extPtr != 0 && extBytes >= qwenWorkBytes) {
                _cdArena = extPtr; _usingSharedArena = true; _ownsSharedArena = false;
            } else if (wantPersist && totB >= (7500UL << 20) && cuMemAlloc_v2(out _cdArena, SHARED_ARENA_BYTES) == 0) {
                _usingSharedArena = true; _ownsSharedArena = true;
                Environment.SetEnvironmentVariable("SHARED_CUDA_ARENA", _cdArena.ToString() + ":" + SHARED_ARENA_BYTES.ToString());
            } else {
                _usingSharedArena = false; _ownsSharedArena = false;
                if (cuMemAlloc_v2(out _cdArena, qwenWorkBytes) != 0) { ReleaseCuda(); return false; }
            }

            ulong cur = _cdArena;
            _cdW16  = Carve(ref cur, 12288UL * 4096UL * 2UL);
            for (int s = 0; s < NUM_SLOTS; s++) {
                _cdW[s]  = Carve(ref cur, wBytes);
                _cdSr[s] = Carve(ref cur, srBytes);
                _cdCb[s] = Carve(ref cur, 64UL);
                _cdSc[s] = Carve(ref cur, 12288UL * 4UL);
            }
            _cdH    = Carve(ref cur, (ulong)maxT * 4096UL * 4UL);
            _cdY    = Carve(ref cur, (ulong)maxT * 4096UL * 4UL);
            _cdXrot = Carve(ref cur, (ulong)maxT * 12288UL * 4UL);
            _cdX16  = Carve(ref cur, (ulong)maxT * 12288UL * 2UL);
            _cdQkv  = Carve(ref cur, (ulong)maxT * 8192UL * 4UL);
            _cdConv = Carve(ref cur, (ulong)maxT * 8192UL * 4UL);
            _cdZ    = Carve(ref cur, (ulong)maxT * 4096UL * 4UL);
            _cdK    = Carve(ref cur, (ulong)maxT * 1024UL * 4UL);
            _cdV    = Carve(ref cur, (ulong)maxT * 1024UL * 4UL);
            _cdAttn = Carve(ref cur, (ulong)maxT * 4096UL * 4UL);
            _cdA    = Carve(ref cur, (ulong)maxT * 32UL * 4UL);
            _cdB    = Carve(ref cur, (ulong)maxT * 32UL * 4UL);
            _cdMlpG = Carve(ref cur, (ulong)maxT * 12288UL * 4UL);
            _cdMlpU = Carve(ref cur, (ulong)maxT * 12288UL * 4UL);
            _cdRope = Carve(ref cur, (ulong)maxT * 64UL * 4UL);

            for (int s = 0; s < NUM_SLOTS; s++) {
                ea |= cuMemAllocHost_v2(out _hPinW[s],  wBytes);
                ea |= cuMemAllocHost_v2(out _hPinSr[s], srBytes);
                ea |= cuMemAllocHost_v2(out _hPinCb[s], 64UL);
                ea |= cuMemAllocHost_v2(out _hPinSc[s], 12288UL * 4UL);
                ea |= cuEventCreate(out _evCopy[s], 2);
                ea |= cuEventCreate(out _evComp[s], 2);
                _slotUsed[s] = false;
            }
            if (ea != 0) { ReleaseCuda(); return false; }

            fixed (float* pLut = fp8Lut) cuMemcpyHtoD_v2(_cdLut, (IntPtr)pLut, 256UL * 4UL);
            TryInitCublas();
            _chunkT = maxT;
            _cudaPersistent = wantPersist;
            Log("GPU", string.Format("CUDA EXTREME v6 ACTIVE ({0} + 100% GPU GDN/GQA/FWHT + 3-Slot Async DMA + SharedArena={1}) | Persist={2}",
                _useCublas ? ("W4->FP16 " + _cbDllName) : "Pure PTX W4A8", _usingSharedArena ? "ON" : "OFF", _cudaPersistent ? "ON" : "OFF"));
            return true;
        } catch (Exception ex) {
            Log("WARN", "CUDA Qwen skipped (" + ex.Message + ") -> checking OpenCL/CPU.");
            ReleaseCuda(); return false;
        }
    }

    static void UploadQwenSmallWeightsGpu(Dictionary<string, TensorInfo> tensors, byte* basePtr) {
        if (_smallWeightsUploaded) return;
        var keys = new List<string> { "model.language_model.norm.weight" };
        for (int L = 0; L < 32; L++) {
            string p = "model.language_model.layers." + L + ".";
            keys.Add(p + "input_layernorm.weight");
            keys.Add(p + "post_attention_layernorm.weight");
            if ((L + 1) % 4 != 0) {
                keys.Add(p + "linear_attn.in_proj_a.weight");
                keys.Add(p + "linear_attn.in_proj_b.weight");
                keys.Add(p + "linear_attn.conv1d.weight");
                keys.Add(p + "linear_attn.A_log");
                keys.Add(p + "linear_attn.dt_bias");
                keys.Add(p + "linear_attn.norm.weight");
            } else {
                keys.Add(p + "self_attn.q_norm.weight");
                keys.Add(p + "self_attn.k_norm.weight");
            }
        }
        long totBytes = 0;
        foreach (var k in keys) totBytes += (tensors[k].Length + 255L) & ~255L;
        if (_cdSmallSlab == 0 && cuMemAlloc_v2(out _cdSmallSlab, (ulong)totBytes) != 0) throw new Exception("Failed to alloc Qwen small slab");
        byte[] slab = new byte[totBytes]; long cur = 0; _gpuSmall.Clear();
        fixed (byte* pSlab = slab) {
            foreach (var k in keys) {
                var ti = tensors[k];
                _gpuSmall[k] = _cdSmallSlab + (ulong)cur;
                Buffer.MemoryCopy(basePtr + ti.Offset, pSlab + cur, ti.Length, ti.Length);
                cur += (ti.Length + 255L) & ~255L;
            }
            cuMemcpyHtoD_v2(_cdSmallSlab, (IntPtr)pSlab, (ulong)totBytes);
        }
        _smallWeightsUploaded = true;
    }

    static void ParallelCopy(byte* src, byte* dst, long bytes) {
        if (bytes < 2 * 1024 * 1024) { Buffer.MemoryCopy(src, dst, bytes, bytes); return; }
        int chunks = Math.Min(6, Environment.ProcessorCount); long per = (bytes + chunks - 1) / chunks;
        Parallel.For(0, chunks, i => {
            long off = i * per, len = Math.Min(per, bytes - off);
            if (len > 0) Buffer.MemoryCopy(src + off, dst + off, len, len);
        });
    }

    // 3-Stage Zero-Sync Async Pipeline: CPU ParallelCopy (slot S) || PCIe DMA (slot S-1) || GPU Tensor Core (slot S-2)!
    static void RunW4A8Gpu(ulong dIn, ulong dOut, int T, int K, int N,
                           byte* pW, float* pCb, float* pSc, byte* pSr, bool convertX, ref int ringIdx) {
        int slot = ringIdx;
        ringIdx = (ringIdx + 1) % NUM_SLOTS;
        if (_slotUsed[slot]) {
            cuEventSynchronize(_evCopy[slot]);
            cuEventSynchronize(_evComp[slot]);
        }
        long wBytes = (long)N * (K >> 1), srBytes = (long)N * (K >> 4);
        ParallelCopy(pW,  (byte*)_hPinW[slot],  wBytes);
        ParallelCopy(pSr, (byte*)_hPinSr[slot], srBytes);
        Buffer.MemoryCopy(pCb, (void*)_hPinCb[slot], 64, 64);
        Buffer.MemoryCopy(pSc, (void*)_hPinSc[slot], (long)N * 4, (long)N * 4);
        cuMemcpyHtoDAsync_v2(_cdW[slot],  _hPinW[slot],  (ulong)wBytes,  _cuStreamCopy);
        cuMemcpyHtoDAsync_v2(_cdSr[slot], _hPinSr[slot], (ulong)srBytes, _cuStreamCopy);
        cuMemcpyHtoDAsync_v2(_cdCb[slot], _hPinCb[slot], 64UL,           _cuStreamCopy);
        cuMemcpyHtoDAsync_v2(_cdSc[slot], _hPinSc[slot], (ulong)(N * 4), _cuStreamCopy);
        cuEventRecord(_evCopy[slot], _cuStreamCopy);

        cuStreamWaitEvent(_cuStreamComp, _evCopy[slot], 0);
        if (_useCublas) {
            ulong aW = _cdW[slot], aCb = _cdCb[slot], aSr = _cdSr[slot], aLut = _cdLut, aW16 = _cdW16;
            uint totG = (uint)((long)N * (K >> 4));
            cuLaunchKernel(_fUnpackF16, (totG + 255) / 256, 1, 1, 256, 1, 1, 0, _cuStreamComp,
                new[]{(IntPtr)(&aW),(IntPtr)(&aCb),(IntPtr)(&aSr),(IntPtr)(&aLut),(IntPtr)(&aW16),(IntPtr)(&totG)}, IntPtr.Zero);
            if (convertX) {
                ulong aIn = dIn, aX16 = _cdX16; uint n4 = (uint)((T * K) >> 2);
                cuLaunchKernel(_fF32ToF16, (n4 + 255) / 256, 1, 1, 256, 1, 1, 0, _cuStreamComp,
                    new[]{(IntPtr)(&aIn),(IntPtr)(&aX16),(IntPtr)(&n4)}, IntPtr.Zero);
            }
            float a1 = 1.0f, b0 = 0.0f;
            int st = _cbGemmEx(_cbHandle, 1, 0, N, T, K, (IntPtr)(&a1), _cdW16, 2, K, _cdX16, 2, K, (IntPtr)(&b0), dOut, 0, N, 68, 99);
            if (st != 0) throw new Exception("Qwen cublasGemmEx FP16 error: " + st);
            ulong aOut = dOut, aSc = _cdSc[slot]; uint uT = (uint)T, uN = (uint)N;
            cuLaunchKernel(_fScaleCols, ((uN >> 2) + 255) / 256, uT, 1, 256, 1, 1, 0, _cuStreamComp,
                new[]{(IntPtr)(&aOut),(IntPtr)(&aSc),(IntPtr)(&uT),(IntPtr)(&uN)}, IntPtr.Zero);
        } else {
            ulong a0 = dIn, a1 = _cdW[slot], a2 = _cdCb[slot], a3 = _cdSc[slot], a4 = _cdSr[slot], a5 = _cdLut, a6 = dOut;
            uint uT = (uint)T, uK = (uint)K, uN = (uint)N;
            cuLaunchKernel(_fW4A8, uN, (uT + 31) >> 5, 1, 64, 1, 1, 0, _cuStreamComp,
                new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2),(IntPtr)(&a3),(IntPtr)(&a4),(IntPtr)(&a5),(IntPtr)(&a6),(IntPtr)(&uT),(IntPtr)(&uK),(IntPtr)(&uN)}, IntPtr.Zero);
        }
        cuEventRecord(_evComp[slot], _cuStreamComp);
        _slotUsed[slot] = true;
    }

    // ==================== TIER 2: OPENCL FALLBACK ====================
    [DllImport("OpenCL.dll")] static extern int clGetPlatformIDs(uint n, IntPtr[] p, out uint count);
    [DllImport("OpenCL.dll")] static extern int clGetDeviceIDs(IntPtr p, ulong dtype, uint n, IntPtr[] d, out uint count);
    [DllImport("OpenCL.dll")] static extern int clGetDeviceInfo(IntPtr d, uint param, IntPtr sz, byte[] val, out IntPtr ret);
    [DllImport("OpenCL.dll")] static extern IntPtr clCreateContext(IntPtr props, uint nd, IntPtr[] devs, IntPtr cb, IntPtr ud, out int err);
    [DllImport("OpenCL.dll")] static extern IntPtr clCreateCommandQueue(IntPtr ctx, IntPtr dev, ulong props, out int err);
    [DllImport("OpenCL.dll")] static extern IntPtr clCreateProgramWithSource(IntPtr ctx, uint count, string[] strings, IntPtr[] lengths, out int err);
    [DllImport("OpenCL.dll")] static extern int clBuildProgram(IntPtr prog, uint nd, IntPtr[] devs, string opts, IntPtr cb, IntPtr ud);
    [DllImport("OpenCL.dll")] static extern IntPtr clCreateKernel(IntPtr prog, string name, out int err);
    [DllImport("OpenCL.dll")] static extern IntPtr clCreateBuffer(IntPtr ctx, ulong flags, IntPtr size, IntPtr hostPtr, out int err);
    [DllImport("OpenCL.dll")] static extern int clReleaseMemObject(IntPtr mem);
    [DllImport("OpenCL.dll")] static extern int clReleaseKernel(IntPtr k);
    [DllImport("OpenCL.dll")] static extern int clReleaseProgram(IntPtr p);
    [DllImport("OpenCL.dll")] static extern int clReleaseCommandQueue(IntPtr q);
    [DllImport("OpenCL.dll")] static extern int clReleaseContext(IntPtr c);
    [DllImport("OpenCL.dll")] static extern int clSetKernelArg(IntPtr k, uint idx, IntPtr sz, ref IntPtr val);
    [DllImport("OpenCL.dll")] static extern int clSetKernelArg(IntPtr k, uint idx, IntPtr sz, ref int val);
    [DllImport("OpenCL.dll")] static extern int clEnqueueWriteBuffer(IntPtr q, IntPtr buf, uint blk, IntPtr off, IntPtr sz, IntPtr ptr, uint nw, IntPtr[] wl, IntPtr ev);
    [DllImport("OpenCL.dll")] static extern int clEnqueueReadBuffer(IntPtr q, IntPtr buf, uint blk, IntPtr off, IntPtr sz, IntPtr ptr, uint nw, IntPtr[] wl, IntPtr ev);
    [DllImport("OpenCL.dll")] static extern int clEnqueueNDRangeKernel(IntPtr q, IntPtr k, uint dim, IntPtr[] goff, IntPtr[] gsz, IntPtr[] lsz, uint nw, IntPtr[] wl, IntPtr ev);

    static bool _useGpu = false;
    static int _chunkT = 256;
    static IntPtr _clCtx, _clQueue, _clProg, _kW4A8;
    static IntPtr _dX, _dOut, _dW, _dCb, _dSc, _dSr, _dFp8Lut;

    const string CL_SRC = @"
__kernel void w4a8_linear(__global const float* restrict X, __global const uchar* restrict W, __global const float* restrict CB,
    __global const float* restrict SC, __global const uchar* restrict SR, __global const float* restrict FP8LUT,
    __global float* restrict OUT, const int T, const int K, const int N) {
    int n=get_group_id(0), tb0=get_group_id(1)*8, lid=get_local_id(0); if(n>=N)return;
    __local float l_cb[16]; if(lid<16)l_cb[lid]=CB[lid]; barrier(CLK_LOCAL_MEM_FENCE);
    int k_groups=K>>4; long w_row=(long)n*(long)(K>>1), sr_row=(long)n*(long)k_groups;
    float acc0=0,acc1=0,acc2=0,acc3=0,acc4=0,acc5=0,acc6=0,acc7=0; int t_rem=T-tb0; if(t_rem>8)t_rem=8;
    for(int g=lid;g<k_groups;g+=64){
        float sr=FP8LUT[SR[sr_row+g]]; __global const uchar* wp=W+w_row+((long)g<<3); float wv[16];
        for(int b=0;b<8;b++){uchar pk=wp[b]; wv[b*2]=clamp(rint(l_cb[pk&15]*sr),-127.0f,127.0f); wv[b*2+1]=clamp(rint(l_cb[pk>>4]*sr),-127.0f,127.0f);}
        int k_off=g<<4;
        if(t_rem>0){__global const float* xp=X+(long)(tb0+0)*K+k_off;float s=0;for(int i=0;i<16;i++)s+=wv[i]*xp[i];acc0+=s;}
        if(t_rem>1){__global const float* xp=X+(long)(tb0+1)*K+k_off;float s=0;for(int i=0;i<16;i++)s+=wv[i]*xp[i];acc1+=s;}
        if(t_rem>2){__global const float* xp=X+(long)(tb0+2)*K+k_off;float s=0;for(int i=0;i<16;i++)s+=wv[i]*xp[i];acc2+=s;}
        if(t_rem>3){__global const float* xp=X+(long)(tb0+3)*K+k_off;float s=0;for(int i=0;i<16;i++)s+=wv[i]*xp[i];acc3+=s;}
        if(t_rem>4){__global const float* xp=X+(long)(tb0+4)*K+k_off;float s=0;for(int i=0;i<16;i++)s+=wv[i]*xp[i];acc4+=s;}
        if(t_rem>5){__global const float* xp=X+(long)(tb0+5)*K+k_off;float s=0;for(int i=0;i<16;i++)s+=wv[i]*xp[i];acc5+=s;}
        if(t_rem>6){__global const float* xp=X+(long)(tb0+6)*K+k_off;float s=0;for(int i=0;i<16;i++)s+=wv[i]*xp[i];acc6+=s;}
        if(t_rem>7){__global const float* xp=X+(long)(tb0+7)*K+k_off;float s=0;for(int i=0;i<16;i++)s+=wv[i]*xp[i];acc7+=s;}
    }
    __local float sm[8][64]; sm[0][lid]=acc0;sm[1][lid]=acc1;sm[2][lid]=acc2;sm[3][lid]=acc3;sm[4][lid]=acc4;sm[5][lid]=acc5;sm[6][lid]=acc6;sm[7][lid]=acc7;
    barrier(CLK_LOCAL_MEM_FENCE);
    for(int st=32;st>0;st>>=1){if(lid<st)for(int tb=0;tb<t_rem;tb++)sm[tb][lid]+=sm[tb][lid+st]; barrier(CLK_LOCAL_MEM_FENCE);}
    if(lid<t_rem) OUT[(long)(tb0+lid)*N+n]=sm[lid][0]*SC[n];
}";

    static void SafeReleaseMem(ref IntPtr m) { if (m != IntPtr.Zero) { clReleaseMemObject(m); m = IntPtr.Zero; } }
    static void ReleaseOpenCL() {
        SafeReleaseMem(ref _dX); SafeReleaseMem(ref _dOut); SafeReleaseMem(ref _dW);
        SafeReleaseMem(ref _dCb); SafeReleaseMem(ref _dSc); SafeReleaseMem(ref _dSr); SafeReleaseMem(ref _dFp8Lut);
        if (_kW4A8 != IntPtr.Zero) { clReleaseKernel(_kW4A8); _kW4A8 = IntPtr.Zero; }
        if (_clProg != IntPtr.Zero) { clReleaseProgram(_clProg); _clProg = IntPtr.Zero; }
        if (_clQueue != IntPtr.Zero) { clReleaseCommandQueue(_clQueue); _clQueue = IntPtr.Zero; }
        if (_clCtx != IntPtr.Zero) { clReleaseContext(_clCtx); _clCtx = IntPtr.Zero; }
        _useGpu = false;
    }

    static bool InitOpenCL(float[] fp8Lut, int T) {
        if (Environment.GetEnvironmentVariable("FORCE_CPU") == "1") return false;
        try {
            uint np; if (clGetPlatformIDs(0, null, out np) != 0 || np == 0) return false;
            var plats = new IntPtr[np]; clGetPlatformIDs(np, plats, out np);
            IntPtr bestDev = IntPtr.Zero; string bestName = ""; ulong bestVram = 0, bestMaxAlloc = 0; long bestScore = -1;
            foreach (var p in plats) {
                uint nd; if (clGetDeviceIDs(p, 4, 0, null, out nd) != 0 || nd == 0) continue;
                var devs = new IntPtr[nd]; clGetDeviceIDs(p, 4, nd, devs, out nd);
                foreach (var d in devs) {
                    byte[] nbuf = new byte[256]; IntPtr nret; clGetDeviceInfo(d, 0x102B, (IntPtr)256, nbuf, out nret);
                    string nm = Encoding.ASCII.GetString(nbuf, 0, Math.Max(0, (int)nret - 1)).Trim();
                    byte[] mbuf = new byte[8]; clGetDeviceInfo(d, 0x101F, (IntPtr)8, mbuf, out nret); ulong vram = BitConverter.ToUInt64(mbuf, 0);
                    clGetDeviceInfo(d, 0x1010, (IntPtr)8, mbuf, out nret); ulong maxA = BitConverter.ToUInt64(mbuf, 0);
                    long score = (long)(vram >> 20); string up = nm.ToUpperInvariant();
                    if (up.Contains("NVIDIA") || up.Contains("RADEON") || up.Contains("GEFORCE") || up.Contains("RTX") || up.Contains("RX ")) score += 100000;
                    if (score > bestScore) { bestScore = score; bestDev = d; bestName = nm; bestVram = vram; bestMaxAlloc = maxA; }
                }
            }
            if (bestDev == IntPtr.Zero) return false;
            ulong vramMiB = bestVram >> 20;
            ulong reserveMiB = vramMiB >= 4096 ? 1024UL : (vramMiB >= 2048 ? 512UL : 256UL);
            ulong safeBudgetMiB = vramMiB > reserveMiB ? Math.Min((ulong)(vramMiB * 0.65), vramMiB - reserveMiB) : vramMiB / 2;
            long wBufBytes = 12288L * 2048L, srBufBytes = 12288L * 256L, fixedBytes = wBufBytes + srBufBytes + 12288L * 4L + 16L * 4L + 256L * 4L;
            int chunkT = Math.Min(Math.Max(T, 1), 256);
            while (chunkT > 16) { long io = (long)chunkT * 12288L * 4L; if ((ulong)((fixedBytes + 2L * io) >> 20) + 16UL <= safeBudgetMiB && (ulong)io <= bestMaxAlloc) break; chunkT >>= 1; }
            long needBytes = fixedBytes + 2L * chunkT * 12288L * 4L;
            if ((ulong)(needBytes >> 20) + 8UL > safeBudgetMiB || (ulong)wBufBytes > bestMaxAlloc) return false;
            int err;
            _clCtx = clCreateContext(IntPtr.Zero, 1, new[] { bestDev }, IntPtr.Zero, IntPtr.Zero, out err); if (err != 0) { ReleaseOpenCL(); return false; }
            _clQueue = clCreateCommandQueue(_clCtx, bestDev, 0, out err); if (err != 0) { ReleaseOpenCL(); return false; }
            _clProg = clCreateProgramWithSource(_clCtx, 1, new[] { CL_SRC }, null, out err);
            if (clBuildProgram(_clProg, 1, new[] { bestDev }, "-cl-fast-relaxed-math", IntPtr.Zero, IntPtr.Zero) != 0) { ReleaseOpenCL(); return false; }
            _kW4A8 = clCreateKernel(_clProg, "w4a8_linear", out err); if (err != 0) { ReleaseOpenCL(); return false; }
            int e1, e2, e3, e4, e5, e6, e7;
            _dX = clCreateBuffer(_clCtx, 1, (IntPtr)((long)chunkT * 12288L * 4L), IntPtr.Zero, out e1);
            _dOut = clCreateBuffer(_clCtx, 1, (IntPtr)((long)chunkT * 12288L * 4L), IntPtr.Zero, out e2);
            _dW = clCreateBuffer(_clCtx, 1, (IntPtr)wBufBytes, IntPtr.Zero, out e3);
            _dCb = clCreateBuffer(_clCtx, 1, (IntPtr)(16 * 4), IntPtr.Zero, out e4);
            _dSc = clCreateBuffer(_clCtx, 1, (IntPtr)(12288 * 4), IntPtr.Zero, out e5);
            _dSr = clCreateBuffer(_clCtx, 1, (IntPtr)srBufBytes, IntPtr.Zero, out e6);
            _dFp8Lut = clCreateBuffer(_clCtx, 1, (IntPtr)(256 * 4), IntPtr.Zero, out e7);
            if ((e1|e2|e3|e4|e5|e6|e7) != 0) { ReleaseOpenCL(); return false; }
            fixed (float* pLut = fp8Lut) clEnqueueWriteBuffer(_clQueue, _dFp8Lut, 1, IntPtr.Zero, (IntPtr)(256 * 4), (IntPtr)pLut, 0, null, IntPtr.Zero);
            _chunkT = chunkT;
            Log("GPU", string.Format("OPENCL STREAMING ACTIVE ({0}) | Alloc={1:F1} MiB / Budget={2} MiB | TokenChunk={3}", bestName, needBytes / 1048576.0, safeBudgetMiB, _chunkT));
            return true;
        } catch { ReleaseOpenCL(); return false; }
    }

    struct TensorInfo { public long Offset; public long Length; }
    static Dictionary<string, TensorInfo> ParseSafetensors(string path, out long dataStart) {
        using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite)) {
            byte[] lb = new byte[8]; fs.Read(lb, 0, 8); long hl = BitConverter.ToInt64(lb, 0);
            byte[] hb = new byte[hl]; int rt = 0; while (rt < hl) { int n = fs.Read(hb, rt, (int)(hl - rt)); if (n <= 0) break; rt += n; }
            dataStart = 8 + hl;
            var ser = new JavaScriptSerializer { MaxJsonLength = int.MaxValue };
            var raw = (Dictionary<string, object>)ser.DeserializeObject(Encoding.UTF8.GetString(hb));
            var map = new Dictionary<string, TensorInfo>(raw.Count);
            foreach (var kv in raw) {
                if (kv.Key == "__metadata__") continue;
                var d = (Dictionary<string, object>)kv.Value; var offs = (object[])d["data_offsets"];
                long o0 = Convert.ToInt64(offs[0]), o1 = Convert.ToInt64(offs[1]);
                map[kv.Key] = new TensorInfo { Offset = dataStart + o0, Length = o1 - o0 };
            }
            return map;
        }
    }

    static bool TryHitPromptCache(string outPath, string pClean, out int cachedT, out long cachedBytes) {
        cachedT = 0; cachedBytes = 0;
        if (Environment.GetEnvironmentVariable("FORCE_QWEN") == "1") return false;
        if (!File.Exists(outPath)) return false;
        try {
            var fi = new FileInfo(outPath);
            if (fi.Length < 16) return false;
            using (var fs = new FileStream(outPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite)) {
                byte[] lb = new byte[8]; if (fs.Read(lb, 0, 8) != 8) return false;
                long hl = BitConverter.ToInt64(lb, 0);
                if (hl <= 0 || hl > 1024 * 1024 || 8 + hl >= fi.Length) return false;
                byte[] hb = new byte[hl]; int rt = 0;
                while (rt < hl) { int n = fs.Read(hb, rt, (int)(hl - rt)); if (n <= 0) break; rt += n; }
                var ser = new JavaScriptSerializer { MaxJsonLength = int.MaxValue };
                var raw = (Dictionary<string, object>)ser.DeserializeObject(Encoding.UTF8.GetString(hb));
                if (!raw.ContainsKey("__metadata__") || !raw.ContainsKey("context")) return false;
                var meta = (Dictionary<string, object>)raw["__metadata__"];
                if (!meta.ContainsKey("prompt")) return false;
                string savedPrompt = ((string)meta["prompt"] ?? "").TrimStart('\uFEFF').Replace("\r\n", "\n").Replace("\r", "\n");
                if (savedPrompt != pClean) return false;
                var ctxObj = (Dictionary<string, object>)raw["context"];
                var sh = (object[])ctxObj["shape"];
                var offs = (object[])ctxObj["data_offsets"];
                long dLen = Convert.ToInt64(offs[1]) - Convert.ToInt64(offs[0]);
                if (8 + hl + Convert.ToInt64(offs[1]) != fi.Length) return false;
                int tVal = Convert.ToInt32(sh[0]);
                if (tVal < 1 || dLen != (long)tVal * 4096L * 4L) return false;
                cachedT = tVal; cachedBytes = fi.Length;
                return true;
            }
        } catch { return false; }
    }

    static string _cachedTokPath;
    static Dictionary<string, int> _tokVocab, _tokAdded, _tokRanks;
    static char[] _b2u;
    static Regex _tokRx = new Regex(@"(?i:'s|'t|'re|'ve|'m|'ll|'d)|[^\r\n\p{L}\p{N}]?\p{L}+|\p{N}| ?[^\s\p{L}\p{N}]+[\r\n]*|\s*[\r\n]+|\s+(?!\S)|\s+", RegexOptions.Compiled);

    static int[] Tokenize(string tokJsonPath, string prompt) {
        if (_cachedTokPath != tokJsonPath || _tokVocab == null) {
            var swTok = Stopwatch.StartNew();
            Log("TOK", "Loading BPE tokenizer from cache: " + tokJsonPath);
            var ser = new JavaScriptSerializer { MaxJsonLength = int.MaxValue };
            var tj = (Dictionary<string, object>)ser.DeserializeObject(File.ReadAllText(tokJsonPath, Encoding.UTF8));
            var model = (Dictionary<string, object>)tj["model"];
            var vocabObj = (Dictionary<string, object>)model["vocab"];
            _tokVocab = new Dictionary<string, int>(vocabObj.Count);
            foreach (var kv in vocabObj) _tokVocab[kv.Key] = Convert.ToInt32(kv.Value);
            _tokAdded = new Dictionary<string, int>();
            foreach (Dictionary<string, object> at in (object[])tj["added_tokens"]) _tokAdded[(string)at["content"]] = Convert.ToInt32(at["id"]);
            var mergesObj = (object[])model["merges"];
            _tokRanks = new Dictionary<string, int>(mergesObj.Length);
            for (int i = 0; i < mergesObj.Length; i++) {
                string key = (mergesObj[i] is string) ? (string)mergesObj[i] : (((object[])mergesObj[i])[0] + " " + ((object[])mergesObj[i])[1]);
                if (!_tokRanks.ContainsKey(key)) _tokRanks[key] = i;
            }
            _b2u = new char[256]; int n = 0;
            for (int b = 0; b < 256; b++) {
                if ((b >= 33 && b <= 126) || (b >= 161 && b <= 172) || (b >= 174 && b <= 255)) _b2u[b] = (char)b;
                else { _b2u[b] = (char)(256 + n); n++; }
            }
            _cachedTokPath = tokJsonPath;
            Log("TOK", string.Format("BPE vocabulary loaded ({0} tokens, {1} merges) in {2:F0} ms", _tokVocab.Count, _tokRanks.Count, swTok.Elapsed.TotalMilliseconds));
        } else {
            Log("TOK", "Using hot in-memory BPE tokenizer cache (0 ms)");
        }
        Func<string, List<int>> bpe = (piece) => {
            byte[] bytes = Encoding.UTF8.GetBytes(piece);
            var word = new List<string>(bytes.Length);
            for (int i = 0; i < bytes.Length; i++) word.Add(_b2u[bytes[i]].ToString());
            while (word.Count > 1) {
                int bestRank = int.MaxValue, bestIdx = -1;
                for (int i = 0; i < word.Count - 1; i++) { int r; if (_tokRanks.TryGetValue(word[i] + " " + word[i + 1], out r) && r < bestRank) { bestRank = r; bestIdx = i; } }
                if (bestIdx < 0) break;
                word[bestIdx] = word[bestIdx] + word[bestIdx + 1]; word.RemoveAt(bestIdx + 1);
            }
            var outIds = new List<int>(word.Count);
            foreach (var w in word) { int id; if (_tokVocab.TryGetValue(w, out id)) outIds.Add(id); }
            return outIds;
        };
        var ids = new List<int>();
        Action<string> appendText = (txt) => { foreach (Match m in _tokRx.Matches(txt)) ids.AddRange(bpe(m.Value)); };
        ids.Add(_tokAdded["<|im_start|>"]); appendText("user\n" + prompt);
        ids.Add(_tokAdded["<|im_end|>"]); appendText("\n");
        ids.Add(_tokAdded["<|im_start|>"]); appendText("assistant\n");
        if (_tokAdded.ContainsKey("<think>")) ids.Add(_tokAdded["<think>"]);
        appendText("\n");
        if (ids.Count > 256) ids.RemoveRange(256, ids.Count - 256);
        return ids.ToArray();
    }

    static float Bf16ToF32(ushort u) { uint bits = ((uint)u) << 16; return *(float*)&bits; }
    static float[] BuildFp8Lut() {
        float[] lut = new float[256];
        for (int i = 0; i < 256; i++) {
            uint sign = ((uint)i >> 7) << 31, exp = ((uint)i >> 3) & 0xF, mant = (uint)i & 0x7;
            if (exp == 15 && mant == 7) { lut[i] = 0f; continue; }
            if (exp == 0) { float val = mant * (1.0f / 512.0f); uint b = *(uint*)&val | sign; lut[i] = *(float*)&b; }
            else { uint b = sign | ((exp + 120) << 23) | (mant << 20); lut[i] = *(float*)&b; }
        }
        return lut;
    }

    static void Fwht256InPlace(float* a) {
        for (int len = 1; len < 256; len <<= 2) {
            int step = len << 2;
            for (int i = 0; i < 256; i += step) {
                for (int j = i; j < i + len; j++) {
                    float a0 = a[j], a1 = a[j+len], a2 = a[j+2*len], a3 = a[j+3*len];
                    float s = a0 + a1 + a2 + a3;
                    a[j] = s - 2f*a3; a[j+len] = s - 2f*a2; a[j+2*len] = s - 2f*a1; a[j+3*len] = s - 2f*a0;
                }
            }
        }
        for (int i = 0; i < 256; i++) a[i] *= 0.0625f;
    }

    static void RotateH256(float[] inp, float[] outp, int T, int K) {
        int nb = K >> 8;
        Parallel.For(0, T, t => {
            fixed (float* pIn = inp, pOut = outp) {
                float* src = pIn + t * K, dst = pOut + t * K;
                Buffer.MemoryCopy(src, dst, (long)K * 4, (long)K * 4);
                for (int b = 0; b < nb; b++) Fwht256InPlace(dst + b * 256);
            }
        });
    }

    static void QwenRmsNorm(float[] inp, float[] outp, ushort* w, int T, int D) {
        Parallel.For(0, T, t => {
            fixed (float* pIn = inp, pOut = outp) {
                float* x = pIn + t * D, y = pOut + t * D; float ss = 0f;
                for (int i = 0; i < D; i++) ss += x[i] * x[i];
                float inv = 1.0f / (float)Math.Sqrt(ss / D + 1e-6f);
                for (int i = 0; i < D; i++) y[i] = x[i] * inv * (1.0f + Bf16ToF32(w[i]));
            }
        });
    }

    static void W4A8LinearFallback(float[] xRot, float[] outp, int T, int K, int N,
                                   byte* pW, float* pCb, float* pSc, byte* pSr, float[] fp8Lut, bool uploadX) {
        if (_useGpu) {
            int err = 0;
            err |= clEnqueueWriteBuffer(_clQueue, _dW, 0, IntPtr.Zero, (IntPtr)((long)N * (K >> 1)), (IntPtr)pW, 0, null, IntPtr.Zero);
            err |= clEnqueueWriteBuffer(_clQueue, _dCb, 0, IntPtr.Zero, (IntPtr)(16 * 4), (IntPtr)pCb, 0, null, IntPtr.Zero);
            err |= clEnqueueWriteBuffer(_clQueue, _dSc, 0, IntPtr.Zero, (IntPtr)(N * 4), (IntPtr)pSc, 0, null, IntPtr.Zero);
            err |= clEnqueueWriteBuffer(_clQueue, _dSr, 0, IntPtr.Zero, (IntPtr)((long)N * (K >> 4)), (IntPtr)pSr, 0, null, IntPtr.Zero);
            bool singleChunk = (T <= _chunkT);
            for (int t0 = 0; t0 < T; t0 += _chunkT) {
                int tc = Math.Min(_chunkT, T - t0);
                if (!singleChunk || uploadX) fixed (float* px = xRot) err |= clEnqueueWriteBuffer(_clQueue, _dX, 1, IntPtr.Zero, (IntPtr)((long)tc * K * 4), (IntPtr)(px + (long)t0 * K), 0, null, IntPtr.Zero);
                int tArg = tc, kArg = K, nArg = N;
                clSetKernelArg(_kW4A8,0,(IntPtr)IntPtr.Size,ref _dX); clSetKernelArg(_kW4A8,1,(IntPtr)IntPtr.Size,ref _dW);
                clSetKernelArg(_kW4A8,2,(IntPtr)IntPtr.Size,ref _dCb); clSetKernelArg(_kW4A8,3,(IntPtr)IntPtr.Size,ref _dSc);
                clSetKernelArg(_kW4A8,4,(IntPtr)IntPtr.Size,ref _dSr); clSetKernelArg(_kW4A8,5,(IntPtr)IntPtr.Size,ref _dFp8Lut);
                clSetKernelArg(_kW4A8,6,(IntPtr)IntPtr.Size,ref _dOut); clSetKernelArg(_kW4A8,7,(IntPtr)4,ref tArg);
                clSetKernelArg(_kW4A8,8,(IntPtr)4,ref kArg); clSetKernelArg(_kW4A8,9,(IntPtr)4,ref nArg);
                err |= clEnqueueNDRangeKernel(_clQueue, _kW4A8, 2, null, new[]{(IntPtr)(N*64),(IntPtr)((tc+7)>>3)}, new[]{(IntPtr)64,(IntPtr)1}, 0, null, IntPtr.Zero);
                if (err != 0) { ReleaseOpenCL(); break; }
                fixed (float* po = outp) err |= clEnqueueReadBuffer(_clQueue, _dOut, 1, IntPtr.Zero, (IntPtr)((long)tc * N * 4), (IntPtr)(po + (long)t0 * N), 0, null, IntPtr.Zero);
                if (err != 0) { ReleaseOpenCL(); break; }
            }
            if (_useGpu) return;
        }
        int kGroups = K >> 4;
        Parallel.For(0, N, n => {
            fixed (float* px = xRot, po = outp, pLut = fp8Lut) {
                float sc = pSc[n]; byte* wRow = pW + (long)n * (K >> 1), srRow = pSr + (long)n * kGroups;
                float* acc = stackalloc float[T]; for (int t = 0; t < T; t++) acc[t] = 0f; float* wv = stackalloc float[16];
                for (int g = 0; g < kGroups; g++) {
                    float sr = pLut[srRow[g]]; byte* wp = wRow + (g << 3);
                    for (int b = 0; b < 8; b++) { byte pk = wp[b]; float v0 = (float)Math.Round(pCb[pk&15]*sr), v1 = (float)Math.Round(pCb[pk>>4]*sr); wv[b*2]=v0<-127f?-127f:(v0>127f?127f:v0); wv[b*2+1]=v1<-127f?-127f:(v1>127f?127f:v1); }
                    int kOff = g << 4;
                    for (int t = 0; t < T; t++) { float* xp = px + t * K + kOff; float s = 0f; for (int i = 0; i < 16; i++) s += wv[i] * xp[i]; acc[t] += s; }
                }
                for (int t = 0; t < T; t++) po[t * N + n] = acc[t] * sc;
            }
        });
    }

    static void Bf16Linear32(float[] inp, float[] outp, ushort* w, int T) {
        Parallel.For(0, 32, row => {
            fixed (float* px = inp, po = outp) {
                ushort* wr = w + row * 4096;
                for (int t = 0; t < T; t++) { float* xt = px + t * 4096; float s = 0f; for (int k = 0; k < 4096; k++) s += xt[k] * Bf16ToF32(wr[k]); po[t * 32 + row] = s; }
            }
        });
    }

    static void WriteContextSafetensors(string path, float[] data, int T, string prompt, int[] tokens) {
        int byteLen = T * 4096 * 4; var ser = new JavaScriptSerializer();
        string hdr = "{\"__metadata__\":{\"model\":\"qwen3.5_9b_w4a8_gptq\",\"prompt\":" + ser.Serialize(prompt) + ",\"tokens\":" + ser.Serialize(string.Join(",", tokens)) +
                     "},\"context\":{\"dtype\":\"F32\",\"shape\":[" + T + ",4096],\"data_offsets\":[0," + byteLen + "]}}";
        byte[] hb = Encoding.UTF8.GetBytes(hdr); int pad = (8 - (hb.Length % 8)) % 8;
        byte[] hbPad = new byte[hb.Length + pad]; Buffer.BlockCopy(hb, 0, hbPad, 0, hb.Length);
        for (int i = hb.Length; i < hbPad.Length; i++) hbPad[i] = 0x20;
        byte[] raw = new byte[byteLen]; Buffer.BlockCopy(data, 0, raw, 0, byteLen);
        using (var fs = File.Create(path)) { fs.Write(BitConverter.GetBytes((ulong)hbPad.Length), 0, 8); fs.Write(hbPad, 0, hbPad.Length); fs.Write(raw, 0, raw.Length); }
    }

    static void RunAll32LayersCuda(float[] H, float[] Y, float[] ropePacked, int T, Func<string, IntPtr> PtrOf) {
        uint uT = (uint)T, uN4H = (uint)((T * 4096) >> 2);
        fixed (float* pH = H, pR = ropePacked) {
            cuMemcpyHtoD_v2(_cdH, (IntPtr)pH, (ulong)((long)T * 4096L * 4L));
            cuMemcpyHtoD_v2(_cdRope, (IntPtr)pR, (ulong)((long)T * 64L * 4L));
        }
        int ring = 0;
        for (int L = 0; L < 32; L++) {
            string p = "model.language_model.layers." + L + ".";
            bool isFull = ((L + 1) % 4 == 0);

            // 1. Fused RMSNorm + Warp-FWHT256 on GPU
            { ulong a0=_cdH, a1=_gpuSmall[p+"input_layernorm.weight"], a2=_cdY, a3=_cdXrot; uint a4=1;
              cuLaunchKernel(_fRmsFwht, uT, 1, 1, 256, 1, 1, 0, _cuStreamComp, new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2),(IntPtr)(&a3),(IntPtr)(&a4)}, IntPtr.Zero); }

            if (!isFull) {
                RunW4A8Gpu(_cdXrot, _cdQkv, T, 4096, 8192,
                    (byte*)PtrOf(p + "linear_attn.in_proj_qkv.weight"), (float*)PtrOf(p + "linear_attn.in_proj_qkv.weight_codebook"),
                    (float*)PtrOf(p + "linear_attn.in_proj_qkv.weight_s_channel"), (byte*)PtrOf(p + "linear_attn.in_proj_qkv.weight_s_rel"), true, ref ring);
                RunW4A8Gpu(_cdXrot, _cdZ, T, 4096, 4096,
                    (byte*)PtrOf(p + "linear_attn.in_proj_z.weight"), (float*)PtrOf(p + "linear_attn.in_proj_z.weight_codebook"),
                    (float*)PtrOf(p + "linear_attn.in_proj_z.weight_s_channel"), (byte*)PtrOf(p + "linear_attn.in_proj_z.weight_s_rel"), false, ref ring);

                // GPU Bf16Linear32 (a & b) + Conv1d+SiLU + 128-Reg Linear-GDN + Warp-FWHT256 (ALL on GPU, 0 CPU stalls!)
                { ulong a0=_cdY, a1=_gpuSmall[p+"linear_attn.in_proj_a.weight"], a2=_cdA;
                  cuLaunchKernel(_fBf16Lin32, 32, uT, 1, 64, 1, 1, 0, _cuStreamComp, new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2)}, IntPtr.Zero); }
                { ulong a0=_cdY, a1=_gpuSmall[p+"linear_attn.in_proj_b.weight"], a2=_cdB;
                  cuLaunchKernel(_fBf16Lin32, 32, uT, 1, 64, 1, 1, 0, _cuStreamComp, new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2)}, IntPtr.Zero); }
                { ulong a0=_cdQkv, a1=_gpuSmall[p+"linear_attn.conv1d.weight"], a2=_cdConv;
                  cuLaunchKernel(_fConv1dSilu, 32, uT, 1, 256, 1, 1, 0, _cuStreamComp, new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2)}, IntPtr.Zero); }
                { ulong a0=_cdConv, a1=_cdZ, a2=_cdA, a3=_cdB, a4=_gpuSmall[p+"linear_attn.A_log"], a5=_gpuSmall[p+"linear_attn.dt_bias"], a6=_gpuSmall[p+"linear_attn.norm.weight"], a7=_cdAttn; uint a8=uT;
                  cuLaunchKernel(_fLinGdn, 32, 1, 1, 128, 1, 1, 0, _cuStreamComp, new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2),(IntPtr)(&a3),(IntPtr)(&a4),(IntPtr)(&a5),(IntPtr)(&a6),(IntPtr)(&a7),(IntPtr)(&a8)}, IntPtr.Zero); }
                { ulong a0=_cdAttn, a1=_cdXrot; uint a2=4096;
                  cuLaunchKernel(_fFwht, uT, 16, 1, 256, 1, 1, 0, _cuStreamComp, new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2)}, IntPtr.Zero); }

                RunW4A8Gpu(_cdXrot, _cdY, T, 4096, 4096,
                    (byte*)PtrOf(p + "linear_attn.out_proj.weight"), (float*)PtrOf(p + "linear_attn.out_proj.weight_codebook"),
                    (float*)PtrOf(p + "linear_attn.out_proj.weight_s_channel"), (byte*)PtrOf(p + "linear_attn.out_proj.weight_s_rel"), true, ref ring);
            } else {
                RunW4A8Gpu(_cdXrot, _cdQkv, T, 4096, 8192,
                    (byte*)PtrOf(p + "self_attn.q_proj.weight"), (float*)PtrOf(p + "self_attn.q_proj.weight_codebook"),
                    (float*)PtrOf(p + "self_attn.q_proj.weight_s_channel"), (byte*)PtrOf(p + "self_attn.q_proj.weight_s_rel"), true, ref ring);
                RunW4A8Gpu(_cdXrot, _cdK, T, 4096, 1024,
                    (byte*)PtrOf(p + "self_attn.k_proj.weight"), (float*)PtrOf(p + "self_attn.k_proj.weight_codebook"),
                    (float*)PtrOf(p + "self_attn.k_proj.weight_s_channel"), (byte*)PtrOf(p + "self_attn.k_proj.weight_s_rel"), false, ref ring);
                RunW4A8Gpu(_cdXrot, _cdV, T, 4096, 1024,
                    (byte*)PtrOf(p + "self_attn.v_proj.weight"), (float*)PtrOf(p + "self_attn.v_proj.weight_codebook"),
                    (float*)PtrOf(p + "self_attn.v_proj.weight_s_channel"), (byte*)PtrOf(p + "self_attn.v_proj.weight_s_rel"), false, ref ring);

                // GPU QK-Norm + Partial RoPE + Causal GQA + Output Gate + Warp-FWHT256
                { ulong a0=_cdQkv, a1=_cdK, a2=_gpuSmall[p+"self_attn.q_norm.weight"], a3=_gpuSmall[p+"self_attn.k_norm.weight"], a4=_cdRope;
                  cuLaunchKernel(_fGqaQkRope, 20, uT, 1, 256, 1, 1, 0, _cuStreamComp, new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2),(IntPtr)(&a3),(IntPtr)(&a4)}, IntPtr.Zero); }
                { ulong a0=_cdQkv, a1=_cdK, a2=_cdV, a3=_cdAttn;
                  cuLaunchKernel(_fGqaAttn, 16, uT, 1, 256, 1, 1, 0, _cuStreamComp, new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2),(IntPtr)(&a3)}, IntPtr.Zero); }
                { ulong a0=_cdAttn, a1=_cdXrot; uint a2=4096;
                  cuLaunchKernel(_fFwht, uT, 16, 1, 256, 1, 1, 0, _cuStreamComp, new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2)}, IntPtr.Zero); }

                RunW4A8Gpu(_cdXrot, _cdY, T, 4096, 4096,
                    (byte*)PtrOf(p + "self_attn.o_proj.weight"), (float*)PtrOf(p + "self_attn.o_proj.weight_codebook"),
                    (float*)PtrOf(p + "self_attn.o_proj.weight_s_channel"), (byte*)PtrOf(p + "self_attn.o_proj.weight_s_rel"), true, ref ring);
            }

            // Residual Add + Post-Attn RMSNorm + Warp-FWHT256
            { ulong a0=_cdH, a1=_cdY; uint a2=uN4H;
              cuLaunchKernel(_fResAdd, (uN4H+255)/256, 1, 1, 256, 1, 1, 0, _cuStreamComp, new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2)}, IntPtr.Zero); }
            { ulong a0=_cdH, a1=_gpuSmall[p+"post_attention_layernorm.weight"], a2=_cdY, a3=_cdXrot; uint a4=1;
              cuLaunchKernel(_fRmsFwht, uT, 1, 1, 256, 1, 1, 0, _cuStreamComp, new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2),(IntPtr)(&a3),(IntPtr)(&a4)}, IntPtr.Zero); }

            // MLP: gate_proj + up_proj -> Fused SiLU*Up+FWHT256 -> down_proj + Residual Add
            RunW4A8Gpu(_cdXrot, _cdMlpG, T, 4096, 12288,
                (byte*)PtrOf(p + "mlp.gate_proj.weight"), (float*)PtrOf(p + "mlp.gate_proj.weight_codebook"),
                (float*)PtrOf(p + "mlp.gate_proj.weight_s_channel"), (byte*)PtrOf(p + "mlp.gate_proj.weight_s_rel"), true, ref ring);
            RunW4A8Gpu(_cdXrot, _cdMlpU, T, 4096, 12288,
                (byte*)PtrOf(p + "mlp.up_proj.weight"), (float*)PtrOf(p + "mlp.up_proj.weight_codebook"),
                (float*)PtrOf(p + "mlp.up_proj.weight_s_channel"), (byte*)PtrOf(p + "mlp.up_proj.weight_s_rel"), false, ref ring);
            { ulong a0=_cdMlpG, a1=_cdMlpU, a2=_cdXrot;
              cuLaunchKernel(_fSiluFwht, uT, 48, 1, 256, 1, 1, 0, _cuStreamComp, new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2)}, IntPtr.Zero); }
            RunW4A8Gpu(_cdXrot, _cdY, T, 12288, 4096,
                (byte*)PtrOf(p + "mlp.down_proj.weight"), (float*)PtrOf(p + "mlp.down_proj.weight_codebook"),
                (float*)PtrOf(p + "mlp.down_proj.weight_s_channel"), (byte*)PtrOf(p + "mlp.down_proj.weight_s_rel"), true, ref ring);
            { ulong a0=_cdH, a1=_cdY; uint a2=uN4H;
              cuLaunchKernel(_fResAdd, (uN4H+255)/256, 1, 1, 256, 1, 1, 0, _cuStreamComp, new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2)}, IntPtr.Zero); }
        }

        // Final RMSNorm on GPU -> single DtoH copy of [T, 4096] F32!
        { ulong a0=_cdH, a1=_gpuSmall["model.language_model.norm.weight"], a2=_cdY, a3=_cdXrot; uint a4=0;
          cuLaunchKernel(_fRmsFwht, uT, 1, 1, 256, 1, 1, 0, _cuStreamComp, new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2),(IntPtr)(&a3),(IntPtr)(&a4)}, IntPtr.Zero); }
        cuStreamSynchronize(_cuStreamComp);
        fixed (float* pY = Y) cuMemcpyDtoH_v2((IntPtr)pY, _cdY, (ulong)((long)T * 4096L * 4L));
    }

    public static void Run(string workDir, string prompt, string tokCachePath) {
        _swAll = Stopwatch.StartNew();
        string envLog = Environment.GetEnvironmentVariable("PIPELINE_LOG");
        bool appendLog = !string.IsNullOrEmpty(envLog);
        string logPath = appendLog ? envLog : Path.Combine(workDir, "pipeline.log");
        _log = new StreamWriter(logPath, appendLog, new UTF8Encoding(false));
        try {
            string pClean = (prompt ?? "").TrimStart('\uFEFF').Replace("\r\n", "\n").Replace("\r", "\n");
            int lineCount = pClean.Split('\n').Length;
            string pPreview = pClean.Replace("\n", "\\n");
            if (pPreview.Length > 140) pPreview = pPreview.Substring(0, 140) + "...";
            Log("INIT", "================================================================");
            Log("INIT", "NODE 1: QWEN3.5-9B W4A8 32-LAYER TEXT ENCODER (EXTREME v6)");
            Log("INIT", "WorkDir : " + workDir);
            Log("INIT", string.Format("Prompt  : ({0} chars, {1} line(s)) \"{2}\"", pClean.Length, lineCount, pPreview));
            Log("INIT", "================================================================");

            string outPath = Path.Combine(workDir, "qwen_context.safetensors");
            int cachedT; long cachedBytes;
            if (TryHitPromptCache(outPath, pClean, out cachedT, out cachedBytes)) {
                Log("CACHE", string.Format("HIT! Exact prompt match in qwen_context.safetensors | Shape=[{0}, 4096] F32 | Size={1:N0} bytes", cachedT, cachedBytes));
                Log("DONE", string.Format("Skipped 32-layer Qwen encode (CACHED MODE) | Elapsed={0:F3}s", _swAll.Elapsed.TotalSeconds));
                return;
            }

            string modelPath = Path.Combine(workDir, "qwen3.5_9b_w4a8_gptq.safetensors");
            if (!File.Exists(modelPath)) throw new FileNotFoundException("Missing model file: " + modelPath);

            int[] tokens = Tokenize(tokCachePath, pClean);
            int T = tokens.Length;
            Log("TOK", string.Format("Encoded {0} tokens (first 12: [{1}])", T, string.Join(", ", Array.ConvertAll(tokens, x => x.ToString()), 0, Math.Min(12, T))));

            Dictionary<string, TensorInfo> tensors; long dataStart;
            if (_cachedQwenTensors != null && _cachedQwenPath == modelPath) {
                tensors = _cachedQwenTensors; dataStart = _cachedQwenDS;
            } else {
                tensors = ParseSafetensors(modelPath, out dataStart);
                _cachedQwenTensors = tensors; _cachedQwenDS = dataStart; _cachedQwenPath = modelPath;
                Log("MMAP", string.Format("Parsed {0} tensors from safetensors header (dataStart={1})", tensors.Count, dataStart));
            }

            float[] fp8Lut = BuildFp8Lut();
            _useCuda = InitCuda(fp8Lut, T);
            if (!_useCuda) {
                _useGpu = InitOpenCL(fp8Lut, T);
                if (!_useGpu) Log("CPU", "Running on multi-threaded CPU engine (" + Environment.ProcessorCount + " threads)");
            }

            float[] ropeCos = new float[T * 32], ropeSin = new float[T * 32], ropePacked = new float[T * 64];
            double[] invFreq = new double[32]; for (int j = 0; j < 32; j++) invFreq[j] = Math.Pow(10000000.0, -(double)j / 32.0);
            for (int t = 0; t < T; t++) for (int j = 0; j < 32; j++) {
                double ang = t * invFreq[j]; float c = (float)Math.Cos(ang), s = (float)Math.Sin(ang);
                ropeCos[t*32+j] = c; ropeSin[t*32+j] = s;
                ropePacked[t*64+j] = c; ropePacked[t*64+32+j] = s;
            }

            float[] H = new float[T * 4096], Y = new float[T * 4096];

            bool ownMmap = false;
            MemoryMappedFile locMmf = null; MemoryMappedViewAccessor locView = null; byte* basePtr = null;
            if (_cudaPersistent) {
                if (_persMmf == null || _persMmfPath != modelPath) {
                    ReleasePersistentMmap();
                    var fsQ = new FileStream(modelPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
                    _persMmf = MemoryMappedFile.CreateFromFile(fsQ, null, 0, MemoryMappedFileAccess.Read, null, HandleInheritability.None, false);
                    _persView = _persMmf.CreateViewAccessor(0, 0, MemoryMappedFileAccess.Read);
                    _persView.SafeMemoryMappedViewHandle.AcquirePointer(ref _persBase);
                    _persMmfPath = modelPath;
                }
                basePtr = _persBase;
            } else {
                ownMmap = true;
                var fsQ = new FileStream(modelPath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
                locMmf = MemoryMappedFile.CreateFromFile(fsQ, null, 0, MemoryMappedFileAccess.Read, null, HandleInheritability.None, false);
                locView = locMmf.CreateViewAccessor(0, 0, MemoryMappedFileAccess.Read);
                locView.SafeMemoryMappedViewHandle.AcquirePointer(ref basePtr);
            }
            try {
                Func<string, IntPtr> PtrOf = (key) => { TensorInfo ti; if (!tensors.TryGetValue(key, out ti)) throw new Exception("Missing tensor: " + key); return (IntPtr)(basePtr + ti.Offset); };

                var swEmb = Stopwatch.StartNew();
                sbyte* embW = (sbyte*)PtrOf("model.language_model.embed_tokens.weight");
                float* embS = (float*)PtrOf("model.language_model.embed_tokens.weight_scale");
                Parallel.For(0, T, t => {
                    fixed (float* pH = H) {
                        int tid = tokens[t]; float sc = embS[tid]; sbyte* row = embW + (long)tid * 4096; float* dst = pH + t * 4096;
                        for (int i = 0; i < 4096; i++) dst[i] = row[i] * sc;
                        for (int b = 0; b < 16; b++) Fwht256InPlace(dst + b * 256);
                    }
                });
                Log("EMBED", string.Format("Token embeddings ready in {0:F1} ms (H[0]={1:F5})", swEmb.Elapsed.TotalMilliseconds, H[0]));

                var swFwd = Stopwatch.StartNew();
                if (_useCuda) {
                    UploadQwenSmallWeightsGpu(tensors, basePtr);
                    RunAll32LayersCuda(H, Y, ropePacked, T, PtrOf);
                    Log("NORM", string.Format("All 32 layers + final norm (100% GPU Zero-Sync) finished in {0:F2} s ({1:F1} ms/layer)", swFwd.Elapsed.TotalSeconds, swFwd.Elapsed.TotalMilliseconds / 32.0));
                } else {
                    float[] Xrot = new float[T * 12288], QKV = new float[T * 8192], CONV = new float[T * 8192], Z = new float[T * 4096];
                    float[] Kbuf = new float[T * 1024], Vbuf = new float[T * 1024], ATTN = new float[T * 4096];
                    float[] Abuf = new float[T * 32], Bbuf = new float[T * 32], MlpG = new float[T * 12288], MlpU = new float[T * 12288];
                    for (int L = 0; L < 32; L++) {
                        var swL = Stopwatch.StartNew();
                        string p = "model.language_model.layers." + L + ".";
                        bool isFull = ((L + 1) % 4 == 0);
                        QwenRmsNorm(H, Y, (ushort*)PtrOf(p + "input_layernorm.weight"), T, 4096);
                        RotateH256(Y, Xrot, T, 4096);
                        if (!isFull) {
                            W4A8LinearFallback(Xrot, QKV, T, 4096, 8192, (byte*)PtrOf(p + "linear_attn.in_proj_qkv.weight"), (float*)PtrOf(p + "linear_attn.in_proj_qkv.weight_codebook"), (float*)PtrOf(p + "linear_attn.in_proj_qkv.weight_s_channel"), (byte*)PtrOf(p + "linear_attn.in_proj_qkv.weight_s_rel"), fp8Lut, true);
                            W4A8LinearFallback(Xrot, Z, T, 4096, 4096, (byte*)PtrOf(p + "linear_attn.in_proj_z.weight"), (float*)PtrOf(p + "linear_attn.in_proj_z.weight_codebook"), (float*)PtrOf(p + "linear_attn.in_proj_z.weight_s_channel"), (byte*)PtrOf(p + "linear_attn.in_proj_z.weight_s_rel"), fp8Lut, false);
                            Bf16Linear32(Y, Abuf, (ushort*)PtrOf(p + "linear_attn.in_proj_a.weight"), T);
                            Bf16Linear32(Y, Bbuf, (ushort*)PtrOf(p + "linear_attn.in_proj_b.weight"), T);
                            ushort* cvW = (ushort*)PtrOf(p + "linear_attn.conv1d.weight");
                            Parallel.For(0, 128, blk => {
                                int c0 = blk * 64;
                                fixed (float* pQkv = QKV, pConv = CONV) {
                                    for (int c = c0; c < c0 + 64; c++) {
                                        float w0=Bf16ToF32(cvW[c*4]), w1=Bf16ToF32(cvW[c*4+1]), w2=Bf16ToF32(cvW[c*4+2]), w3=Bf16ToF32(cvW[c*4+3]);
                                        for (int t = 0; t < T; t++) {
                                            float s = w3 * pQkv[t*8192+c];
                                            if (t >= 1) s += w2 * pQkv[(t-1)*8192+c]; if (t >= 2) s += w1 * pQkv[(t-2)*8192+c]; if (t >= 3) s += w0 * pQkv[(t-3)*8192+c];
                                            pConv[t*8192+c] = s / (1.0f + (float)Math.Exp(-s));
                                        }
                                    }
                                }
                            });
                            float* pAlog = (float*)PtrOf(p + "linear_attn.A_log"), pNormW = (float*)PtrOf(p + "linear_attn.norm.weight");
                            ushort* pDtBias = (ushort*)PtrOf(p + "linear_attn.dt_bias");
                            Parallel.For(0, 32, hv => {
                                int hk = hv >> 1;
                                float[] S = new float[128*128], qn = new float[128], kn = new float[128], kvMem = new float[128], core = new float[128];
                                float expAlog = (float)Math.Exp(pAlog[hv]), dtBias = Bf16ToF32(pDtBias[hv]);
                                fixed (float* pConv = CONV, pZ = Z, pAttn = ATTN, pA = Abuf, pB = Bbuf, pS = S) {
                                    for (int t = 0; t < T; t++) {
                                        float av = pA[t*32+hv] + dtBias; float sp = av > 20f ? av : (float)Math.Log(1.0 + Math.Exp(av));
                                        float decay = (float)Math.Exp(-expAlog * sp), beta = 1.0f / (1.0f + (float)Math.Exp(-pB[t*32+hv]));
                                        float* qSrc = pConv + t*8192 + hk*128, kSrc = pConv + t*8192 + 2048 + hk*128, vSrc = pConv + t*8192 + 4096 + hv*128;
                                        float qss = 0f, kss = 0f; for (int d = 0; d < 128; d++) { qss += qSrc[d]*qSrc[d]; kss += kSrc[d]*kSrc[d]; }
                                        float qInv = 0.088388348f / (float)Math.Sqrt(qss + 1e-6f), kInv = 1.0f / (float)Math.Sqrt(kss + 1e-6f);
                                        for (int d = 0; d < 128; d++) { qn[d] = qSrc[d]*qInv; kn[d] = kSrc[d]*kInv; kvMem[d] = 0f; core[d] = 0f; }
                                        for (int dk = 0; dk < 128; dk++) { float* sRow = pS + dk*128; float kd = kn[dk]; for (int dv = 0; dv < 128; dv++) { float sv = sRow[dv]*decay; sRow[dv] = sv; kvMem[dv] += sv*kd; } }
                                        for (int dv = 0; dv < 128; dv++) kvMem[dv] = (vSrc[dv] - kvMem[dv]) * beta;
                                        for (int dk = 0; dk < 128; dk++) { float* sRow = pS + dk*128; float kd = kn[dk], qd = qn[dk]; for (int dv = 0; dv < 128; dv++) { float sv = sRow[dv] + kd*kvMem[dv]; sRow[dv] = sv; core[dv] += sv*qd; } }
                                        float css = 0f; for (int dv = 0; dv < 128; dv++) css += core[dv]*core[dv];
                                        float cInv = 1.0f / (float)Math.Sqrt(css * 0.0078125f + 1e-6f);
                                        float* zPtr = pZ + t*4096 + hv*128, oPtr = pAttn + t*4096 + hv*128;
                                        for (int dv = 0; dv < 128; dv++) { float zv = zPtr[dv]; oPtr[dv] = (core[dv]*cInv*pNormW[dv]) * (zv / (1.0f + (float)Math.Exp(-zv))); }
                                    }
                                }
                            });
                            RotateH256(ATTN, Xrot, T, 4096);
                            W4A8LinearFallback(Xrot, Y, T, 4096, 4096, (byte*)PtrOf(p + "linear_attn.out_proj.weight"), (float*)PtrOf(p + "linear_attn.out_proj.weight_codebook"), (float*)PtrOf(p + "linear_attn.out_proj.weight_s_channel"), (byte*)PtrOf(p + "linear_attn.out_proj.weight_s_rel"), fp8Lut, true);
                        } else {
                            W4A8LinearFallback(Xrot, QKV, T, 4096, 8192, (byte*)PtrOf(p + "self_attn.q_proj.weight"), (float*)PtrOf(p + "self_attn.q_proj.weight_codebook"), (float*)PtrOf(p + "self_attn.q_proj.weight_s_channel"), (byte*)PtrOf(p + "self_attn.q_proj.weight_s_rel"), fp8Lut, true);
                            W4A8LinearFallback(Xrot, Kbuf, T, 4096, 1024, (byte*)PtrOf(p + "self_attn.k_proj.weight"), (float*)PtrOf(p + "self_attn.k_proj.weight_codebook"), (float*)PtrOf(p + "self_attn.k_proj.weight_s_channel"), (byte*)PtrOf(p + "self_attn.k_proj.weight_s_rel"), fp8Lut, false);
                            W4A8LinearFallback(Xrot, Vbuf, T, 4096, 1024, (byte*)PtrOf(p + "self_attn.v_proj.weight"), (float*)PtrOf(p + "self_attn.v_proj.weight_codebook"), (float*)PtrOf(p + "self_attn.v_proj.weight_s_channel"), (byte*)PtrOf(p + "self_attn.v_proj.weight_s_rel"), fp8Lut, false);
                            ushort* qnW = (ushort*)PtrOf(p + "self_attn.q_norm.weight"), knW = (ushort*)PtrOf(p + "self_attn.k_norm.weight");
                            Parallel.For(0, T, t => {
                                fixed (float* pQkv = QKV, pK = Kbuf, pCos = ropeCos, pSin = ropeSin) {
                                    float* cs = pCos + t*32, sn = pSin + t*32;
                                    for (int h = 0; h < 16; h++) {
                                        float* qh = pQkv + t*8192 + h*512; float ss = 0f; for (int d = 0; d < 256; d++) ss += qh[d]*qh[d];
                                        float inv = 1.0f / (float)Math.Sqrt(ss*0.00390625f + 1e-6f);
                                        for (int d = 0; d < 256; d++) qh[d] = qh[d]*inv*(1.0f + Bf16ToF32(qnW[d]));
                                        for (int j = 0; j < 32; j++) { float x0 = qh[j], x1 = qh[j+32]; qh[j] = x0*cs[j] - x1*sn[j]; qh[j+32] = x1*cs[j] + x0*sn[j]; }
                                    }
                                    for (int h = 0; h < 4; h++) {
                                        float* kh = pK + t*1024 + h*256; float ss = 0f; for (int d = 0; d < 256; d++) ss += kh[d]*kh[d];
                                        float inv = 1.0f / (float)Math.Sqrt(ss*0.00390625f + 1e-6f);
                                        for (int d = 0; d < 256; d++) kh[d] = kh[d]*inv*(1.0f + Bf16ToF32(knW[d]));
                                        for (int j = 0; j < 32; j++) { float x0 = kh[j], x1 = kh[j+32]; kh[j] = x0*cs[j] - x1*sn[j]; kh[j+32] = x1*cs[j] + x0*sn[j]; }
                                    }
                                }
                            });
                            Parallel.For(0, T * 16, task => {
                                int tq = task >> 4, hq = task & 15, hk = hq >> 2; float[] sc = new float[tq + 1];
                                fixed (float* pQkv = QKV, pK = Kbuf, pV = Vbuf, pAttn = ATTN) {
                                    float* qPtr = pQkv + tq*8192 + hq*512, gPtr = qPtr + 256; float mx = float.NegativeInfinity;
                                    for (int tk = 0; tk <= tq; tk++) { float* kPtr = pK + tk*1024 + hk*256; float dot = 0f; for (int d = 0; d < 256; d++) dot += qPtr[d]*kPtr[d]; dot *= 0.0625f; sc[tk] = dot; if (dot > mx) mx = dot; }
                                    float sum = 0f; for (int tk = 0; tk <= tq; tk++) { float e = (float)Math.Exp(sc[tk]-mx); sc[tk] = e; sum += e; }
                                    float invSum = 1.0f / sum; float* oPtr = pAttn + tq*4096 + hq*256; for (int d = 0; d < 256; d++) oPtr[d] = 0f;
                                    for (int tk = 0; tk <= tq; tk++) { float w = sc[tk]*invSum; float* vPtr = pV + tk*1024 + hk*256; for (int d = 0; d < 256; d++) oPtr[d] += w*vPtr[d]; }
                                    for (int d = 0; d < 256; d++) oPtr[d] *= 1.0f / (1.0f + (float)Math.Exp(-gPtr[d]));
                                }
                            });
                            RotateH256(ATTN, Xrot, T, 4096);
                            W4A8LinearFallback(Xrot, Y, T, 4096, 4096, (byte*)PtrOf(p + "self_attn.o_proj.weight"), (float*)PtrOf(p + "self_attn.o_proj.weight_codebook"), (float*)PtrOf(p + "self_attn.o_proj.weight_s_channel"), (byte*)PtrOf(p + "self_attn.o_proj.weight_s_rel"), fp8Lut, true);
                        }
                        int nH = T * 4096; for (int i = 0; i < nH; i++) H[i] += Y[i];
                        QwenRmsNorm(H, Y, (ushort*)PtrOf(p + "post_attention_layernorm.weight"), T, 4096);
                        RotateH256(Y, Xrot, T, 4096);
                        W4A8LinearFallback(Xrot, MlpG, T, 4096, 12288, (byte*)PtrOf(p + "mlp.gate_proj.weight"), (float*)PtrOf(p + "mlp.gate_proj.weight_codebook"), (float*)PtrOf(p + "mlp.gate_proj.weight_s_channel"), (byte*)PtrOf(p + "mlp.gate_proj.weight_s_rel"), fp8Lut, true);
                        W4A8LinearFallback(Xrot, MlpU, T, 4096, 12288, (byte*)PtrOf(p + "mlp.up_proj.weight"), (float*)PtrOf(p + "mlp.up_proj.weight_codebook"), (float*)PtrOf(p + "mlp.up_proj.weight_s_channel"), (byte*)PtrOf(p + "mlp.up_proj.weight_s_rel"), fp8Lut, false);
                        Parallel.For(0, T, t => { int b0 = t * 12288; for (int i = 0; i < 12288; i++) { float g = MlpG[b0+i]; MlpG[b0+i] = (g / (1.0f + (float)Math.Exp(-g))) * MlpU[b0+i]; } });
                        RotateH256(MlpG, Xrot, T, 12288);
                        W4A8LinearFallback(Xrot, Y, T, 12288, 4096, (byte*)PtrOf(p + "mlp.down_proj.weight"), (float*)PtrOf(p + "mlp.down_proj.weight_codebook"), (float*)PtrOf(p + "mlp.down_proj.weight_s_channel"), (byte*)PtrOf(p + "mlp.down_proj.weight_s_rel"), fp8Lut, true);
                        for (int i = 0; i < nH; i++) H[i] += Y[i];
                        if (L == 0 || L == 15 || L == 31) Log("LAYER", string.Format("L{0:00}/31 [{1}] completed in {2,6:F1} ms | H[0]={3:F5}", L, isFull ? "FULL-GQA" : "LIN-GDN ", swL.Elapsed.TotalMilliseconds, H[0]));
                    }
                    QwenRmsNorm(H, Y, (ushort*)PtrOf("model.language_model.norm.weight"), T, 4096);
                    Log("NORM", string.Format("32 layers + final norm finished in {0:F2} s", swFwd.Elapsed.TotalSeconds));
                }

                double statSum = 0, statSq = 0; float statMn = float.MaxValue, statMx = float.MinValue;
                for (int i = 0; i < Y.Length; i++) { float v = Y[i]; statSum += v; if (v < statMn) statMn = v; if (v > statMx) statMx = v; }
                double mean = statSum / Y.Length;
                for (int i = 0; i < Y.Length; i++) { double d = Y[i] - mean; statSq += d * d; }
                double std = Math.Sqrt(statSq / Y.Length);

                WriteContextSafetensors(outPath, Y, T, pClean, tokens);
                Log("DONE", string.Format("Saved qwen_context.safetensors | Shape=[{0}, 4096] F32 | Size={1:N0} bytes", T, new FileInfo(outPath).Length));
                Log("STAT", string.Format("Mean={0:F5} | Std={1:F5} | Min={2:F3} | Max={3:F3} | Elapsed={4:F2}s", mean, std, statMn, statMx, _swAll.Elapsed.TotalSeconds));
            } finally {
                if (ownMmap) {
                    if (locView != null) { try { locView.SafeMemoryMappedViewHandle.ReleasePointer(); } catch { } locView.Dispose(); }
                    if (locMmf != null) locMmf.Dispose();
                }
            }
        } finally {
            if (!_cudaPersistent) ReleaseCuda();
            ReleaseOpenCL();
            if (_log != null) { _log.Close(); _log = null; }
        }
    }
}
'@

$cacheDir = Join-Path $env:LOCALAPPDATA "MOSS_Pipeline"
if (-not (Test-Path $cacheDir)) { New-Item -ItemType Directory -Force -Path $cacheDir | Out-Null }
$tokPath = Join-Path $cacheDir "qwen_tokenizer.json"
if (-not (Test-Path $tokPath)) {
    Write-Host "[QWEN][DL   ] Downloading Qwen3.5-9B tokenizer.json to local cache..." -ForegroundColor Cyan
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Invoke-WebRequest -Uri "https://huggingface.co/Qwen/Qwen3.5-9B/resolve/main/tokenizer.json" -OutFile $tokPath
}

$cp = New-Object System.CodeDom.Compiler.CompilerParameters
$cp.GenerateInMemory = $true
$cp.CompilerOptions = "/unsafe /optimize+"
[void]$cp.ReferencedAssemblies.Add("System.dll")
[void]$cp.ReferencedAssemblies.Add("System.Core.dll")
[void]$cp.ReferencedAssemblies.Add("System.Web.Extensions.dll")
Add-Type -TypeDefinition $csCode -CompilerParameters $cp
[QwenNodeEngine]::Run($PWD.Path, $Prompt, $tokPath)
