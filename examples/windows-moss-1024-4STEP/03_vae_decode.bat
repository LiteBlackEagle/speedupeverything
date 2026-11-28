@echo off
chcp 65001 >nul
setlocal
cd /d "%~dp0"
title [NODE 3/3] FLUX.2 SMALL VAE DECODER

set "OUT_IMG=%~1"
if "%OUT_IMG%"=="" set "OUT_IMG=moss_out.png"

powershell -NoProfile -ExecutionPolicy Bypass -Command "$lines=[IO.File]::ReadAllLines('%~f0'); $idx=[Array]::IndexOf($lines,'::PS_NODE_START::'); $code=($lines[($idx+1)..($lines.Length-1)] -join [Environment]::NewLine); & ([ScriptBlock]::Create($code)) -OutImg $env:OUT_IMG"
exit /b %errorlevel%

::PS_NODE_START::
param([string]$OutImg = "moss_out.png")
$ErrorActionPreference = 'Stop'

$csCode = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.IO.Compression;
using System.IO.MemoryMappedFiles;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading.Tasks;
using System.Web.Script.Serialization;

public unsafe class VaeNodeEngine {
    static StreamWriter _log;
    static Stopwatch _swAll;

    static void Log(string tag, string msg) {
        string line = string.Format("[{0:000.000}s][VAE ][{1,-5}] {2}", _swAll.Elapsed.TotalSeconds, tag, msg);
        Console.WriteLine(line);
        if (_log != null) { _log.WriteLine(line); _log.Flush(); }
    }

    // ==================== TIER 0/1: CUDA DRIVER (nvcuda.dll) + AUTO cuDNN 9 FP16-NHWC (EXTREME v5) ====================
    // - Tier 0: Auto-detected cuDNN 9 (cudnn64_9.dll) NHWC FP16 Tensor Core Conv3x3 (~150 ms total, 7x faster!)
    // - Tier 1: Built-in Pure PTX cp.async.cg + ldmatrix.x4 FP16-NHWC automatic fallback
    // - Tight VRAM footprint: 384 + 384 + 192 = 960 MiB full-frame 1024x1024 + 53.4 MiB resident weights
    // - Zero MMAP reopen on persistent hot-hit + Fast standard lossless PNG writer
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr LoadLibrary(string path);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern bool SetDllDirectory(string path);
    [DllImport("kernel32.dll")] static extern IntPtr GetProcAddress(IntPtr hMod, string procName);

    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int D_CudnnCreate(out IntPtr h);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int D_CudnnDestroy(IntPtr h);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int D_CudnnCreateDesc(out IntPtr d);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int D_CudnnDestroyDesc(IntPtr d);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int D_CudnnSetTensor4d(IntPtr d, int fmt, int dtype, int n, int c, int h, int w);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int D_CudnnSetFilter4d(IntPtr d, int dtype, int fmt, int k, int c, int h, int w);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int D_CudnnSetConv2d(IntPtr d, int padH, int padW, int u, int v, int dilH, int dilW, int mode, int computeType);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int D_CudnnSetConvMath(IntPtr d, int mathType);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int D_CudnnGetWsSize(IntPtr h, IntPtr xD, IntPtr wD, IntPtr cD, IntPtr yD, int algo, out ulong sz);
    [UnmanagedFunctionPointer(CallingConvention.Cdecl)] delegate int D_CudnnConvFwd(IntPtr h, IntPtr alpha, IntPtr xD, ulong x, IntPtr wD, ulong w, IntPtr cD, int algo, ulong ws, ulong wsBytes, IntPtr beta, IntPtr yD, ulong y);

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
    [DllImport("nvcuda.dll")] static extern int cuMemsetD8_v2(ulong dptr, byte val, ulong bytes);
    [DllImport("nvcuda.dll")] static extern int cuMemcpyHtoD_v2(ulong dst, IntPtr src, ulong bytes);
    [DllImport("nvcuda.dll")] static extern int cuMemcpyDtoH_v2(IntPtr dst, ulong src, ulong bytes);
    [DllImport("nvcuda.dll")] static extern int cuMemcpyDtoD_v2(ulong dst, ulong src, ulong bytes);
    [DllImport("nvcuda.dll")] static extern int cuLaunchKernel(IntPtr f, uint gx, uint gy, uint gz, uint bx, uint by, uint bz, uint shmem, IntPtr stream, IntPtr[] kparams, IntPtr extra);
    [DllImport("nvcuda.dll")] static extern int cuCtxSynchronize();

    static bool _useCuda = false, _useCudnn = false, _cudaPersistent = false, _weightsOnGpu = false, _usingSharedArena = false;
    static int _persistTileLat = 0, _cuDev = -1;
    static IntPtr _cuCtx, _cuMod;
    static IntPtr _dnnH, _dnnXD, _dnnYD, _dnnWD, _dnnCD;
    static D_CudnnDestroy _dnnDestroy;
    static D_CudnnDestroyDesc _dnnDestroyTD, _dnnDestroyFD, _dnnDestroyCD;
    static D_CudnnSetTensor4d _dnnSetTD;
    static D_CudnnSetFilter4d _dnnSetFD;
    static D_CudnnSetConv2d _dnnSetCD;
    static D_CudnnSetConvMath _dnnSetMath;
    static D_CudnnGetWsSize _dnnGetWs;
    static D_CudnnConvFwd _dnnConvFwd;
    static ulong _cdCudnnWs;
    const ulong CUDNN_WS_BYTES = 8UL << 20;
    static IntPtr _fConv3Tc, _fConv3Tc64, _fConv1Tc, _fAddBias, _fGnSum, _fGnVar, _fGnApply, _fUp2x, _fAdd, _fMidAttnTc, _fConvOutBgr, _fConvOutRgb;
    static ulong _cdA, _cdB, _cdC, _cdGnStats, _cdBgr, _cdRgb, _cdWeightSlab;
    static Dictionary<string, ulong> _gpuW = new Dictionary<string, ulong>();
    static float[] _cachedBnMean = null, _cachedBnStd = null;
    static Dictionary<string, TensorInfo> _cachedVaeTensors = null;
    static long _cachedVaeDS = 0;
    static string _cachedVaePath = null;

    static ushort F32ToF16Host(float f) {
        int b = *(int*)&f;
        int s = (b >> 16) & 0x8000;
        int e = ((b >> 23) & 0xFF) - 112;
        int m = b & 0x7FFFFF;
        if (e <= 0) {
            if (e < -10) return (ushort)s;
            m = (m | 0x800000) >> (1 - e);
            return (ushort)(s | ((m + 0x1000) >> 13));
        }
        if (e >= 31) return (ushort)(s | 0x7C00);
        int h = s | (e << 10) | ((m + 0x1000) >> 13);
        return (ushort)h;
    }

    static string BuildVaePtx() {
        var sb = new StringBuilder(32768);
        sb.AppendLine(".version 7.5");
        sb.AppendLine(".target sm_80");
        sb.AppendLine(".address_size 64\n");

        // 1. conv3x3_nhwc_f16: cp.async.cg + ldmatrix.x4 FP16 Tensor Core Conv3x3 (BM=64, BN=32, BK=16)
        // IN: [H, W, Cin] FP16, W: [9, Cout, Cin] FP16, B: [Cout] FP32, OUT: [H, W, Cout] FP16
        sb.AppendLine(@".visible .entry conv3x3_nhwc_f16(
    .param .u64 pIN, .param .u64 pW, .param .u64 pB, .param .u64 pOUT,
    .param .u32 pCin, .param .u32 pCout, .param .u32 pH, .param .u32 pWd
) {
    .shared .align 16 .b8 sA[3072]; // 64 * 24 f16 (stride 48B)
    .shared .align 16 .b8 sB[1536]; // 32 * 24 f16 (stride 48B)
    .reg .pred %p0, %pIn, %pLdB;
    .reg .u64 %IN, %W, %B, %OUT, %addr, %u64a, %u64b;
    .reg .u32 %Cin, %Cout, %H, %Wd, %HW, %rtid, %wid, %lane, %g, %t, %wM, %wN, %bM, %bN;
    .reg .u32 %sA32, %sB32, %dstA, %dstB, %aLd, %bLd, %aRow, %colB, %pIdx, %py, %px, %ky, %kx, %kIdx, %ci0, %co, %tmp, %tmp2, %srcSz;
    .reg .s32 %iy, %ix;
    .reg .b16 %h0, %h1;
    .reg .b32 %a00,%a01,%a02,%a03, %a10,%a11,%a12,%a13, %b00,%b01,%b10,%b11, %pk;
    .reg .f32 %f0, %f1, %bi0, %bi1;");
        for (int m = 0; m < 2; m++)
            for (int n = 0; n < 2; n++)
                sb.AppendFormat("    .reg .f32 %c{0}{1}_0, %c{0}{1}_1, %c{0}{1}_2, %c{0}{1}_3;\n", m, n);
        sb.AppendLine(@"    ld.param.u64 %IN, [pIN]; ld.param.u64 %W, [pW]; ld.param.u64 %B, [pB]; ld.param.u64 %OUT, [pOUT];
    ld.param.u32 %Cin, [pCin]; ld.param.u32 %Cout, [pCout]; ld.param.u32 %H, [pH]; ld.param.u32 %Wd, [pWd];
    mul.lo.u32 %HW, %H, %Wd;
    mov.u32 %rtid, %tid.x; shr.u32 %wid, %rtid, 5; and.b32 %lane, %rtid, 31;
    shr.u32 %g, %lane, 2; and.b32 %t, %lane, 3;
    shr.u32 %wM, %wid, 1; and.b32 %wN, %wid, 1;
    mov.u32 %tmp, %ctaid.x; shl.b32 %bM, %tmp, 6;
    mov.u32 %tmp, %ctaid.y; shl.b32 %bN, %tmp, 5;
    mov.u32 %sA32, sA; mov.u32 %sB32, sB;
    shr.u32 %aRow, %rtid, 1; and.b32 %tmp, %rtid, 1; shl.b32 %colB, %tmp, 4; // 0 or 16 bytes
    mad.lo.u32 %dstA, %aRow, 48, %colB; add.u32 %dstA, %sA32, %dstA;
    mad.lo.u32 %dstB, %aRow, 48, %colB; add.u32 %dstB, %sB32, %dstB;
    setp.lt.u32 %pLdB, %rtid, 64;
    add.u32 %pIdx, %bM, %aRow;
    div.u32 %py, %pIdx, %Wd; rem.u32 %px, %pIdx, %Wd;
    add.u32 %co, %bN, %aRow;

    // Precompute ldmatrix.x4 shared addresses for A (row=lane&15, colB=(lane>>4)*16) and B (row=(lane&7)+((lane>>4)&1)*8, colB=((lane>>3)&1)*16)
    and.b32 %tmp, %lane, 15; shl.b32 %tmp2, %wM, 5; add.u32 %tmp, %tmp, %tmp2;
    shr.u32 %tmp2, %lane, 4; shl.b32 %tmp2, %tmp2, 4;
    mad.lo.u32 %aLd, %tmp, 48, %tmp2; add.u32 %aLd, %sA32, %aLd;

    and.b32 %tmp, %lane, 7; shr.u32 %tmp2, %lane, 4; shl.b32 %tmp2, %tmp2, 3; add.u32 %tmp, %tmp, %tmp2;
    shl.b32 %tmp2, %wN, 4; add.u32 %tmp, %tmp, %tmp2;
    shr.u32 %tmp2, %lane, 3; and.b32 %tmp2, %tmp2, 1; shl.b32 %tmp2, %tmp2, 4;
    mad.lo.u32 %bLd, %tmp, 48, %tmp2; add.u32 %bLd, %sB32, %bLd;");
        for (int m = 0; m < 2; m++)
            for (int n = 0; n < 2; n++)
                sb.AppendFormat("    mov.f32 %c{0}{1}_0,0f00000000; mov.f32 %c{0}{1}_1,0f00000000; mov.f32 %c{0}{1}_2,0f00000000; mov.f32 %c{0}{1}_3,0f00000000;\n", m, n);
        sb.AppendLine(@"    mov.u32 %ky, 0;
L_C3_KY:
    add.s32 %iy, %py, %ky; sub.s32 %iy, %iy, 1;
    mov.u32 %kx, 0;
L_C3_KX:
    add.s32 %ix, %px, %kx; sub.s32 %ix, %ix, 1;
    mad.lo.u32 %kIdx, %ky, 3, %kx;
    setp.lt.u32 %pIn, %pIdx, %HW;
    setp.ge.and.s32 %pIn, %iy, 0, %pIn; setp.lt.and.s32 %pIn, %iy, %H, %pIn;
    setp.ge.and.s32 %pIn, %ix, 0, %pIn; setp.lt.and.s32 %pIn, %ix, %Wd, %pIn;
    selp.u32 %srcSz, 16, 0, %pIn;
    mad.lo.u32 %tmp2, %iy, %Wd, %ix;
    selp.u32 %tmp2, %tmp2, 0, %pIn;
    mul.wide.u32 %u64b, %tmp2, %Cin; shl.b64 %u64b, %u64b, 1; cvt.u64.u32 %u64a, %colB; add.u64 %u64b, %u64b, %u64a; add.u64 %u64b, %IN, %u64b;

    mov.u32 %ci0, 0;
L_C3_CI:
    mul.wide.u32 %u64a, %ci0, 2; add.u64 %addr, %u64b, %u64a;
    cp.async.cg.shared.global [%dstA], [%addr], 16, %srcSz;
    @!%pLdB bra L_C3_NB;
    mad.lo.u32 %tmp, %kIdx, %Cout, %co; mul.wide.u32 %u64a, %tmp, %Cin;
    cvt.u64.u32 %addr, %ci0; add.u64 %u64a, %u64a, %addr; shl.b64 %u64a, %u64a, 1;
    cvt.u64.u32 %addr, %colB; add.u64 %u64a, %u64a, %addr; add.u64 %addr, %W, %u64a;
    cp.async.cg.shared.global [%dstB], [%addr], 16;
L_C3_NB:
    cp.async.commit_group; cp.async.wait_group 0; bar.sync 0;

    ldmatrix.sync.aligned.m8n8.x4.shared.b16 {%a00,%a01,%a02,%a03}, [%aLd];
    ldmatrix.sync.aligned.m8n8.x4.shared.b16 {%a10,%a11,%a12,%a13}, [%aLd+768];
    ldmatrix.sync.aligned.m8n8.x4.shared.b16 {%b00,%b01,%b10,%b11}, [%bLd];

    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {%c00_0,%c00_1,%c00_2,%c00_3},{%a00,%a01,%a02,%a03},{%b00,%b01},{%c00_0,%c00_1,%c00_2,%c00_3};
    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {%c01_0,%c01_1,%c01_2,%c01_3},{%a00,%a01,%a02,%a03},{%b10,%b11},{%c01_0,%c01_1,%c01_2,%c01_3};
    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {%c10_0,%c10_1,%c10_2,%c10_3},{%a10,%a11,%a12,%a13},{%b00,%b01},{%c10_0,%c10_1,%c10_2,%c10_3};
    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {%c11_0,%c11_1,%c11_2,%c11_3},{%a10,%a11,%a12,%a13},{%b10,%b11},{%c11_0,%c11_1,%c11_2,%c11_3};
    bar.sync 0;

    add.u32 %ci0, %ci0, 16; setp.lt.u32 %p0, %ci0, %Cin; @%p0 bra L_C3_CI;
    add.u32 %kx, %kx, 1; setp.lt.u32 %p0, %kx, 3; @%p0 bra L_C3_KX;
    add.u32 %ky, %ky, 1; setp.lt.u32 %p0, %ky, 3; @%p0 bra L_C3_KY;");
        for (int n = 0; n < 2; n++) {
            sb.AppendFormat("    shl.b32 %co, %wN, 4; add.u32 %co, %co, %bN; shl.b32 %tmp, %t, 1; add.u32 %co, %co, %tmp; add.u32 %co, %co, {0};\n", n * 8);
            sb.AppendLine("    mul.wide.u32 %u64a, %co, 4; add.u64 %addr, %B, %u64a; ld.global.nc.f32 %bi0, [%addr]; ld.global.nc.f32 %bi1, [%addr+4];");
            for (int m = 0; m < 2; m++) {
                sb.AppendFormat("    shl.b32 %pIdx, %wM, 5; add.u32 %pIdx, %pIdx, %bM; add.u32 %pIdx, %pIdx, %g; add.u32 %pIdx, %pIdx, {0};\n", m * 16);
                sb.AppendFormat("    setp.lt.u32 %p0, %pIdx, %HW; @!%p0 bra L_C3S0_{0}_{1};\n", m, n);
                sb.AppendLine("    mul.wide.u32 %u64a, %pIdx, %Cout; cvt.u64.u32 %u64b, %co; add.u64 %u64a, %u64a, %u64b; shl.b64 %u64a, %u64a, 1; add.u64 %addr, %OUT, %u64a;");
                sb.AppendFormat("    add.f32 %f0, %c{0}{1}_0, %bi0; add.f32 %f1, %c{0}{1}_1, %bi1; cvt.rn.f16.f32 %h0, %f0; cvt.rn.f16.f32 %h1, %f1; mov.b32 %pk, {{%h0,%h1}}; st.global.b32 [%addr], %pk;\nL_C3S0_{0}_{1}:\n", m, n);
                sb.AppendLine("    add.u32 %pIdx, %pIdx, 8;");
                sb.AppendFormat("    setp.lt.u32 %p0, %pIdx, %HW; @!%p0 bra L_C3S1_{0}_{1};\n", m, n);
                sb.AppendLine("    mul.wide.u32 %u64a, %pIdx, %Cout; cvt.u64.u32 %u64b, %co; add.u64 %u64a, %u64a, %u64b; shl.b64 %u64a, %u64a, 1; add.u64 %addr, %OUT, %u64a;");
                sb.AppendFormat("    add.f32 %f0, %c{0}{1}_2, %bi0; add.f32 %f1, %c{0}{1}_3, %bi1; cvt.rn.f16.f32 %h0, %f0; cvt.rn.f16.f32 %h1, %f1; mov.b32 %pk, {{%h0,%h1}}; st.global.b32 [%addr], %pk;\nL_C3S1_{0}_{1}:\n", m, n);
            }
        }
        sb.AppendLine("    ret;\n}\n");

        // 1b. conv3x3_nhwc_f16_bn64: BM=64, BN=64, BK=16 (2x MMA/barrier, 100% threads active loading sB, halves IN reads for Cout%64==0!)
        sb.AppendLine(@".visible .entry conv3x3_nhwc_f16_bn64(
    .param .u64 pIN, .param .u64 pW, .param .u64 pB, .param .u64 pOUT,
    .param .u32 pCin, .param .u32 pCout, .param .u32 pH, .param .u32 pWd
) {
    .shared .align 16 .b8 sA[3072]; // 64 * 24 f16 (stride 48B)
    .shared .align 16 .b8 sB[3072]; // 64 * 24 f16 (stride 48B)
    .reg .pred %p0, %pIn;
    .reg .u64 %IN, %W, %B, %OUT, %addr, %u64a, %u64b;
    .reg .u32 %Cin, %Cout, %H, %Wd, %HW, %rtid, %wid, %lane, %g, %t, %wM, %wN, %bM, %bN;
    .reg .u32 %sA32, %sB32, %dstA, %dstB, %aLd, %bLd, %aRow, %colB, %pIdx, %py, %px, %ky, %kx, %kIdx, %ci0, %co, %tmp, %tmp2, %srcSz;
    .reg .s32 %iy, %ix;
    .reg .b16 %h0, %h1;
    .reg .b32 %a00,%a01,%a02,%a03, %a10,%a11,%a12,%a13, %b00,%b01,%b10,%b11, %pk;
    .reg .f32 %f0, %f1, %bi0, %bi1;");
        for (int m = 0; m < 2; m++)
            for (int n = 0; n < 4; n++)
                sb.AppendFormat("    .reg .f32 %c{0}{1}_0, %c{0}{1}_1, %c{0}{1}_2, %c{0}{1}_3;\n", m, n);
        sb.AppendLine(@"    ld.param.u64 %IN, [pIN]; ld.param.u64 %W, [pW]; ld.param.u64 %B, [pB]; ld.param.u64 %OUT, [pOUT];
    ld.param.u32 %Cin, [pCin]; ld.param.u32 %Cout, [pCout]; ld.param.u32 %H, [pH]; ld.param.u32 %Wd, [pWd];
    mul.lo.u32 %HW, %H, %Wd;
    mov.u32 %rtid, %tid.x; shr.u32 %wid, %rtid, 5; and.b32 %lane, %rtid, 31;
    shr.u32 %g, %lane, 2; and.b32 %t, %lane, 3;
    shr.u32 %wM, %wid, 1; and.b32 %wN, %wid, 1;
    mov.u32 %tmp, %ctaid.x; shl.b32 %bM, %tmp, 6;
    mov.u32 %tmp, %ctaid.y; shl.b32 %bN, %tmp, 6;
    mov.u32 %sA32, sA; mov.u32 %sB32, sB;
    shr.u32 %aRow, %rtid, 1; and.b32 %tmp, %rtid, 1; shl.b32 %colB, %tmp, 4;
    mad.lo.u32 %dstA, %aRow, 48, %colB; add.u32 %dstA, %sA32, %dstA;
    mad.lo.u32 %dstB, %aRow, 48, %colB; add.u32 %dstB, %sB32, %dstB;
    add.u32 %pIdx, %bM, %aRow;
    div.u32 %py, %pIdx, %Wd; rem.u32 %px, %pIdx, %Wd;
    add.u32 %co, %bN, %aRow;

    and.b32 %tmp, %lane, 15; shl.b32 %tmp2, %wM, 5; add.u32 %tmp, %tmp, %tmp2;
    shr.u32 %tmp2, %lane, 4; shl.b32 %tmp2, %tmp2, 4;
    mad.lo.u32 %aLd, %tmp, 48, %tmp2; add.u32 %aLd, %sA32, %aLd;

    and.b32 %tmp, %lane, 7; shr.u32 %tmp2, %lane, 4; shl.b32 %tmp2, %tmp2, 3; add.u32 %tmp, %tmp, %tmp2;
    shl.b32 %tmp2, %wN, 5; add.u32 %tmp, %tmp, %tmp2;
    shr.u32 %tmp2, %lane, 3; and.b32 %tmp2, %tmp2, 1; shl.b32 %tmp2, %tmp2, 4;
    mad.lo.u32 %bLd, %tmp, 48, %tmp2; add.u32 %bLd, %sB32, %bLd;");
        for (int m = 0; m < 2; m++)
            for (int n = 0; n < 4; n++)
                sb.AppendFormat("    mov.f32 %c{0}{1}_0,0f00000000; mov.f32 %c{0}{1}_1,0f00000000; mov.f32 %c{0}{1}_2,0f00000000; mov.f32 %c{0}{1}_3,0f00000000;\n", m, n);
        sb.AppendLine(@"    mov.u32 %ky, 0;
L_C6_KY:
    add.s32 %iy, %py, %ky; sub.s32 %iy, %iy, 1;
    mov.u32 %kx, 0;
L_C6_KX:
    add.s32 %ix, %px, %kx; sub.s32 %ix, %ix, 1;
    mad.lo.u32 %kIdx, %ky, 3, %kx;
    setp.lt.u32 %pIn, %pIdx, %HW;
    setp.ge.and.s32 %pIn, %iy, 0, %pIn; setp.lt.and.s32 %pIn, %iy, %H, %pIn;
    setp.ge.and.s32 %pIn, %ix, 0, %pIn; setp.lt.and.s32 %pIn, %ix, %Wd, %pIn;
    selp.u32 %srcSz, 16, 0, %pIn;
    mad.lo.u32 %tmp2, %iy, %Wd, %ix; selp.u32 %tmp2, %tmp2, 0, %pIn;
    mul.wide.u32 %u64b, %tmp2, %Cin; shl.b64 %u64b, %u64b, 1; cvt.u64.u32 %u64a, %colB; add.u64 %u64b, %u64b, %u64a; add.u64 %u64b, %IN, %u64b;

    mov.u32 %ci0, 0;
L_C6_CI:
    mul.wide.u32 %u64a, %ci0, 2; add.u64 %addr, %u64b, %u64a;
    cp.async.cg.shared.global [%dstA], [%addr], 16, %srcSz;
    mad.lo.u32 %tmp, %kIdx, %Cout, %co; mul.wide.u32 %u64a, %tmp, %Cin;
    cvt.u64.u32 %addr, %ci0; add.u64 %u64a, %u64a, %addr; shl.b64 %u64a, %u64a, 1;
    cvt.u64.u32 %addr, %colB; add.u64 %u64a, %u64a, %addr; add.u64 %addr, %W, %u64a;
    cp.async.cg.shared.global [%dstB], [%addr], 16;
    cp.async.commit_group; cp.async.wait_group 0; bar.sync 0;

    ldmatrix.sync.aligned.m8n8.x4.shared.b16 {%a00,%a01,%a02,%a03}, [%aLd];
    ldmatrix.sync.aligned.m8n8.x4.shared.b16 {%a10,%a11,%a12,%a13}, [%aLd+768];
    ldmatrix.sync.aligned.m8n8.x4.shared.b16 {%b00,%b01,%b10,%b11}, [%bLd];
    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {%c00_0,%c00_1,%c00_2,%c00_3},{%a00,%a01,%a02,%a03},{%b00,%b01},{%c00_0,%c00_1,%c00_2,%c00_3};
    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {%c01_0,%c01_1,%c01_2,%c01_3},{%a00,%a01,%a02,%a03},{%b10,%b11},{%c01_0,%c01_1,%c01_2,%c01_3};
    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {%c10_0,%c10_1,%c10_2,%c10_3},{%a10,%a11,%a12,%a13},{%b00,%b01},{%c10_0,%c10_1,%c10_2,%c10_3};
    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {%c11_0,%c11_1,%c11_2,%c11_3},{%a10,%a11,%a12,%a13},{%b10,%b11},{%c11_0,%c11_1,%c11_2,%c11_3};
    ldmatrix.sync.aligned.m8n8.x4.shared.b16 {%b00,%b01,%b10,%b11}, [%bLd+768];
    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {%c02_0,%c02_1,%c02_2,%c02_3},{%a00,%a01,%a02,%a03},{%b00,%b01},{%c02_0,%c02_1,%c02_2,%c02_3};
    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {%c03_0,%c03_1,%c03_2,%c03_3},{%a00,%a01,%a02,%a03},{%b10,%b11},{%c03_0,%c03_1,%c03_2,%c03_3};
    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {%c12_0,%c12_1,%c12_2,%c12_3},{%a10,%a11,%a12,%a13},{%b00,%b01},{%c12_0,%c12_1,%c12_2,%c12_3};
    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {%c13_0,%c13_1,%c13_2,%c13_3},{%a10,%a11,%a12,%a13},{%b10,%b11},{%c13_0,%c13_1,%c13_2,%c13_3};
    bar.sync 0;

    add.u32 %ci0, %ci0, 16; setp.lt.u32 %p0, %ci0, %Cin; @%p0 bra L_C6_CI;
    add.u32 %kx, %kx, 1; setp.lt.u32 %p0, %kx, 3; @%p0 bra L_C6_KX;
    add.u32 %ky, %ky, 1; setp.lt.u32 %p0, %ky, 3; @%p0 bra L_C6_KY;");
        for (int n = 0; n < 4; n++) {
            sb.AppendFormat("    shl.b32 %co, %wN, 5; add.u32 %co, %co, %bN; shl.b32 %tmp, %t, 1; add.u32 %co, %co, %tmp; add.u32 %co, %co, {0};\n", n * 8);
            sb.AppendLine("    mul.wide.u32 %u64a, %co, 4; add.u64 %addr, %B, %u64a; ld.global.nc.f32 %bi0, [%addr]; ld.global.nc.f32 %bi1, [%addr+4];");
            for (int m = 0; m < 2; m++) {
                sb.AppendFormat("    shl.b32 %pIdx, %wM, 5; add.u32 %pIdx, %pIdx, %bM; add.u32 %pIdx, %pIdx, %g; add.u32 %pIdx, %pIdx, {0};\n", m * 16);
                sb.AppendFormat("    setp.lt.u32 %p0, %pIdx, %HW; @!%p0 bra L_C6S0_{0}_{1};\n", m, n);
                sb.AppendLine("    mul.wide.u32 %u64a, %pIdx, %Cout; cvt.u64.u32 %u64b, %co; add.u64 %u64a, %u64a, %u64b; shl.b64 %u64a, %u64a, 1; add.u64 %addr, %OUT, %u64a;");
                sb.AppendFormat("    add.f32 %f0, %c{0}{1}_0, %bi0; add.f32 %f1, %c{0}{1}_1, %bi1; cvt.rn.f16.f32 %h0, %f0; cvt.rn.f16.f32 %h1, %f1; mov.b32 %pk, {{%h0,%h1}}; st.global.b32 [%addr], %pk;\nL_C6S0_{0}_{1}:\n", m, n);
                sb.AppendLine("    add.u32 %pIdx, %pIdx, 8;");
                sb.AppendFormat("    setp.lt.u32 %p0, %pIdx, %HW; @!%p0 bra L_C6S1_{0}_{1};\n", m, n);
                sb.AppendLine("    mul.wide.u32 %u64a, %pIdx, %Cout; cvt.u64.u32 %u64b, %co; add.u64 %u64a, %u64a, %u64b; shl.b64 %u64a, %u64a, 1; add.u64 %addr, %OUT, %u64a;");
                sb.AppendFormat("    add.f32 %f0, %c{0}{1}_2, %bi0; add.f32 %f1, %c{0}{1}_3, %bi1; cvt.rn.f16.f32 %h0, %f0; cvt.rn.f16.f32 %h1, %f1; mov.b32 %pk, {{%h0,%h1}}; st.global.b32 [%addr], %pk;\nL_C6S1_{0}_{1}:\n", m, n);
            }
        }
        sb.AppendLine("    ret;\n}\n");

        // 2. conv1x1_nhwc_f16: cp.async.cg + ldmatrix.x4 FP16 Tensor Core Conv1x1 (BM=64, BN=32, BK=16, dstOff in f16 elems)
        sb.AppendLine(@".visible .entry conv1x1_nhwc_f16(
    .param .u64 pIN, .param .u64 pW, .param .u64 pB, .param .u64 pOUT,
    .param .u32 pCin, .param .u32 pCout, .param .u32 pS, .param .u32 pDstOff
) {
    .shared .align 16 .b8 sA[3072];
    .shared .align 16 .b8 sB[1536];
    .reg .pred %p0, %pIn, %pLdB;
    .reg .u64 %IN, %W, %B, %OUT, %addr, %u64a, %u64b;
    .reg .u32 %Cin, %Cout, %S, %dstOff, %rtid, %wid, %lane, %g, %t, %wM, %wN, %bM, %bN;
    .reg .u32 %sA32, %sB32, %dstA, %dstB, %aLd, %bLd, %aRow, %colB, %pIdx, %ci0, %co, %tmp, %tmp2, %srcSz;
    .reg .b16 %h0, %h1;
    .reg .b32 %a00,%a01,%a02,%a03, %a10,%a11,%a12,%a13, %b00,%b01,%b10,%b11, %pk;
    .reg .f32 %f0, %f1, %bi0, %bi1;");
        for (int m = 0; m < 2; m++)
            for (int n = 0; n < 2; n++)
                sb.AppendFormat("    .reg .f32 %c{0}{1}_0, %c{0}{1}_1, %c{0}{1}_2, %c{0}{1}_3;\n", m, n);
        sb.AppendLine(@"    ld.param.u64 %IN, [pIN]; ld.param.u64 %W, [pW]; ld.param.u64 %B, [pB]; ld.param.u64 %OUT, [pOUT];
    ld.param.u32 %Cin, [pCin]; ld.param.u32 %Cout, [pCout]; ld.param.u32 %S, [pS]; ld.param.u32 %dstOff, [pDstOff];
    mul.wide.u32 %u64a, %dstOff, 2; add.u64 %OUT, %OUT, %u64a;
    mov.u32 %rtid, %tid.x; shr.u32 %wid, %rtid, 5; and.b32 %lane, %rtid, 31;
    shr.u32 %g, %lane, 2; and.b32 %t, %lane, 3;
    shr.u32 %wM, %wid, 1; and.b32 %wN, %wid, 1;
    mov.u32 %tmp, %ctaid.x; shl.b32 %bM, %tmp, 6;
    mov.u32 %tmp, %ctaid.y; shl.b32 %bN, %tmp, 5;
    mov.u32 %sA32, sA; mov.u32 %sB32, sB;
    shr.u32 %aRow, %rtid, 1; and.b32 %tmp, %rtid, 1; shl.b32 %colB, %tmp, 4;
    mad.lo.u32 %dstA, %aRow, 48, %colB; add.u32 %dstA, %sA32, %dstA;
    mad.lo.u32 %dstB, %aRow, 48, %colB; add.u32 %dstB, %sB32, %dstB;
    setp.lt.u32 %pLdB, %rtid, 64;
    add.u32 %pIdx, %bM, %aRow; setp.lt.u32 %pIn, %pIdx, %S; selp.u32 %srcSz, 16, 0, %pIn;
    selp.u32 %tmp2, %pIdx, 0, %pIn;
    mul.wide.u32 %u64b, %tmp2, %Cin; shl.b64 %u64b, %u64b, 1; cvt.u64.u32 %u64a, %colB; add.u64 %u64b, %u64b, %u64a; add.u64 %u64b, %IN, %u64b;
    add.u32 %co, %bN, %aRow;

    and.b32 %tmp, %lane, 15; shl.b32 %tmp2, %wM, 5; add.u32 %tmp, %tmp, %tmp2;
    shr.u32 %tmp2, %lane, 4; shl.b32 %tmp2, %tmp2, 4;
    mad.lo.u32 %aLd, %tmp, 48, %tmp2; add.u32 %aLd, %sA32, %aLd;

    and.b32 %tmp, %lane, 7; shr.u32 %tmp2, %lane, 4; shl.b32 %tmp2, %tmp2, 3; add.u32 %tmp, %tmp, %tmp2;
    shl.b32 %tmp2, %wN, 4; add.u32 %tmp, %tmp, %tmp2;
    shr.u32 %tmp2, %lane, 3; and.b32 %tmp2, %tmp2, 1; shl.b32 %tmp2, %tmp2, 4;
    mad.lo.u32 %bLd, %tmp, 48, %tmp2; add.u32 %bLd, %sB32, %bLd;");
        for (int m = 0; m < 2; m++)
            for (int n = 0; n < 2; n++)
                sb.AppendFormat("    mov.f32 %c{0}{1}_0,0f00000000; mov.f32 %c{0}{1}_1,0f00000000; mov.f32 %c{0}{1}_2,0f00000000; mov.f32 %c{0}{1}_3,0f00000000;\n", m, n);
        sb.AppendLine(@"    mov.u32 %ci0, 0;
L_C1_CI:
    mul.wide.u32 %u64a, %ci0, 2; add.u64 %addr, %u64b, %u64a;
    cp.async.cg.shared.global [%dstA], [%addr], 16, %srcSz;
    @!%pLdB bra L_C1_NB;
    mul.wide.u32 %u64a, %co, %Cin; cvt.u64.u32 %addr, %ci0; add.u64 %u64a, %u64a, %addr; shl.b64 %u64a, %u64a, 1;
    cvt.u64.u32 %addr, %colB; add.u64 %u64a, %u64a, %addr; add.u64 %addr, %W, %u64a;
    cp.async.cg.shared.global [%dstB], [%addr], 16;
L_C1_NB:
    cp.async.commit_group; cp.async.wait_group 0; bar.sync 0;

    ldmatrix.sync.aligned.m8n8.x4.shared.b16 {%a00,%a01,%a02,%a03}, [%aLd];
    ldmatrix.sync.aligned.m8n8.x4.shared.b16 {%a10,%a11,%a12,%a13}, [%aLd+768];
    ldmatrix.sync.aligned.m8n8.x4.shared.b16 {%b00,%b01,%b10,%b11}, [%bLd];

    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {%c00_0,%c00_1,%c00_2,%c00_3},{%a00,%a01,%a02,%a03},{%b00,%b01},{%c00_0,%c00_1,%c00_2,%c00_3};
    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {%c01_0,%c01_1,%c01_2,%c01_3},{%a00,%a01,%a02,%a03},{%b10,%b11},{%c01_0,%c01_1,%c01_2,%c01_3};
    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {%c10_0,%c10_1,%c10_2,%c10_3},{%a10,%a11,%a12,%a13},{%b00,%b01},{%c10_0,%c10_1,%c10_2,%c10_3};
    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {%c11_0,%c11_1,%c11_2,%c11_3},{%a10,%a11,%a12,%a13},{%b10,%b11},{%c11_0,%c11_1,%c11_2,%c11_3};
    bar.sync 0;

    add.u32 %ci0, %ci0, 16; setp.lt.u32 %p0, %ci0, %Cin; @%p0 bra L_C1_CI;");
        for (int n = 0; n < 2; n++) {
            sb.AppendFormat("    shl.b32 %co, %wN, 4; add.u32 %co, %co, %bN; shl.b32 %tmp, %t, 1; add.u32 %co, %co, %tmp; add.u32 %co, %co, {0};\n", n * 8);
            sb.AppendLine("    mul.wide.u32 %u64a, %co, 4; add.u64 %addr, %B, %u64a; ld.global.nc.f32 %bi0, [%addr]; ld.global.nc.f32 %bi1, [%addr+4];");
            for (int m = 0; m < 2; m++) {
                sb.AppendFormat("    shl.b32 %pIdx, %wM, 5; add.u32 %pIdx, %pIdx, %bM; add.u32 %pIdx, %pIdx, %g; add.u32 %pIdx, %pIdx, {0};\n", m * 16);
                sb.AppendFormat("    setp.lt.u32 %p0, %pIdx, %S; @!%p0 bra L_C1S0_{0}_{1};\n", m, n);
                sb.AppendLine("    mul.wide.u32 %u64a, %pIdx, %Cout; cvt.u64.u32 %u64b, %co; add.u64 %u64a, %u64a, %u64b; shl.b64 %u64a, %u64a, 1; add.u64 %addr, %OUT, %u64a;");
                sb.AppendFormat("    add.f32 %f0, %c{0}{1}_0, %bi0; add.f32 %f1, %c{0}{1}_1, %bi1; cvt.rn.f16.f32 %h0, %f0; cvt.rn.f16.f32 %h1, %f1; mov.b32 %pk, {{%h0,%h1}}; st.global.b32 [%addr], %pk;\nL_C1S0_{0}_{1}:\n", m, n);
                sb.AppendLine("    add.u32 %pIdx, %pIdx, 8;");
                sb.AppendFormat("    setp.lt.u32 %p0, %pIdx, %S; @!%p0 bra L_C1S1_{0}_{1};\n", m, n);
                sb.AppendLine("    mul.wide.u32 %u64a, %pIdx, %Cout; cvt.u64.u32 %u64b, %co; add.u64 %u64a, %u64a, %u64b; shl.b64 %u64a, %u64a, 1; add.u64 %addr, %OUT, %u64a;");
                sb.AppendFormat("    add.f32 %f0, %c{0}{1}_2, %bi0; add.f32 %f1, %c{0}{1}_3, %bi1; cvt.rn.f16.f32 %h0, %f0; cvt.rn.f16.f32 %h1, %f1; mov.b32 %pk, {{%h0,%h1}}; st.global.b32 [%addr], %pk;\nL_C1S1_{0}_{1}:\n", m, n);
            }
        }
        sb.AppendLine("    ret;\n}\n");

        // 3 & 4. 100% COALESCED Single-Pass GroupNorm32 stats (sum + sumSq in FP32) + Coalesced Apply+SiLU on NHWC FP16!
        // Reads linear contiguous 4-byte f16x2 words across threads (128B/warp = 100% GDDR6 bandwidth, ~25x faster than strided!)
        sb.AppendLine(@".visible .entry gn32_sum_nhwc_f16(
    .param .u64 pIN, .param .u64 pSTATS, .param .u32 pC, .param .u32 pS
) {
    .shared .align 4 .f32 sSum[32];
    .shared .align 4 .f32 sSq[32];
    .reg .pred %p0; .reg .u64 %IN, %STATS, %sS0, %sQ0, %addr, %u64a;
    .reg .u32 %C, %S, %tot2, %chPG, %rtid, %idx, %stride, %e, %c, %g0, %g1, %tmp;
    .reg .b16 %h0, %h1; .reg .b32 %pk; .reg .f32 %v0, %v1, %q0, %q1;
    ld.param.u64 %IN, [pIN]; ld.param.u64 %STATS, [pSTATS]; ld.param.u32 %C, [pC]; ld.param.u32 %S, [pS];
    mov.u32 %rtid, %tid.x; mov.u64 %sS0, sSum; mov.u64 %sQ0, sSq;
    setp.lt.u32 %p0, %rtid, 32; @!%p0 bra L_GS_Z;
    mul.wide.u32 %u64a, %rtid, 4;
    add.u64 %addr, %sS0, %u64a; st.shared.f32 [%addr], 0f00000000;
    add.u64 %addr, %sQ0, %u64a; st.shared.f32 [%addr], 0f00000000;
L_GS_Z:
    bar.sync 0;
    shr.u32 %chPG, %C, 5;
    mul.lo.u32 %tot2, %S, %C; shr.u32 %tot2, %tot2, 1;
    mov.u32 %tmp, %ctaid.x; shl.b32 %idx, %tmp, 8; add.u32 %idx, %idx, %rtid;
    mov.u32 %tmp, %nctaid.x; shl.b32 %stride, %tmp, 8;
L_GS_LOOP:
    setp.ge.u32 %p0, %idx, %tot2; @%p0 bra L_GS_FLUSH;
    mul.wide.u32 %u64a, %idx, 4; add.u64 %addr, %IN, %u64a;
    ld.global.b32 %pk, [%addr]; mov.b32 {%h0,%h1}, %pk;
    cvt.f32.f16 %v0, %h0; cvt.f32.f16 %v1, %h1;
    mul.f32 %q0, %v0, %v0; mul.f32 %q1, %v1, %v1;
    shl.b32 %e, %idx, 1; rem.u32 %c, %e, %C;
    div.u32 %g0, %c, %chPG;
    add.u32 %tmp, %c, 1; div.u32 %g1, %tmp, %chPG;
    setp.eq.u32 %p0, %g0, %g1; @!%p0 bra L_GS_DIFF;
    add.f32 %v0, %v0, %v1; add.f32 %q0, %q0, %q1;
    mul.wide.u32 %u64a, %g0, 4;
    add.u64 %addr, %sS0, %u64a; red.shared.add.f32 [%addr], %v0;
    add.u64 %addr, %sQ0, %u64a; red.shared.add.f32 [%addr], %q0;
    bra L_GS_NEXT;
L_GS_DIFF:
    mul.wide.u32 %u64a, %g0, 4;
    add.u64 %addr, %sS0, %u64a; red.shared.add.f32 [%addr], %v0;
    add.u64 %addr, %sQ0, %u64a; red.shared.add.f32 [%addr], %q0;
    mul.wide.u32 %u64a, %g1, 4;
    add.u64 %addr, %sS0, %u64a; red.shared.add.f32 [%addr], %v1;
    add.u64 %addr, %sQ0, %u64a; red.shared.add.f32 [%addr], %q1;
L_GS_NEXT:
    add.u32 %idx, %idx, %stride; bra L_GS_LOOP;
L_GS_FLUSH:
    bar.sync 0;
    setp.lt.u32 %p0, %rtid, 32; @!%p0 bra L_GS_END;
    mul.wide.u32 %u64a, %rtid, 4;
    add.u64 %addr, %sS0, %u64a; ld.shared.f32 %v0, [%addr];
    add.u64 %addr, %sQ0, %u64a; ld.shared.f32 %q0, [%addr];
    add.u64 %addr, %STATS, %u64a; red.global.add.f32 [%addr], %v0;
    add.u64 %addr, %addr, 128;    red.global.add.f32 [%addr], %q0;
L_GS_END:
    ret;
}

.visible .entry gn32_var_nhwc_f16(
    .param .u64 pIN, .param .u64 pSTATS, .param .u32 pC, .param .u32 pS
) {
    // Kept as no-op stub (variance is now computed in 1 pass inside gn32_sum_nhwc_f16!)
    ret;
}

.visible .entry gn32_apply_nhwc_f16(
    .param .u64 pIN, .param .u64 pNW, .param .u64 pNB, .param .u64 pSTATS, .param .u64 pOUT,
    .param .u32 pC, .param .u32 pS, .param .u32 pDoSilu
) {
    .shared .align 4 .f32 sMean[32];
    .shared .align 4 .f32 sInv[32];
    .shared .align 4 .f32 sGam[384];
    .shared .align 4 .f32 sBet[384];
    .reg .pred %p0, %pSilu; .reg .u64 %IN, %NW, %NB, %STATS, %OUT, %sM0, %sI0, %sG0, %sB0, %addr, %u64a;
    .reg .u32 %C, %S, %doSilu, %tot2, %chPG, %grpE, %rtid, %idx, %e, %c0, %c1, %g0, %g1, %ci, %tmp;
    .reg .b16 %h0, %h1; .reg .b32 %pk;
    .reg .f32 %fGrpE, %mn, %sq, %vr, %inv, %v0, %v1, %m0, %m1, %i0, %i1, %gm0, %gm1, %bt0, %bt1, %t, %ex, %r;
    ld.param.u64 %IN, [pIN]; ld.param.u64 %NW, [pNW]; ld.param.u64 %NB, [pNB]; ld.param.u64 %STATS, [pSTATS]; ld.param.u64 %OUT, [pOUT];
    ld.param.u32 %C, [pC]; ld.param.u32 %S, [pS]; ld.param.u32 %doSilu, [pDoSilu];
    mov.u32 %rtid, %tid.x; mov.u64 %sM0, sMean; mov.u64 %sI0, sInv; mov.u64 %sG0, sGam; mov.u64 %sB0, sBet;
    shr.u32 %chPG, %C, 5; mul.lo.u32 %grpE, %chPG, %S; cvt.rn.f32.u32 %fGrpE, %grpE;
    setp.lt.u32 %p0, %rtid, 32; @!%p0 bra L_GA_P2;
    mul.wide.u32 %u64a, %rtid, 4; add.u64 %addr, %STATS, %u64a;
    ld.global.nc.f32 %mn, [%addr]; div.rn.f32 %mn, %mn, %fGrpE;
    ld.global.nc.f32 %sq, [%addr+128]; div.rn.f32 %sq, %sq, %fGrpE;
    mul.f32 %vr, %mn, %mn; sub.f32 %vr, %sq, %vr; max.f32 %vr, %vr, 0f00000000;
    add.f32 %vr, %vr, 0f358637BD; rsqrt.approx.f32 %inv, %vr;
    add.u64 %addr, %sM0, %u64a; st.shared.f32 [%addr], %mn;
    add.u64 %addr, %sI0, %u64a; st.shared.f32 [%addr], %inv;
L_GA_P2:
    mov.u32 %ci, %rtid;
L_GA_LDW:
    setp.ge.u32 %p0, %ci, %C; @%p0 bra L_GA_SYNC;
    mul.wide.u32 %u64a, %ci, 4;
    add.u64 %addr, %NW, %u64a; ld.global.nc.f32 %gm0, [%addr]; add.u64 %addr, %sG0, %u64a; st.shared.f32 [%addr], %gm0;
    add.u64 %addr, %NB, %u64a; ld.global.nc.f32 %bt0, [%addr]; add.u64 %addr, %sB0, %u64a; st.shared.f32 [%addr], %bt0;
    add.u32 %ci, %ci, 256; bra L_GA_LDW;
L_GA_SYNC:
    bar.sync 0;
    mul.lo.u32 %tot2, %S, %C; shr.u32 %tot2, %tot2, 1;
    mov.u32 %tmp, %ctaid.x; shl.b32 %idx, %tmp, 8; add.u32 %idx, %idx, %rtid;
    setp.ge.u32 %p0, %idx, %tot2; @%p0 bra L_GA_END;
    mul.wide.u32 %u64a, %idx, 4; add.u64 %addr, %IN, %u64a;
    ld.global.b32 %pk, [%addr]; mov.b32 {%h0,%h1}, %pk;
    cvt.f32.f16 %v0, %h0; cvt.f32.f16 %v1, %h1;
    shl.b32 %e, %idx, 1; rem.u32 %c0, %e, %C; add.u32 %c1, %c0, 1;
    div.u32 %g0, %c0, %chPG; div.u32 %g1, %c1, %chPG;
    mul.wide.u32 %u64a, %g0, 4; add.u64 %addr, %sM0, %u64a; ld.shared.f32 %m0, [%addr]; add.u64 %addr, %sI0, %u64a; ld.shared.f32 %i0, [%addr];
    mul.wide.u32 %u64a, %g1, 4; add.u64 %addr, %sM0, %u64a; ld.shared.f32 %m1, [%addr]; add.u64 %addr, %sI0, %u64a; ld.shared.f32 %i1, [%addr];
    mul.wide.u32 %u64a, %c0, 4; add.u64 %addr, %sG0, %u64a; ld.shared.f32 %gm0, [%addr]; add.u64 %addr, %sB0, %u64a; ld.shared.f32 %bt0, [%addr];
    mul.wide.u32 %u64a, %c1, 4; add.u64 %addr, %sG0, %u64a; ld.shared.f32 %gm1, [%addr]; add.u64 %addr, %sB0, %u64a; ld.shared.f32 %bt1, [%addr];
    sub.f32 %v0, %v0, %m0; mul.f32 %v0, %v0, %i0; fma.rn.f32 %v0, %v0, %gm0, %bt0;
    sub.f32 %v1, %v1, %m1; mul.f32 %v1, %v1, %i1; fma.rn.f32 %v1, %v1, %gm1, %bt1;
    setp.ne.u32 %pSilu, %doSilu, 0; @!%pSilu bra L_GA_ST;
    neg.f32 %t, %v0; max.f32 %t, %t, 0fC2A00000; min.f32 %t, %t, 0f42A00000;
    mul.f32 %t, %t, 0f3FB8AA3B; ex2.approx.f32 %ex, %t; add.f32 %ex, %ex, 0f3F800000; rcp.approx.f32 %r, %ex; mul.f32 %v0, %v0, %r;
    neg.f32 %t, %v1; max.f32 %t, %t, 0fC2A00000; min.f32 %t, %t, 0f42A00000;
    mul.f32 %t, %t, 0f3FB8AA3B; ex2.approx.f32 %ex, %t; add.f32 %ex, %ex, 0f3F800000; rcp.approx.f32 %r, %ex; mul.f32 %v1, %v1, %r;
L_GA_ST:
    cvt.rn.f16.f32 %h0, %v0; cvt.rn.f16.f32 %h1, %v1; mov.b32 %pk, {%h0,%h1};
    mul.wide.u32 %u64a, %idx, 4; add.u64 %addr, %OUT, %u64a; st.global.b32 [%addr], %pk;
L_GA_END:
    ret;
}

// 6. upsample2x_nhwc_f16 (vectorized 16B = 8 f16 per thread!)
.visible .entry upsample2x_nhwc_f16(
    .param .u64 pIN, .param .u64 pOUT, .param .u32 pC, .param .u32 pH, .param .u32 pWd
) {
    .reg .pred %p0; .reg .u64 %IN, %OUT, %addr, %u64a;
    .reg .u32 %C, %H, %Wd, %C8, %H2, %W2, %c8, %x2, %y2, %x, %y, %tmp, %v0, %v1, %v2, %v3;
    ld.param.u64 %IN, [pIN]; ld.param.u64 %OUT, [pOUT];
    ld.param.u32 %C, [pC]; ld.param.u32 %H, [pH]; ld.param.u32 %Wd, [pWd];
    shr.u32 %C8, %C, 3; shl.b32 %H2, %H, 1; shl.b32 %W2, %Wd, 1;
    mov.u32 %tmp, %ctaid.x; shl.b32 %tmp, %tmp, 8; mov.u32 %c8, %tid.x; add.u32 %tmp, %tmp, %c8;
    div.u32 %x2, %tmp, %C8; rem.u32 %c8, %tmp, %C8;
    mov.u32 %y2, %ctaid.y;
    setp.ge.u32 %p0, %x2, %W2; setp.ge.or.u32 %p0, %y2, %H2, %p0; @%p0 bra L_UP_END;
    shr.u32 %x, %x2, 1; shr.u32 %y, %y2, 1;
    mad.lo.u32 %tmp, %y, %Wd, %x; mul.lo.u32 %tmp, %tmp, %C8; add.u32 %tmp, %tmp, %c8;
    mul.wide.u32 %u64a, %tmp, 16; add.u64 %addr, %IN, %u64a; ld.global.v4.u32 {%v0,%v1,%v2,%v3}, [%addr];
    mad.lo.u32 %tmp, %y2, %W2, %x2; mul.lo.u32 %tmp, %tmp, %C8; add.u32 %tmp, %tmp, %c8;
    mul.wide.u32 %u64a, %tmp, 16; add.u64 %addr, %OUT, %u64a; st.global.v4.u32 [%addr], {%v0,%v1,%v2,%v3};
L_UP_END:
    ret;
}

// 7. add_inplace_f16 (8 f16 per thread using add.rn.f16x2!)
.visible .entry add_inplace_f16(.param .u64 pDST, .param .u64 pSRC, .param .u32 pN8) {
    .reg .pred %p0; .reg .u64 %DST, %SRC, %u64a, %aD, %aS; .reg .u32 %N8, %i, %tmp;
    .reg .b32 %d0,%d1,%d2,%d3, %s0,%s1,%s2,%s3;
    ld.param.u64 %DST, [pDST]; ld.param.u64 %SRC, [pSRC]; ld.param.u32 %N8, [pN8];
    mov.u32 %tmp, %ctaid.x; shl.b32 %i, %tmp, 8; mov.u32 %tmp, %tid.x; add.u32 %i, %i, %tmp;
    setp.ge.u32 %p0, %i, %N8; @%p0 bra L_AF_END;
    mul.wide.u32 %u64a, %i, 16; add.u64 %aD, %DST, %u64a; add.u64 %aS, %SRC, %u64a;
    ld.global.v4.b32 {%d0,%d1,%d2,%d3}, [%aD]; ld.global.v4.b32 {%s0,%s1,%s2,%s3}, [%aS];
    add.rn.f16x2 %d0, %d0, %s0; add.rn.f16x2 %d1, %d1, %s1; add.rn.f16x2 %d2, %d2, %s2; add.rn.f16x2 %d3, %d3, %s3;
    st.global.v4.b32 [%aD], {%d0,%d1,%d2,%d3};
L_AF_END:
    ret;
}

// 7b. add_bias_nhwc_f16 (vectorized 8 f16 per thread for cuDNN Conv3x3 output!)
.visible .entry add_bias_nhwc_f16(.param .u64 pOUT, .param .u64 pB, .param .u32 pS, .param .u32 pC) {
    .reg .pred %p0; .reg .u64 %OUT, %B, %addr, %u64a;
    .reg .u32 %S, %C, %C8, %idx, %s, %c8, %c, %tmp;
    .reg .b16 %h0, %h1;
    .reg .b32 %d0,%d1,%d2,%d3, %b0,%b1,%b2,%b3;
    .reg .f32 %f0,%f1,%f2,%f3;
    ld.param.u64 %OUT, [pOUT]; ld.param.u64 %B, [pB]; ld.param.u32 %S, [pS]; ld.param.u32 %C, [pC];
    shr.u32 %C8, %C, 3;
    mov.u32 %tmp, %ctaid.x; shl.b32 %idx, %tmp, 8; mov.u32 %tmp, %tid.x; add.u32 %idx, %idx, %tmp;
    mul.lo.u32 %tmp, %S, %C8; setp.ge.u32 %p0, %idx, %tmp; @%p0 bra L_AB_END;
    rem.u32 %c8, %idx, %C8; shl.b32 %c, %c8, 3;
    mul.wide.u32 %u64a, %c, 4; add.u64 %addr, %B, %u64a;
    ld.global.nc.v4.f32 {%f0,%f1,%f2,%f3}, [%addr];
    cvt.rn.f16.f32 %h0,%f0; cvt.rn.f16.f32 %h1,%f1; mov.b32 %b0, {%h0,%h1};
    cvt.rn.f16.f32 %h0,%f2; cvt.rn.f16.f32 %h1,%f3; mov.b32 %b1, {%h0,%h1};
    ld.global.nc.v4.f32 {%f0,%f1,%f2,%f3}, [%addr+16];
    cvt.rn.f16.f32 %h0,%f0; cvt.rn.f16.f32 %h1,%f1; mov.b32 %b2, {%h0,%h1};
    cvt.rn.f16.f32 %h0,%f2; cvt.rn.f16.f32 %h1,%f3; mov.b32 %b3, {%h0,%h1};
    mul.wide.u32 %u64a, %idx, 16; add.u64 %addr, %OUT, %u64a;
    ld.global.v4.b32 {%d0,%d1,%d2,%d3}, [%addr];
    add.rn.f16x2 %d0, %d0, %b0; add.rn.f16x2 %d1, %d1, %b1; add.rn.f16x2 %d2, %d2, %b2; add.rn.f16x2 %d3, %d3, %b3;
    st.global.v4.b32 [%addr], {%d0,%d1,%d2,%d3};
L_AB_END:
    ret;
}

// 8. conv_out_bgr24_f16: NHWC [H, W, 96] FP16 + W[9, 3, 96] FP32 -> BGR24 [H, W, 3] byte directly on GPU!
.visible .entry conv_out_bgr24_f16(
    .param .u64 pIN, .param .u64 pW, .param .u64 pB, .param .u64 pBGR, .param .u32 pH, .param .u32 pWd
) {
    .reg .pred %p0, %p1; .reg .u64 %IN, %W, %B, %BGR, %aIn, %aW, %addr, %u64a;
    .reg .u32 %H, %Wd, %x, %y, %ky, %kx, %kIdx, %ci, %tmp, %ur, %ug, %ub;
    .reg .s32 %iy, %ix; .reg .b16 %h0, %h1; .reg .b32 %pk;
    .reg .f32 %r, %g, %b, %iv0, %iv1, %w0, %w1;
    ld.param.u64 %IN, [pIN]; ld.param.u64 %W, [pW]; ld.param.u64 %B, [pB]; ld.param.u64 %BGR, [pBGR];
    ld.param.u32 %H, [pH]; ld.param.u32 %Wd, [pWd];
    mov.u32 %tmp, %ctaid.x; shl.b32 %x, %tmp, 4; mov.u32 %tmp, %tid.x; add.u32 %x, %x, %tmp;
    mov.u32 %tmp, %ctaid.y; shl.b32 %y, %tmp, 4; mov.u32 %tmp, %tid.y; add.u32 %y, %y, %tmp;
    setp.ge.u32 %p0, %x, %Wd; setp.ge.or.u32 %p0, %y, %H, %p0; @%p0 bra L_COB_END;
    ld.global.nc.f32 %r, [%B+0]; ld.global.nc.f32 %g, [%B+4]; ld.global.nc.f32 %b, [%B+8];
    mov.u32 %ky, 0;
L_COB_KY:
    add.s32 %iy, %y, %ky; sub.s32 %iy, %iy, 1;
    setp.lt.s32 %p0, %iy, 0; setp.ge.or.s32 %p0, %iy, %H, %p0; @%p0 bra L_COB_NKY;
    mov.u32 %kx, 0;
L_COB_KX:
    add.s32 %ix, %x, %kx; sub.s32 %ix, %ix, 1;
    setp.lt.s32 %p0, %ix, 0; setp.ge.or.s32 %p0, %ix, %Wd, %p0; @%p0 bra L_COB_NKX;
    mad.lo.u32 %tmp, %iy, %Wd, %ix; mul.wide.u32 %u64a, %tmp, 192; add.u64 %aIn, %IN, %u64a;
    mad.lo.u32 %kIdx, %ky, 3, %kx; mul.wide.u32 %u64a, %kIdx, 1152; add.u64 %aW, %W, %u64a;
    mov.u32 %ci, 0;
L_COB_CI:
    ld.global.b32 %pk, [%aIn]; mov.b32 {%h0,%h1}, %pk; cvt.f32.f16 %iv0, %h0; cvt.f32.f16 %iv1, %h1;
    ld.global.nc.f32 %w0, [%aW+0];   ld.global.nc.f32 %w1, [%aW+4];   fma.rn.f32 %r, %iv0, %w0, %r; fma.rn.f32 %r, %iv1, %w1, %r;
    ld.global.nc.f32 %w0, [%aW+384]; ld.global.nc.f32 %w1, [%aW+388]; fma.rn.f32 %g, %iv0, %w0, %g; fma.rn.f32 %g, %iv1, %w1, %g;
    ld.global.nc.f32 %w0, [%aW+768]; ld.global.nc.f32 %w1, [%aW+772]; fma.rn.f32 %b, %iv0, %w0, %b; fma.rn.f32 %b, %iv1, %w1, %b;
    add.u64 %aIn, %aIn, 4; add.u64 %aW, %aW, 8; add.u32 %ci, %ci, 2; setp.lt.u32 %p1, %ci, 96; @%p1 bra L_COB_CI;
L_COB_NKX:
    add.u32 %kx, %kx, 1; setp.lt.u32 %p1, %kx, 3; @%p1 bra L_COB_KX;
L_COB_NKY:
    add.u32 %ky, %ky, 1; setp.lt.u32 %p1, %ky, 3; @%p1 bra L_COB_KY;
    max.f32 %r, %r, 0fBF800000; min.f32 %r, %r, 0f3F800000; fma.rn.f32 %r, %r, 0f42FF0000, 0f42FF0000; cvt.rni.u32.f32 %ur, %r;
    max.f32 %g, %g, 0fBF800000; min.f32 %g, %g, 0f3F800000; fma.rn.f32 %g, %g, 0f42FF0000, 0f42FF0000; cvt.rni.u32.f32 %ug, %g;
    max.f32 %b, %b, 0fBF800000; min.f32 %b, %b, 0f3F800000; fma.rn.f32 %b, %b, 0f42FF0000, 0f42FF0000; cvt.rni.u32.f32 %ub, %b;
    mad.lo.u32 %tmp, %y, %Wd, %x; mul.wide.u32 %u64a, %tmp, 3; add.u64 %addr, %BGR, %u64a;
    st.global.u8 [%addr+0], %ub; st.global.u8 [%addr+1], %ug; st.global.u8 [%addr+2], %ur;
L_COB_END:
    ret;
}

// 9. conv_out_rgb_f32 (for tiled fallback on low-VRAM GPUs -> NCHW FP32 [3, H, W])
.visible .entry conv_out_rgb_f32(
    .param .u64 pIN, .param .u64 pW, .param .u64 pB, .param .u64 pRGB, .param .u32 pH, .param .u32 pWd
) {
    .reg .pred %p0, %p1; .reg .u64 %IN, %W, %B, %RGB, %aIn, %aW, %addr, %u64a, %hwB;
    .reg .u32 %H, %Wd, %HW, %x, %y, %ky, %kx, %kIdx, %ci, %tmp;
    .reg .s32 %iy, %ix; .reg .b16 %h0, %h1; .reg .b32 %pk;
    .reg .f32 %r, %g, %b, %iv0, %iv1, %w0, %w1;
    ld.param.u64 %IN, [pIN]; ld.param.u64 %W, [pW]; ld.param.u64 %B, [pB]; ld.param.u64 %RGB, [pRGB];
    ld.param.u32 %H, [pH]; ld.param.u32 %Wd, [pWd];
    mov.u32 %tmp, %ctaid.x; shl.b32 %x, %tmp, 4; mov.u32 %tmp, %tid.x; add.u32 %x, %x, %tmp;
    mov.u32 %tmp, %ctaid.y; shl.b32 %y, %tmp, 4; mov.u32 %tmp, %tid.y; add.u32 %y, %y, %tmp;
    setp.ge.u32 %p0, %x, %Wd; setp.ge.or.u32 %p0, %y, %H, %p0; @%p0 bra L_COR_END;
    mul.lo.u32 %HW, %H, %Wd;
    ld.global.nc.f32 %r, [%B+0]; ld.global.nc.f32 %g, [%B+4]; ld.global.nc.f32 %b, [%B+8];
    mov.u32 %ky, 0;
L_COR_KY:
    add.s32 %iy, %y, %ky; sub.s32 %iy, %iy, 1;
    setp.lt.s32 %p0, %iy, 0; setp.ge.or.s32 %p0, %iy, %H, %p0; @%p0 bra L_COR_NKY;
    mov.u32 %kx, 0;
L_COR_KX:
    add.s32 %ix, %x, %kx; sub.s32 %ix, %ix, 1;
    setp.lt.s32 %p0, %ix, 0; setp.ge.or.s32 %p0, %ix, %Wd, %p0; @%p0 bra L_COR_NKX;
    mad.lo.u32 %tmp, %iy, %Wd, %ix; mul.wide.u32 %u64a, %tmp, 192; add.u64 %aIn, %IN, %u64a;
    mad.lo.u32 %kIdx, %ky, 3, %kx; mul.wide.u32 %u64a, %kIdx, 1152; add.u64 %aW, %W, %u64a;
    mov.u32 %ci, 0;
L_COR_CI:
    ld.global.b32 %pk, [%aIn]; mov.b32 {%h0,%h1}, %pk; cvt.f32.f16 %iv0, %h0; cvt.f32.f16 %iv1, %h1;
    ld.global.nc.f32 %w0, [%aW+0];   ld.global.nc.f32 %w1, [%aW+4];   fma.rn.f32 %r, %iv0, %w0, %r; fma.rn.f32 %r, %iv1, %w1, %r;
    ld.global.nc.f32 %w0, [%aW+384]; ld.global.nc.f32 %w1, [%aW+388]; fma.rn.f32 %g, %iv0, %w0, %g; fma.rn.f32 %g, %iv1, %w1, %g;
    ld.global.nc.f32 %w0, [%aW+768]; ld.global.nc.f32 %w1, [%aW+772]; fma.rn.f32 %b, %iv0, %w0, %b; fma.rn.f32 %b, %iv1, %w1, %b;
    add.u64 %aIn, %aIn, 4; add.u64 %aW, %aW, 8; add.u32 %ci, %ci, 2; setp.lt.u32 %p1, %ci, 96; @%p1 bra L_COR_CI;
L_COR_NKX:
    add.u32 %kx, %kx, 1; setp.lt.u32 %p1, %kx, 3; @%p1 bra L_COR_KX;
L_COR_NKY:
    add.u32 %ky, %ky, 1; setp.lt.u32 %p1, %ky, 3; @%p1 bra L_COR_KY;
    mad.lo.u32 %tmp, %y, %Wd, %x; mul.wide.u32 %u64a, %tmp, 4; mul.wide.u32 %hwB, %HW, 4;
    add.u64 %addr, %RGB, %u64a; st.global.f32 [%addr], %r;
    add.u64 %addr, %addr, %hwB; st.global.f32 [%addr], %g;
    add.u64 %addr, %addr, %hwB; st.global.f32 [%addr], %b;
L_COR_END:
    ret;
}
");

        // 10. mid_attn_flash_nhwc_f16: cp.async.cg + ldmatrix.x4 + ldmatrix.x4.trans (ZERO scalar transpose!)
        // Q,K,V are 3 contiguous [S, 384] FP16 planes in pQKV -> OUT [S, 384] FP16
        sb.AppendLine(@".visible .entry mid_attn_flash_nhwc_f16(
    .param .u64 pQKV, .param .u64 pOUT, .param .u32 pS
) {
    .shared .align 16 .b8 sQ[3072];  // 64 * 24 f16 (stride 48B)
    .shared .align 16 .b8 sK[1536];  // 32 * 24 f16 (stride 48B)
    .shared .align 16 .b8 sV[8704];  // 32 * 136 f16 (stride 272B)
    .reg .pred %p0, %p1, %p2, %pLdK;
    .reg .u64 %QKV, %OUT, %kBase, %vBase, %addr, %u64a, %u64b, %planeB;
    .reg .u32 %S, %ltid, %wid, %lane, %g, %t, %dSlice, %cBaseOut, %bQ, %qRow0, %qRow1, %sk0, %kc;
    .reg .u32 %sQ32, %sK32, %sV32, %dstQ, %dstK, %dstV, %qLd, %kLd, %vLd, %aRow, %colB, %vRow, %vColB, %gRow, %srcSz, %tmp, %tmp2;
    .reg .b16 %h0, %h1;
    .reg .b32 %a0,%a1,%a2,%a3, %b0,%b1,%b2,%b3, %p00,%p01,%p02,%p03, %p10,%p11,%p12,%p13, %pk;
    .reg .f32 %f0, %f1, %m0, %m1, %l0, %l1, %nm0, %nm1, %al0, %al1, %sm0, %sm1, %shf, %inv0, %inv1;");
        for (int nt = 0; nt < 4; nt++)
            sb.AppendFormat("    .reg .f32 %sc{0}0,%sc{0}1,%sc{0}2,%sc{0}3;\n", nt);
        for (int dn = 0; dn < 16; dn++)
            sb.AppendFormat("    .reg .f32 %o{0}_0,%o{0}_1,%o{0}_2,%o{0}_3;\n", dn);
        sb.AppendLine(@"    ld.param.u64 %QKV, [pQKV]; ld.param.u64 %OUT, [pOUT]; ld.param.u32 %S, [pS];
    mov.u32 %lane, %tid.x; mov.u32 %wid, %tid.y; mad.lo.u32 %ltid, %wid, 32, %lane;
    shr.u32 %g, %lane, 2; and.b32 %t, %lane, 3;
    mov.u32 %tmp, %ctaid.x; shl.b32 %bQ, %tmp, 6;
    mov.u32 %dSlice, %ctaid.y; shl.b32 %cBaseOut, %dSlice, 7;
    shl.b32 %tmp, %wid, 4; add.u32 %qRow0, %bQ, %tmp; add.u32 %qRow0, %qRow0, %g; add.u32 %qRow1, %qRow0, 8;
    mov.u32 %sQ32, sQ; mov.u32 %sK32, sK; mov.u32 %sV32, sV;
    mul.wide.u32 %planeB, %S, 768; // S * 384 * 2
    add.u64 %kBase, %QKV, %planeB; add.u64 %vBase, %kBase, %planeB;

    shr.u32 %aRow, %ltid, 1; and.b32 %tmp, %ltid, 1; shl.b32 %colB, %tmp, 4;
    mad.lo.u32 %dstQ, %aRow, 48, %colB; add.u32 %dstQ, %sQ32, %dstQ;
    mad.lo.u32 %dstK, %aRow, 48, %colB; add.u32 %dstK, %sK32, %dstK;
    setp.lt.u32 %pLdK, %ltid, 64;

    shr.u32 %vRow, %ltid, 4; and.b32 %tmp, %ltid, 15; shl.b32 %vColB, %tmp, 4;
    mad.lo.u32 %dstV, %vRow, 272, %vColB; add.u32 %dstV, %sV32, %dstV;

    // ldmatrix offsets: Q (A-frag 16x16), K (B-frag 16x16), V (transposed B-frag 16x16)
    and.b32 %tmp, %lane, 15; shl.b32 %tmp2, %wid, 4; add.u32 %tmp, %tmp, %tmp2;
    shr.u32 %tmp2, %lane, 4; shl.b32 %tmp2, %tmp2, 4;
    mad.lo.u32 %qLd, %tmp, 48, %tmp2; add.u32 %qLd, %sQ32, %qLd;

    and.b32 %tmp, %lane, 7; shr.u32 %tmp2, %lane, 4; shl.b32 %tmp2, %tmp2, 3; add.u32 %tmp, %tmp, %tmp2;
    shr.u32 %tmp2, %lane, 3; and.b32 %tmp2, %tmp2, 1; shl.b32 %tmp2, %tmp2, 4;
    mad.lo.u32 %kLd, %tmp, 48, %tmp2; add.u32 %kLd, %sK32, %kLd;

    and.b32 %tmp, %lane, 15; shr.u32 %tmp2, %lane, 4; shl.b32 %tmp2, %tmp2, 4;
    mad.lo.u32 %vLd, %tmp, 272, %tmp2; add.u32 %vLd, %sV32, %vLd;");
        for (int dn = 0; dn < 16; dn++)
            sb.AppendFormat("    mov.f32 %o{0}_0,0f00000000; mov.f32 %o{0}_1,0f00000000; mov.f32 %o{0}_2,0f00000000; mov.f32 %o{0}_3,0f00000000;\n", dn);
        sb.AppendLine(@"    mov.f32 %m0, 0fFF7FFFFF; mov.f32 %m1, 0fFF7FFFFF; mov.f32 %l0, 0f00000000; mov.f32 %l1, 0f00000000;
    mov.u32 %sk0, 0;
L_MA_SK:
    // Async load V[sk0..sk0+31, cBaseOut..+127] -> sV[32][136]
    add.u32 %gRow, %sk0, %vRow; mul.wide.u32 %u64b, %gRow, 768; mul.wide.u32 %u64a, %cBaseOut, 2; add.u64 %u64b, %u64b, %u64a;
    cvt.u64.u32 %u64a, %vColB; add.u64 %u64b, %u64b, %u64a; add.u64 %u64b, %vBase, %u64b;");
        for (int it = 0; it < 4; it++) {
            if (it > 0) sb.AppendLine("    add.u32 %gRow, %gRow, 8; add.u64 %u64b, %u64b, 6144;");
            sb.AppendFormat("    setp.lt.u32 %p2, %gRow, %S; selp.u32 %srcSz, 16, 0, %p2; cp.async.cg.shared.global [%dstV+{0}], [%u64b], 16, %srcSz;\n", it * 2176);
        }
        for (int nt = 0; nt < 4; nt++)
            sb.AppendFormat("    mov.f32 %sc{0}0,0f00000000; mov.f32 %sc{0}1,0f00000000; mov.f32 %sc{0}2,0f00000000; mov.f32 %sc{0}3,0f00000000;\n", nt);
        sb.AppendLine(@"    mov.u32 %kc, 0;
L_MA_KC:
    add.u32 %gRow, %bQ, %aRow; setp.lt.u32 %p2, %gRow, %S; selp.u32 %srcSz, 16, 0, %p2; selp.u32 %tmp, %gRow, 0, %p2;
    mul.wide.u32 %u64a, %tmp, 768; mul.wide.u32 %u64b, %kc, 2; add.u64 %u64a, %u64a, %u64b; cvt.u64.u32 %u64b, %colB; add.u64 %addr, %QKV, %u64a; add.u64 %addr, %addr, %u64b;
    cp.async.cg.shared.global [%dstQ], [%addr], 16, %srcSz;
    @!%pLdK bra L_MA_NK;
    add.u32 %gRow, %sk0, %aRow; setp.lt.u32 %p2, %gRow, %S; selp.u32 %srcSz, 16, 0, %p2; selp.u32 %tmp, %gRow, 0, %p2;
    mul.wide.u32 %u64a, %tmp, 768; mul.wide.u32 %u64b, %kc, 2; add.u64 %u64a, %u64a, %u64b; cvt.u64.u32 %u64b, %colB; add.u64 %addr, %kBase, %u64a; add.u64 %addr, %addr, %u64b;
    cp.async.cg.shared.global [%dstK], [%addr], 16, %srcSz;
L_MA_NK:
    cp.async.commit_group; cp.async.wait_group 0; bar.sync 0;

    ldmatrix.sync.aligned.m8n8.x4.shared.b16 {%a0,%a1,%a2,%a3}, [%qLd];
    ldmatrix.sync.aligned.m8n8.x4.shared.b16 {%b0,%b1,%b2,%b3}, [%kLd];
    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {%sc00,%sc01,%sc02,%sc03}, {%a0,%a1,%a2,%a3}, {%b0,%b1}, {%sc00,%sc01,%sc02,%sc03};
    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {%sc10,%sc11,%sc12,%sc13}, {%a0,%a1,%a2,%a3}, {%b2,%b3}, {%sc10,%sc11,%sc12,%sc13};
    ldmatrix.sync.aligned.m8n8.x4.shared.b16 {%b0,%b1,%b2,%b3}, [%kLd+768];
    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {%sc20,%sc21,%sc22,%sc23}, {%a0,%a1,%a2,%a3}, {%b0,%b1}, {%sc20,%sc21,%sc22,%sc23};
    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {%sc30,%sc31,%sc32,%sc33}, {%a0,%a1,%a2,%a3}, {%b2,%b3}, {%sc30,%sc31,%sc32,%sc33};
    bar.sync 0;
    add.u32 %kc, %kc, 16; setp.lt.u32 %p2, %kc, 384; @%p2 bra L_MA_KC;");
        // Scale by 1/sqrt(384) * log2(e) = 0.073622223f (0f3D96C946)
        for (int nt = 0; nt < 4; nt++)
            sb.AppendFormat("    mul.f32 %sc{0}0,%sc{0}0,0f3D96C946; mul.f32 %sc{0}1,%sc{0}1,0f3D96C946; mul.f32 %sc{0}2,%sc{0}2,0f3D96C946; mul.f32 %sc{0}3,%sc{0}3,0f3D96C946;\n", nt);
        for (int nt = 0; nt < 4; nt++) {
            sb.AppendFormat("    shl.b32 %tmp, %t, 1; add.u32 %tmp, %tmp, %sk0; add.u32 %tmp, %tmp, {0};\n", nt * 8);
            sb.AppendFormat("    setp.ge.u32 %p2, %tmp, %S; @%p2 mov.f32 %sc{0}0, 0fFF7FFFFF; @%p2 mov.f32 %sc{0}2, 0fFF7FFFFF;\n", nt);
            sb.AppendFormat("    add.u32 %tmp, %tmp, 1; setp.ge.u32 %p2, %tmp, %S; @%p2 mov.f32 %sc{0}1, 0fFF7FFFFF; @%p2 mov.f32 %sc{0}3, 0fFF7FFFFF;\n", nt);
        }
        sb.AppendLine(@"    max.f32 %nm0, %sc00, %sc01; max.f32 %f0, %sc10, %sc11; max.f32 %nm0, %nm0, %f0;
    max.f32 %f0, %sc20, %sc21; max.f32 %nm0, %nm0, %f0; max.f32 %f0, %sc30, %sc31; max.f32 %nm0, %nm0, %f0;
    shfl.sync.bfly.b32 %shf, %nm0, 1, 31, 0xffffffff; max.f32 %nm0, %nm0, %shf;
    shfl.sync.bfly.b32 %shf, %nm0, 2, 31, 0xffffffff; max.f32 %nm0, %nm0, %shf;
    max.f32 %nm0, %m0, %nm0; sub.f32 %al0, %m0, %nm0; ex2.approx.f32 %al0, %al0; mul.f32 %l0, %l0, %al0; mov.f32 %m0, %nm0;

    max.f32 %nm1, %sc02, %sc03; max.f32 %f0, %sc12, %sc13; max.f32 %nm1, %nm1, %f0;
    max.f32 %f0, %sc22, %sc23; max.f32 %nm1, %nm1, %f0; max.f32 %f0, %sc32, %sc33; max.f32 %nm1, %nm1, %f0;
    shfl.sync.bfly.b32 %shf, %nm1, 1, 31, 0xffffffff; max.f32 %nm1, %nm1, %shf;
    shfl.sync.bfly.b32 %shf, %nm1, 2, 31, 0xffffffff; max.f32 %nm1, %nm1, %shf;
    max.f32 %nm1, %m1, %nm1; sub.f32 %al1, %m1, %nm1; ex2.approx.f32 %al1, %al1; mul.f32 %l1, %l1, %al1; mov.f32 %m1, %nm1;");
        for (int dn = 0; dn < 16; dn++)
            sb.AppendFormat("    mul.f32 %o{0}_0,%o{0}_0,%al0; mul.f32 %o{0}_1,%o{0}_1,%al0; mul.f32 %o{0}_2,%o{0}_2,%al1; mul.f32 %o{0}_3,%o{0}_3,%al1;\n", dn);
        for (int nt = 0; nt < 4; nt++) {
            sb.AppendFormat("    sub.f32 %sc{0}0,%sc{0}0,%m0; ex2.approx.f32 %sc{0}0,%sc{0}0; sub.f32 %sc{0}1,%sc{0}1,%m0; ex2.approx.f32 %sc{0}1,%sc{0}1;\n", nt);
            sb.AppendFormat("    sub.f32 %sc{0}2,%sc{0}2,%m1; ex2.approx.f32 %sc{0}2,%sc{0}2; sub.f32 %sc{0}3,%sc{0}3,%m1; ex2.approx.f32 %sc{0}3,%sc{0}3;\n", nt);
        }
        sb.AppendLine(@"    add.f32 %sm0, %sc00, %sc01; add.f32 %f0, %sc10, %sc11; add.f32 %sm0, %sm0, %f0;
    add.f32 %f0, %sc20, %sc21; add.f32 %sm0, %sm0, %f0; add.f32 %f0, %sc30, %sc31; add.f32 %sm0, %sm0, %f0;
    shfl.sync.bfly.b32 %shf, %sm0, 1, 31, 0xffffffff; add.f32 %sm0, %sm0, %shf;
    shfl.sync.bfly.b32 %shf, %sm0, 2, 31, 0xffffffff; add.f32 %sm0, %sm0, %shf; add.f32 %l0, %l0, %sm0;
    add.f32 %sm1, %sc02, %sc03; add.f32 %f0, %sc12, %sc13; add.f32 %sm1, %sm1, %f0;
    add.f32 %f0, %sc22, %sc23; add.f32 %sm1, %sm1, %f0; add.f32 %f0, %sc32, %sc33; add.f32 %sm1, %sm1, %f0;
    shfl.sync.bfly.b32 %shf, %sm1, 1, 31, 0xffffffff; add.f32 %sm1, %sm1, %shf;
    shfl.sync.bfly.b32 %shf, %sm1, 2, 31, 0xffffffff; add.f32 %sm1, %sm1, %shf; add.f32 %l1, %l1, %sm1;

    cvt.rn.f16.f32 %h0,%sc00; cvt.rn.f16.f32 %h1,%sc01; mov.b32 %p00,{%h0,%h1};
    cvt.rn.f16.f32 %h0,%sc02; cvt.rn.f16.f32 %h1,%sc03; mov.b32 %p01,{%h0,%h1};
    cvt.rn.f16.f32 %h0,%sc10; cvt.rn.f16.f32 %h1,%sc11; mov.b32 %p02,{%h0,%h1};
    cvt.rn.f16.f32 %h0,%sc12; cvt.rn.f16.f32 %h1,%sc13; mov.b32 %p03,{%h0,%h1};
    cvt.rn.f16.f32 %h0,%sc20; cvt.rn.f16.f32 %h1,%sc21; mov.b32 %p10,{%h0,%h1};
    cvt.rn.f16.f32 %h0,%sc22; cvt.rn.f16.f32 %h1,%sc23; mov.b32 %p11,{%h0,%h1};
    cvt.rn.f16.f32 %h0,%sc30; cvt.rn.f16.f32 %h1,%sc31; mov.b32 %p12,{%h0,%h1};
    cvt.rn.f16.f32 %h0,%sc32; cvt.rn.f16.f32 %h1,%sc33; mov.b32 %p13,{%h0,%h1};

    add.u32 %tmp, %vLd, 4352;");
        for (int dp = 0; dp < 8; dp++) {
            int d0 = dp * 2, d1 = dp * 2 + 1, off = dp * 32;
            sb.AppendFormat("    ldmatrix.sync.aligned.m8n8.x4.trans.shared.b16 {{%b0,%b1,%b2,%b3}}, [%vLd+{2}];\n" +
                            "    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {{%o{0}_0,%o{0}_1,%o{0}_2,%o{0}_3}}, {{%p00,%p01,%p02,%p03}}, {{%b0,%b1}}, {{%o{0}_0,%o{0}_1,%o{0}_2,%o{0}_3}};\n" +
                            "    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {{%o{1}_0,%o{1}_1,%o{1}_2,%o{1}_3}}, {{%p00,%p01,%p02,%p03}}, {{%b2,%b3}}, {{%o{1}_0,%o{1}_1,%o{1}_2,%o{1}_3}};\n" +
                            "    ldmatrix.sync.aligned.m8n8.x4.trans.shared.b16 {{%b0,%b1,%b2,%b3}}, [%tmp+{2}];\n" +
                            "    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {{%o{0}_0,%o{0}_1,%o{0}_2,%o{0}_3}}, {{%p10,%p11,%p12,%p13}}, {{%b0,%b1}}, {{%o{0}_0,%o{0}_1,%o{0}_2,%o{0}_3}};\n" +
                            "    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {{%o{1}_0,%o{1}_1,%o{1}_2,%o{1}_3}}, {{%p10,%p11,%p12,%p13}}, {{%b2,%b3}}, {{%o{1}_0,%o{1}_1,%o{1}_2,%o{1}_3}};\n", d0, d1, off);
        }
        sb.AppendLine(@"    bar.sync 0; add.u32 %sk0, %sk0, 32; setp.lt.u32 %p2, %sk0, %S; @%p2 bra L_MA_SK;

    rcp.approx.f32 %inv0, %l0; rcp.approx.f32 %inv1, %l1;
    setp.lt.u32 %p0, %qRow0, %S; setp.lt.u32 %p1, %qRow1, %S;
    shl.b32 %tmp, %t, 1; add.u32 %tmp, %tmp, %cBaseOut;
    @!%p0 bra L_MAS1;
    mul.wide.u32 %u64a, %qRow0, 384; cvt.u64.u32 %u64b, %tmp; add.u64 %u64a, %u64a, %u64b; shl.b64 %u64a, %u64a, 1; add.u64 %addr, %OUT, %u64a;");
        for (int dn = 0; dn < 16; dn++)
            sb.AppendFormat("    mul.f32 %f0,%o{0}_0,%inv0; mul.f32 %f1,%o{0}_1,%inv0; cvt.rn.f16.f32 %h0,%f0; cvt.rn.f16.f32 %h1,%f1; mov.b32 %pk,{{%h0,%h1}}; st.global.b32 [%addr+{1}], %pk;\n", dn, dn * 16);
        sb.AppendLine(@"L_MAS1:
    @!%p1 bra L_MA_END;
    mul.wide.u32 %u64a, %qRow1, 384; cvt.u64.u32 %u64b, %tmp; add.u64 %u64a, %u64a, %u64b; shl.b64 %u64a, %u64a, 1; add.u64 %addr, %OUT, %u64a;");
        for (int dn = 0; dn < 16; dn++)
            sb.AppendFormat("    mul.f32 %f0,%o{0}_2,%inv1; mul.f32 %f1,%o{0}_3,%inv1; cvt.rn.f16.f32 %h0,%f0; cvt.rn.f16.f32 %h1,%f1; mov.b32 %pk,{{%h0,%h1}}; st.global.b32 [%addr+{1}], %pk;\n", dn, dn * 16);
        sb.AppendLine("L_MA_END:\n    ret;\n}");
        return sb.ToString();
    }

    static T GetDnnFn<T>(IntPtr[] mods, string name) where T : class {
        foreach (var m in mods) {
            if (m == IntPtr.Zero) continue;
            IntPtr p = GetProcAddress(m, name);
            if (p != IntPtr.Zero) return Marshal.GetDelegateForFunctionPointer(p, typeof(T)) as T;
        }
        return null;
    }

    static bool TryInitCudnn() {
        _useCudnn = false;
        if (Environment.GetEnvironmentVariable("DISABLE_CUDNN") == "1") return false;
        try {
            var dirs = new List<string>();
            string envDir = Environment.GetEnvironmentVariable("CUDNN_DIR");
            if (!string.IsNullOrEmpty(envDir) && Directory.Exists(envDir)) dirs.Add(envDir);
            string cudaPath = Environment.GetEnvironmentVariable("CUDA_PATH");
            if (!string.IsNullOrEmpty(cudaPath) && Directory.Exists(Path.Combine(cudaPath, "bin"))) dirs.Add(Path.Combine(cudaPath, "bin"));
            string[] staticDirs = new[] {
                @"C:\Program Files\NVIDIA\CUDNN\v9.8\bin\12.8",
                @"C:\Program Files\NVIDIA\CUDNN\v9.6\bin\12.6",
                @"C:\Program Files\NVIDIA GPU Computing Toolkit\CUDA\v13.0\bin",
                @"C:\Program Files\NVIDIA GPU Computing Toolkit\CUDA\v12.8\bin",
                ""
            };
            foreach (var d in staticDirs) if (d == "" || Directory.Exists(d)) dirs.Add(d);
            IntPtr hCudnn = IntPtr.Zero, hOps = IntPtr.Zero, hCnn = IntPtr.Zero;
            foreach (var d in dirs) {
                string pMain = string.IsNullOrEmpty(d) ? "cudnn64_9.dll" : Path.Combine(d, "cudnn64_9.dll");
                if (!string.IsNullOrEmpty(d) && !File.Exists(pMain)) continue;
                if (!string.IsNullOrEmpty(d)) SetDllDirectory(d);
                hOps   = LoadLibrary(string.IsNullOrEmpty(d) ? "cudnn_ops64_9.dll" : Path.Combine(d, "cudnn_ops64_9.dll"));
                hCnn   = LoadLibrary(string.IsNullOrEmpty(d) ? "cudnn_cnn64_9.dll" : Path.Combine(d, "cudnn_cnn64_9.dll"));
                hCudnn = LoadLibrary(pMain);
                if (hCudnn != IntPtr.Zero) break;
            }
            if (hCudnn == IntPtr.Zero) return false;
            var mods = new[] { hCudnn, hOps, hCnn };
            var fnCreate   = GetDnnFn<D_CudnnCreate>(mods, "cudnnCreate");
            _dnnDestroy    = GetDnnFn<D_CudnnDestroy>(mods, "cudnnDestroy");
            var fnCreateTD = GetDnnFn<D_CudnnCreateDesc>(mods, "cudnnCreateTensorDescriptor");
            _dnnDestroyTD  = GetDnnFn<D_CudnnDestroyDesc>(mods, "cudnnDestroyTensorDescriptor");
            _dnnSetTD      = GetDnnFn<D_CudnnSetTensor4d>(mods, "cudnnSetTensor4dDescriptor");
            var fnCreateFD = GetDnnFn<D_CudnnCreateDesc>(mods, "cudnnCreateFilterDescriptor");
            _dnnDestroyFD  = GetDnnFn<D_CudnnDestroyDesc>(mods, "cudnnDestroyFilterDescriptor");
            _dnnSetFD      = GetDnnFn<D_CudnnSetFilter4d>(mods, "cudnnSetFilter4dDescriptor");
            var fnCreateCD = GetDnnFn<D_CudnnCreateDesc>(mods, "cudnnCreateConvolutionDescriptor");
            _dnnDestroyCD  = GetDnnFn<D_CudnnDestroyDesc>(mods, "cudnnDestroyConvolutionDescriptor");
            _dnnSetCD      = GetDnnFn<D_CudnnSetConv2d>(mods, "cudnnSetConvolution2dDescriptor");
            _dnnSetMath    = GetDnnFn<D_CudnnSetConvMath>(mods, "cudnnSetConvolutionMathType");
            _dnnGetWs      = GetDnnFn<D_CudnnGetWsSize>(mods, "cudnnGetConvolutionForwardWorkspaceSize");
            _dnnConvFwd    = GetDnnFn<D_CudnnConvFwd>(mods, "cudnnConvolutionForward");
            if (fnCreate == null || _dnnConvFwd == null || _dnnSetTD == null || _dnnSetFD == null || _dnnSetCD == null) return false;
            if (fnCreate(out _dnnH) != 0 || _dnnH == IntPtr.Zero) return false;
            if (fnCreateTD(out _dnnXD) != 0 || fnCreateTD(out _dnnYD) != 0 || fnCreateFD(out _dnnWD) != 0 || fnCreateCD(out _dnnCD) != 0) {
                ReleaseCudnn(); return false;
            }
            if (cuMemAlloc_v2(out _cdCudnnWs, CUDNN_WS_BYTES) != 0) { ReleaseCudnn(); return false; }
            _useCudnn = true;
            return true;
        } catch {
            ReleaseCudnn();
            return false;
        }
    }

    static void ReleaseCudnn() {
        _useCudnn = false;
        if (_cdCudnnWs != 0) { cuMemFree_v2(_cdCudnnWs); _cdCudnnWs = 0; }
        if (_dnnXD != IntPtr.Zero && _dnnDestroyTD != null) { try { _dnnDestroyTD(_dnnXD); } catch { } _dnnXD = IntPtr.Zero; }
        if (_dnnYD != IntPtr.Zero && _dnnDestroyTD != null) { try { _dnnDestroyTD(_dnnYD); } catch { } _dnnYD = IntPtr.Zero; }
        if (_dnnWD != IntPtr.Zero && _dnnDestroyFD != null) { try { _dnnDestroyFD(_dnnWD); } catch { } _dnnWD = IntPtr.Zero; }
        if (_dnnCD != IntPtr.Zero && _dnnDestroyCD != null) { try { _dnnDestroyCD(_dnnCD); } catch { } _dnnCD = IntPtr.Zero; }
        if (_dnnH  != IntPtr.Zero && _dnnDestroy   != null) { try { _dnnDestroy(_dnnH); } catch { } _dnnH = IntPtr.Zero; }
    }

    public static void CleanupPersistent() {
        _cudaPersistent = false;
        ReleaseCuda();
        ReleaseOpenCL();
    }

    static void ReleaseCuda() {
        if (_cuCtx != IntPtr.Zero) cuCtxSetCurrent(_cuCtx);
        ReleaseCudnn();
        if (!_usingSharedArena) {
            if (_cdA != 0) { cuMemFree_v2(_cdA); }
            if (_cdB != 0) { cuMemFree_v2(_cdB); }
            if (_cdC != 0) { cuMemFree_v2(_cdC); }
        }
        _cdA = 0; _cdB = 0; _cdC = 0; _usingSharedArena = false;
        if (_cdGnStats != 0)    { cuMemFree_v2(_cdGnStats); _cdGnStats = 0; }
        if (_cdBgr != 0)        { cuMemFree_v2(_cdBgr); _cdBgr = 0; }
        if (_cdRgb != 0)        { cuMemFree_v2(_cdRgb); _cdRgb = 0; }
        if (_cdWeightSlab != 0) { cuMemFree_v2(_cdWeightSlab); _cdWeightSlab = 0; }
        _gpuW.Clear(); _weightsOnGpu = false; _cachedBnMean = null; _cachedBnStd = null;
        if (_cuMod != IntPtr.Zero) { cuModuleUnload(_cuMod); _cuMod = IntPtr.Zero; }
        if (_cuCtx != IntPtr.Zero) { if (_cuDev >= 0) cuDevicePrimaryCtxRelease_v2(_cuDev); _cuCtx = IntPtr.Zero; _cuDev = -1; }
        _useCuda = false; _persistTileLat = 0;
    }

    static long CalcFeatBytesCuda(int th, int tw) {
        long hOut = (long)th * 16L, wOut = (long)tw * 16L;
        return Math.Max(Math.Max(192L * hOut * wOut * 2L, 384L * (hOut / 2) * (wOut / 2) * 2L), 16L * 1024L * 1024L);
    }

    // Buffer C never holds 192ch at full HOut x WOut (max is 96ch at HOut x WOut or 384ch at HOut/2 x WOut/2 -> 192 MiB vs 384 MiB!)
    static long CalcFeatBytesCudaC(int th, int tw) {
        long hOut = (long)th * 16L, wOut = (long)tw * 16L;
        return Math.Max(Math.Max(96L * hOut * wOut * 2L, 384L * (hOut / 2) * (wOut / 2) * 2L), 16L * 1024L * 1024L);
    }

    static void UploadVaeWeightsGpu(Dictionary<string, TensorInfo> tensors, byte* basePtr) {
        if (_weightsOnGpu) return;
        var sw = Stopwatch.StartNew();
        // Cache BN stats in RAM so subsequent turns never need to re-open flux2-vae_small.safetensors!
        _cachedBnMean = new float[128]; _cachedBnStd = new float[128];
        float* pBm = (float*)(basePtr + tensors["bn.running_mean"].Offset);
        float* pBv = (float*)(basePtr + tensors["bn.running_var"].Offset);
        for (int c = 0; c < 128; c++) { _cachedBnMean[c] = pBm[c]; _cachedBnStd[c] = (float)Math.Sqrt(pBv[c] + 1e-4f); }

        var names = new List<string>();
        var sizes = new List<long>();
        long totalBytes = 0;
        foreach (var kv in tensors) {
            string k = kv.Key;
            if (!k.StartsWith("decoder.") && !k.StartsWith("post_quant_conv.")) continue;
            var ti = kv.Value;
            long elemCnt = ti.Length / 4L;
            bool isWeight = k.EndsWith(".weight") && !k.Contains("norm");
            bool isConvOut = (k == "decoder.conv_out.weight");
            long bLen = (isWeight && !isConvOut) ? (elemCnt * 2L) : (elemCnt * 4L);
            long aligned = (bLen + 255L) & ~255L;
            names.Add(k); sizes.Add(aligned); totalBytes += aligned;
        }
        if (_cdWeightSlab == 0) {
            if (cuMemAlloc_v2(out _cdWeightSlab, (ulong)totalBytes) != 0) throw new Exception("Failed to alloc VAE weight slab (" + (totalBytes >> 20) + " MiB)");
        }
        byte[] slab = new byte[totalBytes];
        long cur = 0;
        _gpuW.Clear();
        fixed (byte* pSlab = slab) {
            for (int idx = 0; idx < names.Count; idx++) {
                string k = names[idx]; var ti = tensors[k];
                float* src = (float*)(basePtr + ti.Offset);
                byte* dst = pSlab + cur;
                _gpuW[k] = _cdWeightSlab + (ulong)cur;
                bool isWeight = k.EndsWith(".weight") && !k.Contains("norm");
                if (k == "decoder.conv_out.weight") {
                    // [3, 96, 3, 3] -> [9, 3, 96] FP32
                    float* d32 = (float*)dst;
                    for (int co = 0; co < 3; co++)
                        for (int ci = 0; ci < 96; ci++)
                            for (int kk = 0; kk < 9; kk++)
                                d32[(kk * 3 + co) * 96 + ci] = src[(co * 96 + ci) * 9 + kk];
                } else if (isWeight && ti.Shape.Length == 4 && ti.Shape[2] == 3 && ti.Shape[3] == 3) {
                    int Cout = (int)ti.Shape[0], Cin = (int)ti.Shape[1];
                    ushort* d16 = (ushort*)dst;
                    if (_useCudnn) {
                        // cuDNN NHWC filter layout (KRSC): [Cout, 3, 3, Cin] FP16
                        Parallel.For(0, Cout, co => {
                            for (int ci = 0; ci < Cin; ci++) {
                                float* s9 = src + ((long)co * Cin + ci) * 9L;
                                for (int kk = 0; kk < 9; kk++)
                                    d16[((long)co * 9L + kk) * Cin + ci] = F32ToF16Host(s9[kk]);
                            }
                        });
                    } else {
                        // PTX fallback layout: [9, Cout, Cin] FP16
                        Parallel.For(0, Cout, co => {
                            for (int ci = 0; ci < Cin; ci++) {
                                float* s9 = src + ((long)co * Cin + ci) * 9L;
                                for (int kk = 0; kk < 9; kk++)
                                    d16[((long)kk * Cout + co) * Cin + ci] = F32ToF16Host(s9[kk]);
                            }
                        });
                    }
                } else if (isWeight) {
                    long n = ti.Length / 4L;
                    ushort* d16 = (ushort*)dst;
                    for (long i = 0; i < n; i++) d16[i] = F32ToF16Host(src[i]);
                } else {
                    Buffer.MemoryCopy(src, dst, ti.Length, ti.Length);
                }
                cur += sizes[idx];
            }
            cuMemcpyHtoD_v2(_cdWeightSlab, (IntPtr)pSlab, (ulong)totalBytes);
        }
        _weightsOnGpu = true;
        Log("GPU", string.Format("Pre-packed & uploaded all VAE FP16 weights ({0:F1} MiB | Layout={1}) in {2:F1} ms",
            totalBytes / 1048576.0, _useCudnn ? "cuDNN-KRSC" : "PTX-9OC", sw.Elapsed.TotalMilliseconds));
    }

    static bool InitCuda(int hLat, int wLat) {
        if (Environment.GetEnvironmentVariable("FORCE_CPU") == "1" || Environment.GetEnvironmentVariable("FORCE_OPENCL") == "1")
            return false;
        bool wantPersist = Environment.GetEnvironmentVariable("PERSIST_VRAM") == "1";
        if (_useCuda && _cuCtx != IntPtr.Zero) {
            if (cuCtxSetCurrent(_cuCtx) == 0 && _persistTileLat >= Math.Min(Math.Max(hLat, wLat), _persistTileLat)) {
                Log("GPU", string.Format("PERSISTENT {0} VAE HOT-HIT | TileLat={1} | WeightsResident={2} | 0.00s init",
                    _useCudnn ? "cuDNN 9 FP16-NHWC" : "PTX FP16-NHWC", _tileLat, _weightsOnGpu));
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

            ulong freeB, totB; int mErr = cuMemGetInfo_v2(out freeB, out totB);
            ulong reserveB = wantPersist ? (140UL << 20) : Math.Max(480UL << 20, totB / 12UL);
            ulong safeFreeMiB = freeB > reserveB ? ((freeB - reserveB) >> 20) : 0UL;
            Log("AUTO", string.Format("Detected CUDA GPU: {0} (sm_{1}{2}) | Free={3} MiB / Total={4} MiB | SafeAvail={5} MiB (rc={6})",
                bestName, bestMaj, bestMin, freeB >> 20, totB >> 20, safeFreeMiB, mErr));

            int chosenTile = Math.Max(hLat, wLat);
            string envTile = Environment.GetEnvironmentVariable("VAE_TILE");
            if (!string.IsNullOrEmpty(envTile)) { int parsed; if (int.TryParse(envTile, out parsed) && parsed >= 16) chosenTile = Math.Min(chosenTile, parsed); }

            // Check if MOSS already allocated SHARED_CUDA_ARENA (960 MiB) on the shared primary context!
            ulong sharedPtr = 0, sharedBytes = 0;
            string envArena = Environment.GetEnvironmentVariable("SHARED_CUDA_ARENA");
            if (!string.IsNullOrEmpty(envArena)) {
                string[] parts = envArena.Split(':');
                if (parts.Length == 2) { ulong.TryParse(parts[0], out sharedPtr); ulong.TryParse(parts[1], out sharedBytes); }
            }

            int[] candidates = new[] { chosenTile, 64, 48, 32, 24, 16 };
            long featBytes = 0, featBytesC = 0; bool foundFit = false, canUseShared = false;
            foreach (int cand in candidates) {
                if (cand > chosenTile) continue;
                long fb  = CalcFeatBytesCuda(Math.Min(hLat, cand), Math.Min(wLat, cand));
                long fbc = CalcFeatBytesCudaC(Math.Min(hLat, cand), Math.Min(wLat, cand));
                if (sharedPtr != 0 && (ulong)(fb * 2L + fbc) <= sharedBytes && (freeB >> 20) >= 120UL) {
                    chosenTile = cand; featBytes = fb; featBytesC = fbc; foundFit = true; canUseShared = true; break;
                }
                ulong totMiB = (ulong)((fb * 2L + fbc + 110L * 1024L * 1024L) >> 20);
                if (totMiB <= safeFreeMiB) { chosenTile = cand; featBytes = fb; featBytesC = fbc; foundFit = true; break; }
            }
            if (!foundFit) { ReleaseCuda(); return false; }

            byte[] ptxBytes = Encoding.ASCII.GetBytes(BuildVaePtx() + "\0");
            byte[] errLog = new byte[8192]; int mr;
            fixed (byte* pErr = errLog) {
                int[] opts = new[] { 5, 6 }; IntPtr[] vals = new[] { (IntPtr)pErr, (IntPtr)errLog.Length };
                mr = cuModuleLoadDataEx(out _cuMod, ptxBytes, 2, opts, vals);
            }
            if (mr != 0) {
                Log("WARN", "CUDA VAE PTX JIT failed (" + mr + "): " + Encoding.ASCII.GetString(errLog).TrimEnd('\0'));
                ReleaseCuda(); return false;
            }
            int fk = 0;
            fk |= cuModuleGetFunction(out _fConv3Tc,    _cuMod, "conv3x3_nhwc_f16");
            fk |= cuModuleGetFunction(out _fConv3Tc64,  _cuMod, "conv3x3_nhwc_f16_bn64");
            fk |= cuModuleGetFunction(out _fConv1Tc,    _cuMod, "conv1x1_nhwc_f16");
            fk |= cuModuleGetFunction(out _fAddBias,    _cuMod, "add_bias_nhwc_f16");
            fk |= cuModuleGetFunction(out _fGnSum,      _cuMod, "gn32_sum_nhwc_f16");
            fk |= cuModuleGetFunction(out _fGnVar,      _cuMod, "gn32_var_nhwc_f16");
            fk |= cuModuleGetFunction(out _fGnApply,    _cuMod, "gn32_apply_nhwc_f16");
            fk |= cuModuleGetFunction(out _fUp2x,       _cuMod, "upsample2x_nhwc_f16");
            fk |= cuModuleGetFunction(out _fAdd,        _cuMod, "add_inplace_f16");
            fk |= cuModuleGetFunction(out _fMidAttnTc,  _cuMod, "mid_attn_flash_nhwc_f16");
            fk |= cuModuleGetFunction(out _fConvOutBgr, _cuMod, "conv_out_bgr24_f16");
            fk |= cuModuleGetFunction(out _fConvOutRgb, _cuMod, "conv_out_rgb_f32");
            if (fk != 0) { ReleaseCuda(); return false; }

            int maxOutH = Math.Min(hLat, chosenTile) * 16, maxOutW = Math.Min(wLat, chosenTile) * 16;
            bool isTiled = (chosenTile < hLat || chosenTile < wLat);
            int ea = 0;
            if (canUseShared) {
                _usingSharedArena = true;
                _cdA = sharedPtr;
                _cdB = sharedPtr + (ulong)featBytes;
                _cdC = sharedPtr + (ulong)(featBytes * 2L);
            } else {
                _usingSharedArena = false;
                ea |= cuMemAlloc_v2(out _cdA, (ulong)featBytes);
                ea |= cuMemAlloc_v2(out _cdB, (ulong)featBytes);
                ea |= cuMemAlloc_v2(out _cdC, (ulong)featBytesC);
            }
            ea |= cuMemAlloc_v2(out _cdGnStats, 64UL * 4UL);
            if (!isTiled) ea |= cuMemAlloc_v2(out _cdBgr, (ulong)((long)maxOutH * maxOutW * 3L));
            else          ea |= cuMemAlloc_v2(out _cdRgb, (ulong)((long)maxOutH * maxOutW * 3L * 4L));
            if (ea != 0) { ReleaseCuda(); return false; }

            TryInitCudnn();

            _tileLat = chosenTile; _persistTileLat = chosenTile;
            cuMemGetInfo_v2(out freeB, out totB);
            _cudaPersistent = wantPersist && !isTiled && (freeB >= (80UL << 20));
            Log("GPU", string.Format("CUDA EXTREME v5 {0} {1} ACTIVE | {2} ({3:F0}+{3:F0}+{4:F0} MiB) | Persist={5} | FreeVRAM={6} MiB",
                _useCudnn ? "cuDNN9-FP16-NHWC" : "PTX-FP16-NHWC", isTiled ? "TILED-DECODE" : "FULL-FRAME",
                _usingSharedArena ? "SHARED-ARENA (0 MiB new)" : string.Format("Alloc={0:F1} MiB", (featBytes * 2.0 + featBytesC) / 1048576.0),
                featBytes / 1048576.0, featBytesC / 1048576.0, _cudaPersistent ? "ON" : "OFF", freeB >> 20));
            return true;
        } catch (Exception ex) {
            Log("WARN", "CUDA VAE init skipped (" + ex.Message + ") -> checking OpenCL/CPU.");
            ReleaseCuda(); return false;
        }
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
    [DllImport("OpenCL.dll")] static extern int clEnqueueCopyBuffer(IntPtr q, IntPtr src, IntPtr dst, IntPtr sOff, IntPtr dOff, IntPtr sz, uint nw, IntPtr[] wl, IntPtr ev);
    [DllImport("OpenCL.dll")] static extern int clEnqueueNDRangeKernel(IntPtr q, IntPtr k, uint dim, IntPtr[] goff, IntPtr[] gsz, IntPtr[] lsz, uint nw, IntPtr[] wl, IntPtr ev);
    [DllImport("OpenCL.dll")] static extern int clFinish(IntPtr q);

    static bool _useGpu = false;
    static int _tileLat = 64;
    static IntPtr _clCtx, _clQueue, _clProg;
    static IntPtr _kConv3, _kConv1, _kGnSilu, _kUp2x, _kAdd, _kMidAttn;
    static IntPtr _dA, _dB, _dC, _dW, _dBias, _dNw, _dNb;

    const string CL_SRC = @"
__kernel void conv3x3_nchw(__global const float* restrict IN, __global const float* restrict W, __global const float* restrict B,
    __global float* restrict OUT, const int Cin, const int Cout, const int H, const int Wd) {
    int x = get_global_id(0), y = get_global_id(1), co = get_global_id(2);
    if (x >= Wd || y >= H || co >= Cout) return;
    float acc = B[co]; int hw = H * Wd; __global const float* wCo = W + (long)co * Cin * 9;
    for (int ci = 0; ci < Cin; ci++) {
        __global const float* inC = IN + (long)ci * hw; __global const float* wc = wCo + ci * 9;
        int ym1 = y - 1, yp1 = y + 1, xm1 = x - 1, xp1 = x + 1;
        if (ym1 >= 0) { int r = ym1 * Wd; if (xm1 >= 0) acc += inC[r + xm1] * wc[0]; acc += inC[r + x] * wc[1]; if (xp1 < Wd) acc += inC[r + xp1] * wc[2]; }
        { int r = y * Wd; if (xm1 >= 0) acc += inC[r + xm1] * wc[3]; acc += inC[r + x] * wc[4]; if (xp1 < Wd) acc += inC[r + xp1] * wc[5]; }
        if (yp1 < H) { int r = yp1 * Wd; if (xm1 >= 0) acc += inC[r + xm1] * wc[6]; acc += inC[r + x] * wc[7]; if (xp1 < Wd) acc += inC[r + xp1] * wc[8]; }
    }
    OUT[((long)co * H + y) * Wd + x] = acc;
}
__kernel void conv1x1_nchw(__global const float* restrict IN, __global const float* restrict W, __global const float* restrict B,
    __global float* restrict OUT, const int Cin, const int Cout, const int S, const int dstOff) {
    int s = get_global_id(0), co = get_global_id(1); if (s >= S || co >= Cout) return;
    float acc = B[co]; __global const float* wc = W + (long)co * Cin;
    for (int ci = 0; ci < Cin; ci++) acc += IN[(long)ci * S + s] * wc[ci];
    OUT[(long)dstOff + (long)co * S + s] = acc;
}
__kernel void groupnorm32_silu(__global const float* restrict IN, __global const float* restrict NW, __global const float* restrict NB,
    __global float* restrict OUT, const int C, const int S, const int doSilu) {
    int g = get_group_id(0), lid = get_local_id(0), chPerGrp = C >> 5, grpElems = chPerGrp * S;
    long baseOff = (long)g * grpElems; __local float sm[256]; float sum = 0.0f;
    for (int i = lid; i < grpElems; i += 256) sum += IN[baseOff + i]; sm[lid] = sum; barrier(CLK_LOCAL_MEM_FENCE);
    for (int st = 128; st > 0; st >>= 1) { if (lid < st) sm[lid] += sm[lid + st]; barrier(CLK_LOCAL_MEM_FENCE); }
    float mean = sm[0] / (float)grpElems; barrier(CLK_LOCAL_MEM_FENCE); float vsum = 0.0f;
    for (int i = lid; i < grpElems; i += 256) { float d = IN[baseOff + i] - mean; vsum += d * d; } sm[lid] = vsum; barrier(CLK_LOCAL_MEM_FENCE);
    for (int st = 128; st > 0; st >>= 1) { if (lid < st) sm[lid] += sm[lid + st]; barrier(CLK_LOCAL_MEM_FENCE); }
    float invStd = rsqrt(sm[0] / (float)grpElems + 1.0e-6f); int c0 = g * chPerGrp;
    for (int i = lid; i < grpElems; i += 256) { int c = c0 + i / S; float v = (IN[baseOff + i] - mean) * invStd * NW[c] + NB[c]; if (doSilu) v = v / (1.0f + exp(-v)); OUT[baseOff + i] = v; }
}
__kernel void upsample2x_nchw(__global const float* restrict IN, __global float* restrict OUT, const int C, const int H, const int Wd) {
    int x2 = get_global_id(0), y2 = get_global_id(1), c = get_global_id(2), W2 = Wd << 1, H2 = H << 1;
    if (x2 >= W2 || y2 >= H2 || c >= C) return;
    OUT[((long)c * H2 + y2) * W2 + x2] = IN[((long)c * H + (y2 >> 1)) * Wd + (x2 >> 1)];
}
__kernel void add_inplace(__global float* restrict DST, __global const float* restrict SRC, const int N) {
    int i = get_global_id(0); if (i < N) DST[i] += SRC[i];
}
__kernel void mid_attn_flash(__global const float* restrict QKV, __global float* restrict OUT, const int S, const int qStart, const int qCount) {
    int lane = get_local_id(0), qy = get_local_id(1), tid = qy * 32 + lane;
    int sq = qStart + get_group_id(0) * 4 + qy, validQ = (sq < qStart + qCount) ? 1 : 0;
    long plane = (long)384 * (long)S; int c0 = lane * 12; float qv[12], acc[12];
    if (validQ) { for (int i = 0; i < 12; i++) { qv[i] = QKV[(long)(c0 + i) * S + sq]; acc[i] = 0.0f; } }
    else { for (int i = 0; i < 12; i++) { qv[i] = 0.0f; acc[i] = 0.0f; } }
    float m_i = -1.0e30f, l_i = 0.0f; __local float sK[8][384], sV[8][384], sPart[4][8][32], sScore[4][8];
    for (int sk0 = 0; sk0 < S; sk0 += 8) {
        int kRem = S - sk0; if (kRem > 8) kRem = 8;
        for (int rep = 0; rep < 3; rep++) { int ch = tid + rep * 128; long kB = plane + (long)ch * S + sk0, vB = 2L * plane + (long)ch * S + sk0;
            for (int k = 0; k < kRem; k++) { sK[k][ch] = QKV[kB + k]; sV[k][ch] = QKV[vB + k]; } }
        barrier(CLK_LOCAL_MEM_FENCE);
        for (int k = 0; k < kRem; k++) { float p = 0.0f; for (int i = 0; i < 12; i++) p += qv[i] * sK[k][c0 + i]; sPart[qy][k][lane] = p; }
        barrier(CLK_LOCAL_MEM_FENCE);
        if (lane < kRem) { float dot = 0.0f; for (int l = 0; l < 32; l++) dot += sPart[qy][lane][l]; sScore[qy][lane] = dot * 0.051031036f; }
        barrier(CLK_LOCAL_MEM_FENCE);
        float tmax = -1.0e30f; for (int k = 0; k < kRem; k++) if (sScore[qy][k] > tmax) tmax = sScore[qy][k];
        float m_new = (tmax > m_i) ? tmax : m_i, alpha = exp(m_i - m_new);
        l_i *= alpha; for (int i = 0; i < 12; i++) acc[i] *= alpha;
        for (int k = 0; k < kRem; k++) { float w = exp(sScore[qy][k] - m_new); l_i += w; for (int i = 0; i < 12; i++) acc[i] += w * sV[k][c0 + i]; }
        m_i = m_new; barrier(CLK_LOCAL_MEM_FENCE);
    }
    if (validQ) { float invL = 1.0f / l_i; for (int i = 0; i < 12; i++) OUT[(long)(c0 + i) * S + sq] = acc[i] * invL; }
}";

    static void SafeReleaseMem(ref IntPtr m) { if (m != IntPtr.Zero) { clReleaseMemObject(m); m = IntPtr.Zero; } }
    static void ReleaseOpenCL() {
        SafeReleaseMem(ref _dA); SafeReleaseMem(ref _dB); SafeReleaseMem(ref _dC);
        SafeReleaseMem(ref _dW); SafeReleaseMem(ref _dBias); SafeReleaseMem(ref _dNw); SafeReleaseMem(ref _dNb);
        if (_kConv3 != IntPtr.Zero)   { clReleaseKernel(_kConv3); _kConv3 = IntPtr.Zero; }
        if (_kConv1 != IntPtr.Zero)   { clReleaseKernel(_kConv1); _kConv1 = IntPtr.Zero; }
        if (_kGnSilu != IntPtr.Zero)  { clReleaseKernel(_kGnSilu); _kGnSilu = IntPtr.Zero; }
        if (_kUp2x != IntPtr.Zero)    { clReleaseKernel(_kUp2x); _kUp2x = IntPtr.Zero; }
        if (_kAdd != IntPtr.Zero)     { clReleaseKernel(_kAdd); _kAdd = IntPtr.Zero; }
        if (_kMidAttn != IntPtr.Zero) { clReleaseKernel(_kMidAttn); _kMidAttn = IntPtr.Zero; }
        if (_clProg != IntPtr.Zero)   { clReleaseProgram(_clProg); _clProg = IntPtr.Zero; }
        if (_clQueue != IntPtr.Zero)  { clReleaseCommandQueue(_clQueue); _clQueue = IntPtr.Zero; }
        if (_clCtx != IntPtr.Zero)    { clReleaseContext(_clCtx); _clCtx = IntPtr.Zero; }
        _useGpu = false;
    }

    static long CalcFeatBytes(int th, int tw) {
        long hOut = (long)th * 16L, wOut = (long)tw * 16L;
        return Math.Max(Math.Max(192L * hOut * wOut * 4L, 384L * (hOut / 2) * (wOut / 2) * 4L), 16L * 1024L * 1024L);
    }

    static bool InitOpenCL(int hLat, int wLat) {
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
            ulong vramMiB = bestVram >> 20, maxAllocMiB = bestMaxAlloc >> 20;
            ulong reserveMiB = vramMiB >= 4096 ? 1024UL : (vramMiB >= 2048 ? 512UL : 256UL);
            ulong safeBudgetMiB = vramMiB > reserveMiB ? Math.Min((ulong)(vramMiB * 0.65), vramMiB - reserveMiB) : vramMiB / 2;
            Log("AUTO", string.Format("Detected OpenCL GPU: {0} | VRAM={1} MiB | MaxAlloc={2} MiB | SafeBudget={3} MiB", bestName, vramMiB, maxAllocMiB, safeBudgetMiB));

            int chosenTile = Math.Max(hLat, wLat);
            string envTile = Environment.GetEnvironmentVariable("VAE_TILE");
            if (!string.IsNullOrEmpty(envTile)) { int parsed; if (int.TryParse(envTile, out parsed) && parsed >= 16) chosenTile = Math.Min(chosenTile, parsed); }
            int[] candidates = new[] { chosenTile, 64, 48, 32, 24, 16 };
            long featBytes = 0; bool foundFit = false;
            foreach (int cand in candidates) {
                if (cand > chosenTile) continue;
                long fb = CalcFeatBytes(Math.Min(hLat, cand), Math.Min(wLat, cand));
                ulong totalMiB = (ulong)((fb * 3L + 32L * 1024L * 1024L) >> 20);
                if (totalMiB <= safeBudgetMiB && (ulong)fb <= bestMaxAlloc) { chosenTile = cand; featBytes = fb; foundFit = true; break; }
            }
            if (!foundFit) return false;
            int err;
            _clCtx = clCreateContext(IntPtr.Zero, 1, new[] { bestDev }, IntPtr.Zero, IntPtr.Zero, out err); if (err != 0) { ReleaseOpenCL(); return false; }
            _clQueue = clCreateCommandQueue(_clCtx, bestDev, 0, out err); if (err != 0) { ReleaseOpenCL(); return false; }
            _clProg = clCreateProgramWithSource(_clCtx, 1, new[] { CL_SRC }, null, out err);
            if (clBuildProgram(_clProg, 1, new[] { bestDev }, "-cl-fast-relaxed-math", IntPtr.Zero, IntPtr.Zero) != 0) { ReleaseOpenCL(); return false; }
            int k1, k2, k3, k4, k5, k6;
            _kConv3 = clCreateKernel(_clProg, "conv3x3_nchw", out k1); _kConv1 = clCreateKernel(_clProg, "conv1x1_nchw", out k2);
            _kGnSilu = clCreateKernel(_clProg, "groupnorm32_silu", out k3); _kUp2x = clCreateKernel(_clProg, "upsample2x_nchw", out k4);
            _kAdd = clCreateKernel(_clProg, "add_inplace", out k5); _kMidAttn = clCreateKernel(_clProg, "mid_attn_flash", out k6);
            if ((k1|k2|k3|k4|k5|k6) != 0) { ReleaseOpenCL(); return false; }
            int e1, e2, e3, e4, e5, e6, e7;
            _dA = clCreateBuffer(_clCtx, 1, (IntPtr)featBytes, IntPtr.Zero, out e1);
            _dB = clCreateBuffer(_clCtx, 1, (IntPtr)featBytes, IntPtr.Zero, out e2);
            _dC = clCreateBuffer(_clCtx, 1, (IntPtr)featBytes, IntPtr.Zero, out e3);
            _dW = clCreateBuffer(_clCtx, 1, (IntPtr)(384 * 384 * 9 * 4), IntPtr.Zero, out e4);
            _dBias = clCreateBuffer(_clCtx, 1, (IntPtr)(384 * 4), IntPtr.Zero, out e5);
            _dNw = clCreateBuffer(_clCtx, 1, (IntPtr)(384 * 4), IntPtr.Zero, out e6);
            _dNb = clCreateBuffer(_clCtx, 1, (IntPtr)(384 * 4), IntPtr.Zero, out e7);
            if ((e1|e2|e3|e4|e5|e6|e7) != 0) { ReleaseOpenCL(); return false; }
            _tileLat = chosenTile;
            Log("GPU", string.Format("OPENCL {0} ACTIVE | Alloc={1:F1} MiB ({2:F1} MiB x3) / Budget={3} MiB | TileLat={4}",
                (_tileLat < hLat || _tileLat < wLat) ? "TILED-DECODE" : "FULL-FRAME", (featBytes * 3.0) / 1048576.0, featBytes / 1048576.0, safeBudgetMiB, _tileLat));
            return true;
        } catch { ReleaseOpenCL(); return false; }
    }

    struct TensorInfo { public long Offset; public long Length; public long[] Shape; }

    static Dictionary<string, TensorInfo> ParseSafetensors(string path, out long dataStart) {
        using (var fs = File.OpenRead(path)) {
            byte[] lb = new byte[8]; fs.Read(lb, 0, 8);
            long hl = BitConverter.ToInt64(lb, 0); byte[] hb = new byte[hl]; int rt = 0;
            while (rt < hl) { int n = fs.Read(hb, rt, (int)(hl - rt)); if (n <= 0) break; rt += n; }
            dataStart = 8 + hl;
            var ser = new JavaScriptSerializer { MaxJsonLength = int.MaxValue };
            var raw = (Dictionary<string, object>)ser.DeserializeObject(Encoding.UTF8.GetString(hb));
            var map = new Dictionary<string, TensorInfo>(raw.Count);
            foreach (var kv in raw) {
                if (kv.Key == "__metadata__") continue;
                var d = (Dictionary<string, object>)kv.Value; var offs = (object[])d["data_offsets"]; var shObj = (object[])d["shape"];
                long[] sh = new long[shObj.Length]; for (int i = 0; i < sh.Length; i++) sh[i] = Convert.ToInt64(shObj[i]);
                long o0 = Convert.ToInt64(offs[0]), o1 = Convert.ToInt64(offs[1]);
                map[kv.Key] = new TensorInfo { Offset = dataStart + o0, Length = o1 - o0, Shape = sh };
            }
            return map;
        }
    }

    static float[] _hA, _hB, _hC;
    static ulong CudaBuf(int id) { return (id == 0) ? _cdA : (id == 1 ? _cdB : _cdC); }

    static void RunConv3x3(int srcId, int dstId, string wKey, string bKey, Func<string, IntPtr> PtrOf, int Cin, int Cout, int H, int W) {
        if (_useCuda) {
            ulong dSrc = CudaBuf(srcId), dDst = CudaBuf(dstId), dW = _gpuW[wKey], dBi = _gpuW[bKey];
            if (_useCudnn) {
                _dnnSetTD(_dnnXD, 1, 2, 1, Cin, H, W);
                _dnnSetTD(_dnnYD, 1, 2, 1, Cout, H, W);
                _dnnSetFD(_dnnWD, 2, 1, Cout, Cin, 3, 3);
                _dnnSetCD(_dnnCD, 1, 1, 1, 1, 1, 1, 1, 0);
                _dnnSetMath(_dnnCD, 1);
                ulong wsNeed = 0; int algo = 1;
                if (_dnnGetWs(_dnnH, _dnnXD, _dnnWD, _dnnCD, _dnnYD, algo, out wsNeed) != 0 || wsNeed > CUDNN_WS_BYTES) {
                    algo = 0; _dnnGetWs(_dnnH, _dnnXD, _dnnWD, _dnnCD, _dnnYD, algo, out wsNeed);
                }
                float a1 = 1.0f, b0 = 0.0f;
                int st = _dnnConvFwd(_dnnH, (IntPtr)(&a1), _dnnXD, dSrc, _dnnWD, dW, _dnnCD, algo, _cdCudnnWs, wsNeed, (IntPtr)(&b0), _dnnYD, dDst);
                if (st != 0) throw new Exception("cudnnConvolutionForward error: " + st);
                uint uS = (uint)(H * W), uC = (uint)Cout;
                uint n8 = uS * (uC >> 3);
                IntPtr[] bp = new[] { (IntPtr)(&dDst), (IntPtr)(&dBi), (IntPtr)(&uS), (IntPtr)(&uC) };
                int bErr = cuLaunchKernel(_fAddBias, (n8 + 255) / 256, 1, 1, 256, 1, 1, 0, IntPtr.Zero, bp, IntPtr.Zero);
                if (bErr != 0) throw new Exception("add_bias_nhwc_f16 error: " + bErr);
                return;
            }
            uint uCin = (uint)Cin, uCout = (uint)Cout, uH = (uint)H, uW = (uint)W;
            IntPtr[] ps = new[] { (IntPtr)(&dSrc),(IntPtr)(&dW),(IntPtr)(&dBi),(IntPtr)(&dDst),(IntPtr)(&uCin),(IntPtr)(&uCout),(IntPtr)(&uH),(IntPtr)(&uW) };
            uint hw = (uint)(H * W);
            int err = ((Cout & 63) == 0)
                ? cuLaunchKernel(_fConv3Tc64, (hw + 63) / 64, uCout / 64, 1, 128, 1, 1, 0, IntPtr.Zero, ps, IntPtr.Zero)
                : cuLaunchKernel(_fConv3Tc,   (hw + 63) / 64, uCout / 32, 1, 128, 1, 1, 0, IntPtr.Zero, ps, IntPtr.Zero);
            if (err != 0) throw new Exception("conv3x3_nhwc_f16 error: " + err);
            return;
        }
        float* w = (float*)PtrOf(wKey), b = (float*)PtrOf(bKey);
        if (_useGpu) {
            IntPtr dSrc = (srcId == 0) ? _dA : (srcId == 1 ? _dB : _dC);
            IntPtr dDst = (dstId == 0) ? _dA : (dstId == 1 ? _dB : _dC);
            clEnqueueWriteBuffer(_clQueue, _dW, 0, IntPtr.Zero, (IntPtr)((long)Cout * Cin * 9 * 4), (IntPtr)w, 0, null, IntPtr.Zero);
            clEnqueueWriteBuffer(_clQueue, _dBias, 0, IntPtr.Zero, (IntPtr)(Cout * 4), (IntPtr)b, 0, null, IntPtr.Zero);
            clSetKernelArg(_kConv3, 0, (IntPtr)IntPtr.Size, ref dSrc); clSetKernelArg(_kConv3, 1, (IntPtr)IntPtr.Size, ref _dW);
            clSetKernelArg(_kConv3, 2, (IntPtr)IntPtr.Size, ref _dBias); clSetKernelArg(_kConv3, 3, (IntPtr)IntPtr.Size, ref dDst);
            clSetKernelArg(_kConv3, 4, (IntPtr)4, ref Cin); clSetKernelArg(_kConv3, 5, (IntPtr)4, ref Cout);
            clSetKernelArg(_kConv3, 6, (IntPtr)4, ref H); clSetKernelArg(_kConv3, 7, (IntPtr)4, ref W);
            clEnqueueNDRangeKernel(_clQueue, _kConv3, 3, null, new[] { (IntPtr)W, (IntPtr)H, (IntPtr)Cout }, null, 0, null, IntPtr.Zero);
            return;
        }
        float[] src = (srcId == 0) ? _hA : (srcId == 1 ? _hB : _hC);
        float[] dst = (dstId == 0) ? _hA : (dstId == 1 ? _hB : _hC);
        int hwCpu = H * W;
        Parallel.For(0, Cout * H, task => {
            int co = task / H, y = task % H;
            fixed (float* pIn = src, pOut = dst) {
                float bias = b[co]; float* wCo = w + (long)co * Cin * 9; float* oRow = pOut + ((long)co * H + y) * W;
                for (int x = 0; x < W; x++) {
                    float acc = bias;
                    for (int ci = 0; ci < Cin; ci++) {
                        float* inC = pIn + (long)ci * hwCpu; float* wc = wCo + ci * 9;
                        for (int ky = -1; ky <= 1; ky++) { int iy = y + ky; if (iy < 0 || iy >= H) continue;
                            for (int kx = -1; kx <= 1; kx++) { int ix = x + kx; if (ix >= 0 && ix < W) acc += inC[iy * W + ix] * wc[(ky + 1) * 3 + (kx + 1)]; } }
                    }
                    oRow[x] = acc;
                }
            }
        });
    }

    static void RunConv1x1(int srcId, int dstId, string wKey, string bKey, Func<string, IntPtr> PtrOf, int Cin, int Cout, int H, int W, int dstOff = 0) {
        int S = H * W;
        if (_useCuda) {
            ulong dSrc = CudaBuf(srcId), dDst = CudaBuf(dstId), dW = _gpuW[wKey], dBi = _gpuW[bKey];
            uint uCin = (uint)Cin, uCout = (uint)Cout, uS = (uint)S, uOff = (uint)dstOff;
            IntPtr[] ps = new[] { (IntPtr)(&dSrc),(IntPtr)(&dW),(IntPtr)(&dBi),(IntPtr)(&dDst),(IntPtr)(&uCin),(IntPtr)(&uCout),(IntPtr)(&uS),(IntPtr)(&uOff) };
            int err = cuLaunchKernel(_fConv1Tc, (uS + 63) / 64, uCout / 32, 1, 128, 1, 1, 0, IntPtr.Zero, ps, IntPtr.Zero);
            if (err != 0) throw new Exception("conv1x1_nhwc_f16 error: " + err);
            return;
        }
        float* w = (float*)PtrOf(wKey), b = (float*)PtrOf(bKey);
        if (_useGpu) {
            IntPtr dSrc = (srcId == 0) ? _dA : (srcId == 1 ? _dB : _dC);
            IntPtr dDst = (dstId == 0) ? _dA : (dstId == 1 ? _dB : _dC);
            clEnqueueWriteBuffer(_clQueue, _dW, 0, IntPtr.Zero, (IntPtr)((long)Cout * Cin * 4), (IntPtr)w, 0, null, IntPtr.Zero);
            clEnqueueWriteBuffer(_clQueue, _dBias, 0, IntPtr.Zero, (IntPtr)(Cout * 4), (IntPtr)b, 0, null, IntPtr.Zero);
            clSetKernelArg(_kConv1, 0, (IntPtr)IntPtr.Size, ref dSrc); clSetKernelArg(_kConv1, 1, (IntPtr)IntPtr.Size, ref _dW);
            clSetKernelArg(_kConv1, 2, (IntPtr)IntPtr.Size, ref _dBias); clSetKernelArg(_kConv1, 3, (IntPtr)IntPtr.Size, ref dDst);
            clSetKernelArg(_kConv1, 4, (IntPtr)4, ref Cin); clSetKernelArg(_kConv1, 5, (IntPtr)4, ref Cout);
            clSetKernelArg(_kConv1, 6, (IntPtr)4, ref S); clSetKernelArg(_kConv1, 7, (IntPtr)4, ref dstOff);
            clEnqueueNDRangeKernel(_clQueue, _kConv1, 2, null, new[] { (IntPtr)S, (IntPtr)Cout }, null, 0, null, IntPtr.Zero);
            return;
        }
        float[] src = (srcId == 0) ? _hA : (srcId == 1 ? _hB : _hC);
        float[] dst = (dstId == 0) ? _hA : (dstId == 1 ? _hB : _hC);
        Parallel.For(0, Cout, co => {
            fixed (float* pIn = src, pOut = dst) {
                float bias = b[co]; float* wc = w + (long)co * Cin; float* oC = pOut + dstOff + (long)co * S;
                for (int s = 0; s < S; s++) { float acc = bias; for (int ci = 0; ci < Cin; ci++) acc += pIn[(long)ci * S + s] * wc[ci]; oC[s] = acc; }
            }
        });
    }

    static void RunGnSilu(int srcId, int dstId, string nwKey, string nbKey, Func<string, IntPtr> PtrOf, int C, int S, int doSilu) {
        if (_useCuda) {
            ulong dSrc = CudaBuf(srcId), dDst = CudaBuf(dstId), dNw = _gpuW[nwKey], dNb = _gpuW[nbKey], dSt = _cdGnStats;
            uint uC = (uint)C, uS = (uint)S, uSilu = (uint)doSilu;
            uint tot2 = (uS * uC) >> 1;
            uint statBlocks = Math.Min(1024U, (tot2 + 255U) / 256U);
            cuMemsetD8_v2(dSt, 0, 64UL * 4UL);
            cuLaunchKernel(_fGnSum, statBlocks, 1, 1, 256, 1, 1, 0, IntPtr.Zero, new[] { (IntPtr)(&dSrc),(IntPtr)(&dSt),(IntPtr)(&uC),(IntPtr)(&uS) }, IntPtr.Zero);
            cuLaunchKernel(_fGnApply, (tot2 + 255U) / 256U, 1, 1, 256, 1, 1, 0, IntPtr.Zero, new[] { (IntPtr)(&dSrc),(IntPtr)(&dNw),(IntPtr)(&dNb),(IntPtr)(&dSt),(IntPtr)(&dDst),(IntPtr)(&uC),(IntPtr)(&uS),(IntPtr)(&uSilu) }, IntPtr.Zero);
            return;
        }
        float* nw = (float*)PtrOf(nwKey), nb = (float*)PtrOf(nbKey);
        if (_useGpu) {
            IntPtr dSrc = (srcId == 0) ? _dA : (srcId == 1 ? _dB : _dC);
            IntPtr dDst = (dstId == 0) ? _dA : (dstId == 1 ? _dB : _dC);
            clEnqueueWriteBuffer(_clQueue, _dNw, 0, IntPtr.Zero, (IntPtr)(C * 4), (IntPtr)nw, 0, null, IntPtr.Zero);
            clEnqueueWriteBuffer(_clQueue, _dNb, 0, IntPtr.Zero, (IntPtr)(C * 4), (IntPtr)nb, 0, null, IntPtr.Zero);
            clSetKernelArg(_kGnSilu, 0, (IntPtr)IntPtr.Size, ref dSrc); clSetKernelArg(_kGnSilu, 1, (IntPtr)IntPtr.Size, ref _dNw);
            clSetKernelArg(_kGnSilu, 2, (IntPtr)IntPtr.Size, ref _dNb); clSetKernelArg(_kGnSilu, 3, (IntPtr)IntPtr.Size, ref dDst);
            clSetKernelArg(_kGnSilu, 4, (IntPtr)4, ref C); clSetKernelArg(_kGnSilu, 5, (IntPtr)4, ref S); clSetKernelArg(_kGnSilu, 6, (IntPtr)4, ref doSilu);
            clEnqueueNDRangeKernel(_clQueue, _kGnSilu, 1, null, new[] { (IntPtr)(32 * 256) }, new[] { (IntPtr)256 }, 0, null, IntPtr.Zero);
            return;
        }
        float[] src = (srcId == 0) ? _hA : (srcId == 1 ? _hB : _hC);
        float[] dst = (dstId == 0) ? _hA : (dstId == 1 ? _hB : _hC);
        int chPerGrp = C >> 5, grpElems = chPerGrp * S;
        Parallel.For(0, 32, g => {
            long baseOff = (long)g * grpElems; double sum = 0; for (int i = 0; i < grpElems; i++) sum += src[baseOff + i];
            float mean = (float)(sum / grpElems); double vsum = 0;
            for (int i = 0; i < grpElems; i++) { float d = src[baseOff + i] - mean; vsum += d * d; }
            float invStd = 1.0f / (float)Math.Sqrt(vsum / grpElems + 1e-6); int c0 = g * chPerGrp;
            for (int lc = 0; lc < chPerGrp; lc++) {
                float gam = nw[c0 + lc], bet = nb[c0 + lc]; long cOff = baseOff + (long)lc * S;
                for (int s = 0; s < S; s++) { float v = (src[cOff + s] - mean) * invStd * gam + bet; if (doSilu != 0) v = v / (1.0f + (float)Math.Exp(-v)); dst[cOff + s] = v; }
            }
        });
    }

    static void RunAddInPlace(int dstId, int srcId, int count) {
        if (_useCuda) {
            ulong dDst = CudaBuf(dstId), dSrc = CudaBuf(srcId); uint uN8 = (uint)(count >> 3);
            IntPtr[] ps = new[] { (IntPtr)(&dDst),(IntPtr)(&dSrc),(IntPtr)(&uN8) };
            cuLaunchKernel(_fAdd, (uN8 + 255) / 256, 1, 1, 256, 1, 1, 0, IntPtr.Zero, ps, IntPtr.Zero);
            return;
        }
        if (_useGpu) {
            IntPtr dDst = (dstId == 0) ? _dA : (dstId == 1 ? _dB : _dC);
            IntPtr dSrc = (srcId == 0) ? _dA : (srcId == 1 ? _dB : _dC);
            clSetKernelArg(_kAdd, 0, (IntPtr)IntPtr.Size, ref dDst); clSetKernelArg(_kAdd, 1, (IntPtr)IntPtr.Size, ref dSrc); clSetKernelArg(_kAdd, 2, (IntPtr)4, ref count);
            clEnqueueNDRangeKernel(_clQueue, _kAdd, 1, null, new[] { (IntPtr)count }, null, 0, null, IntPtr.Zero);
            return;
        }
        float[] dst = (dstId == 0) ? _hA : (dstId == 1 ? _hB : _hC);
        float[] src = (srcId == 0) ? _hA : (srcId == 1 ? _hB : _hC);
        Parallel.For(0, (count + 4095) / 4096, blk => { int i0 = blk * 4096, i1 = Math.Min(i0 + 4096, count); for (int i = i0; i < i1; i++) dst[i] += src[i]; });
    }

    static void RunCopyBuf(int srcId, int dstId, int count) {
        if (_useCuda) { cuMemcpyDtoD_v2(CudaBuf(dstId), CudaBuf(srcId), (ulong)((long)count * 2L)); return; }
        if (_useGpu) {
            IntPtr dSrc = (srcId == 0) ? _dA : (srcId == 1 ? _dB : _dC);
            IntPtr dDst = (dstId == 0) ? _dA : (dstId == 1 ? _dB : _dC);
            clEnqueueCopyBuffer(_clQueue, dSrc, dDst, IntPtr.Zero, IntPtr.Zero, (IntPtr)((long)count * 4), 0, null, IntPtr.Zero);
            return;
        }
        float[] src = (srcId == 0) ? _hA : (srcId == 1 ? _hB : _hC);
        float[] dst = (dstId == 0) ? _hA : (dstId == 1 ? _hB : _hC);
        Array.Copy(src, 0, dst, 0, count);
    }

    static void RunUpsample2x(int srcId, int dstId, int C, int H, int W) {
        if (_useCuda) {
            ulong dSrc = CudaBuf(srcId), dDst = CudaBuf(dstId); uint uC = (uint)C, uH = (uint)H, uW = (uint)W;
            uint gx = ((uW * 2U * (uC >> 3)) + 255U) / 256U;
            IntPtr[] ps = new[] { (IntPtr)(&dSrc),(IntPtr)(&dDst),(IntPtr)(&uC),(IntPtr)(&uH),(IntPtr)(&uW) };
            cuLaunchKernel(_fUp2x, gx, uH * 2U, 1, 256, 1, 1, 0, IntPtr.Zero, ps, IntPtr.Zero);
            return;
        }
        if (_useGpu) {
            IntPtr dSrc = (srcId == 0) ? _dA : (srcId == 1 ? _dB : _dC);
            IntPtr dDst = (dstId == 0) ? _dA : (dstId == 1 ? _dB : _dC);
            clSetKernelArg(_kUp2x, 0, (IntPtr)IntPtr.Size, ref dSrc); clSetKernelArg(_kUp2x, 1, (IntPtr)IntPtr.Size, ref dDst);
            clSetKernelArg(_kUp2x, 2, (IntPtr)4, ref C); clSetKernelArg(_kUp2x, 3, (IntPtr)4, ref H); clSetKernelArg(_kUp2x, 4, (IntPtr)4, ref W);
            clEnqueueNDRangeKernel(_clQueue, _kUp2x, 3, null, new[] { (IntPtr)(W * 2), (IntPtr)(H * 2), (IntPtr)C }, null, 0, null, IntPtr.Zero);
            return;
        }
        float[] src = (srcId == 0) ? _hA : (srcId == 1 ? _hB : _hC);
        float[] dst = (dstId == 0) ? _hA : (dstId == 1 ? _hB : _hC);
        int H2 = H * 2, W2 = W * 2;
        Parallel.For(0, C, c => {
            for (int y = 0; y < H; y++) for (int x = 0; x < W; x++) {
                float v = src[((long)c * H + y) * W + x]; long d0 = ((long)c * H2 + y * 2) * W2 + x * 2;
                dst[d0] = v; dst[d0+1] = v; dst[d0+W2] = v; dst[d0+W2+1] = v;
            }
        });
    }

    static void SyncGpu() {
        if (_useCuda) cuCtxSynchronize();
        else if (_useGpu) clFinish(_clQueue);
    }

    static void RunResNet(Func<string, IntPtr> PtrOf, string prefix, int Cin, int Cout, int H, int W) {
        int S = H * W;
        RunGnSilu(0, 1, prefix + "norm1.weight", prefix + "norm1.bias", PtrOf, Cin, S, 1);
        RunConv3x3(1, 2, prefix + "conv1.weight", prefix + "conv1.bias", PtrOf, Cin, Cout, H, W);
        RunGnSilu(2, 1, prefix + "norm2.weight", prefix + "norm2.bias", PtrOf, Cout, S, 1);
        RunConv3x3(1, 2, prefix + "conv2.weight", prefix + "conv2.bias", PtrOf, Cout, Cout, H, W);
        if (Cin != Cout) {
            RunConv1x1(0, 1, prefix + "conv_shortcut.weight", prefix + "conv_shortcut.bias", PtrOf, Cin, Cout, H, W);
            RunAddInPlace(1, 2, Cout * S);
            RunCopyBuf(1, 0, Cout * S);
        } else {
            RunAddInPlace(0, 2, Cout * S);
        }
        if (!_useCuda && _useGpu) clFinish(_clQueue);
    }

    static void RunMidAttn(Func<string, IntPtr> PtrOf, int H, int W) {
        int S = H * W; string p = "decoder.mid_block.attentions.0.";
        RunGnSilu(0, 1, p + "group_norm.weight", p + "group_norm.bias", PtrOf, 384, S, 0);
        int plane = 384 * S;
        RunConv1x1(1, 2, p + "to_q.weight", p + "to_q.bias", PtrOf, 384, 384, H, W, 0);
        RunConv1x1(1, 2, p + "to_k.weight", p + "to_k.bias", PtrOf, 384, 384, H, W, plane);
        RunConv1x1(1, 2, p + "to_v.weight", p + "to_v.bias", PtrOf, 384, 384, H, W, 2 * plane);

        if (_useCuda) {
            ulong a0 = _cdC, a1 = _cdB; uint uS = (uint)S;
            IntPtr[] ps = new[] { (IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&uS) };
            int err = cuLaunchKernel(_fMidAttnTc, (uS + 63) / 64, 3, 1, 32, 4, 1, 0, IntPtr.Zero, ps, IntPtr.Zero);
            if (err != 0) throw new Exception("mid_attn_flash_nhwc_f16 error: " + err);
            RunConv1x1(1, 2, p + "to_out.0.weight", p + "to_out.0.bias", PtrOf, 384, 384, H, W, 0);
            RunAddInPlace(0, 2, plane);
            return;
        }
        if (_useGpu) {
            for (int qs = 0; qs < S; qs += 1024) {
                int qc = Math.Min(1024, S - qs); int sA = S, qsA = qs, qcA = qc;
                clSetKernelArg(_kMidAttn, 0, (IntPtr)IntPtr.Size, ref _dC); clSetKernelArg(_kMidAttn, 1, (IntPtr)IntPtr.Size, ref _dB);
                clSetKernelArg(_kMidAttn, 2, (IntPtr)4, ref sA); clSetKernelArg(_kMidAttn, 3, (IntPtr)4, ref qsA); clSetKernelArg(_kMidAttn, 4, (IntPtr)4, ref qcA);
                int g0 = ((qc + 3) / 4) * 32;
                clEnqueueNDRangeKernel(_clQueue, _kMidAttn, 2, null, new[] { (IntPtr)g0, (IntPtr)4 }, new[] { (IntPtr)32, (IntPtr)4 }, 0, null, IntPtr.Zero);
            }
            RunConv1x1(1, 2, p + "to_out.0.weight", p + "to_out.0.bias", PtrOf, 384, 384, H, W, 0);
            RunAddInPlace(0, 2, plane); clFinish(_clQueue);
            return;
        }
        Parallel.For(0, S, sq => {
            float[] sc = new float[S]; float mx = float.NegativeInfinity;
            for (int sk = 0; sk < S; sk++) {
                float dot = 0f; for (int c = 0; c < 384; c++) dot += _hC[c * S + sq] * _hC[plane + c * S + sk];
                dot *= 0.051031036f; sc[sk] = dot; if (dot > mx) mx = dot;
            }
            float sum = 0f; for (int sk = 0; sk < S; sk++) { float e = (float)Math.Exp(sc[sk] - mx); sc[sk] = e; sum += e; }
            float inv = 1.0f / sum;
            for (int c = 0; c < 384; c++) { float acc = 0f; int vBase = 2 * plane + c * S; for (int sk = 0; sk < S; sk++) acc += (sc[sk] * inv) * _hC[vBase + sk]; _hB[c * S + sq] = acc; }
        });
        RunConv1x1(1, 2, p + "to_out.0.weight", p + "to_out.0.bias", PtrOf, 384, 384, H, W, 0);
        RunAddInPlace(0, 2, plane);
    }

    static void RunDecoderCore(Func<string, IntPtr> PtrOf, float[] latTile, int th, int tw, bool verbose, bool directBgr, out byte[] bgrOut, out float[] rgbOut) {
        bgrOut = null; rgbOut = null;
        var sw = Stopwatch.StartNew();
        int H = th * 2, W = tw * 2, hwLat = th * tw;
        if (_useCuda) {
            ushort[] unpatch16 = new ushort[H * W * 32];
            for (int c = 0; c < 128; c++) {
                float mean = _cachedBnMean[c], std = _cachedBnStd[c];
                int cOut = c >> 2, py = (c >> 1) & 1, px = c & 1;
                for (int y = 0; y < th; y++) for (int x = 0; x < tw; x++)
                    unpatch16[((y * 2 + py) * W + (x * 2 + px)) * 32 + cOut] = F32ToF16Host(latTile[c * hwLat + y * tw + x] * std + mean);
            }
            fixed (ushort* pU = unpatch16) cuMemcpyHtoD_v2(_cdC, (IntPtr)pU, (ulong)(unpatch16.Length * 2));
        } else {
            float* bnMean = (float*)PtrOf("bn.running_mean"), bnVar = (float*)PtrOf("bn.running_var");
            float[] unpatch = new float[32 * H * W];
            for (int c = 0; c < 128; c++) {
                float mean = bnMean[c], std = (float)Math.Sqrt(bnVar[c] + 1e-4f);
                int cOut = c >> 2, py = (c >> 1) & 1, px = c & 1;
                for (int y = 0; y < th; y++) for (int x = 0; x < tw; x++)
                    unpatch[(cOut * H + (y * 2 + py)) * W + (x * 2 + px)] = latTile[c * hwLat + y * tw + x] * std + mean;
            }
            if (_useGpu) { fixed (float* pU = unpatch) clEnqueueWriteBuffer(_clQueue, _dC, 1, IntPtr.Zero, (IntPtr)(unpatch.Length * 4), (IntPtr)pU, 0, null, IntPtr.Zero); }
            else Array.Copy(unpatch, 0, _hC, 0, unpatch.Length);
        }

        RunConv1x1(2, 1, "post_quant_conv.weight", "post_quant_conv.bias", PtrOf, 32, 32, H, W);
        RunConv3x3(1, 0, "decoder.conv_in.weight", "decoder.conv_in.bias", PtrOf, 32, 384, H, W);

        RunResNet(PtrOf, "decoder.mid_block.resnets.0.", 384, 384, H, W);
        RunMidAttn(PtrOf, H, W);
        RunResNet(PtrOf, "decoder.mid_block.resnets.1.", 384, 384, H, W);

        for (int r = 0; r < 3; r++) RunResNet(PtrOf, "decoder.up_blocks.0.resnets." + r + ".", 384, 384, H, W);
        RunUpsample2x(0, 1, 384, H, W); H *= 2; W *= 2;
        RunConv3x3(1, 0, "decoder.up_blocks.0.upsamplers.0.conv.weight", "decoder.up_blocks.0.upsamplers.0.conv.bias", PtrOf, 384, 384, H, W);

        for (int r = 0; r < 3; r++) RunResNet(PtrOf, "decoder.up_blocks.1.resnets." + r + ".", 384, 384, H, W);
        RunUpsample2x(0, 1, 384, H, W); H *= 2; W *= 2;
        RunConv3x3(1, 0, "decoder.up_blocks.1.upsamplers.0.conv.weight", "decoder.up_blocks.1.upsamplers.0.conv.bias", PtrOf, 384, 384, H, W);

        RunResNet(PtrOf, "decoder.up_blocks.2.resnets.0.", 384, 192, H, W);
        RunResNet(PtrOf, "decoder.up_blocks.2.resnets.1.", 192, 192, H, W);
        RunResNet(PtrOf, "decoder.up_blocks.2.resnets.2.", 192, 192, H, W);
        RunUpsample2x(0, 1, 192, H, W); H *= 2; W *= 2;
        RunConv3x3(1, 0, "decoder.up_blocks.2.upsamplers.0.conv.weight", "decoder.up_blocks.2.upsamplers.0.conv.bias", PtrOf, 192, 192, H, W);

        RunResNet(PtrOf, "decoder.up_blocks.3.resnets.0.", 192, 96, H, W);
        RunResNet(PtrOf, "decoder.up_blocks.3.resnets.1.", 96, 96, H, W);
        RunResNet(PtrOf, "decoder.up_blocks.3.resnets.2.", 96, 96, H, W);
        RunGnSilu(0, 1, "decoder.conv_norm_out.weight", "decoder.conv_norm_out.bias", PtrOf, 96, H * W, 1);

        if (_useCuda) {
            ulong dIn = _cdB, dW = _gpuW["decoder.conv_out.weight"], dBi = _gpuW["decoder.conv_out.bias"];
            uint uH = (uint)H, uW = (uint)W;
            if (directBgr) {
                ulong dOut = _cdBgr;
                cuLaunchKernel(_fConvOutBgr, (uW + 15) / 16, (uH + 15) / 16, 1, 16, 16, 1, 0, IntPtr.Zero,
                    new[] { (IntPtr)(&dIn),(IntPtr)(&dW),(IntPtr)(&dBi),(IntPtr)(&dOut),(IntPtr)(&uH),(IntPtr)(&uW) }, IntPtr.Zero);
                cuCtxSynchronize();
                bgrOut = new byte[H * W * 3];
                fixed (byte* pBgr = bgrOut) cuMemcpyDtoH_v2((IntPtr)pBgr, _cdBgr, (ulong)bgrOut.Length);
            } else {
                ulong dOut = _cdRgb;
                cuLaunchKernel(_fConvOutRgb, (uW + 15) / 16, (uH + 15) / 16, 1, 16, 16, 1, 0, IntPtr.Zero,
                    new[] { (IntPtr)(&dIn),(IntPtr)(&dW),(IntPtr)(&dBi),(IntPtr)(&dOut),(IntPtr)(&uH),(IntPtr)(&uW) }, IntPtr.Zero);
                cuCtxSynchronize();
                rgbOut = new float[3 * H * W];
                fixed (float* pRgb = rgbOut) cuMemcpyDtoH_v2((IntPtr)pRgb, _cdRgb, (ulong)(rgbOut.Length * 4));
            }
            if (verbose) Log("STAGE", string.Format("Full FP16-NHWC Decode [128->3, {0}x{1}] finished in {2:F1} ms", H, W, sw.Elapsed.TotalMilliseconds));
            return;
        }
        RunConv3x3(1, 0, "decoder.conv_out.weight", "decoder.conv_out.bias", PtrOf, 96, 3, H, W);
        SyncGpu();
        rgbOut = new float[3 * H * W];
        if (_useGpu) { fixed (float* pRgb = rgbOut) clEnqueueReadBuffer(_clQueue, _dA, 1, IntPtr.Zero, (IntPtr)(rgbOut.Length * 4), (IntPtr)pRgb, 0, null, IntPtr.Zero); }
        else Array.Copy(_hA, 0, rgbOut, 0, rgbOut.Length);
        if (verbose) Log("STAGE", string.Format("Decode [128->3, {0}x{1}] finished in {2:F1} ms", H, W, sw.Elapsed.TotalMilliseconds));
    }

    static List<int> BuildTileStarts(int total, int tileSize, int overlap) {
        var starts = new List<int>();
        if (total <= tileSize) { starts.Add(0); return starts; }
        int step = Math.Max(1, tileSize - overlap);
        for (int pos = 0; pos < total; pos += step) {
            int s = pos;
            if (s + tileSize >= total) { s = Math.Max(0, total - tileSize); if (starts.Count == 0 || starts[starts.Count - 1] != s) starts.Add(s); break; }
            starts.Add(s);
        }
        return starts;
    }

    static uint[] _crcTable;
    static uint PngCrc32(byte[] buf, int off, int len) {
        if (_crcTable == null) {
            _crcTable = new uint[256];
            for (uint n = 0; n < 256; n++) {
                uint c = n;
                for (int k = 0; k < 8; k++) c = ((c & 1) != 0) ? (0xEDB88320U ^ (c >> 1)) : (c >> 1);
                _crcTable[n] = c;
            }
        }
        uint crc = 0xFFFFFFFFU;
        for (int i = off; i < off + len; i++) crc = _crcTable[(crc ^ buf[i]) & 0xFF] ^ (crc >> 8);
        return crc ^ 0xFFFFFFFFU;
    }

    static void WriteBeU32(byte[] buf, int off, uint v) {
        buf[off] = (byte)(v >> 24); buf[off + 1] = (byte)(v >> 16); buf[off + 2] = (byte)(v >> 8); buf[off + 3] = (byte)v;
    }

    static void WritePngChunk(Stream s, string type, byte[] data, int len) {
        byte[] chunk = new byte[12 + len];
        WriteBeU32(chunk, 0, (uint)len);
        chunk[4] = (byte)type[0]; chunk[5] = (byte)type[1]; chunk[6] = (byte)type[2]; chunk[7] = (byte)type[3];
        if (len > 0) Buffer.BlockCopy(data, 0, chunk, 8, len);
        uint crc = PngCrc32(chunk, 4, 4 + len);
        WriteBeU32(chunk, 8 + len, crc);
        s.Write(chunk, 0, chunk.Length);
    }

    // Ultra-fast 100% standard lossless 24-bit RGB PNG encoder (~25 ms vs 73 ms GDI+!)
    static void SaveFastPng24(string path, byte[] bgr, int width, int height) {
        int rowBytes = width * 3, stride = rowBytes + 1;
        byte[] raw = new byte[height * stride];
        Parallel.For(0, height, y => {
            int sOff = y * rowBytes, dOff = y * stride;
            raw[dOff++] = 0; // Filter 0 (None)
            for (int x = 0; x < width; x++) {
                raw[dOff + 0] = bgr[sOff + 2]; // R
                raw[dOff + 1] = bgr[sOff + 1]; // G
                raw[dOff + 2] = bgr[sOff + 0]; // B
                sOff += 3; dOff += 3;
            }
        });
        uint s1 = 1, s2 = 0;
        for (int i = 0; i < raw.Length; i++) {
            s1 += raw[i]; if (s1 >= 65521U) s1 -= 65521U;
            s2 += s1;     if (s2 >= 65521U) s2 -= 65521U;
        }
        uint adler = (s2 << 16) | s1;
        byte[] zbuf; int zlen;
        using (var ms = new MemoryStream(raw.Length / 2 + 64)) {
            ms.WriteByte(0x78); ms.WriteByte(0x01); // zlib header (fastest)
            using (var ds = new DeflateStream(ms, CompressionLevel.Fastest, true)) ds.Write(raw, 0, raw.Length);
            ms.WriteByte((byte)(adler >> 24)); ms.WriteByte((byte)(adler >> 16)); ms.WriteByte((byte)(adler >> 8)); ms.WriteByte((byte)adler);
            zbuf = ms.GetBuffer(); zlen = (int)ms.Length;
        }
        using (var fs = File.Create(path)) {
            fs.Write(new byte[] { 137, 80, 78, 71, 13, 10, 26, 10 }, 0, 8);
            byte[] ihdr = new byte[13];
            WriteBeU32(ihdr, 0, (uint)width); WriteBeU32(ihdr, 4, (uint)height);
            ihdr[8] = 8; ihdr[9] = 2; ihdr[10] = 0; ihdr[11] = 0; ihdr[12] = 0;
            WritePngChunk(fs, "IHDR", ihdr, 13);
            WritePngChunk(fs, "IDAT", zbuf, zlen);
            WritePngChunk(fs, "IEND", null, 0);
        }
    }

    public static void Run(string workDir, string outImgName) {
        _swAll = Stopwatch.StartNew();
        string envLog = Environment.GetEnvironmentVariable("PIPELINE_LOG");
        bool appendLog = !string.IsNullOrEmpty(envLog);
        string logPath = appendLog ? envLog : Path.Combine(workDir, "pipeline.log");
        _log = new StreamWriter(logPath, appendLog, new UTF8Encoding(false));
        try {
            Log("INIT", "================================================================");
            Log("INIT", "NODE 3: FLUX.2 SMALL VAE DECODER -> PNG (EXTREME v5 cuDNN9-FP16)");
            Log("INIT", "WorkDir : " + workDir);
            Log("INIT", "OutImg  : " + outImgName);
            Log("INIT", "CPU     : " + Environment.ProcessorCount + " logical cores");
            Log("INIT", "================================================================");

            string vaePath = Path.Combine(workDir, "flux2-vae_small.safetensors");
            string latPath = Path.Combine(workDir, "moss_latent.safetensors");
            string pngPath = Path.Combine(workDir, outImgName);
            if (!File.Exists(vaePath)) throw new FileNotFoundException("Missing VAE weights: " + vaePath);
            if (!File.Exists(latPath)) throw new FileNotFoundException("Missing moss_latent.safetensors! Run 02_moss_4step.bat first.");

            long latDS; var latMap = ParseSafetensors(latPath, out latDS);
            TensorInfo lti; if (!latMap.TryGetValue("latent", out lti)) throw new Exception("Invalid moss_latent.safetensors");
            int hLat = (int)lti.Shape[2], wLat = (int)lti.Shape[3];
            float[] latent = new float[128 * hLat * wLat]; byte[] lraw = new byte[latent.Length * 4];
            using (var fs = File.OpenRead(latPath)) { fs.Seek(lti.Offset, SeekOrigin.Begin); int rt = 0; while (rt < lraw.Length) { int n = fs.Read(lraw, rt, lraw.Length - rt); if (n <= 0) break; rt += n; } }
            Buffer.BlockCopy(lraw, 0, latent, 0, lraw.Length);
            int HOut = hLat * 16, WOut = wLat * 16;
            Log("LOAD", string.Format("Loaded moss_latent.safetensors | Shape=[1, 128, {0}, {1}] -> Target PNG: {2}x{3}", hLat, wLat, HOut, WOut));

            Dictionary<string, TensorInfo> tensors; long vaeDS;
            if (_cachedVaeTensors != null && _cachedVaePath == vaePath) {
                tensors = _cachedVaeTensors; vaeDS = _cachedVaeDS;
            } else {
                tensors = ParseSafetensors(vaePath, out vaeDS);
                _cachedVaeTensors = tensors; _cachedVaeDS = vaeDS; _cachedVaePath = vaePath;
                Log("MMAP", string.Format("Parsed {0} tensors from flux2-vae_small.safetensors", tensors.Count));
            }

            _useCuda = InitCuda(hLat, wLat);
            if (!_useCuda) {
                _useGpu = InitOpenCL(hLat, wLat);
                if (!_useGpu) {
                    _tileLat = Math.Min(Math.Max(hLat, wLat), 32);
                    long maxElems = CalcFeatBytes(Math.Min(hLat, _tileLat), Math.Min(wLat, _tileLat)) / 4L;
                    Log("CPU", string.Format("Running on multi-threaded CPU engine ({0} threads | TileLat={1} | RAM={2:F1} MiB x3)",
                        Environment.ProcessorCount, _tileLat, (maxElems * 4.0) / 1048576.0));
                    _hA = new float[maxElems]; _hB = new float[maxElems]; _hC = new float[maxElems];
                }
            }

            byte[] directBgr = null;
            float[] finalRgb = null;
            if (_useCuda && _weightsOnGpu && _tileLat >= hLat && _tileLat >= wLat) {
                // Zero-MMAP hot path! Weights + BN stats already resident on GPU/RAM!
                RunDecoderCore(null, latent, hLat, wLat, true, true, out directBgr, out finalRgb);
            } else {
                using (var fsV = new FileStream(vaePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
                using (var mmf = MemoryMappedFile.CreateFromFile(fsV, null, 0, MemoryMappedFileAccess.Read, null, HandleInheritability.None, false))
                using (var view = mmf.CreateViewAccessor(0, 0, MemoryMappedFileAccess.Read)) {
                    byte* basePtr = null; view.SafeMemoryMappedViewHandle.AcquirePointer(ref basePtr);
                    try {
                        if (_useCuda) UploadVaeWeightsGpu(tensors, basePtr);
                        Func<string, IntPtr> PtrOf = (key) => {
                            TensorInfo ti; if (!tensors.TryGetValue(key, out ti)) throw new Exception("Missing VAE tensor: " + key);
                            return (IntPtr)(basePtr + ti.Offset);
                        };
                        if (_tileLat >= hLat && _tileLat >= wLat) {
                            RunDecoderCore(PtrOf, latent, hLat, wLat, true, _useCuda, out directBgr, out finalRgb);
                        } else {
                            int overlap = Math.Min(4, _tileLat / 4);
                            var yStarts = BuildTileStarts(hLat, _tileLat, overlap);
                            var xStarts = BuildTileStarts(wLat, _tileLat, overlap);
                            Log("TILE", string.Format("Decoding {0}x{1} grid ({2} tiles | tileLat={3}, overlap={4}) with smooth feathering...",
                                yStarts.Count, xStarts.Count, yStarts.Count * xStarts.Count, _tileLat, overlap));
                            finalRgb = new float[3 * HOut * WOut]; float[] wSum = new float[HOut * WOut];
                            int hwFull = hLat * wLat, hwOut = HOut * WOut, featherPx = overlap * 16, tileIdx = 0;
                            foreach (int y0 in yStarts) {
                                int th = Math.Min(_tileLat, hLat - y0);
                                foreach (int x0 in xStarts) {
                                    int tw = Math.Min(_tileLat, wLat - x0); tileIdx++; var swT = Stopwatch.StartNew();
                                    float[] subLat = new float[128 * th * tw]; int hwSub = th * tw;
                                    for (int c = 0; c < 128; c++) for (int y = 0; y < th; y++) Array.Copy(latent, c * hwFull + (y0 + y) * wLat + x0, subLat, c * hwSub + y * tw, tw);
                                    byte[] dummyB; float[] tileRgb;
                                    RunDecoderCore(PtrOf, subLat, th, tw, false, false, out dummyB, out tileRgb);
                                    int pH = th * 16, pW = tw * 16, py0 = y0 * 16, px0 = x0 * 16, pHW = pH * pW;
                                    bool hasTop = (y0 > 0), hasBot = (y0 + th < hLat), hasLft = (x0 > 0), hasRgt = (x0 + tw < wLat);
                                    for (int py = 0; py < pH; py++) {
                                        float wy = 1.0f; if (hasTop && py < featherPx) wy = Math.Min(wy, (py + 0.5f) / featherPx); if (hasBot && py >= pH - featherPx) wy = Math.Min(wy, (pH - 0.5f - py) / featherPx);
                                        int gy = py0 + py;
                                        for (int px = 0; px < pW; px++) {
                                            float wx = 1.0f; if (hasLft && px < featherPx) wx = Math.Min(wx, (px + 0.5f) / featherPx); if (hasRgt && px >= pW - featherPx) wx = Math.Min(wx, (pW - 0.5f - px) / featherPx);
                                            float w = wy * wx; int gIdx = gy * WOut + px0 + px, lIdx = py * pW + px;
                                            wSum[gIdx] += w; finalRgb[gIdx] += w * tileRgb[lIdx]; finalRgb[hwOut + gIdx] += w * tileRgb[pHW + lIdx]; finalRgb[2 * hwOut + gIdx] += w * tileRgb[2 * pHW + lIdx];
                                        }
                                    }
                                    Log("TILE", string.Format("Tile {0}/{1} [lat ({2},{3}) {4}x{5}] decoded in {6:F2}s", tileIdx, yStarts.Count * xStarts.Count, y0, x0, th, tw, swT.Elapsed.TotalSeconds));
                                }
                            }
                            for (int i = 0; i < hwOut; i++) { float invW = wSum[i] > 1e-6f ? (1.0f / wSum[i]) : 1.0f; finalRgb[i] *= invW; finalRgb[hwOut + i] *= invW; finalRgb[2 * hwOut + i] *= invW; }
                        }
                    } finally { view.SafeMemoryMappedViewHandle.ReleasePointer(); }
                }
            }

            if (directBgr != null && Environment.GetEnvironmentVariable("USE_FAST_PNG") == "1") {
                SaveFastPng24(pngPath, directBgr, WOut, HOut);
            } else {
                using (var bmp = new Bitmap(WOut, HOut, PixelFormat.Format24bppRgb)) {
                    var bd = bmp.LockBits(new Rectangle(0, 0, WOut, HOut), ImageLockMode.WriteOnly, PixelFormat.Format24bppRgb);
                    try {
                        byte* scan0 = (byte*)bd.Scan0; int stride = bd.Stride, rowBytes = WOut * 3;
                        if (directBgr != null) {
                            fixed (byte* pSrc = directBgr) {
                                if (stride == rowBytes) Buffer.MemoryCopy(pSrc, scan0, (long)HOut * rowBytes, (long)HOut * rowBytes);
                                else for (int y = 0; y < HOut; y++) Buffer.MemoryCopy(pSrc + (long)y * rowBytes, scan0 + (long)y * stride, rowBytes, rowBytes);
                            }
                        } else {
                            int hw = HOut * WOut;
                            for (int y = 0; y < HOut; y++) {
                                byte* row = scan0 + y * stride;
                                for (int x = 0; x < WOut; x++) {
                                    int idx = y * WOut + x;
                                    float r = finalRgb[idx], g = finalRgb[hw + idx], b = finalRgb[2 * hw + idx];
                                    r = (r < -1f ? -1f : (r > 1f ? 1f : r)) * 0.5f + 0.5f;
                                    g = (g < -1f ? -1f : (g > 1f ? 1f : g)) * 0.5f + 0.5f;
                                    b = (b < -1f ? -1f : (b > 1f ? 1f : b)) * 0.5f + 0.5f;
                                    row[x * 3 + 0] = (byte)Math.Round(b * 255.0f);
                                    row[x * 3 + 1] = (byte)Math.Round(g * 255.0f);
                                    row[x * 3 + 2] = (byte)Math.Round(r * 255.0f);
                                }
                            }
                        }
                    } finally { bmp.UnlockBits(bd); }
                    bmp.Save(pngPath, ImageFormat.Png);
                }
            }
            Log("DONE", string.Format("Saved {0} ({1}x{2} RGB PNG | {3:N0} bytes | Elapsed={4:F2}s)", outImgName, WOut, HOut, new FileInfo(pngPath).Length, _swAll.Elapsed.TotalSeconds));
        } finally {
            if (!_cudaPersistent) ReleaseCuda();
            ReleaseOpenCL();
            if (_log != null) { _log.Close(); _log = null; }
        }
    }
}
'@

$cp = New-Object System.CodeDom.Compiler.CompilerParameters
$cp.GenerateInMemory = $true
$cp.CompilerOptions = "/unsafe /optimize+"
[void]$cp.ReferencedAssemblies.Add("System.dll")
[void]$cp.ReferencedAssemblies.Add("System.Core.dll")
[void]$cp.ReferencedAssemblies.Add("System.Drawing.dll")
[void]$cp.ReferencedAssemblies.Add("System.Web.Extensions.dll")
Add-Type -TypeDefinition $csCode -CompilerParameters $cp
[VaeNodeEngine]::Run($PWD.Path, $OutImg)
