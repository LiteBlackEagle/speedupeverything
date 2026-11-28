@echo off
chcp 65001 >nul
setlocal
cd /d "%~dp0"
title [NODE 2/3] MOSS-IMAGE-SFT 5B INT8 4-STEP DIFFUSION (1024x1024)

set "H_LAT=%~1"
set "W_LAT=%~2"
set "STEPS=%~3"
set "SEED=%~4"
if "%H_LAT%"=="" set "H_LAT=64"
if "%W_LAT%"=="" set "W_LAT=64"
if "%STEPS%"=="" set "STEPS=4"
if "%SEED%"=="" set "SEED=random"

powershell -NoProfile -ExecutionPolicy Bypass -Command "$lines=[IO.File]::ReadAllLines('%~f0'); $idx=[Array]::IndexOf($lines,'::PS_NODE_START::'); $code=($lines[($idx+1)..($lines.Length-1)] -join [Environment]::NewLine); & ([ScriptBlock]::Create($code)) -HLat ([int]$env:H_LAT) -WLat ([int]$env:W_LAT) -Steps ([int]$env:STEPS) -SeedStr $env:SEED"
exit /b %errorlevel%

::PS_NODE_START::
param(
    [int]$HLat = 64,
    [int]$WLat = 64,
    [int]$Steps = 4,
    [string]$SeedStr = "random"
)
$ErrorActionPreference = 'Stop'

$csCode = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.MemoryMappedFiles;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;

public unsafe class MossNodeEngine {
    static StreamWriter _log;
    static Stopwatch _swAll;

    static void Log(string tag, string msg) {
        string line = string.Format("[{0:000.000}s][MOSS][{1,-5}] {2}", _swAll.Elapsed.TotalSeconds, tag, msg);
        Console.WriteLine(line);
        if (_log != null) { _log.WriteLine(line); _log.Flush(); }
    }

    // ==================== TIER 0/1: CUDA DRIVER (nvcuda.dll) + AUTO cuBLAS INT8 IMMA (EXTREME v4) ====================
    // - Tier 0: Auto-detected cublas64_13/12.dll INT8 IMMA (124-140 TOPS, ~7.4 ms/layer) with fused INT32->FP32 epilogues
    // - Tier 1: Built-in Pure PTX 128x128x64 INT8 IMMA (20 KB smem, 2 blocks/SM) automatic fallback
    // - FlashAttention-2 v4: cp.async.cg + ldmatrix.x4 + ldmatrix.x4.trans (zero V transpose, 5.98 ms/layer!)
    // - 256-thread Warp-Shuffle FWHT256 (shfl.sync.bfly len=1,4 + 2 barriers/block)
    // - Persistent VRAM residency (PERSIST_VRAM=1) + cached text_embedder + zero mid-step CPU stalls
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
    [DllImport("nvcuda.dll")] static extern int cuMemsetD8_v2(ulong dptr, byte val, ulong bytes);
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
    [DllImport("nvcuda.dll")] static extern int cuStreamWaitEvent(IntPtr stream, IntPtr ev, uint flags);
    [DllImport("nvcuda.dll")] static extern int cuLaunchKernel(IntPtr f, uint gx, uint gy, uint gz, uint bx, uint by, uint bz, uint shmem, IntPtr stream, IntPtr[] kparams, IntPtr extra);

    static bool _useCuda = false, _useCublas = false, _useSage = true, _cudaPersistent = false, _staticWeightsUploaded = false, _txtWeightsOnGpu = false;
    static int _persistCapTok = 0, _persistImg = 0, _cuDev = -1;
    static IntPtr _cuCtx, _cuMod, _cuStreamComp, _cuStreamCopy;
    static IntPtr _cbHandle;
    static D_CbDestroy _cbDestroy;
    static D_CbGemmEx _cbGemmEx;
    static string _cbDllName = "";
    static IntPtr _fI8GemmTc, _fRmsNorm, _fRmsFwhtQ, _fFwhtQ, _fSituFwhtQ, _fQkRopeF16, _fQkRopeSage, _fSdpaF16, _fSdpaSage, _fResGate, _fBf16Lin, _fBf16Fast;
    static ulong _cdX, _cdY, _cdXi8, _cdXsc, _cdWork, _cdRope, _cdMod, _cdSmall, _cdHead, _cdLat, _cdVel, _cdAuxW, _cdTxtWSlab, _cdSharedArena;
    static bool _ownsSharedArena = false;
    const ulong SHARED_ARENA_BYTES = 960UL << 20; // Shared between MOSS activations (~410 MiB) and VAE FP16-NHWC (384+384+192 = 960 MiB)!
    static Dictionary<string, ulong> _gpuTxtW = new Dictionary<string, ulong>();
    static MemoryMappedFile _persMmf = null;
    static MemoryMappedViewAccessor _persView = null;
    static byte* _persBase = null;
    static string _persMmfPath = null;
    static ulong[] _cdWSlot = new ulong[2];
    static IntPtr[] _hPinW = new IntPtr[2];
    static IntPtr[] _evCopyDone = new IntPtr[2];
    static IntPtr[] _evCompDone = new IntPtr[2];
    static ulong[] _cdLayerW = new ulong[42];
    static bool[] _layerCached = new bool[42];
    static IntPtr[] _hPinTail = new IntPtr[42];
    static bool[] _tailPacked = new bool[42];
    static int _maxCachedLayers = 0;
    static string _cachedTxtSig = null;
    static float[] _cachedXTxt = null;
    static int _cachedTxtN = 0;
    static Dictionary<string, TensorInfo> _cachedMossTensors = null;
    static long _cachedMossDataStart = 0;
    static string _cachedMossPath = null;

    const long L_OFF_QKV = 0L, L_SZ_QKV = 9216L * 3072L;
    const long L_OFF_O   = L_OFF_QKV + L_SZ_QKV, L_SZ_O = 3072L * 3072L;
    const long L_OFF_UP  = L_OFF_O + L_SZ_O, L_SZ_UP = 16384L * 3072L;
    const long L_OFF_DN  = L_OFF_UP + L_SZ_UP, L_SZ_DN = 3072L * 8192L;
    const long L_SZ_TOT  = L_OFF_DN + L_SZ_DN; // 113,246,208 B

    const long S_OFF_N1   = 0L, S_OFF_N2 = 6144L, S_OFF_QN = 12288L, S_OFF_KN = 12544L;
    const long S_OFF_SQKV = 12800L, S_OFF_SO = 49664L, S_OFF_SUP = 61952L, S_OFF_SDN = 127488L;
    const long S_STRIDE   = 139776L;

    const long A_OFF_VEW = 0L, A_OFF_VEB = 786432L, A_OFF_FNW = 792576L, A_OFF_FLW = 798720L, A_SZ_TOT = 1585152L;

    static string BuildMossPtx() {
        var sb = new StringBuilder(65536);
        sb.AppendLine(".version 7.5");
        sb.AppendLine(".target sm_80");
        sb.AppendLine(".address_size 64\n");

        // 1. int8_gemm_tc (Tier-1 Fallback): Fast 20 KB smem 128x128x64 INT8 IMMA (2 blocks/SM = ~72 TOPS when cuBLAS unavailable)
        sb.AppendLine(@".visible .entry int8_gemm_tc(
    .param .u64 pX, .param .u64 pXSC, .param .u64 pW, .param .u64 pWSC, .param .u64 pOUT,
    .param .u32 pN, .param .u32 pK, .param .u32 pO
) {
    .shared .align 16 .b8 sA[10240]; // 128 * 80
    .shared .align 16 .b8 sB[10240]; // 128 * 80
    .reg .pred %p0, %p1, %pLoop;
    .reg .u64 %X, %XSC, %W, %WSC, %OUT, %sA0, %sB0, %gA0, %gA1, %gB0, %gB1, %gAddr, %sAddr, %u64a, %u64b;
    .reg .u32 %N, %K, %O, %rtid, %wid, %lane, %g, %t, %wM, %wN, %bM, %bN;
    .reg .u32 %lRow0, %lRow1, %lCol, %gRow0, %gRow1, %kt, %sRow, %sCol, %tmp, %tmp2;
    .reg .u32 %sA32, %sB32, %dstA0, %dstA1, %dstB0, %dstB1;
    .reg .b32 %a00, %a01, %a02, %a03, %a10, %a11, %a12, %a13, %b0, %b1;
    .reg .f32 %xsc0, %xsc1, %wsc0, %wsc1, %f0, %f1;");
        for (int m = 0; m < 2; m++)
            for (int n = 0; n < 8; n++)
                sb.AppendFormat("    .reg .s32 %c{0}{1}_0, %c{0}{1}_1, %c{0}{1}_2, %c{0}{1}_3;\n", m, n);
        sb.AppendLine(@"    ld.param.u64 %X, [pX]; ld.param.u64 %XSC, [pXSC];
    ld.param.u64 %W, [pW]; ld.param.u64 %WSC, [pWSC]; ld.param.u64 %OUT, [pOUT];
    ld.param.u32 %N, [pN]; ld.param.u32 %K, [pK]; ld.param.u32 %O, [pO];
    mov.u32 %rtid, %tid.x; shr.u32 %wid, %rtid, 5; and.b32 %lane, %rtid, 31;
    shr.u32 %g, %lane, 2; and.b32 %t, %lane, 3;
    shr.u32 %wM, %wid, 1; and.b32 %wN, %wid, 1;
    mov.u32 %tmp, %ctaid.x; shl.b32 %bN, %tmp, 7;
    mov.u32 %tmp, %ctaid.y; shl.b32 %bM, %tmp, 7;
    mov.u64 %sA0, sA; mov.u64 %sB0, sB;
    cvt.u32.u64 %sA32, %sA0; cvt.u32.u64 %sB32, %sB0;
    shr.u32 %lRow0, %rtid, 2; add.u32 %lRow1, %lRow0, 64;
    and.b32 %tmp, %rtid, 3; shl.b32 %lCol, %tmp, 4;

    add.u32 %gRow0, %bM, %lRow0; mul.wide.u32 %u64a, %gRow0, %K; cvt.u64.u32 %u64b, %lCol; add.u64 %gA0, %X, %u64a; add.u64 %gA0, %gA0, %u64b;
    add.u32 %gRow1, %bM, %lRow1; mul.wide.u32 %u64a, %gRow1, %K; add.u64 %gA1, %X, %u64a; add.u64 %gA1, %gA1, %u64b;
    add.u32 %gRow0, %bN, %lRow0; mul.wide.u32 %u64a, %gRow0, %K; add.u64 %gB0, %W, %u64a; add.u64 %gB0, %gB0, %u64b;
    add.u32 %gRow1, %bN, %lRow1; mul.wide.u32 %u64a, %gRow1, %K; add.u64 %gB1, %W, %u64a; add.u64 %gB1, %gB1, %u64b;

    mad.lo.u32 %tmp, %lRow0, 80, %lCol; add.u32 %dstA0, %sA32, %tmp; add.u32 %dstB0, %sB32, %tmp;
    mad.lo.u32 %tmp, %lRow1, 80, %lCol; add.u32 %dstA1, %sA32, %tmp; add.u32 %dstB1, %sB32, %tmp;");
        for (int m = 0; m < 2; m++)
            for (int n = 0; n < 8; n++)
                sb.AppendFormat("    mov.s32 %c{0}{1}_0,0; mov.s32 %c{0}{1}_1,0; mov.s32 %c{0}{1}_2,0; mov.s32 %c{0}{1}_3,0;\n", m, n);
        sb.AppendLine(@"    mov.u32 %kt, 0;
L_KLOOP:
    cp.async.cg.shared.global [%dstA0], [%gA0], 16;
    cp.async.cg.shared.global [%dstA1], [%gA1], 16;
    cp.async.cg.shared.global [%dstB0], [%gB0], 16;
    cp.async.cg.shared.global [%dstB1], [%gB1], 16;
    cp.async.commit_group;
    cp.async.wait_group 0;
    bar.sync 0;");
        for (int ks = 0; ks < 64; ks += 32) {
            sb.AppendFormat("    shl.b32 %tmp, %t, 2; add.u32 %sCol, %tmp, {0};\n", ks);
            sb.AppendLine("    shl.b32 %sRow, %wM, 5; add.u32 %sRow, %sRow, %g;");
            sb.AppendLine("    mad.lo.u32 %tmp, %sRow, 80, %sCol; cvt.u64.u32 %u64a, %tmp; add.u64 %sAddr, %sA0, %u64a;");
            sb.AppendLine("    ld.shared.b32 %a00, [%sAddr]; ld.shared.b32 %a02, [%sAddr+16]; ld.shared.b32 %a01, [%sAddr+640]; ld.shared.b32 %a03, [%sAddr+656];");
            sb.AppendLine("    ld.shared.b32 %a10, [%sAddr+1280]; ld.shared.b32 %a12, [%sAddr+1296]; ld.shared.b32 %a11, [%sAddr+1920]; ld.shared.b32 %a13, [%sAddr+1936];");
            sb.AppendLine("    shl.b32 %sRow, %wN, 6; add.u32 %sRow, %sRow, %g;");
            sb.AppendLine("    mad.lo.u32 %tmp, %sRow, 80, %sCol; cvt.u64.u32 %u64a, %tmp; add.u64 %sAddr, %sB0, %u64a;");
            for (int n = 0; n < 8; n++) {
                sb.AppendFormat("    ld.shared.b32 %b0, [%sAddr+{0}]; ld.shared.b32 %b1, [%sAddr+{1}];\n", n * 640, n * 640 + 16);
                sb.AppendFormat("    mma.sync.aligned.m16n8k32.row.col.s32.s8.s8.s32 {{%c0{0}_0,%c0{0}_1,%c0{0}_2,%c0{0}_3}},{{%a00,%a01,%a02,%a03}},{{%b0,%b1}},{{%c0{0}_0,%c0{0}_1,%c0{0}_2,%c0{0}_3}};\n", n);
                sb.AppendFormat("    mma.sync.aligned.m16n8k32.row.col.s32.s8.s8.s32 {{%c1{0}_0,%c1{0}_1,%c1{0}_2,%c1{0}_3}},{{%a10,%a11,%a12,%a13}},{{%b0,%b1}},{{%c1{0}_0,%c1{0}_1,%c1{0}_2,%c1{0}_3}};\n", n);
            }
        }
        sb.AppendLine(@"    bar.sync 0;
    add.u64 %gA0, %gA0, 64; add.u64 %gA1, %gA1, 64; add.u64 %gB0, %gB0, 64; add.u64 %gB1, %gB1, 64;
    add.u32 %kt, %kt, 64; setp.lt.u32 %pLoop, %kt, %K; @%pLoop bra L_KLOOP;");
        for (int m = 0; m < 2; m++) {
            sb.AppendFormat("    shl.b32 %tmp, %wM, 5; add.u32 %gRow0, %bM, %tmp; add.u32 %gRow0, %gRow0, %g; add.u32 %gRow0, %gRow0, {0};\n", m * 16);
            sb.AppendLine("    add.u32 %gRow1, %gRow0, 8; setp.lt.u32 %p0, %gRow0, %N; setp.lt.u32 %p1, %gRow1, %N;");
            sb.AppendLine("    mov.f32 %xsc0, 0f00000000; mov.f32 %xsc1, 0f00000000;");
            sb.AppendFormat("    @!%p0 bra L_EX0_{0}; mul.wide.u32 %u64a, %gRow0, 4; add.u64 %gAddr, %XSC, %u64a; ld.global.f32 %xsc0, [%gAddr];\nL_EX0_{0}:\n", m);
            sb.AppendFormat("    @!%p1 bra L_EX1_{0}; mul.wide.u32 %u64a, %gRow1, 4; add.u64 %gAddr, %XSC, %u64a; ld.global.f32 %xsc1, [%gAddr];\nL_EX1_{0}:\n", m);
            for (int n = 0; n < 8; n++) {
                sb.AppendFormat("    shl.b32 %tmp, %wN, 6; add.u32 %tmp, %bN, %tmp; shl.b32 %tmp2, %t, 1; add.u32 %tmp, %tmp, %tmp2; add.u32 %tmp, %tmp, {0};\n", n * 8);
                sb.AppendLine("    mul.wide.u32 %u64a, %tmp, 4; add.u64 %gAddr, %WSC, %u64a; ld.global.f32 %wsc0, [%gAddr]; ld.global.f32 %wsc1, [%gAddr+4];");
                sb.AppendFormat("    @!%p0 bra L_ST0_{0}_{1};\n", m, n);
                sb.AppendLine("    mul.wide.u32 %u64a, %gRow0, %O; cvt.u64.u32 %u64b, %tmp; add.u64 %u64a, %u64a, %u64b; shl.b64 %u64a, %u64a, 2; add.u64 %gAddr, %OUT, %u64a;");
                sb.AppendFormat("    cvt.rn.f32.s32 %f0, %c{0}{1}_0; mul.f32 %f0, %f0, %xsc0; mul.f32 %f0, %f0, %wsc0; st.global.f32 [%gAddr], %f0;\n", m, n);
                sb.AppendFormat("    cvt.rn.f32.s32 %f1, %c{0}{1}_1; mul.f32 %f1, %f1, %xsc0; mul.f32 %f1, %f1, %wsc1; st.global.f32 [%gAddr+4], %f1;\n", m, n);
                sb.AppendFormat("L_ST0_{0}_{1}:\n", m, n);
                sb.AppendFormat("    @!%p1 bra L_ST1_{0}_{1};\n", m, n);
                sb.AppendLine("    mul.wide.u32 %u64a, %gRow1, %O; cvt.u64.u32 %u64b, %tmp; add.u64 %u64a, %u64a, %u64b; shl.b64 %u64a, %u64a, 2; add.u64 %gAddr, %OUT, %u64a;");
                sb.AppendFormat("    cvt.rn.f32.s32 %f0, %c{0}{1}_2; mul.f32 %f0, %f0, %xsc1; mul.f32 %f0, %f0, %wsc0; st.global.f32 [%gAddr], %f0;\n", m, n);
                sb.AppendFormat("    cvt.rn.f32.s32 %f1, %c{0}{1}_3; mul.f32 %f1, %f1, %xsc1; mul.f32 %f1, %f1, %wsc1; st.global.f32 [%gAddr+4], %f1;\n", m, n);
                sb.AppendFormat("L_ST1_{0}_{1}:\n", m, n);
            }
        }
        sb.AppendLine("    ret;\n}\n");

        // Helper for 256-thread Warp-Shuffle FWHT256 (0 barriers for len=1,4; 100% threads active for len=16,64!)
        string warpFwht256Body = @"    // Stage 0 (len=1) in registers via shfl.sync.bfly
    shfl.sync.bfly.b32 %t1, %v, 1, 31, 0xffffffff;
    shfl.sync.bfly.b32 %t2, %v, 2, 31, 0xffffffff;
    shfl.sync.bfly.b32 %t3, %v, 3, 31, 0xffffffff;
    add.f32 %sum, %v, %t1; add.f32 %t1, %t2, %t3; add.f32 %sum, %sum, %t1;
    fma.rn.f32 %v, %t3, 0fC0000000, %sum;
    // Stage 1 (len=4) in registers via shfl.sync.bfly
    shfl.sync.bfly.b32 %t1, %v, 4, 31, 0xffffffff;
    shfl.sync.bfly.b32 %t2, %v, 8, 31, 0xffffffff;
    shfl.sync.bfly.b32 %t3, %v, 12, 31, 0xffffffff;
    add.f32 %sum, %v, %t1; add.f32 %t1, %t2, %t3; add.f32 %sum, %sum, %t1;
    fma.rn.f32 %v, %t3, 0fC0000000, %sum;
    // Stage 2 (len=16) in sBuf (all 256 threads active!)
    mul.wide.u32 %u64a, %rtid, 4; add.u64 %addr, %sb0, %u64a; st.shared.f32 [%addr], %v; bar.sync 0;
    and.b32 %base, %rtid, 0xCF; mul.wide.u32 %u64a, %base, 4; add.u64 %addr, %sb0, %u64a;
    ld.shared.f32 %a0, [%addr]; ld.shared.f32 %a1, [%addr+64]; ld.shared.f32 %a2, [%addr+128]; ld.shared.f32 %a3, [%addr+192];
    xor.b32 %tmp, %rtid, 48; mul.wide.u32 %u64a, %tmp, 4; add.u64 %addr, %sb0, %u64a; ld.shared.f32 %t3, [%addr];
    add.f32 %sum, %a0, %a1; add.f32 %t1, %a2, %a3; add.f32 %sum, %sum, %t1;
    fma.rn.f32 %v, %t3, 0fC0000000, %sum;
    bar.sync 0;
    mul.wide.u32 %u64a, %rtid, 4; add.u64 %addr, %sb0, %u64a; st.shared.f32 [%addr], %v; bar.sync 0;
    // Stage 3 (len=64) in sBuf -> direct register result * 0.0625!
    and.b32 %base, %rtid, 63; mul.wide.u32 %u64a, %base, 4; add.u64 %addr, %sb0, %u64a;
    ld.shared.f32 %a0, [%addr]; ld.shared.f32 %a1, [%addr+256]; ld.shared.f32 %a2, [%addr+512]; ld.shared.f32 %a3, [%addr+768];
    xor.b32 %tmp, %rtid, 192; mul.wide.u32 %u64a, %tmp, 4; add.u64 %addr, %sb0, %u64a; ld.shared.f32 %t3, [%addr];
    add.f32 %sum, %a0, %a1; add.f32 %t1, %a2, %a3; add.f32 %sum, %sum, %t1;
    fma.rn.f32 %v, %t3, 0fC0000000, %sum;
    mul.f32 %v, %v, 0f3D800000;
    bar.sync 0;";

        // 2. FUSED rmsnorm_fwht256_quant_i8 v4: Warp-Shuffle FWHT256 + Warp-Shuffle reductions!
        sb.AppendLine(@".visible .entry rmsnorm_fwht256_quant_i8(
    .param .u64 pX, .param .u64 pNW, .param .u64 pMod, .param .u32 pShOff, .param .u32 pScOff,
    .param .u64 pXI8, .param .u64 pXSC
) {
    .shared .align 4 .f32 sBuf[256];
    .shared .align 4 .f32 sRot[3072];
    .reg .pred %p0;
    .reg .u64 %X, %NW, %MOD, %XI8, %XSC, %sb0, %sr0, %addr, %u64a, %u64b;
    .reg .u32 %rtid, %wid, %lane, %tok, %shOff, %scOff, %b, %idx, %tmp, %base, %u;
    .reg .s32 %qi;
    .reg .f32 %ss, %v, %inv, %nw, %sh, %sc, %amax, %qsc, %qinv, %t, %t1, %t2, %t3, %a0, %a1, %a2, %a3, %sum;
    ld.param.u64 %X, [pX]; ld.param.u64 %NW, [pNW]; ld.param.u64 %MOD, [pMod];
    ld.param.u32 %shOff, [pShOff]; ld.param.u32 %scOff, [pScOff];
    ld.param.u64 %XI8, [pXI8]; ld.param.u64 %XSC, [pXSC];
    mov.u32 %rtid, %tid.x; shr.u32 %wid, %rtid, 5; and.b32 %lane, %rtid, 31; mov.u32 %tok, %ctaid.x;
    mov.u64 %sb0, sBuf; mov.u64 %sr0, sRot;
    mul.wide.u32 %u64a, %tok, 12288; add.u64 %X, %X, %u64a;

    // Pass 1: Load X into sRot + warp-shuffle sum of squares
    mov.f32 %ss, 0f00000000; mov.u32 %b, 0;
L_RF1:
    shl.b32 %idx, %b, 8; add.u32 %idx, %idx, %rtid;
    mul.wide.u32 %u64a, %idx, 4; add.u64 %addr, %X, %u64a; ld.global.f32 %v, [%addr];
    add.u64 %addr, %sr0, %u64a; st.shared.f32 [%addr], %v;
    fma.rn.f32 %ss, %v, %v, %ss;
    add.u32 %b, %b, 1; setp.lt.u32 %p0, %b, 12; @%p0 bra L_RF1;

    shfl.sync.bfly.b32 %t, %ss, 16, 31, 0xffffffff; add.f32 %ss, %ss, %t;
    shfl.sync.bfly.b32 %t, %ss, 8,  31, 0xffffffff; add.f32 %ss, %ss, %t;
    shfl.sync.bfly.b32 %t, %ss, 4,  31, 0xffffffff; add.f32 %ss, %ss, %t;
    shfl.sync.bfly.b32 %t, %ss, 2,  31, 0xffffffff; add.f32 %ss, %ss, %t;
    shfl.sync.bfly.b32 %t, %ss, 1,  31, 0xffffffff; add.f32 %ss, %ss, %t;
    setp.eq.u32 %p0, %lane, 0; @!%p0 bra L_RF_W1;
    mul.wide.u32 %u64a, %wid, 4; add.u64 %addr, %sb0, %u64a; st.shared.f32 [%addr], %ss;
L_RF_W1:
    bar.sync 0;
    setp.eq.u32 %p0, %wid, 0; @!%p0 bra L_RF_W2;
    mov.f32 %ss, 0f00000000;
    setp.lt.u32 %p0, %lane, 8; @!%p0 bra L_RF_WL;
    mul.wide.u32 %u64a, %lane, 4; add.u64 %addr, %sb0, %u64a; ld.shared.f32 %ss, [%addr];
L_RF_WL:
    shfl.sync.bfly.b32 %t, %ss, 4, 31, 0xffffffff; add.f32 %ss, %ss, %t;
    shfl.sync.bfly.b32 %t, %ss, 2, 31, 0xffffffff; add.f32 %ss, %ss, %t;
    shfl.sync.bfly.b32 %t, %ss, 1, 31, 0xffffffff; add.f32 %ss, %ss, %t;
    setp.eq.u32 %p0, %lane, 0; @%p0 st.shared.f32 [%sb0], %ss;
L_RF_W2:
    bar.sync 0;
    ld.shared.f32 %ss, [%sb0]; div.rn.f32 %ss, %ss, 0f45400000; add.f32 %ss, %ss, 0f358637BD; rsqrt.approx.f32 %inv, %ss;
    bar.sync 0;

    // Pass 2: Norm+Mod + Warp-Shuffle FWHT256 -> sRot + amax
    mov.f32 %amax, 0f00000000; mov.u32 %b, 0;
L_RF_BLK:
    shl.b32 %idx, %b, 8; add.u32 %idx, %idx, %rtid;
    mul.wide.u32 %u64a, %idx, 4; add.u64 %addr, %sr0, %u64a; ld.shared.f32 %v, [%addr];
    mul.wide.u32 %u64a, %idx, 2; add.u64 %addr, %NW, %u64a; ld.global.nc.u16 %u, [%addr]; shl.b32 %u, %u, 16; mov.b32 %nw, %u;
    add.u32 %tmp, %shOff, %idx; mul.wide.u32 %u64a, %tmp, 4; add.u64 %addr, %MOD, %u64a; ld.global.nc.f32 %sh, [%addr];
    add.u32 %tmp, %scOff, %idx; mul.wide.u32 %u64a, %tmp, 4; add.u64 %addr, %MOD, %u64a; ld.global.nc.f32 %sc, [%addr];
    add.f32 %sc, %sc, 0f3F800000; mul.f32 %v, %v, %inv; mul.f32 %v, %v, %nw; fma.rn.f32 %v, %v, %sc, %sh;");
        sb.AppendLine(warpFwht256Body);
        sb.AppendLine(@"    mul.wide.u32 %u64a, %idx, 4; add.u64 %addr, %sr0, %u64a; st.shared.f32 [%addr], %v;
    abs.f32 %t, %v; max.f32 %amax, %amax, %t;
    add.u32 %b, %b, 1; setp.lt.u32 %p0, %b, 12; @%p0 bra L_RF_BLK;

    shfl.sync.bfly.b32 %t, %amax, 16, 31, 0xffffffff; max.f32 %amax, %amax, %t;
    shfl.sync.bfly.b32 %t, %amax, 8,  31, 0xffffffff; max.f32 %amax, %amax, %t;
    shfl.sync.bfly.b32 %t, %amax, 4,  31, 0xffffffff; max.f32 %amax, %amax, %t;
    shfl.sync.bfly.b32 %t, %amax, 2,  31, 0xffffffff; max.f32 %amax, %amax, %t;
    shfl.sync.bfly.b32 %t, %amax, 1,  31, 0xffffffff; max.f32 %amax, %amax, %t;
    setp.eq.u32 %p0, %lane, 0; @!%p0 bra L_RF_M1;
    mul.wide.u32 %u64a, %wid, 4; add.u64 %addr, %sb0, %u64a; st.shared.f32 [%addr], %amax;
L_RF_M1:
    bar.sync 0;
    setp.eq.u32 %p0, %wid, 0; @!%p0 bra L_RF_M2;
    mov.f32 %amax, 0f00000000;
    setp.lt.u32 %p0, %lane, 8; @!%p0 bra L_RF_ML;
    mul.wide.u32 %u64a, %lane, 4; add.u64 %addr, %sb0, %u64a; ld.shared.f32 %amax, [%addr];
L_RF_ML:
    shfl.sync.bfly.b32 %t, %amax, 4, 31, 0xffffffff; max.f32 %amax, %amax, %t;
    shfl.sync.bfly.b32 %t, %amax, 2, 31, 0xffffffff; max.f32 %amax, %amax, %t;
    shfl.sync.bfly.b32 %t, %amax, 1, 31, 0xffffffff; max.f32 %amax, %amax, %t;
    setp.eq.u32 %p0, %lane, 0; @%p0 st.shared.f32 [%sb0], %amax;
L_RF_M2:
    bar.sync 0;
    ld.shared.f32 %amax, [%sb0]; max.f32 %amax, %amax, 0f358637BD;
    div.rn.f32 %qsc, %amax, 0f42FE0000; div.rn.f32 %qinv, 0f42FE0000, %amax;
    setp.eq.u32 %p0, %rtid, 0; @!%p0 bra L_RF_Q;
    mul.wide.u32 %u64a, %tok, 4; add.u64 %addr, %XSC, %u64a; st.global.f32 [%addr], %qsc;
L_RF_Q:
    mov.u32 %b, 0;
L_RF_QL:
    shl.b32 %idx, %b, 8; add.u32 %idx, %idx, %rtid;
    mul.wide.u32 %u64a, %idx, 4; add.u64 %addr, %sr0, %u64a; ld.shared.f32 %v, [%addr];
    mul.f32 %v, %v, %qinv; max.f32 %v, %v, 0fC2FE0000; min.f32 %v, %v, 0f42FE0000; cvt.rni.s32.f32 %qi, %v;
    mul.wide.u32 %u64a, %tok, 3072; cvt.u64.u32 %u64b, %idx; add.u64 %u64a, %u64a, %u64b; add.u64 %addr, %XI8, %u64a;
    st.global.s8 [%addr], %qi;
    add.u32 %b, %b, 1; setp.lt.u32 %p0, %b, 12; @%p0 bra L_RF_QL;
    ret;
}
");

        // 3. Standalone moss_rmsnorm_mod (for final_norm_video)
        sb.AppendLine(@".visible .entry moss_rmsnorm_mod(
    .param .u64 pX, .param .u64 pY, .param .u64 pNW, .param .u64 pMod, .param .u32 pShOff, .param .u32 pScOff
) {
    .shared .align 4 .f32 sm[256];
    .reg .pred %p0; .reg .u64 %X, %Y, %NW, %MOD, %sm0, %addr, %u64a; .reg .u32 %rtid, %tok, %i, %shOff, %scOff, %u, %st, %tmp; .reg .f32 %ss, %v, %inv, %nw, %sh, %sc;
    ld.param.u64 %X, [pX]; ld.param.u64 %Y, [pY]; ld.param.u64 %NW, [pNW]; ld.param.u64 %MOD, [pMod]; ld.param.u32 %shOff, [pShOff]; ld.param.u32 %scOff, [pScOff];
    mov.u32 %rtid, %tid.x; mov.u32 %tok, %ctaid.x; mov.u64 %sm0, sm;
    mul.wide.u32 %u64a, %tok, 12288; add.u64 %X, %X, %u64a; add.u64 %Y, %Y, %u64a;
    mov.f32 %ss, 0f00000000; mov.u32 %i, %rtid;
L_RN1:
    mul.wide.u32 %u64a, %i, 4; add.u64 %addr, %X, %u64a; ld.global.f32 %v, [%addr]; fma.rn.f32 %ss, %v, %v, %ss;
    add.u32 %i, %i, 256; setp.lt.u32 %p0, %i, 3072; @%p0 bra L_RN1;
    mul.wide.u32 %u64a, %rtid, 4; add.u64 %addr, %sm0, %u64a; st.shared.f32 [%addr], %ss; bar.sync 0; mov.u32 %st, 128;
L_RN_RED:
    setp.lt.u32 %p0, %rtid, %st; @!%p0 bra L_RN_RS;
    add.u32 %tmp, %rtid, %st; mul.wide.u32 %u64a, %tmp, 4; add.u64 %addr, %sm0, %u64a; ld.shared.f32 %v, [%addr];
    mul.wide.u32 %u64a, %rtid, 4; add.u64 %addr, %sm0, %u64a; ld.shared.f32 %ss, [%addr]; add.f32 %ss, %ss, %v; st.shared.f32 [%addr], %ss;
L_RN_RS:
    bar.sync 0; shr.u32 %st, %st, 1; setp.gt.u32 %p0, %st, 0; @%p0 bra L_RN_RED;
    ld.shared.f32 %ss, [%sm0]; div.rn.f32 %ss, %ss, 0f45400000; add.f32 %ss, %ss, 0f358637BD; rsqrt.approx.f32 %inv, %ss; mov.u32 %i, %rtid;
L_RN2:
    mul.wide.u32 %u64a, %i, 4; add.u64 %addr, %X, %u64a; ld.global.f32 %v, [%addr];
    mul.wide.u32 %u64a, %i, 2; add.u64 %addr, %NW, %u64a; ld.global.u16 %u, [%addr]; shl.b32 %u, %u, 16; mov.b32 %nw, %u;
    add.u32 %tmp, %shOff, %i; mul.wide.u32 %u64a, %tmp, 4; add.u64 %addr, %MOD, %u64a; ld.global.f32 %sh, [%addr];
    add.u32 %tmp, %scOff, %i; mul.wide.u32 %u64a, %tmp, 4; add.u64 %addr, %MOD, %u64a; ld.global.f32 %sc, [%addr];
    add.f32 %sc, %sc, 0f3F800000; mul.f32 %v, %v, %inv; mul.f32 %v, %v, %nw; fma.rn.f32 %v, %v, %sc, %sh;
    mul.wide.u32 %u64a, %i, 4; add.u64 %addr, %Y, %u64a; st.global.f32 [%addr], %v;
    add.u32 %i, %i, 256; setp.lt.u32 %p0, %i, 3072; @%p0 bra L_RN2;
    ret;
}
");

        // 4 & 5. Warp-Shuffle fwht256_quant_i8 & situ_fwht256_quant_i8 (with fused INT32->FP32 dequant when pIsI32=1!)
        for (int isSitu = 0; isSitu < 2; isSitu++) {
            string kname = isSitu == 0 ? "fwht256_quant_i8" : "situ_fwht256_quant_i8";
            int rotLen = isSitu == 0 ? 3072 : 8192;
            string extraParams = isSitu == 1 ? ", .param .u64 pWSC, .param .u32 pIsI32" : "";
            sb.AppendFormat(@".visible .entry {0}(
    .param .u64 pIN, .param .u64 pXI8, .param .u64 pXSC, .param .u32 pK{3}
) {{
    .shared .align 4 .f32 sBuf[256];
    .shared .align 4 .f32 sRot[{2}];
    .reg .pred %p0, %pI32;
    .reg .u64 %IN, %XI8, %XSC, %WSC, %sb0, %sr0, %addr, %u64a, %u64b;
    .reg .u32 %K, %nBlk, %rtid, %wid, %lane, %tok, %b, %idx, %tmp, %base, %isI32;
    .reg .s32 %qi, %i0, %i1;
    .reg .f32 %v, %g, %xc, %t, %e, %r, %hv, %gv, %amax, %sc, %inv, %xscIn, %w0, %w1, %t1, %t2, %t3, %a0, %a1, %a2, %a3, %sum;
    ld.param.u64 %IN, [pIN]; ld.param.u64 %XI8, [pXI8]; ld.param.u64 %XSC, [pXSC]; ld.param.u32 %K, [pK];
", kname, isSitu, rotLen, extraParams);
            if (isSitu == 1) {
                sb.AppendLine(@"    ld.param.u64 %WSC, [pWSC]; ld.param.u32 %isI32, [pIsI32];
    setp.ne.u32 %pI32, %isI32, 0;
    mov.f32 %xscIn, 0f3F800000;
    mov.u32 %tok, %ctaid.x;
    @!%pI32 bra L_SW_NX;
    mul.wide.u32 %u64a, %tok, 4; add.u64 %addr, %XSC, %u64a; ld.global.f32 %xscIn, [%addr];
L_SW_NX:");
            } else {
                sb.AppendLine("    mov.u32 %tok, %ctaid.x;");
            }
            sb.AppendFormat(@"    mov.u32 %rtid, %tid.x; shr.u32 %wid, %rtid, 5; and.b32 %lane, %rtid, 31; shr.u32 %nBlk, %K, 8;
    mov.u64 %sb0, sBuf; mov.u64 %sr0, sRot;
    mov.f32 %amax, 0f00000000; mov.u32 %b, 0;
L_FW_BLK_{0}:
    shl.b32 %idx, %b, 8; add.u32 %idx, %idx, %rtid;
", isSitu);
            if (isSitu == 0) {
                sb.AppendLine("    mul.wide.u32 %u64a, %tok, %K; cvt.u64.u32 %u64b, %idx; add.u64 %u64a, %u64a, %u64b; shl.b64 %u64a, %u64a, 2; add.u64 %addr, %IN, %u64a; ld.global.f32 %v, [%addr];");
            } else {
                sb.AppendLine(@"    mul.wide.u32 %u64a, %tok, 16384; cvt.u64.u32 %u64b, %idx; add.u64 %u64a, %u64a, %u64b; shl.b64 %u64a, %u64a, 2; add.u64 %addr, %IN, %u64a;
    @%pI32 bra L_SW_I32;
    ld.global.f32 %v, [%addr]; ld.global.f32 %g, [%addr+32768];
    bra L_SW_DO;
L_SW_I32:
    ld.global.s32 %i0, [%addr]; ld.global.s32 %i1, [%addr+32768];
    cvt.rn.f32.s32 %v, %i0; cvt.rn.f32.s32 %g, %i1;
    mul.wide.u32 %u64a, %idx, 4; add.u64 %addr, %WSC, %u64a;
    ld.global.nc.f32 %w0, [%addr]; ld.global.nc.f32 %w1, [%addr+32768];
    mul.f32 %w0, %w0, %xscIn; mul.f32 %w1, %w1, %xscIn;
    mul.f32 %v, %v, %w0; mul.f32 %g, %g, %w1;
L_SW_DO:
    mul.f32 %xc, %v, 0f3D23D70A; max.f32 %xc, %xc, 0fC1200000; min.f32 %xc, %xc, 0f41200000;
    mul.f32 %t, %xc, 0f4038AA3B; ex2.approx.f32 %e, %t; add.f32 %e, %e, 0f3F800000; rcp.approx.f32 %r, %e;
    fma.rn.f32 %hv, %r, 0fC0000000, 0f3F800000; mul.f32 %hv, %hv, 0f41C80000;
    mul.f32 %xc, %g, 0f3E800000; max.f32 %xc, %xc, 0fC1200000; min.f32 %xc, %xc, 0f41200000;
    mul.f32 %t, %xc, 0f4038AA3B; ex2.approx.f32 %e, %t; add.f32 %e, %e, 0f3F800000; rcp.approx.f32 %r, %e;
    fma.rn.f32 %gv, %r, 0fC0000000, 0f3F800000; mul.f32 %gv, %gv, 0f40800000;
    neg.f32 %xc, %g; max.f32 %xc, %xc, 0fC2A00000; min.f32 %xc, %xc, 0f42A00000;
    mul.f32 %t, %xc, 0f3FB8AA3B; ex2.approx.f32 %e, %t; add.f32 %e, %e, 0f3F800000; rcp.approx.f32 %r, %e;
    mul.f32 %gv, %gv, %r; mul.f32 %v, %hv, %gv;");
            }
            sb.AppendLine(warpFwht256Body);
            sb.AppendFormat(@"    mul.wide.u32 %u64a, %idx, 4; add.u64 %addr, %sr0, %u64a; st.shared.f32 [%addr], %v;
    abs.f32 %t, %v; max.f32 %amax, %amax, %t;
    add.u32 %b, %b, 1; setp.lt.u32 %p0, %b, %nBlk; @%p0 bra L_FW_BLK_{0};

    shfl.sync.bfly.b32 %t, %amax, 16, 31, 0xffffffff; max.f32 %amax, %amax, %t;
    shfl.sync.bfly.b32 %t, %amax, 8,  31, 0xffffffff; max.f32 %amax, %amax, %t;
    shfl.sync.bfly.b32 %t, %amax, 4,  31, 0xffffffff; max.f32 %amax, %amax, %t;
    shfl.sync.bfly.b32 %t, %amax, 2,  31, 0xffffffff; max.f32 %amax, %amax, %t;
    shfl.sync.bfly.b32 %t, %amax, 1,  31, 0xffffffff; max.f32 %amax, %amax, %t;
    setp.eq.u32 %p0, %lane, 0; @!%p0 bra L_FW_M1_{0};
    mul.wide.u32 %u64a, %wid, 4; add.u64 %addr, %sb0, %u64a; st.shared.f32 [%addr], %amax;
L_FW_M1_{0}:
    bar.sync 0;
    setp.eq.u32 %p0, %wid, 0; @!%p0 bra L_FW_M2_{0};
    mov.f32 %amax, 0f00000000;
    setp.lt.u32 %p0, %lane, 8; @!%p0 bra L_FW_ML_{0};
    mul.wide.u32 %u64a, %lane, 4; add.u64 %addr, %sb0, %u64a; ld.shared.f32 %amax, [%addr];
L_FW_ML_{0}:
    shfl.sync.bfly.b32 %t, %amax, 4, 31, 0xffffffff; max.f32 %amax, %amax, %t;
    shfl.sync.bfly.b32 %t, %amax, 2, 31, 0xffffffff; max.f32 %amax, %amax, %t;
    shfl.sync.bfly.b32 %t, %amax, 1, 31, 0xffffffff; max.f32 %amax, %amax, %t;
    setp.eq.u32 %p0, %lane, 0; @%p0 st.shared.f32 [%sb0], %amax;
L_FW_M2_{0}:
    bar.sync 0;
    ld.shared.f32 %amax, [%sb0]; max.f32 %amax, %amax, 0f358637BD;
    div.rn.f32 %sc, %amax, 0f42FE0000; div.rn.f32 %inv, 0f42FE0000, %amax;
    setp.eq.u32 %p0, %rtid, 0; @!%p0 bra L_FW_Q_{0};
    mul.wide.u32 %u64a, %tok, 4; add.u64 %addr, %XSC, %u64a; st.global.f32 [%addr], %sc;
L_FW_Q_{0}:
    mov.u32 %b, 0;
L_FW_QL_{0}:
    shl.b32 %idx, %b, 8; add.u32 %idx, %idx, %rtid;
    mul.wide.u32 %u64a, %idx, 4; add.u64 %addr, %sr0, %u64a; ld.shared.f32 %v, [%addr];
    mul.f32 %v, %v, %inv; max.f32 %v, %v, 0fC2FE0000; min.f32 %v, %v, 0f42FE0000; cvt.rni.s32.f32 %qi, %v;
    mul.wide.u32 %u64a, %tok, %K; cvt.u64.u32 %u64b, %idx; add.u64 %u64a, %u64a, %u64b; add.u64 %addr, %XI8, %u64a;
    st.global.s8 [%addr], %qi;
    add.u32 %b, %b, 1; setp.lt.u32 %p0, %b, %nBlk; @%p0 bra L_FW_QL_{0};
    ret;
}}
", isSitu);
        }

        // 6. qk_norm_rope_f16 v4: Fused INT32->FP32 dequant + QK-Norm + 4D RoPE -> Head-Major FP16 [24, nTok, 128]
        sb.AppendLine(@".visible .entry qk_norm_rope_f16(
    .param .u64 pQKV, .param .u64 pQN, .param .u64 pKN, .param .u64 pROPE,
    .param .u64 pQ16, .param .u64 pK16, .param .u64 pV16, .param .u32 pNTok,
    .param .u64 pXSC, .param .u64 pWSC, .param .u32 pIsI32
) {
    .shared .align 4 .f32 sm[2];
    .reg .pred %p0, %pI32;
    .reg .u64 %QKV, %QN, %KN, %ROPE, %Q16, %K16, %V16, %XSC, %WSC, %NW, %DST, %sm0, %ptr, %addr, %u64a, %u64b;
    .reg .u32 %nTok, %j, %wid, %lane, %h, %tok, %kind, %tmp, %u, %isI32, %col0;
    .reg .s32 %i0, %i1;
    .reg .b16 %h0, %h1;
    .reg .f32 %x0, %x1, %ss, %inv, %w0, %w1, %sn, %cs, %y0, %y1, %v, %xsc, %ws0, %ws1;
    ld.param.u64 %QKV, [pQKV]; ld.param.u64 %QN, [pQN]; ld.param.u64 %KN, [pKN]; ld.param.u64 %ROPE, [pROPE];
    ld.param.u64 %Q16, [pQ16]; ld.param.u64 %K16, [pK16]; ld.param.u64 %V16, [pV16]; ld.param.u32 %nTok, [pNTok];
    ld.param.u64 %XSC, [pXSC]; ld.param.u64 %WSC, [pWSC]; ld.param.u32 %isI32, [pIsI32];
    setp.ne.u32 %pI32, %isI32, 0;
    mov.u32 %j, %tid.x; shr.u32 %wid, %j, 5; and.b32 %lane, %j, 31;
    mov.u32 %h, %ctaid.x; mov.u32 %tok, %ctaid.y; mov.u64 %sm0, sm;
    mov.f32 %xsc, 0f3F800000;
    @!%pI32 bra L_QK_NX;
    mul.wide.u32 %u64a, %tok, 4; add.u64 %addr, %XSC, %u64a; ld.global.nc.f32 %xsc, [%addr];
L_QK_NX:
    mul.wide.u32 %u64a, %tok, 512; add.u64 %ROPE, %ROPE, %u64a;
    mul.wide.u32 %u64a, %j, 4; add.u64 %addr, %ROPE, %u64a;
    ld.global.nc.f32 %sn, [%addr]; ld.global.nc.f32 %cs, [%addr+256];

    mad.lo.u32 %tmp, %h, %nTok, %tok; mul.wide.u32 %u64b, %tmp, 256;
    mul.wide.u32 %u64a, %j, 2; add.u64 %u64b, %u64b, %u64a;

    mov.u32 %kind, 0;
L_QK_K:
    setp.eq.u32 %p0, %kind, 0; selp.u64 %NW, %QN, %KN, %p0; selp.u64 %DST, %Q16, %K16, %p0;
    mul.lo.u32 %col0, %kind, 3072; mad.lo.u32 %col0, %h, 128, %col0; add.u32 %col0, %col0, %j;
    mul.wide.u32 %u64a, %tok, 9216; cvt.u64.u32 %addr, %col0; add.u64 %u64a, %u64a, %addr; shl.b64 %u64a, %u64a, 2; add.u64 %ptr, %QKV, %u64a;
    @%pI32 bra L_QK_I32;
    ld.global.f32 %x0, [%ptr]; ld.global.f32 %x1, [%ptr+256];
    bra L_QK_NORM;
L_QK_I32:
    ld.global.s32 %i0, [%ptr]; ld.global.s32 %i1, [%ptr+256];
    cvt.rn.f32.s32 %x0, %i0; cvt.rn.f32.s32 %x1, %i1;
    mul.wide.u32 %u64a, %col0, 4; add.u64 %addr, %WSC, %u64a;
    ld.global.nc.f32 %ws0, [%addr]; ld.global.nc.f32 %ws1, [%addr+256];
    mul.f32 %ws0, %ws0, %xsc; mul.f32 %ws1, %ws1, %xsc;
    mul.f32 %x0, %x0, %ws0; mul.f32 %x1, %x1, %ws1;
L_QK_NORM:
    mul.f32 %ss, %x0, %x0; fma.rn.f32 %ss, %x1, %x1, %ss;
    shfl.sync.bfly.b32 %v, %ss, 16, 31, 0xffffffff; add.f32 %ss, %ss, %v;
    shfl.sync.bfly.b32 %v, %ss, 8,  31, 0xffffffff; add.f32 %ss, %ss, %v;
    shfl.sync.bfly.b32 %v, %ss, 4,  31, 0xffffffff; add.f32 %ss, %ss, %v;
    shfl.sync.bfly.b32 %v, %ss, 2,  31, 0xffffffff; add.f32 %ss, %ss, %v;
    shfl.sync.bfly.b32 %v, %ss, 1,  31, 0xffffffff; add.f32 %ss, %ss, %v;
    setp.eq.u32 %p0, %lane, 0; @!%p0 bra L_QK_W;
    mul.wide.u32 %u64a, %wid, 4; add.u64 %addr, %sm0, %u64a; st.shared.f32 [%addr], %ss;
L_QK_W:
    bar.sync 0;
    ld.shared.f32 %ss, [%sm0]; ld.shared.f32 %v, [%sm0+4]; add.f32 %ss, %ss, %v;
    fma.rn.f32 %ss, %ss, 0f3C000000, 0f358637BD; rsqrt.approx.f32 %inv, %ss;
    mul.wide.u32 %u64a, %j, 2; add.u64 %addr, %NW, %u64a;
    ld.global.nc.u16 %u, [%addr]; shl.b32 %u, %u, 16; mov.b32 %w0, %u;
    ld.global.nc.u16 %u, [%addr+128]; shl.b32 %u, %u, 16; mov.b32 %w1, %u;
    mul.f32 %x0, %x0, %inv; mul.f32 %x0, %x0, %w0; mul.f32 %x1, %x1, %inv; mul.f32 %x1, %x1, %w1;
    mul.f32 %y0, %x0, %cs; neg.f32 %v, %x1; fma.rn.f32 %y0, %v, %sn, %y0;
    mul.f32 %y1, %x1, %cs; fma.rn.f32 %y1, %x0, %sn, %y1;
    cvt.rn.f16.f32 %h0, %y0; cvt.rn.f16.f32 %h1, %y1;
    add.u64 %addr, %DST, %u64b; st.global.b16 [%addr], %h0; st.global.b16 [%addr+128], %h1;
    bar.sync 0; add.u32 %kind, %kind, 1; setp.lt.u32 %p0, %kind, 2; @%p0 bra L_QK_K;

    // Kind 2 (V): fused INT32->FP32 dequant + head-major FP16 pack
    mad.lo.u32 %col0, %h, 128, 6144; add.u32 %col0, %col0, %j;
    mul.wide.u32 %u64a, %tok, 9216; cvt.u64.u32 %addr, %col0; add.u64 %u64a, %u64a, %addr; shl.b64 %u64a, %u64a, 2; add.u64 %ptr, %QKV, %u64a;
    @%pI32 bra L_QV_I32;
    ld.global.f32 %x0, [%ptr]; ld.global.f32 %x1, [%ptr+256];
    bra L_QV_ST;
L_QV_I32:
    ld.global.s32 %i0, [%ptr]; ld.global.s32 %i1, [%ptr+256];
    cvt.rn.f32.s32 %x0, %i0; cvt.rn.f32.s32 %x1, %i1;
    mul.wide.u32 %u64a, %col0, 4; add.u64 %addr, %WSC, %u64a;
    ld.global.nc.f32 %ws0, [%addr]; ld.global.nc.f32 %ws1, [%addr+256];
    mul.f32 %ws0, %ws0, %xsc; mul.f32 %ws1, %ws1, %xsc;
    mul.f32 %x0, %x0, %ws0; mul.f32 %x1, %x1, %ws1;
L_QV_ST:
    cvt.rn.f16.f32 %h0, %x0; cvt.rn.f16.f32 %h1, %x1;
    add.u64 %addr, %V16, %u64b; st.global.b16 [%addr], %h0; st.global.b16 [%addr+128], %h1;
    ret;
}
");

        // 7. res_gate_add v4: 2D grid (12, nTok) -> 0 div/rem + fused INT32->FP32 dequant!
        sb.AppendLine(@".visible .entry res_gate_add(
    .param .u64 pX, .param .u64 pY, .param .u64 pMOD, .param .u32 pGateOff,
    .param .u64 pXSC, .param .u64 pWSC, .param .u32 pIsI32
) {
    .reg .pred %pI32; .reg .u64 %X, %Y, %MOD, %XSC, %WSC, %addr, %u64a;
    .reg .u32 %ch, %tok, %gateOff, %isI32, %idx, %tmp; .reg .s32 %yi;
    .reg .f32 %x, %y, %g, %xsc, %wsc;
    ld.param.u64 %X, [pX]; ld.param.u64 %Y, [pY]; ld.param.u64 %MOD, [pMOD]; ld.param.u32 %gateOff, [pGateOff];
    ld.param.u64 %XSC, [pXSC]; ld.param.u64 %WSC, [pWSC]; ld.param.u32 %isI32, [pIsI32];
    mov.u32 %tmp, %ctaid.x; shl.b32 %ch, %tmp, 8; mov.u32 %tmp, %tid.x; add.u32 %ch, %ch, %tmp;
    mov.u32 %tok, %ctaid.y;
    add.u32 %tmp, %ch, %gateOff; mul.wide.u32 %u64a, %tmp, 4; add.u64 %addr, %MOD, %u64a; ld.global.nc.f32 %g, [%addr];
    mad.lo.u32 %idx, %tok, 3072, %ch; mul.wide.u32 %u64a, %idx, 4;
    setp.ne.u32 %pI32, %isI32, 0;
    add.u64 %addr, %Y, %u64a;
    @%pI32 bra L_RG_I32;
    ld.global.f32 %y, [%addr];
    bra L_RG_ADD;
L_RG_I32:
    ld.global.s32 %yi, [%addr]; cvt.rn.f32.s32 %y, %yi;
    mul.wide.u32 %addr, %tok, 4; add.u64 %addr, %XSC, %addr; ld.global.nc.f32 %xsc, [%addr];
    mul.wide.u32 %addr, %ch, 4; add.u64 %addr, %WSC, %addr; ld.global.nc.f32 %wsc, [%addr];
    mul.f32 %g, %g, %xsc; mul.f32 %g, %g, %wsc;
L_RG_ADD:
    add.u64 %addr, %X, %u64a; ld.global.f32 %x, [%addr]; fma.rn.f32 %x, %y, %g, %x; st.global.f32 [%addr], %x;
    ret;
}

.visible .entry bf16_linear_f32(
    .param .u64 pX, .param .u64 pW, .param .u64 pB, .param .u64 pOUT,
    .param .u32 pN, .param .u32 pK, .param .u32 pO, .param .u32 pHasBias
) {
    .reg .pred %p0; .reg .u64 %X, %W, %B, %OUT, %xp, %wp, %addr, %u64a, %u64b;
    .reg .u32 %N, %K, %O, %hasB, %go, %gn, %k, %u, %tmp; .reg .f32 %s, %xv, %wv;
    ld.param.u64 %X, [pX]; ld.param.u64 %W, [pW]; ld.param.u64 %B, [pB]; ld.param.u64 %OUT, [pOUT];
    ld.param.u32 %N, [pN]; ld.param.u32 %K, [pK]; ld.param.u32 %O, [pO]; ld.param.u32 %hasB, [pHasBias];
    mov.u32 %tmp, %ctaid.x; shl.b32 %go, %tmp, 4; mov.u32 %tmp, %tid.x; add.u32 %go, %go, %tmp;
    mov.u32 %tmp, %ctaid.y; shl.b32 %gn, %tmp, 4; mov.u32 %tmp, %tid.y; add.u32 %gn, %gn, %tmp;
    setp.ge.u32 %p0, %go, %O; setp.ge.or.u32 %p0, %gn, %N, %p0; @%p0 bra L_BF_END;
    mov.f32 %s, 0f00000000; setp.ne.u32 %p0, %hasB, 0; @!%p0 bra L_BF_NB;
    mul.wide.u32 %u64a, %go, 2; add.u64 %addr, %B, %u64a; ld.global.u16 %u, [%addr]; shl.b32 %u, %u, 16; mov.b32 %s, %u;
L_BF_NB:
    mul.wide.u32 %u64a, %gn, %K; shl.b64 %u64a, %u64a, 2; add.u64 %xp, %X, %u64a;
    mul.wide.u32 %u64a, %go, %K; shl.b64 %u64a, %u64a, 1; add.u64 %wp, %W, %u64a;
    mov.u32 %k, 0;
L_BF_K:
    ld.global.f32 %xv, [%xp]; ld.global.u16 %u, [%wp]; shl.b32 %u, %u, 16; mov.b32 %wv, %u;
    fma.rn.f32 %s, %xv, %wv, %s; add.u64 %xp, %xp, 4; add.u64 %wp, %wp, 2; add.u32 %k, %k, 1; setp.lt.u32 %p0, %k, %K; @%p0 bra L_BF_K;
    mul.wide.u32 %u64a, %gn, %O; cvt.u64.u32 %u64b, %go; add.u64 %u64a, %u64a, %u64b; shl.b64 %u64a, %u64a, 2; add.u64 %addr, %OUT, %u64a;
    st.global.f32 [%addr], %s;
L_BF_END:
    ret;
}

// 8b. bf16_linear_fast: Coalesced 16B v4.u32 BF16 GEMV/GEMM for text_embedder (64 threads/row, 32 tokens/block -> ~3ms!)
.visible .entry bf16_linear_fast(
    .param .u64 pX, .param .u64 pW, .param .u64 pB, .param .u64 pOUT,
    .param .u32 pN, .param .u32 pK, .param .u32 pO, .param .u32 pHasBias
) {
    .shared .align 4 .f32 sm[2048]; // 32 tokens * 64 threads
    .reg .pred %p0, %p1;
    .reg .u64 %X, %W, %B, %OUT, %sm0, %wRow, %addr, %u64a, %u64b;
    .reg .u32 %N, %K, %O, %hasB, %o, %nb0, %lid, %nRem, %k8, %g, %tb, %kOff, %st, %tmp, %i, %u;
    .reg .u32 %pk0, %pk1, %pk2, %pk3, %lo, %hi;
    .reg .f32 %w0, %w1, %w2, %w3, %w4, %w5, %w6, %w7, %x0, %x1, %x2, %x3, %s, %v, %bi;
    ld.param.u64 %X, [pX]; ld.param.u64 %W, [pW]; ld.param.u64 %B, [pB]; ld.param.u64 %OUT, [pOUT];
    ld.param.u32 %N, [pN]; ld.param.u32 %K, [pK]; ld.param.u32 %O, [pO]; ld.param.u32 %hasB, [pHasBias];
    mov.u32 %o, %ctaid.x; setp.ge.u32 %p0, %o, %O; @%p0 bra L_BFF_END;
    mov.u32 %tmp, %ctaid.y; shl.b32 %nb0, %tmp, 5;
    mov.u32 %lid, %tid.x; mov.u64 %sm0, sm;
    sub.u32 %nRem, %N, %nb0; min.u32 %nRem, %nRem, 32;
    mov.u32 %tb, 0;
L_BFF_Z:
    setp.ge.u32 %p0, %tb, %nRem; @%p0 bra L_BFF_ZD;
    shl.b32 %tmp, %tb, 6; add.u32 %tmp, %tmp, %lid; mul.wide.u32 %u64a, %tmp, 4; add.u64 %addr, %sm0, %u64a;
    st.shared.f32 [%addr], 0f00000000;
    add.u32 %tb, %tb, 1; bra L_BFF_Z;
L_BFF_ZD:
    bar.sync 0;
    shr.u32 %k8, %K, 3;
    mul.wide.u32 %wRow, %o, %K; shl.b64 %wRow, %wRow, 1; add.u64 %wRow, %W, %wRow;
    mov.u32 %g, %lid;
L_BFF_G:
    setp.ge.u32 %p0, %g, %k8; @%p0 bra L_BFF_GD;
    mul.wide.u32 %u64a, %g, 16; add.u64 %addr, %wRow, %u64a;
    ld.global.nc.v4.u32 {%pk0,%pk1,%pk2,%pk3}, [%addr];
    shl.b32 %lo, %pk0, 16; mov.b32 %w0, %lo; and.b32 %hi, %pk0, 0xFFFF0000; mov.b32 %w1, %hi;
    shl.b32 %lo, %pk1, 16; mov.b32 %w2, %lo; and.b32 %hi, %pk1, 0xFFFF0000; mov.b32 %w3, %hi;
    shl.b32 %lo, %pk2, 16; mov.b32 %w4, %lo; and.b32 %hi, %pk2, 0xFFFF0000; mov.b32 %w5, %hi;
    shl.b32 %lo, %pk3, 16; mov.b32 %w6, %lo; and.b32 %hi, %pk3, 0xFFFF0000; mov.b32 %w7, %hi;
    shl.b32 %kOff, %g, 3;
    mov.u32 %tb, 0;
L_BFF_T:
    setp.ge.u32 %p0, %tb, %nRem; @%p0 bra L_BFF_TD;
    add.u32 %tmp, %nb0, %tb; mul.wide.u32 %u64a, %tmp, %K; cvt.u64.u32 %u64b, %kOff;
    add.u64 %u64a, %u64a, %u64b; shl.b64 %u64a, %u64a, 2; add.u64 %addr, %X, %u64a;
    mov.f32 %s, 0f00000000;
    ld.global.nc.v4.f32 {%x0,%x1,%x2,%x3}, [%addr];
    fma.rn.f32 %s, %w0, %x0, %s; fma.rn.f32 %s, %w1, %x1, %s; fma.rn.f32 %s, %w2, %x2, %s; fma.rn.f32 %s, %w3, %x3, %s;
    ld.global.nc.v4.f32 {%x0,%x1,%x2,%x3}, [%addr+16];
    fma.rn.f32 %s, %w4, %x0, %s; fma.rn.f32 %s, %w5, %x1, %s; fma.rn.f32 %s, %w6, %x2, %s; fma.rn.f32 %s, %w7, %x3, %s;
    shl.b32 %tmp, %tb, 6; add.u32 %tmp, %tmp, %lid; mul.wide.u32 %u64a, %tmp, 4; add.u64 %addr, %sm0, %u64a;
    ld.shared.f32 %v, [%addr]; add.f32 %v, %v, %s; st.shared.f32 [%addr], %v;
    add.u32 %tb, %tb, 1; bra L_BFF_T;
L_BFF_TD:
    add.u32 %g, %g, 64; bra L_BFF_G;
L_BFF_GD:
    bar.sync 0; mov.u32 %st, 32;
L_BFF_R:
    setp.lt.u32 %p0, %lid, %st; @!%p0 bra L_BFF_RS;
    mov.u32 %tb, 0;
L_BFF_RT:
    setp.ge.u32 %p1, %tb, %nRem; @%p1 bra L_BFF_RS;
    shl.b32 %tmp, %tb, 6; add.u32 %tmp, %tmp, %lid; mul.wide.u32 %u64a, %tmp, 4; add.u64 %addr, %sm0, %u64a; ld.shared.f32 %s, [%addr];
    add.u32 %i, %tmp, %st; mul.wide.u32 %u64a, %i, 4; add.u64 %u64b, %sm0, %u64a; ld.shared.f32 %v, [%u64b];
    add.f32 %s, %s, %v; st.shared.f32 [%addr], %s;
    add.u32 %tb, %tb, 1; bra L_BFF_RT;
L_BFF_RS:
    bar.sync 0; shr.u32 %st, %st, 1; setp.gt.u32 %p0, %st, 0; @%p0 bra L_BFF_R;
    setp.lt.u32 %p0, %lid, %nRem; @!%p0 bra L_BFF_END;
    shl.b32 %tmp, %lid, 6; mul.wide.u32 %u64a, %tmp, 4; add.u64 %addr, %sm0, %u64a; ld.shared.f32 %s, [%addr];
    setp.ne.u32 %p0, %hasB, 0; @!%p0 bra L_BFF_NB;
    mul.wide.u32 %u64a, %o, 2; add.u64 %addr, %B, %u64a; ld.global.nc.u16 %u, [%addr]; shl.b32 %u, %u, 16; mov.b32 %bi, %u; add.f32 %s, %s, %bi;
L_BFF_NB:
    add.u32 %tmp, %nb0, %lid; mul.wide.u32 %u64a, %tmp, %O; cvt.u64.u32 %u64b, %o; add.u64 %u64a, %u64a, %u64b; shl.b64 %u64a, %u64a, 2; add.u64 %addr, %OUT, %u64a;
    st.global.f32 [%addr], %s;
L_BFF_END:
    ret;
}

// 6b. qk_norm_rope_sage: Fused INT32->FP32 dequant + QK-Norm + 4D RoPE -> INT8 Q8/K8 + F32 Qsc/Ksc + FP16 V16 (0 extra launches!)
.visible .entry qk_norm_rope_sage(
    .param .u64 pQKV, .param .u64 pQN, .param .u64 pKN, .param .u64 pROPE,
    .param .u64 pQ8, .param .u64 pK8, .param .u64 pQSC, .param .u64 pKSC, .param .u64 pV16,
    .param .u32 pNTok, .param .u64 pXSC, .param .u64 pWSC, .param .u32 pIsI32
) {
    .shared .align 4 .f32 sm[2];
    .reg .pred %p0, %pI32;
    .reg .u64 %QKV, %QN, %KN, %ROPE, %Q8, %K8, %QSC, %KSC, %V16, %XSC, %WSC, %NW, %DST, %DSC, %sm0, %ptr, %addr, %u64a, %u64b, %u64c;
    .reg .u32 %nTok, %j, %wid, %lane, %h, %tok, %kind, %tmp, %u, %isI32, %col0, %ht;
    .reg .s32 %i0, %i1, %q0, %q1;
    .reg .b16 %h0, %h1;
    .reg .f32 %x0, %x1, %ss, %inv, %w0, %w1, %sn, %cs, %y0, %y1, %v, %xsc, %ws0, %ws1, %am, %qsc, %qinv;
    ld.param.u64 %QKV, [pQKV]; ld.param.u64 %QN, [pQN]; ld.param.u64 %KN, [pKN]; ld.param.u64 %ROPE, [pROPE];
    ld.param.u64 %Q8, [pQ8]; ld.param.u64 %K8, [pK8]; ld.param.u64 %QSC, [pQSC]; ld.param.u64 %KSC, [pKSC]; ld.param.u64 %V16, [pV16];
    ld.param.u32 %nTok, [pNTok]; ld.param.u64 %XSC, [pXSC]; ld.param.u64 %WSC, [pWSC]; ld.param.u32 %isI32, [pIsI32];
    setp.ne.u32 %pI32, %isI32, 0;
    mov.u32 %j, %tid.x; shr.u32 %wid, %j, 5; and.b32 %lane, %j, 31;
    mov.u32 %h, %ctaid.x; mov.u32 %tok, %ctaid.y; mov.u64 %sm0, sm;
    mov.f32 %xsc, 0f3F800000;
    @!%pI32 bra L_QS_NX;
    mul.wide.u32 %u64a, %tok, 4; add.u64 %addr, %XSC, %u64a; ld.global.nc.f32 %xsc, [%addr];
L_QS_NX:
    mul.wide.u32 %u64a, %tok, 512; add.u64 %ROPE, %ROPE, %u64a;
    mul.wide.u32 %u64a, %j, 4; add.u64 %addr, %ROPE, %u64a;
    ld.global.nc.f32 %sn, [%addr]; ld.global.nc.f32 %cs, [%addr+256];

    mad.lo.u32 %ht, %h, %nTok, %tok;
    mul.wide.u32 %u64b, %ht, 128; cvt.u64.u32 %u64a, %j; add.u64 %u64b, %u64b, %u64a; // byte offset into Q8/K8
    mul.wide.u32 %u64c, %ht, 256; mul.wide.u32 %u64a, %j, 2; add.u64 %u64c, %u64c, %u64a; // byte offset into V16

    mov.u32 %kind, 0;
L_QS_K:
    setp.eq.u32 %p0, %kind, 0;
    selp.u64 %NW,  %QN,  %KN,  %p0;
    selp.u64 %DST, %Q8,  %K8,  %p0;
    selp.u64 %DSC, %QSC, %KSC, %p0;
    mul.lo.u32 %col0, %kind, 3072; mad.lo.u32 %col0, %h, 128, %col0; add.u32 %col0, %col0, %j;
    mul.wide.u32 %u64a, %tok, 9216; cvt.u64.u32 %addr, %col0; add.u64 %u64a, %u64a, %addr; shl.b64 %u64a, %u64a, 2; add.u64 %ptr, %QKV, %u64a;
    @%pI32 bra L_QS_I32;
    ld.global.f32 %x0, [%ptr]; ld.global.f32 %x1, [%ptr+256];
    bra L_QS_NORM;
L_QS_I32:
    ld.global.s32 %i0, [%ptr]; ld.global.s32 %i1, [%ptr+256];
    cvt.rn.f32.s32 %x0, %i0; cvt.rn.f32.s32 %x1, %i1;
    mul.wide.u32 %u64a, %col0, 4; add.u64 %addr, %WSC, %u64a;
    ld.global.nc.f32 %ws0, [%addr]; ld.global.nc.f32 %ws1, [%addr+256];
    mul.f32 %ws0, %ws0, %xsc; mul.f32 %ws1, %ws1, %xsc;
    mul.f32 %x0, %x0, %ws0; mul.f32 %x1, %x1, %ws1;
L_QS_NORM:
    mul.f32 %ss, %x0, %x0; fma.rn.f32 %ss, %x1, %x1, %ss;
    shfl.sync.bfly.b32 %v, %ss, 16, 31, 0xffffffff; add.f32 %ss, %ss, %v;
    shfl.sync.bfly.b32 %v, %ss, 8,  31, 0xffffffff; add.f32 %ss, %ss, %v;
    shfl.sync.bfly.b32 %v, %ss, 4,  31, 0xffffffff; add.f32 %ss, %ss, %v;
    shfl.sync.bfly.b32 %v, %ss, 2,  31, 0xffffffff; add.f32 %ss, %ss, %v;
    shfl.sync.bfly.b32 %v, %ss, 1,  31, 0xffffffff; add.f32 %ss, %ss, %v;
    setp.eq.u32 %p0, %lane, 0; @!%p0 bra L_QS_W1;
    mul.wide.u32 %u64a, %wid, 4; add.u64 %addr, %sm0, %u64a; st.shared.f32 [%addr], %ss;
L_QS_W1:
    bar.sync 0;
    ld.shared.f32 %ss, [%sm0]; ld.shared.f32 %v, [%sm0+4]; add.f32 %ss, %ss, %v;
    fma.rn.f32 %ss, %ss, 0f3C000000, 0f358637BD; rsqrt.approx.f32 %inv, %ss;
    mul.wide.u32 %u64a, %j, 2; add.u64 %addr, %NW, %u64a;
    ld.global.nc.u16 %u, [%addr]; shl.b32 %u, %u, 16; mov.b32 %w0, %u;
    ld.global.nc.u16 %u, [%addr+128]; shl.b32 %u, %u, 16; mov.b32 %w1, %u;
    mul.f32 %x0, %x0, %inv; mul.f32 %x0, %x0, %w0; mul.f32 %x1, %x1, %inv; mul.f32 %x1, %x1, %w1;
    mul.f32 %y0, %x0, %cs; neg.f32 %v, %x1; fma.rn.f32 %y0, %v, %sn, %y0;
    mul.f32 %y1, %x1, %cs; fma.rn.f32 %y1, %x0, %sn, %y1;

    // Per-token-head amax reduction & INT8 quantize (SageAttention!)
    abs.f32 %am, %y0; abs.f32 %v, %y1; max.f32 %am, %am, %v;
    shfl.sync.bfly.b32 %v, %am, 16, 31, 0xffffffff; max.f32 %am, %am, %v;
    shfl.sync.bfly.b32 %v, %am, 8,  31, 0xffffffff; max.f32 %am, %am, %v;
    shfl.sync.bfly.b32 %v, %am, 4,  31, 0xffffffff; max.f32 %am, %am, %v;
    shfl.sync.bfly.b32 %v, %am, 2,  31, 0xffffffff; max.f32 %am, %am, %v;
    shfl.sync.bfly.b32 %v, %am, 1,  31, 0xffffffff; max.f32 %am, %am, %v;
    bar.sync 0;
    setp.eq.u32 %p0, %lane, 0; @!%p0 bra L_QS_W2;
    mul.wide.u32 %u64a, %wid, 4; add.u64 %addr, %sm0, %u64a; st.shared.f32 [%addr], %am;
L_QS_W2:
    bar.sync 0;
    ld.shared.f32 %am, [%sm0]; ld.shared.f32 %v, [%sm0+4]; max.f32 %am, %am, %v; max.f32 %am, %am, 0f358637BD;
    div.rn.f32 %qsc, %am, 0f42FE0000; div.rn.f32 %qinv, 0f42FE0000, %am;
    setp.eq.u32 %p0, %j, 0; @!%p0 bra L_QS_ST;
    mul.wide.u32 %u64a, %ht, 4; add.u64 %addr, %DSC, %u64a; st.global.f32 [%addr], %qsc;
L_QS_ST:
    mul.f32 %y0, %y0, %qinv; max.f32 %y0, %y0, 0fC2FE0000; min.f32 %y0, %y0, 0f42FE0000; cvt.rni.s32.f32 %q0, %y0;
    mul.f32 %y1, %y1, %qinv; max.f32 %y1, %y1, 0fC2FE0000; min.f32 %y1, %y1, 0f42FE0000; cvt.rni.s32.f32 %q1, %y1;
    add.u64 %addr, %DST, %u64b; st.global.s8 [%addr], %q0; st.global.s8 [%addr+64], %q1;
    bar.sync 0; add.u32 %kind, %kind, 1; setp.lt.u32 %p0, %kind, 2; @%p0 bra L_QS_K;

    // Kind 2 (V): fused INT32->FP32 dequant + head-major FP16 pack
    mad.lo.u32 %col0, %h, 128, 6144; add.u32 %col0, %col0, %j;
    mul.wide.u32 %u64a, %tok, 9216; cvt.u64.u32 %addr, %col0; add.u64 %u64a, %u64a, %addr; shl.b64 %u64a, %u64a, 2; add.u64 %ptr, %QKV, %u64a;
    @%pI32 bra L_QSV_I32;
    ld.global.f32 %x0, [%ptr]; ld.global.f32 %x1, [%ptr+256];
    bra L_QSV_ST;
L_QSV_I32:
    ld.global.s32 %i0, [%ptr]; ld.global.s32 %i1, [%ptr+256];
    cvt.rn.f32.s32 %x0, %i0; cvt.rn.f32.s32 %x1, %i1;
    mul.wide.u32 %u64a, %col0, 4; add.u64 %addr, %WSC, %u64a;
    ld.global.nc.f32 %ws0, [%addr]; ld.global.nc.f32 %ws1, [%addr+256];
    mul.f32 %ws0, %ws0, %xsc; mul.f32 %ws1, %ws1, %xsc;
    mul.f32 %x0, %x0, %ws0; mul.f32 %x1, %x1, %ws1;
L_QSV_ST:
    cvt.rn.f16.f32 %h0, %x0; cvt.rn.f16.f32 %h1, %x1;
    add.u64 %addr, %V16, %u64c; st.global.b16 [%addr], %h0; st.global.b16 [%addr+128], %h1;
    ret;
}
");

        // 9. sdpa24_flash_f16 v4: cp.async.cg + ldmatrix.x4 (K) + ldmatrix.x4.trans (V) -> 5.98 ms/layer (34.7 TFLOPS)!
        sb.AppendLine(@".visible .entry sdpa24_flash_f16(
    .param .u64 pQ16, .param .u64 pK16, .param .u64 pV16, .param .u64 pATTN, .param .u32 pNTok, .param .f32 pScale
) {
    .shared .align 16 .b8 sKV[17408];
    .reg .u64 %qBase, %kBase, %vBase, %oBase, %addr, %hOff, %r64;
    .reg .u32 %N, %h, %qBlk, %w, %lane, %ltid, %qStart, %qRow, %kvStart, %kv, %vLdOff;
    .reg .u32 %sKbase, %sVbase, %sOff, %r32, %r32b, %r32c, %kLdOff;
    .reg .u32 %i0, %i1, %i2, %i3;
    .reg .f32 %scale, %m0, %m1, %l0, %l1, %nm0, %nm1, %corr0, %corr1, %s0, %s1, %f0, %f1;
    .reg .pred %p0, %p1, %p2;
    .reg .b32 %b0, %b1, %b2, %b3, %p00, %p01, %p02, %p03, %p10, %p11, %p12, %p13;
    .reg .b16 %h0, %h1;");
        for (int qk = 0; qk < 8; qk++)
            sb.AppendFormat("    .reg .b32 %q{0}_0,%q{0}_1,%q{0}_2,%q{0}_3;\n", qk);
        for (int nt = 0; nt < 4; nt++)
            sb.AppendFormat("    .reg .f32 %sc{0}0,%sc{0}1,%sc{0}2,%sc{0}3;\n", nt);
        for (int dn = 0; dn < 16; dn++)
            sb.AppendFormat("    .reg .f32 %o{0}_0,%o{0}_1,%o{0}_2,%o{0}_3;\n", dn);
        sb.AppendLine(@"    ld.param.u64 %qBase, [pQ16]; ld.param.u64 %kBase, [pK16]; ld.param.u64 %vBase, [pV16];
    ld.param.u64 %oBase, [pATTN]; ld.param.u32 %N, [pNTok]; ld.param.f32 %scale, [pScale];
    mov.u32 %qBlk, %ctaid.x; mov.u32 %h, %ctaid.y;
    mov.u32 %lane, %tid.x; mov.u32 %w, %tid.y;
    mad.lo.u32 %ltid, %w, 32, %lane;
    shl.b32 %qStart, %qBlk, 6; shl.b32 %r32, %w, 4; add.u32 %qStart, %qStart, %r32;
    mul.lo.u32 %r32, %h, %N; mul.wide.u32 %hOff, %r32, 256;
    add.u64 %qBase, %qBase, %hOff; add.u64 %kBase, %kBase, %hOff; add.u64 %vBase, %vBase, %hOff;
    mov.u32 %sKbase, sKV; add.u32 %sVbase, %sKbase, 8704;

    shr.u32 %i0, %lane, 2; and.b32 %i1, %lane, 3; shl.b32 %i1, %i1, 2;
    add.u32 %qRow, %qStart, %i0; add.u32 %r32b, %qRow, 8;
    setp.lt.u32 %p0, %qRow, %N; setp.lt.u32 %p1, %r32b, %N;
    mul.wide.u32 %r64, %qRow, 256; cvt.u64.u32 %addr, %i1; add.u64 %r64, %r64, %addr; add.u64 %r64, %qBase, %r64;");
        for (int qk = 0; qk < 8; qk++)
            sb.AppendFormat("    mov.b32 %q{0}_0,0; mov.b32 %q{0}_1,0; mov.b32 %q{0}_2,0; mov.b32 %q{0}_3,0;\n", qk);
        sb.AppendLine("    @!%p0 bra L_FQ1;");
        for (int qk = 0; qk < 8; qk++)
            sb.AppendFormat("    ld.global.nc.b32 %q{0}_0, [%r64+{1}]; ld.global.nc.b32 %q{0}_2, [%r64+{2}];\n", qk, qk * 32, qk * 32 + 16);
        sb.AppendLine("L_FQ1:\n    @!%p1 bra L_FQ_D;\n    add.u64 %addr, %r64, 2048;");
        for (int qk = 0; qk < 8; qk++)
            sb.AppendFormat("    ld.global.nc.b32 %q{0}_1, [%addr+{1}]; ld.global.nc.b32 %q{0}_3, [%addr+{2}];\n", qk, qk * 32, qk * 32 + 16);
        sb.AppendLine("L_FQ_D:\n    mov.f32 %m0, 0fFF7FFFFF; mov.f32 %m1, 0fFF7FFFFF; mov.f32 %l0, 0f00000000; mov.f32 %l1, 0f00000000;");
        for (int dn = 0; dn < 16; dn++)
            sb.AppendFormat("    mov.f32 %o{0}_0,0f00000000; mov.f32 %o{0}_1,0f00000000; mov.f32 %o{0}_2,0f00000000; mov.f32 %o{0}_3,0f00000000;\n", dn);
        sb.AppendLine(@"    shr.u32 %i2, %ltid, 4; and.b32 %i3, %ltid, 15; shl.b32 %r32c, %i3, 4;
    mad.lo.u32 %sOff, %i2, 272, %r32c;
    and.b32 %r32, %lane, 7; shr.u32 %r32b, %lane, 4; shl.b32 %r32b, %r32b, 3; add.u32 %r32, %r32, %r32b;
    shr.u32 %r32b, %lane, 3; and.b32 %r32b, %r32b, 1; shl.b32 %r32b, %r32b, 4;
    mad.lo.u32 %kLdOff, %r32, 272, %r32b;
    and.b32 %r32, %lane, 15; shr.u32 %r32b, %lane, 4; shl.b32 %r32b, %r32b, 4;
    mad.lo.u32 %vLdOff, %r32, 272, %r32b;

    mov.u32 %kvStart, 0;
L_FKV_L:
    setp.ge.u32 %p2, %kvStart, %N; @%p2 bra L_FKV_D;
    add.u32 %kv, %kvStart, %i2; mul.wide.u32 %r64, %kv, 256; cvt.u64.u32 %addr, %r32c; add.u64 %r64, %r64, %addr;");
        for (int it = 0; it < 4; it++) {
            if (it > 0) sb.AppendLine("    add.u32 %kv, %kv, 8; add.u64 %r64, %r64, 2048;");
            sb.AppendFormat(@"    setp.lt.u32 %p2, %kv, %N; selp.u32 %r32, 16, 0, %p2;
    add.u32 %r32b, %sKbase, %sOff; add.u64 %addr, %kBase, %r64; cp.async.cg.shared.global [%r32b+{0}], [%addr], 16, %r32;
    add.u32 %r32b, %sVbase, %sOff; add.u64 %addr, %vBase, %r64; cp.async.cg.shared.global [%r32b+{0}], [%addr], 16, %r32;
", it * 2176);
        }
        sb.AppendLine("    cp.async.commit_group; cp.async.wait_group 0; bar.sync 0;");
        for (int nt = 0; nt < 4; nt++)
            sb.AppendFormat("    mov.f32 %sc{0}0,0f00000000; mov.f32 %sc{0}1,0f00000000; mov.f32 %sc{0}2,0f00000000; mov.f32 %sc{0}3,0f00000000;\n", nt);
        sb.AppendLine("    add.u32 %r32, %sKbase, %kLdOff; add.u32 %r32b, %r32, 4352;");
        for (int qk = 0; qk < 8; qk++) {
            int off = qk * 32;
            sb.AppendFormat("    ldmatrix.sync.aligned.m8n8.x4.shared.b16 {{%b0,%b1,%b2,%b3}}, [%r32+{1}];\n" +
                            "    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {{%sc00,%sc01,%sc02,%sc03}}, {{%q{0}_0,%q{0}_1,%q{0}_2,%q{0}_3}}, {{%b0,%b1}}, {{%sc00,%sc01,%sc02,%sc03}};\n" +
                            "    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {{%sc10,%sc11,%sc12,%sc13}}, {{%q{0}_0,%q{0}_1,%q{0}_2,%q{0}_3}}, {{%b2,%b3}}, {{%sc10,%sc11,%sc12,%sc13}};\n" +
                            "    ldmatrix.sync.aligned.m8n8.x4.shared.b16 {{%b0,%b1,%b2,%b3}}, [%r32b+{1}];\n" +
                            "    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {{%sc20,%sc21,%sc22,%sc23}}, {{%q{0}_0,%q{0}_1,%q{0}_2,%q{0}_3}}, {{%b0,%b1}}, {{%sc20,%sc21,%sc22,%sc23}};\n" +
                            "    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {{%sc30,%sc31,%sc32,%sc33}}, {{%q{0}_0,%q{0}_1,%q{0}_2,%q{0}_3}}, {{%b2,%b3}}, {{%sc30,%sc31,%sc32,%sc33}};\n", qk, off);
        }
        for (int nt = 0; nt < 4; nt++)
            sb.AppendFormat("    mul.f32 %sc{0}0,%sc{0}0,%scale; mul.f32 %sc{0}1,%sc{0}1,%scale; mul.f32 %sc{0}2,%sc{0}2,%scale; mul.f32 %sc{0}3,%sc{0}3,%scale;\n", nt);
        sb.AppendLine(@"    add.u32 %r32, %kvStart, 32; setp.le.u32 %p2, %r32, %N; @%p2 bra L_FNM;
    and.b32 %r32, %lane, 3; shl.b32 %r32, %r32, 1; add.u32 %r32, %kvStart, %r32;");
        for (int nt = 0; nt < 4; nt++) {
            sb.AppendFormat("    add.u32 %r32b, %r32, {1}; setp.ge.u32 %p2, %r32b, %N; @%p2 mov.f32 %sc{0}0, 0fFF7FFFFF; @%p2 mov.f32 %sc{0}2, 0fFF7FFFFF;\n", nt, nt * 8);
            sb.AppendFormat("    add.u32 %r32b, %r32, {1}; setp.ge.u32 %p2, %r32b, %N; @%p2 mov.f32 %sc{0}1, 0fFF7FFFFF; @%p2 mov.f32 %sc{0}3, 0fFF7FFFFF;\n", nt, nt * 8 + 1);
        }
        sb.AppendLine(@"L_FNM:
    max.f32 %nm0, %sc00, %sc01; max.f32 %f0, %sc10, %sc11; max.f32 %nm0, %nm0, %f0;
    max.f32 %f0, %sc20, %sc21; max.f32 %nm0, %nm0, %f0; max.f32 %f0, %sc30, %sc31; max.f32 %nm0, %nm0, %f0;
    shfl.sync.bfly.b32 %f0, %nm0, 1, 31, 0xffffffff; max.f32 %nm0, %nm0, %f0;
    shfl.sync.bfly.b32 %f0, %nm0, 2, 31, 0xffffffff; max.f32 %nm0, %nm0, %f0;
    max.f32 %nm0, %m0, %nm0;
    max.f32 %nm1, %sc02, %sc03; max.f32 %f0, %sc12, %sc13; max.f32 %nm1, %nm1, %f0;
    max.f32 %f0, %sc22, %sc23; max.f32 %nm1, %nm1, %f0; max.f32 %f0, %sc32, %sc33; max.f32 %nm1, %nm1, %f0;
    shfl.sync.bfly.b32 %f0, %nm1, 1, 31, 0xffffffff; max.f32 %nm1, %nm1, %f0;
    shfl.sync.bfly.b32 %f0, %nm1, 2, 31, 0xffffffff; max.f32 %nm1, %nm1, %f0;
    max.f32 %nm1, %m1, %nm1;
    sub.f32 %corr0, %m0, %nm0; ex2.approx.f32 %corr0, %corr0;
    sub.f32 %corr1, %m1, %nm1; ex2.approx.f32 %corr1, %corr1;
    mov.f32 %m0, %nm0; mov.f32 %m1, %nm1;
    mul.f32 %l0, %l0, %corr0; mul.f32 %l1, %l1, %corr1;");
        for (int dn = 0; dn < 16; dn++)
            sb.AppendFormat("    mul.f32 %o{0}_0,%o{0}_0,%corr0; mul.f32 %o{0}_1,%o{0}_1,%corr0; mul.f32 %o{0}_2,%o{0}_2,%corr1; mul.f32 %o{0}_3,%o{0}_3,%corr1;\n", dn);
        for (int nt = 0; nt < 4; nt++) {
            sb.AppendFormat("    sub.f32 %sc{0}0,%sc{0}0,%m0; ex2.approx.f32 %sc{0}0,%sc{0}0; sub.f32 %sc{0}1,%sc{0}1,%m0; ex2.approx.f32 %sc{0}1,%sc{0}1;\n", nt);
            sb.AppendFormat("    sub.f32 %sc{0}2,%sc{0}2,%m1; ex2.approx.f32 %sc{0}2,%sc{0}2; sub.f32 %sc{0}3,%sc{0}3,%m1; ex2.approx.f32 %sc{0}3,%sc{0}3;\n", nt);
        }
        sb.AppendLine(@"    add.f32 %s0, %sc00, %sc01; add.f32 %f0, %sc10, %sc11; add.f32 %s0, %s0, %f0;
    add.f32 %f0, %sc20, %sc21; add.f32 %s0, %s0, %f0; add.f32 %f0, %sc30, %sc31; add.f32 %s0, %s0, %f0;
    shfl.sync.bfly.b32 %f0, %s0, 1, 31, 0xffffffff; add.f32 %s0, %s0, %f0;
    shfl.sync.bfly.b32 %f0, %s0, 2, 31, 0xffffffff; add.f32 %s0, %s0, %f0;
    add.f32 %l0, %l0, %s0;
    add.f32 %s1, %sc02, %sc03; add.f32 %f0, %sc12, %sc13; add.f32 %s1, %s1, %f0;
    add.f32 %f0, %sc22, %sc23; add.f32 %s1, %s1, %f0; add.f32 %f0, %sc32, %sc33; add.f32 %s1, %s1, %f0;
    shfl.sync.bfly.b32 %f0, %s1, 1, 31, 0xffffffff; add.f32 %s1, %s1, %f0;
    shfl.sync.bfly.b32 %f0, %s1, 2, 31, 0xffffffff; add.f32 %s1, %s1, %f0;
    add.f32 %l1, %l1, %s1;

    cvt.rn.f16.f32 %h0,%sc00; cvt.rn.f16.f32 %h1,%sc01; mov.b32 %p00,{%h0,%h1};
    cvt.rn.f16.f32 %h0,%sc02; cvt.rn.f16.f32 %h1,%sc03; mov.b32 %p01,{%h0,%h1};
    cvt.rn.f16.f32 %h0,%sc10; cvt.rn.f16.f32 %h1,%sc11; mov.b32 %p02,{%h0,%h1};
    cvt.rn.f16.f32 %h0,%sc12; cvt.rn.f16.f32 %h1,%sc13; mov.b32 %p03,{%h0,%h1};
    cvt.rn.f16.f32 %h0,%sc20; cvt.rn.f16.f32 %h1,%sc21; mov.b32 %p10,{%h0,%h1};
    cvt.rn.f16.f32 %h0,%sc22; cvt.rn.f16.f32 %h1,%sc23; mov.b32 %p11,{%h0,%h1};
    cvt.rn.f16.f32 %h0,%sc30; cvt.rn.f16.f32 %h1,%sc31; mov.b32 %p12,{%h0,%h1};
    cvt.rn.f16.f32 %h0,%sc32; cvt.rn.f16.f32 %h1,%sc33; mov.b32 %p13,{%h0,%h1};

    add.u32 %r32, %sVbase, %vLdOff; add.u32 %r32b, %r32, 4352;");
        for (int dp = 0; dp < 8; dp++) {
            int d0 = dp * 2, d1 = dp * 2 + 1, off = dp * 32;
            sb.AppendFormat("    ldmatrix.sync.aligned.m8n8.x4.trans.shared.b16 {{%b0,%b1,%b2,%b3}}, [%r32+{2}];\n" +
                            "    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {{%o{0}_0,%o{0}_1,%o{0}_2,%o{0}_3}}, {{%p00,%p01,%p02,%p03}}, {{%b0,%b1}}, {{%o{0}_0,%o{0}_1,%o{0}_2,%o{0}_3}};\n" +
                            "    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {{%o{1}_0,%o{1}_1,%o{1}_2,%o{1}_3}}, {{%p00,%p01,%p02,%p03}}, {{%b2,%b3}}, {{%o{1}_0,%o{1}_1,%o{1}_2,%o{1}_3}};\n" +
                            "    ldmatrix.sync.aligned.m8n8.x4.trans.shared.b16 {{%b0,%b1,%b2,%b3}}, [%r32b+{2}];\n" +
                            "    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {{%o{0}_0,%o{0}_1,%o{0}_2,%o{0}_3}}, {{%p10,%p11,%p12,%p13}}, {{%b0,%b1}}, {{%o{0}_0,%o{0}_1,%o{0}_2,%o{0}_3}};\n" +
                            "    mma.sync.aligned.m16n8k16.row.col.f32.f16.f16.f32 {{%o{1}_0,%o{1}_1,%o{1}_2,%o{1}_3}}, {{%p10,%p11,%p12,%p13}}, {{%b2,%b3}}, {{%o{1}_0,%o{1}_1,%o{1}_2,%o{1}_3}};\n", d0, d1, off);
        }
        sb.AppendLine(@"    bar.sync 0; add.u32 %kvStart, %kvStart, 32; bra L_FKV_L;
L_FKV_D:
    rcp.approx.f32 %l0, %l0; rcp.approx.f32 %l1, %l1;
    shl.b32 %r32b, %h, 7; and.b32 %r32c, %lane, 3; shl.b32 %r32c, %r32c, 1; add.u32 %r32b, %r32b, %r32c;
    @!%p0 bra L_FW1;
    mad.lo.u32 %r32c, %qRow, 3072, %r32b; mul.wide.u32 %r64, %r32c, 4; add.u64 %addr, %oBase, %r64;");
        for (int dn = 0; dn < 16; dn++)
            sb.AppendFormat("    mul.f32 %f0,%o{0}_0,%l0; mul.f32 %f1,%o{0}_1,%l0; st.global.v2.f32 [%addr+{1}],{{%f0,%f1}};\n", dn, dn * 32);
        sb.AppendLine(@"L_FW1:
    @!%p1 bra L_SDPA_END;
    add.u32 %qRow, %qRow, 8; mad.lo.u32 %r32c, %qRow, 3072, %r32b; mul.wide.u32 %r64, %r32c, 4; add.u64 %addr, %oBase, %r64;");
        for (int dn = 0; dn < 16; dn++)
            sb.AppendFormat("    mul.f32 %f0,%o{0}_2,%l1; mul.f32 %f1,%o{0}_3,%l1; st.global.v2.f32 [%addr+{1}],{{%f0,%f1}};\n", dn, dn * 32);
        sb.AppendLine("L_SDPA_END:\n    ret;\n}\n");

        // 10. sdpa24_sage_fast (EXTREME v5): INT8 IMMA Q@K^T (162.6 TOPS) + FP16-accum P@V (81.3 TFLOPS) + overflow-safe log2 shift -> 3.38 ms/layer!!
        sb.AppendLine(@".visible .entry sdpa24_sage_fast(
    .param .u64 pQ8, .param .u64 pK8, .param .u64 pQSC, .param .u64 pKSC,
    .param .u64 pV16, .param .u64 pATTN, .param .u32 pNTok, .param .f32 pScale
) {
    .shared .align 16 .b8 sK[9216];
    .shared .align 16 .b8 sV[17408];
    .shared .align 16 .f32 sKsc[64];
    .reg .u64 %qBase, %kBase, %qsBase, %ksBase, %vBase, %oBase, %addr, %hOff8, %hOff16, %hOff4, %r64;
    .reg .u32 %N, %h, %qBlk, %w, %lane, %ltid, %qStart, %qRow, %qRow1, %kvStart, %kv;
    .reg .u32 %sKbase, %sVbase, %sKsBase, %sKoff, %sVoff, %kLdOff, %vLdOff, %r32, %r32b, %r32c, %g, %t;
    .reg .u32 %i2k, %i3k, %i2v, %i3v;
    .reg .f32 %scale, %qsc0, %qsc1, %m0, %m1, %ms0, %ms1, %l0, %l1, %nm0, %nm1, %corr0, %corr1, %s0, %s1, %f0, %f1, %ks0, %ks1;
    .reg .pred %p0, %p1, %p2;
    .reg .b32 %b0, %b1, %b2, %b3, %c0pk, %c1pk;
    .reg .b16 %h0, %h1;
    .reg .b32 %q0_0,%q0_1,%q0_2,%q0_3, %q1_0,%q1_1,%q1_2,%q1_3, %q2_0,%q2_1,%q2_2,%q2_3, %q3_0,%q3_1,%q3_2,%q3_3;");
        for (int nt = 0; nt < 8; nt++) sb.AppendFormat("    .reg .s32 %si{0}0,%si{0}1,%si{0}2,%si{0}3;\n", nt);
        for (int nt = 0; nt < 8; nt++) sb.AppendFormat("    .reg .f32 %sc{0}0,%sc{0}1,%sc{0}2,%sc{0}3;\n", nt);
        for (int pk = 0; pk < 4; pk++) sb.AppendFormat("    .reg .b32 %p{0}_0,%p{0}_1,%p{0}_2,%p{0}_3;\n", pk);
        for (int dn = 0; dn < 16; dn++) sb.AppendFormat("    .reg .b32 %o{0}_0,%o{0}_1;\n", dn);
        sb.AppendLine(@"    ld.param.u64 %qBase, [pQ8]; ld.param.u64 %kBase, [pK8];
    ld.param.u64 %qsBase, [pQSC]; ld.param.u64 %ksBase, [pKSC];
    ld.param.u64 %vBase, [pV16]; ld.param.u64 %oBase, [pATTN];
    ld.param.u32 %N, [pNTok]; ld.param.f32 %scale, [pScale];
    mov.u32 %qBlk, %ctaid.x; mov.u32 %h, %ctaid.y;
    mov.u32 %lane, %tid.x; mov.u32 %w, %tid.y;
    mad.lo.u32 %ltid, %w, 32, %lane;
    shr.u32 %g, %lane, 2; and.b32 %t, %lane, 3;
    shl.b32 %qStart, %qBlk, 6; shl.b32 %r32, %w, 4; add.u32 %qStart, %qStart, %r32;
    mul.lo.u32 %r32, %h, %N;
    mul.wide.u32 %hOff8,  %r32, 128; mul.wide.u32 %hOff16, %r32, 256; mul.wide.u32 %hOff4, %r32, 4;
    add.u64 %qBase, %qBase, %hOff8; add.u64 %kBase, %kBase, %hOff8;
    add.u64 %qsBase, %qsBase, %hOff4; add.u64 %ksBase, %ksBase, %hOff4;
    add.u64 %vBase, %vBase, %hOff16;
    mov.u32 %sKbase, sK; mov.u32 %sVbase, sV; mov.u32 %sKsBase, sKsc;
    add.u32 %qRow, %qStart, %g; add.u32 %qRow1, %qRow, 8;
    setp.lt.u32 %p0, %qRow, %N; setp.lt.u32 %p1, %qRow1, %N;
    mov.f32 %qsc0, 0f00000000; mov.f32 %qsc1, 0f00000000;
    @!%p0 bra L_SG_QSC1;
    mul.wide.u32 %r64, %qRow, 4; add.u64 %addr, %qsBase, %r64; ld.global.nc.f32 %qsc0, [%addr]; mul.f32 %qsc0, %qsc0, %scale;
L_SG_QSC1:
    @!%p1 bra L_SG_QSC2;
    mul.wide.u32 %r64, %qRow1, 4; add.u64 %addr, %qsBase, %r64; ld.global.nc.f32 %qsc1, [%addr]; mul.f32 %qsc1, %qsc1, %scale;
L_SG_QSC2:
    shl.b32 %r32, %t, 2;
    mul.wide.u32 %r64, %qRow, 128; cvt.u64.u32 %addr, %r32; add.u64 %r64, %r64, %addr; add.u64 %r64, %qBase, %r64;");
        for (int qk = 0; qk < 4; qk++) sb.AppendFormat("    mov.b32 %q{0}_0,0; mov.b32 %q{0}_1,0; mov.b32 %q{0}_2,0; mov.b32 %q{0}_3,0;\n", qk);
        sb.AppendLine("    @!%p0 bra L_SG_Q1;");
        for (int qk = 0; qk < 4; qk++) sb.AppendFormat("    ld.global.nc.b32 %q{0}_0, [%r64+{1}]; ld.global.nc.b32 %q{0}_2, [%r64+{2}];\n", qk, qk * 32, qk * 32 + 16);
        sb.AppendLine("L_SG_Q1:\n    @!%p1 bra L_SG_QD;\n    add.u64 %addr, %r64, 1024;");
        for (int qk = 0; qk < 4; qk++) sb.AppendFormat("    ld.global.nc.b32 %q{0}_1, [%addr+{1}]; ld.global.nc.b32 %q{0}_3, [%addr+{2}];\n", qk, qk * 32, qk * 32 + 16);
        sb.AppendLine("L_SG_QD:\n    mov.f32 %m0, 0fFF7FFFFF; mov.f32 %m1, 0fFF7FFFFF; mov.f32 %l0, 0f00000000; mov.f32 %l1, 0f00000000;");
        for (int dn = 0; dn < 16; dn++) sb.AppendFormat("    mov.b32 %o{0}_0,0; mov.b32 %o{0}_1,0;\n", dn);
        sb.AppendLine(@"    shr.u32 %i2k, %ltid, 3; and.b32 %i3k, %ltid, 7; shl.b32 %i3k, %i3k, 4;
    mad.lo.u32 %sKoff, %i2k, 144, %i3k;
    shr.u32 %i2v, %ltid, 4; and.b32 %i3v, %ltid, 15; shl.b32 %i3v, %i3v, 4;
    mad.lo.u32 %sVoff, %i2v, 272, %i3v;
    and.b32 %r32, %lane, 7; shr.u32 %r32b, %lane, 4; shl.b32 %r32b, %r32b, 3; add.u32 %r32, %r32, %r32b;
    shr.u32 %r32b, %lane, 3; and.b32 %r32b, %r32b, 1; shl.b32 %r32b, %r32b, 4;
    mad.lo.u32 %kLdOff, %r32, 144, %r32b;
    and.b32 %r32, %lane, 15; shr.u32 %r32b, %lane, 4; shl.b32 %r32b, %r32b, 4;
    mad.lo.u32 %vLdOff, %r32, 272, %r32b;

    mov.u32 %kvStart, 0;
L_SG_L:
    setp.ge.u32 %p2, %kvStart, %N; @%p2 bra L_SG_D;
    setp.lt.u32 %p2, %ltid, 64; @!%p2 bra L_SG_KSD;
    add.u32 %kv, %kvStart, %ltid; setp.lt.u32 %p2, %kv, %N;
    mov.f32 %f0, 0f00000000;
    @!%p2 bra L_SG_KSST;
    mul.wide.u32 %r64, %kv, 4; add.u64 %addr, %ksBase, %r64; ld.global.nc.f32 %f0, [%addr];
L_SG_KSST:
    shl.b32 %r32, %ltid, 2; add.u32 %r32, %sKsBase, %r32; st.shared.f32 [%r32], %f0;
L_SG_KSD:
    add.u32 %kv, %kvStart, %i2k; mul.wide.u32 %r64, %kv, 128; cvt.u64.u32 %addr, %i3k; add.u64 %r64, %r64, %addr;");
        for (int it = 0; it < 4; it++) {
            if (it > 0) sb.AppendLine("    add.u32 %kv, %kv, 16; add.u64 %r64, %r64, 2048;");
            sb.AppendFormat("    setp.lt.u32 %p2, %kv, %N; selp.u32 %r32, 16, 0, %p2;\n    add.u32 %r32b, %sKbase, %sKoff; add.u64 %addr, %kBase, %r64; cp.async.cg.shared.global [%r32b+{0}], [%addr], 16, %r32;\n", it * 16 * 144);
        }
        sb.AppendLine("    cp.async.commit_group;");
        sb.AppendLine("    add.u32 %kv, %kvStart, %i2v; mul.wide.u32 %r64, %kv, 256; cvt.u64.u32 %addr, %i3v; add.u64 %r64, %r64, %addr;");
        for (int it = 0; it < 8; it++) {
            if (it > 0) sb.AppendLine("    add.u32 %kv, %kv, 8; add.u64 %r64, %r64, 2048;");
            sb.AppendFormat("    setp.lt.u32 %p2, %kv, %N; selp.u32 %r32, 16, 0, %p2;\n    add.u32 %r32b, %sVbase, %sVoff; add.u64 %addr, %vBase, %r64; cp.async.cg.shared.global [%r32b+{0}], [%addr], 16, %r32;\n", it * 8 * 272);
        }
        sb.AppendLine("    cp.async.commit_group; cp.async.wait_group 1; bar.sync 0;");
        for (int nt = 0; nt < 8; nt++) sb.AppendFormat("    mov.s32 %si{0}0,0; mov.s32 %si{0}1,0; mov.s32 %si{0}2,0; mov.s32 %si{0}3,0;\n", nt);
        sb.AppendLine("    add.u32 %r32, %sKbase, %kLdOff;");
        for (int qk = 0; qk < 4; qk++) {
            int colOff = qk * 32;
            for (int np = 0; np < 4; np++) {
                int n0 = np * 2, n1 = np * 2 + 1, off = np * 16 * 144 + colOff;
                sb.AppendFormat("    ldmatrix.sync.aligned.m8n8.x4.shared.b16 {{%b0,%b1,%b2,%b3}}, [%r32+{2}];\n" +
                                "    mma.sync.aligned.m16n8k32.row.col.s32.s8.s8.s32 {{%si{0}0,%si{0}1,%si{0}2,%si{0}3}}, {{%q{3}_0,%q{3}_1,%q{3}_2,%q{3}_3}}, {{%b0,%b1}}, {{%si{0}0,%si{0}1,%si{0}2,%si{0}3}};\n" +
                                "    mma.sync.aligned.m16n8k32.row.col.s32.s8.s8.s32 {{%si{1}0,%si{1}1,%si{1}2,%si{1}3}}, {{%q{3}_0,%q{3}_1,%q{3}_2,%q{3}_3}}, {{%b2,%b3}}, {{%si{1}0,%si{1}1,%si{1}2,%si{1}3}};\n",
                                n0, n1, off, qk);
            }
        }
        sb.AppendLine("    shl.b32 %r32, %t, 3; add.u32 %r32, %sKsBase, %r32;");
        for (int nt = 0; nt < 8; nt++) {
            sb.AppendFormat("    ld.shared.f32 %ks0, [%r32+{1}]; ld.shared.f32 %ks1, [%r32+{2}];\n" +
                            "    cvt.rn.f32.s32 %sc{0}0, %si{0}0; mul.f32 %sc{0}0, %sc{0}0, %qsc0; mul.f32 %sc{0}0, %sc{0}0, %ks0;\n" +
                            "    cvt.rn.f32.s32 %sc{0}1, %si{0}1; mul.f32 %sc{0}1, %sc{0}1, %qsc0; mul.f32 %sc{0}1, %sc{0}1, %ks1;\n" +
                            "    cvt.rn.f32.s32 %sc{0}2, %si{0}2; mul.f32 %sc{0}2, %sc{0}2, %qsc1; mul.f32 %sc{0}2, %sc{0}2, %ks0;\n" +
                            "    cvt.rn.f32.s32 %sc{0}3, %si{0}3; mul.f32 %sc{0}3, %sc{0}3, %qsc1; mul.f32 %sc{0}3, %sc{0}3, %ks1;\n",
                            nt, nt * 32, nt * 32 + 4);
        }
        sb.AppendLine(@"    add.u32 %r32, %kvStart, 64; setp.le.u32 %p2, %r32, %N; @%p2 bra L_SG_NM;
    shl.b32 %r32, %t, 1; add.u32 %r32, %kvStart, %r32;");
        for (int nt = 0; nt < 8; nt++) {
            sb.AppendFormat("    add.u32 %r32b, %r32, {1}; setp.ge.u32 %p2, %r32b, %N; @%p2 mov.f32 %sc{0}0, 0fFF7FFFFF; @%p2 mov.f32 %sc{0}2, 0fFF7FFFFF;\n", nt, nt * 8);
            sb.AppendFormat("    add.u32 %r32b, %r32, {1}; setp.ge.u32 %p2, %r32b, %N; @%p2 mov.f32 %sc{0}1, 0fFF7FFFFF; @%p2 mov.f32 %sc{0}3, 0fFF7FFFFF;\n", nt, nt * 8 + 1);
        }
        sb.AppendLine("L_SG_NM:\n    max.f32 %nm0, %sc00, %sc01;");
        for (int nt = 1; nt < 8; nt++) sb.AppendFormat("    max.f32 %f0, %sc{0}0, %sc{0}1; max.f32 %nm0, %nm0, %f0;\n", nt);
        sb.AppendLine(@"    shfl.sync.bfly.b32 %f0, %nm0, 1, 31, 0xffffffff; max.f32 %nm0, %nm0, %f0;
    shfl.sync.bfly.b32 %f0, %nm0, 2, 31, 0xffffffff; max.f32 %nm0, %nm0, %f0;
    max.f32 %nm0, %m0, %nm0;
    max.f32 %nm1, %sc02, %sc03;");
        for (int nt = 1; nt < 8; nt++) sb.AppendFormat("    max.f32 %f0, %sc{0}2, %sc{0}3; max.f32 %nm1, %nm1, %f0;\n", nt);
        sb.AppendLine(@"    shfl.sync.bfly.b32 %f0, %nm1, 1, 31, 0xffffffff; max.f32 %nm1, %nm1, %f0;
    shfl.sync.bfly.b32 %f0, %nm1, 2, 31, 0xffffffff; max.f32 %nm1, %nm1, %f0;
    max.f32 %nm1, %m1, %nm1;
    sub.f32 %corr0, %m0, %nm0; ex2.approx.f32 %corr0, %corr0;
    sub.f32 %corr1, %m1, %nm1; ex2.approx.f32 %corr1, %corr1;
    mov.f32 %m0, %nm0; mov.f32 %m1, %nm1;
    mul.f32 %l0, %l0, %corr0; mul.f32 %l1, %l1, %corr1;
    cvt.rn.f16.f32 %h0, %corr0; mov.b32 %c0pk, {%h0,%h0};
    cvt.rn.f16.f32 %h1, %corr1; mov.b32 %c1pk, {%h1,%h1};
    // Overflow-proof log2 shift (+3.0 -> scales P and l by 1/8, mathematically cancels in O/l!)
    add.f32 %ms0, %m0, 0f40400000; add.f32 %ms1, %m1, 0f40400000;");
        for (int dn = 0; dn < 16; dn++)
            sb.AppendFormat("    mul.rn.f16x2 %o{0}_0, %o{0}_0, %c0pk; mul.rn.f16x2 %o{0}_1, %o{0}_1, %c1pk;\n", dn);
        for (int nt = 0; nt < 8; nt++) {
            sb.AppendFormat("    sub.f32 %sc{0}0,%sc{0}0,%ms0; ex2.approx.f32 %sc{0}0,%sc{0}0; sub.f32 %sc{0}1,%sc{0}1,%ms0; ex2.approx.f32 %sc{0}1,%sc{0}1;\n", nt);
            sb.AppendFormat("    sub.f32 %sc{0}2,%sc{0}2,%ms1; ex2.approx.f32 %sc{0}2,%sc{0}2; sub.f32 %sc{0}3,%sc{0}3,%ms1; ex2.approx.f32 %sc{0}3,%sc{0}3;\n", nt);
        }
        sb.AppendLine("    add.f32 %s0, %sc00, %sc01;");
        for (int nt = 1; nt < 8; nt++) sb.AppendFormat("    add.f32 %f0, %sc{0}0, %sc{0}1; add.f32 %s0, %s0, %f0;\n", nt);
        sb.AppendLine(@"    shfl.sync.bfly.b32 %f0, %s0, 1, 31, 0xffffffff; add.f32 %s0, %s0, %f0;
    shfl.sync.bfly.b32 %f0, %s0, 2, 31, 0xffffffff; add.f32 %s0, %s0, %f0;
    add.f32 %l0, %l0, %s0;
    add.f32 %s1, %sc02, %sc03;");
        for (int nt = 1; nt < 8; nt++) sb.AppendFormat("    add.f32 %f0, %sc{0}2, %sc{0}3; add.f32 %s1, %s1, %f0;\n", nt);
        sb.AppendLine(@"    shfl.sync.bfly.b32 %f0, %s1, 1, 31, 0xffffffff; add.f32 %s1, %s1, %f0;
    shfl.sync.bfly.b32 %f0, %s1, 2, 31, 0xffffffff; add.f32 %s1, %s1, %f0;
    add.f32 %l1, %l1, %s1;");
        for (int pk = 0; pk < 4; pk++) {
            int n0 = pk * 2, n1 = pk * 2 + 1;
            sb.AppendFormat("    cvt.rn.f16.f32 %h0,%sc{1}0; cvt.rn.f16.f32 %h1,%sc{1}1; mov.b32 %p{0}_0,{{%h0,%h1}};\n" +
                            "    cvt.rn.f16.f32 %h0,%sc{1}2; cvt.rn.f16.f32 %h1,%sc{1}3; mov.b32 %p{0}_1,{{%h0,%h1}};\n" +
                            "    cvt.rn.f16.f32 %h0,%sc{2}0; cvt.rn.f16.f32 %h1,%sc{2}1; mov.b32 %p{0}_2,{{%h0,%h1}};\n" +
                            "    cvt.rn.f16.f32 %h0,%sc{2}2; cvt.rn.f16.f32 %h1,%sc{2}3; mov.b32 %p{0}_3,{{%h0,%h1}};\n", pk, n0, n1);
        }
        sb.AppendLine("    cp.async.wait_group 0; bar.sync 0;\n    add.u32 %r32, %sVbase, %vLdOff;");
        for (int dp = 0; dp < 8; dp++) {
            int d0 = dp * 2, d1 = dp * 2 + 1, off = dp * 32;
            for (int pk = 0; pk < 4; pk++) {
                int vOff = pk * 16 * 272 + off;
                sb.AppendFormat("    ldmatrix.sync.aligned.m8n8.x4.trans.shared.b16 {{%b0,%b1,%b2,%b3}}, [%r32+{3}];\n" +
                                "    mma.sync.aligned.m16n8k16.row.col.f16.f16.f16.f16 {{%o{0}_0,%o{0}_1}}, {{%p{2}_0,%p{2}_1,%p{2}_2,%p{2}_3}}, {{%b0,%b1}}, {{%o{0}_0,%o{0}_1}};\n" +
                                "    mma.sync.aligned.m16n8k16.row.col.f16.f16.f16.f16 {{%o{1}_0,%o{1}_1}}, {{%p{2}_0,%p{2}_1,%p{2}_2,%p{2}_3}}, {{%b2,%b3}}, {{%o{1}_0,%o{1}_1}};\n", d0, d1, pk, vOff);
            }
        }
        sb.AppendLine(@"    bar.sync 0; add.u32 %kvStart, %kvStart, 64; bra L_SG_L;
L_SG_D:
    rcp.approx.f32 %l0, %l0; rcp.approx.f32 %l1, %l1;
    shl.b32 %r32b, %h, 7; shl.b32 %r32c, %t, 1; add.u32 %r32b, %r32b, %r32c;
    @!%p0 bra L_SG_W1;
    mad.lo.u32 %r32c, %qRow, 3072, %r32b; mul.wide.u32 %r64, %r32c, 4; add.u64 %addr, %oBase, %r64;");
        for (int dn = 0; dn < 16; dn++)
            sb.AppendFormat("    mov.b32 {{%h0,%h1}}, %o{0}_0; cvt.f32.f16 %f0,%h0; cvt.f32.f16 %f1,%h1; mul.f32 %f0,%f0,%l0; mul.f32 %f1,%f1,%l0; st.global.v2.f32 [%addr+{1}],{{%f0,%f1}};\n", dn, dn * 32);
        sb.AppendLine(@"L_SG_W1:
    @!%p1 bra L_SG_END;
    mad.lo.u32 %r32c, %qRow1, 3072, %r32b; mul.wide.u32 %r64, %r32c, 4; add.u64 %addr, %oBase, %r64;");
        for (int dn = 0; dn < 16; dn++)
            sb.AppendFormat("    mov.b32 {{%h0,%h1}}, %o{0}_1; cvt.f32.f16 %f0,%h0; cvt.f32.f16 %f1,%h1; mul.f32 %f0,%f0,%l1; mul.f32 %f1,%f1,%l1; st.global.v2.f32 [%addr+{1}],{{%f0,%f1}};\n", dn, dn * 32);
        sb.AppendLine("L_SG_END:\n    ret;\n}");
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
                    LoadLibrary(ltPath);
                    hCb = LoadLibrary(cbPath);
                    if (hCb != IntPtr.Zero) { foundName = "cublas64_" + v + ".dll"; break; }
                }
                if (hCb != IntPtr.Zero) break;
            }
            if (hCb == IntPtr.Zero) return false;
            IntPtr pCreate = GetProcAddress(hCb, "cublasCreate_v2");
            IntPtr pDestroy = GetProcAddress(hCb, "cublasDestroy_v2");
            IntPtr pSetStream = GetProcAddress(hCb, "cublasSetStream_v2");
            IntPtr pGemmEx = GetProcAddress(hCb, "cublasGemmEx");
            if (pCreate == IntPtr.Zero || pDestroy == IntPtr.Zero || pSetStream == IntPtr.Zero || pGemmEx == IntPtr.Zero) return false;
            var fnCreate = (D_CbCreate)Marshal.GetDelegateForFunctionPointer(pCreate, typeof(D_CbCreate));
            var fnSetStream = (D_CbSetStream)Marshal.GetDelegateForFunctionPointer(pSetStream, typeof(D_CbSetStream));
            _cbDestroy = (D_CbDestroy)Marshal.GetDelegateForFunctionPointer(pDestroy, typeof(D_CbDestroy));
            _cbGemmEx = (D_CbGemmEx)Marshal.GetDelegateForFunctionPointer(pGemmEx, typeof(D_CbGemmEx));
            if (fnCreate(out _cbHandle) != 0 || _cbHandle == IntPtr.Zero) return false;
            if (fnSetStream(_cbHandle, _cuStreamComp) != 0) { _cbDestroy(_cbHandle); _cbHandle = IntPtr.Zero; return false; }
            _useCublas = true; _cbDllName = foundName;
            return true;
        } catch {
            _useCublas = false; _cbHandle = IntPtr.Zero;
            return false;
        }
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
        _cachedTxtSig = null; _cachedXTxt = null; _cachedTxtN = 0;
    }

    static void ReleaseCuda() {
        if (_cuCtx != IntPtr.Zero) cuCtxSetCurrent(_cuCtx);
        if (_cbHandle != IntPtr.Zero && _cbDestroy != null) { try { _cbDestroy(_cbHandle); } catch { } _cbHandle = IntPtr.Zero; }
        _useCublas = false;
        for (int i = 0; i < 42; i++) {
            if (_cdLayerW[i] != 0) { cuMemFree_v2(_cdLayerW[i]); _cdLayerW[i] = 0; }
            _layerCached[i] = false;
            if (_hPinTail[i] != IntPtr.Zero) { cuMemFreeHost(_hPinTail[i]); _hPinTail[i] = IntPtr.Zero; }
            _tailPacked[i] = false;
        }
        for (int i = 0; i < 2; i++) {
            if (_cdWSlot[i] != 0) { cuMemFree_v2(_cdWSlot[i]); _cdWSlot[i] = 0; }
            if (_hPinW[i] != IntPtr.Zero) { cuMemFreeHost(_hPinW[i]); _hPinW[i] = IntPtr.Zero; }
            if (_evCopyDone[i] != IntPtr.Zero) { cuEventDestroy_v2(_evCopyDone[i]); _evCopyDone[i] = IntPtr.Zero; }
            if (_evCompDone[i] != IntPtr.Zero) { cuEventDestroy_v2(_evCompDone[i]); _evCompDone[i] = IntPtr.Zero; }
        }
        if (_cdTxtWSlab != 0) { cuMemFree_v2(_cdTxtWSlab); _cdTxtWSlab = 0; }
        _gpuTxtW.Clear(); _txtWeightsOnGpu = false;
        if (_ownsSharedArena) {
            if (_cdSharedArena != 0) { cuMemFree_v2(_cdSharedArena); _cdSharedArena = 0; }
            _ownsSharedArena = false;
            Environment.SetEnvironmentVariable("SHARED_CUDA_ARENA", null);
            _cdX = 0; _cdY = 0; _cdXi8 = 0; _cdXsc = 0; _cdWork = 0;
        } else {
            if (_cdX != 0)     { cuMemFree_v2(_cdX); _cdX = 0; }
            if (_cdY != 0)     { cuMemFree_v2(_cdY); _cdY = 0; }
            if (_cdXi8 != 0)   { cuMemFree_v2(_cdXi8); _cdXi8 = 0; }
            if (_cdXsc != 0)   { cuMemFree_v2(_cdXsc); _cdXsc = 0; }
            if (_cdWork != 0)  { cuMemFree_v2(_cdWork); _cdWork = 0; }
        }
        if (_cdRope != 0)  { cuMemFree_v2(_cdRope); _cdRope = 0; }
        if (_cdMod != 0)   { cuMemFree_v2(_cdMod); _cdMod = 0; }
        if (_cdHead != 0)  { cuMemFree_v2(_cdHead); _cdHead = 0; }
        if (_cdSmall != 0) { cuMemFree_v2(_cdSmall); _cdSmall = 0; }
        if (_cdLat != 0)   { cuMemFree_v2(_cdLat); _cdLat = 0; }
        if (_cdVel != 0)   { cuMemFree_v2(_cdVel); _cdVel = 0; }
        if (_cdAuxW != 0)  { cuMemFree_v2(_cdAuxW); _cdAuxW = 0; }
        if (_cuStreamComp != IntPtr.Zero) { cuStreamDestroy_v2(_cuStreamComp); _cuStreamComp = IntPtr.Zero; }
        if (_cuStreamCopy != IntPtr.Zero) { cuStreamDestroy_v2(_cuStreamCopy); _cuStreamCopy = IntPtr.Zero; }
        if (_cuMod != IntPtr.Zero) { cuModuleUnload(_cuMod); _cuMod = IntPtr.Zero; }
        if (_cuCtx != IntPtr.Zero) { if (_cuDev >= 0) cuDevicePrimaryCtxRelease_v2(_cuDev); _cuCtx = IntPtr.Zero; _cuDev = -1; }
        _useCuda = false; _maxCachedLayers = 0; _staticWeightsUploaded = false; _persistCapTok = 0; _persistImg = 0;
    }

    static bool InitCuda(int nTok, int nImg) {
        if (Environment.GetEnvironmentVariable("FORCE_CPU") == "1" || Environment.GetEnvironmentVariable("FORCE_OPENCL") == "1") return false;
        bool wantPersist = Environment.GetEnvironmentVariable("PERSIST_VRAM") == "1";
        _useSage = (Environment.GetEnvironmentVariable("DISABLE_SAGE") != "1");

        // Fast-path: reuse persistent CUDA context & cached 42 layers across turns (0.00s startup!)
        if (_useCuda && _cuCtx != IntPtr.Zero) {
            if (cuCtxSetCurrent(_cuCtx) == 0 && nTok <= _persistCapTok && nImg == _persistImg) {
                Log("GPU", string.Format("PERSISTENT VRAM HOT-HIT | {0} | {1} | Cached={2}/42 | TxtGPU={3} | 0.00s init",
                    _useCublas ? ("cuBLAS INT8 (" + _cbDllName + ")") : "Pure PTX INT8",
                    _useSage ? "SageAttn-v5" : "FlashAttn-v4", _maxCachedLayers, _txtWeightsOnGpu ? "ON" : "OFF"));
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
            // On Windows WDDM 8GB GPUs, desktop/browser apps hold ~1.2-1.9 GiB shadow VRAM that cuMemGetInfo only subtracts after commit!
            // Keep ~2050 MiB cuMemGetInfo reserve on 8GB GPUs (so real physical free stays ~550+ MiB -> ZERO WDDM paging + cuDNN 9 VAE always fits!)
            // On >=10GB GPUs, reserve 512 MiB -> caches 42/42 layers 100% resident!
            ulong reserveB = (wantPersist && totB >= (9500UL << 20)) ? (512UL << 20)
                           : (wantPersist && totB >= (7500UL << 20)) ? (2050UL << 20)
                           : Math.Max(640UL << 20, totB / 10UL);
            ulong safeFreeB = freeB > reserveB ? (freeB - reserveB) : 0UL;

            int capTok = wantPersist ? Math.Max(nTok, nImg + 256) : nTok;
            long nPad = ((capTok + 127L) / 128L) * 128L;
            ulong szX = (ulong)(nPad * 3072L * 4L), szY = (ulong)(nPad * 3072L * 4L);
            ulong szXi8 = (ulong)(nPad * 8192L), szXsc = (ulong)(nPad * 4L);
            ulong szWork = (ulong)(nPad * 16384L * 4L);
            ulong szRope = (ulong)(capTok * 128L * 4L), szMod = 18432UL * 4UL, szHead = 6144UL * 4UL;
            ulong szSmall = (ulong)(42L * S_STRIDE), szLat = (ulong)(nImg * 128L * 4L), szSlot = (ulong)L_SZ_TOT;
            ulong actReq = ((szWork + 255UL) & ~255UL) + ((szX + 255UL) & ~255UL) + ((szY + 255UL) & ~255UL) + ((szXi8 + 255UL) & ~255UL) + ((szXsc + 255UL) & ~255UL);
            bool useSharedArena = wantPersist && (totB >= (7500UL << 20)) && (actReq <= SHARED_ARENA_BYTES);
            ulong baseReq = (useSharedArena ? SHARED_ARENA_BYTES : actReq) + szRope + szMod + szHead + szSmall + szLat * 2UL + (ulong)A_SZ_TOT;

            Log("AUTO", string.Format("Detected CUDA GPU: {0} (sm_{1}{2}) | Free={3} MiB / Total={4} MiB | SafeAvail={5} MiB",
                bestName, bestMaj, bestMin, freeB >> 20, totB >> 20, safeFreeB >> 20));
            if (safeFreeB < baseReq + 2UL * szSlot + (64UL << 20)) {
                wantPersist = false;
                reserveB = Math.Max(640UL << 20, totB / 10UL);
                safeFreeB = freeB > reserveB ? (freeB - reserveB) : 0UL;
                if (safeFreeB < baseReq + 2UL * szSlot + (64UL << 20)) { ReleaseCuda(); return false; }
            }

            byte[] ptxBytes = Encoding.ASCII.GetBytes(BuildMossPtx() + "\0");
            byte[] errLog = new byte[8192]; int mr;
            fixed (byte* pErr = errLog) {
                int[] opts = new[] { 5, 6 }; IntPtr[] vals = new[] { (IntPtr)pErr, (IntPtr)errLog.Length };
                mr = cuModuleLoadDataEx(out _cuMod, ptxBytes, 2, opts, vals);
            }
            if (mr != 0) { Log("WARN", "CUDA PTX JIT failed: " + Encoding.ASCII.GetString(errLog).TrimEnd('\0')); ReleaseCuda(); return false; }
            int fk = 0;
            fk |= cuModuleGetFunction(out _fI8GemmTc,   _cuMod, "int8_gemm_tc");
            fk |= cuModuleGetFunction(out _fRmsNorm,    _cuMod, "moss_rmsnorm_mod");
            fk |= cuModuleGetFunction(out _fRmsFwhtQ,   _cuMod, "rmsnorm_fwht256_quant_i8");
            fk |= cuModuleGetFunction(out _fFwhtQ,      _cuMod, "fwht256_quant_i8");
            fk |= cuModuleGetFunction(out _fSituFwhtQ,  _cuMod, "situ_fwht256_quant_i8");
            fk |= cuModuleGetFunction(out _fQkRopeF16,  _cuMod, "qk_norm_rope_f16");
            fk |= cuModuleGetFunction(out _fQkRopeSage, _cuMod, "qk_norm_rope_sage");
            fk |= cuModuleGetFunction(out _fSdpaF16,    _cuMod, "sdpa24_flash_f16");
            fk |= cuModuleGetFunction(out _fSdpaSage,   _cuMod, "sdpa24_sage_fast");
            fk |= cuModuleGetFunction(out _fResGate,    _cuMod, "res_gate_add");
            fk |= cuModuleGetFunction(out _fBf16Lin,    _cuMod, "bf16_linear_f32");
            fk |= cuModuleGetFunction(out _fBf16Fast,   _cuMod, "bf16_linear_fast");
            if (fk != 0) { ReleaseCuda(); return false; }

            int ea = 0;
            ea |= cuStreamCreate(out _cuStreamComp, 0);
            ea |= cuStreamCreate(out _cuStreamCopy, 1);
            if (useSharedArena && cuMemAlloc_v2(out _cdSharedArena, SHARED_ARENA_BYTES) == 0) {
                _ownsSharedArena = true;
                ulong curOff = 0;
                _cdWork = _cdSharedArena + curOff; curOff += (szWork + 255UL) & ~255UL;
                _cdX    = _cdSharedArena + curOff; curOff += (szX    + 255UL) & ~255UL;
                _cdY    = _cdSharedArena + curOff; curOff += (szY    + 255UL) & ~255UL;
                _cdXi8  = _cdSharedArena + curOff; curOff += (szXi8  + 255UL) & ~255UL;
                _cdXsc  = _cdSharedArena + curOff;
                Environment.SetEnvironmentVariable("SHARED_CUDA_ARENA", _cdSharedArena.ToString() + ":" + SHARED_ARENA_BYTES.ToString());
            } else {
                _ownsSharedArena = false; _cdSharedArena = 0;
                ea |= cuMemAlloc_v2(out _cdX, szX); ea |= cuMemAlloc_v2(out _cdY, szY);
                ea |= cuMemAlloc_v2(out _cdXi8, szXi8); ea |= cuMemAlloc_v2(out _cdXsc, szXsc);
                ea |= cuMemAlloc_v2(out _cdWork, szWork);
            }
            ea |= cuMemAlloc_v2(out _cdRope, szRope);
            ea |= cuMemAlloc_v2(out _cdMod, szMod); ea |= cuMemAlloc_v2(out _cdHead, szHead);
            ea |= cuMemAlloc_v2(out _cdSmall, szSmall); ea |= cuMemAlloc_v2(out _cdLat, szLat);
            ea |= cuMemAlloc_v2(out _cdVel, szLat); ea |= cuMemAlloc_v2(out _cdAuxW, (ulong)A_SZ_TOT);
            if (ea != 0) { ReleaseCuda(); return false; }

            TryInitCublas();
            cuMemsetD8_v2(_cdXi8, 0, szXi8);

            for (int s = 0; s < 2; s++) {
                ea |= cuMemAllocHost_v2(out _hPinW[s], szSlot);
                ea |= cuEventCreate(out _evCopyDone[s], 2);
                ea |= cuEventCreate(out _evCompDone[s], 2);
            }
            if (ea != 0) { ReleaseCuda(); return false; }

            if (_useCublas) {
                ulong dTmpW = 0;
                if (cuMemAlloc_v2(out dTmpW, szSlot) == 0) {
                    int nCu = (int)(((nTok + 15) / 16) * 16), a1 = 1, b0 = 0;
                    _cbGemmEx(_cbHandle, 1, 0, 9216,  nCu, 3072, (IntPtr)(&a1), dTmpW, 3, 3072, _cdXi8, 3, 3072, (IntPtr)(&b0), _cdWork, 10, 9216,  72, 99);
                    _cbGemmEx(_cbHandle, 1, 0, 3072,  nCu, 3072, (IntPtr)(&a1), dTmpW, 3, 3072, _cdXi8, 3, 3072, (IntPtr)(&b0), _cdY,    10, 3072,  72, 99);
                    _cbGemmEx(_cbHandle, 1, 0, 16384, nCu, 3072, (IntPtr)(&a1), dTmpW, 3, 3072, _cdXi8, 3, 3072, (IntPtr)(&b0), _cdWork, 10, 16384, 72, 99);
                    _cbGemmEx(_cbHandle, 1, 0, 3072,  nCu, 8192, (IntPtr)(&a1), dTmpW, 3, 8192, _cdXi8, 3, 8192, (IntPtr)(&b0), _cdY,    10, 3072,  72, 99);
                    cuStreamSynchronize(_cuStreamComp);
                    cuMemFree_v2(dTmpW);
                }
            }

            cuMemGetInfo_v2(out freeB, out totB);
            ulong cacheBudget = freeB > reserveB ? (freeB - reserveB) : 0UL;
            int targetLayers = ((int)(cacheBudget / szSlot) >= 42) ? 42 : Math.Min(42, (int)((cacheBudget > 2UL * szSlot ? (cacheBudget - 2UL * szSlot) : 0UL) / szSlot));
            int actualCached = 0;
            for (int L = 0; L < targetLayers; L++) {
                ulong p; if (cuMemAlloc_v2(out p, szSlot) != 0) break;
                _cdLayerW[L] = p; actualCached++;
            }
            _maxCachedLayers = actualCached;
            if (_maxCachedLayers < 42) {
                for (int s = 0; s < 2; s++) if (_cdWSlot[s] == 0 && cuMemAlloc_v2(out _cdWSlot[s], szSlot) != 0) { ReleaseCuda(); return false; }
                // Pre-allocate pinned host buffers for the uncached tail layers (zero CPU memcpy & zero stall during steps!)
                if (wantPersist && (42 - _maxCachedLayers) <= 12) {
                    for (int L = _maxCachedLayers; L < 42; L++) {
                        IntPtr hp;
                        if (cuMemAllocHost_v2(out hp, szSlot) == 0) _hPinTail[L] = hp;
                    }
                }
            }
            cuMemGetInfo_v2(out freeB, out totB);
            _cudaPersistent = wantPersist && (_maxCachedLayers >= 20) && (freeB >= (_ownsSharedArena ? (180UL << 20) : (1150UL << 20)));
            _persistCapTok = capTok; _persistImg = nImg; _staticWeightsUploaded = false;
            Log("GPU", string.Format("CUDA EXTREME v5 ACTIVE ({0} + {1} + SharedArena={2}) | Cached={3}/42 (PinTail={4}) | Persist={5} | FreeVRAM={6} MiB",
                _useCublas ? ("cuBLAS INT8 " + _cbDllName) : "Pure PTX 128x128 IMMA",
                _useSage ? "SageAttn-v5" : "FlashAttn-v4",
                _ownsSharedArena ? "960MiB" : "OFF",
                _maxCachedLayers, (_maxCachedLayers < 42 && _hPinTail[_maxCachedLayers] != IntPtr.Zero) ? (42 - _maxCachedLayers) : 0,
                _cudaPersistent ? "ON" : "OFF", freeB >> 20));
            return true;
        } catch (Exception ex) {
            Log("WARN", "CUDA init skipped (" + ex.Message + ") -> checking OpenCL/CPU.");
            ReleaseCuda(); return false;
        }
    }

    static void PackLayerParallel(byte* dst, Func<string, IntPtr> PtrOf, string lp) {
        IntPtr p0 = PtrOf(lp + "proj.qkv.weight"), p1 = PtrOf(lp + "proj.o.weight");
        IntPtr p2 = PtrOf(lp + "proj.ffn_up_gate.weight"), p3 = PtrOf(lp + "proj.ffn_down.weight");
        Parallel.Invoke(
            () => Buffer.MemoryCopy((void*)p0, dst + L_OFF_QKV, L_SZ_QKV, L_SZ_QKV),
            () => Buffer.MemoryCopy((void*)p1, dst + L_OFF_O,   L_SZ_O,   L_SZ_O),
            () => Buffer.MemoryCopy((void*)p2, dst + L_OFF_UP,  L_SZ_UP,  L_SZ_UP),
            () => Buffer.MemoryCopy((void*)p3, dst + L_OFF_DN,  L_SZ_DN,  L_SZ_DN)
        );
    }

    static void UploadStaticGpuWeights(Func<string, IntPtr> PtrOf, string P) {
        byte[] meta = new byte[42L * S_STRIDE];
        fixed (byte* pM = meta) {
            for (int L = 0; L < 42; L++) {
                string lp = P + "layers." + L + "."; byte* row = pM + L * S_STRIDE;
                Buffer.MemoryCopy((void*)PtrOf(lp + "norm1.weight"),                 row + S_OFF_N1,   6144,  6144);
                Buffer.MemoryCopy((void*)PtrOf(lp + "norm2.weight"),                 row + S_OFF_N2,   6144,  6144);
                Buffer.MemoryCopy((void*)PtrOf(lp + "q_norm.weight"),                row + S_OFF_QN,   256,   256);
                Buffer.MemoryCopy((void*)PtrOf(lp + "k_norm.weight"),                row + S_OFF_KN,   256,   256);
                Buffer.MemoryCopy((void*)PtrOf(lp + "proj.qkv.weight_scale"),        row + S_OFF_SQKV, 36864, 36864);
                Buffer.MemoryCopy((void*)PtrOf(lp + "proj.o.weight_scale"),          row + S_OFF_SO,   12288, 12288);
                Buffer.MemoryCopy((void*)PtrOf(lp + "proj.ffn_up_gate.weight_scale"),row + S_OFF_SUP,  65536, 65536);
                Buffer.MemoryCopy((void*)PtrOf(lp + "proj.ffn_down.weight_scale"),   row + S_OFF_SDN,  12288, 12288);
            }
            cuMemcpyHtoD_v2(_cdSmall, (IntPtr)pM, (ulong)meta.Length);
        }
        byte[] aux = new byte[A_SZ_TOT];
        fixed (byte* pA = aux) {
            Buffer.MemoryCopy((void*)PtrOf(P + "video_embedder.weight"),      pA + A_OFF_VEW, 786432, 786432);
            Buffer.MemoryCopy((void*)PtrOf(P + "video_embedder.bias"),        pA + A_OFF_VEB, 6144,   6144);
            Buffer.MemoryCopy((void*)PtrOf(P + "final_norm_video.weight"),    pA + A_OFF_FNW, 6144,   6144);
            Buffer.MemoryCopy((void*)PtrOf(P + "final_linear_video.weight"),  pA + A_OFF_FLW, 786432, 786432);
            cuMemcpyHtoD_v2(_cdAuxW, (IntPtr)pA, (ulong)aux.Length);
        }
    }

    static void TryCacheTextEmbedderGpu(Dictionary<string, TensorInfo> tensors, byte* basePtr, string P) {
        if (_txtWeightsOnGpu || !_cudaPersistent) return;
        ulong freeB, totB; cuMemGetInfo_v2(out freeB, out totB);
        // Only cache text_embedder (~456 MiB) on >=11 GiB GPUs (on 8 GiB GPUs, save VRAM for 42/42 MOSS + cuDNN VAE; pinned bf16_linear_fast is already ~55ms!)
        if (totB < (10500UL << 20) || freeB < (1200UL << 20)) return;
        var keys = new List<string> { P + "text_embedder.proj.weight", P + "text_embedder.proj.bias" };
        for (int b = 0; b < 2; b++) {
            string bp = P + "text_embedder.blocks." + b + ".";
            keys.AddRange(new[] {
                bp + "qkv.weight", bp + "qkv.bias", bp + "proj.weight", bp + "proj.bias",
                bp + "ffn_gate.weight", bp + "ffn_gate.bias", bp + "ffn_up.weight", bp + "ffn_up.bias",
                bp + "ffn_down.weight", bp + "ffn_down.bias"
            });
        }
        long totBytes = 0;
        foreach (var k in keys) { TensorInfo ti; if (!tensors.TryGetValue(k, out ti)) return; totBytes += (ti.Length + 255L) & ~255L; }
        if (freeB < (ulong)totBytes + (1240UL << 20)) return;
        if (cuMemAlloc_v2(out _cdTxtWSlab, (ulong)totBytes) != 0) { _cdTxtWSlab = 0; return; }
        long cur = 0; _gpuTxtW.Clear();
        foreach (var k in keys) {
            var ti = tensors[k];
            ulong dst = _cdTxtWSlab + (ulong)cur;
            _gpuTxtW[k] = dst;
            long len = ti.Length;
            // Stage through pinned _hPinW[0] in chunks <= L_SZ_TOT for max PCIe bandwidth
            byte* src = basePtr + ti.Offset;
            Buffer.MemoryCopy(src, (void*)_hPinW[0], len, len);
            cuMemcpyHtoD_v2(dst, _hPinW[0], (ulong)len);
            cur += (len + 255L) & ~255L;
        }
        _txtWeightsOnGpu = true;
        cuMemGetInfo_v2(out freeB, out totB);
        Log("GPU", string.Format("Cached text_embedder weights on GPU ({0:F1} MiB) | FreeVRAM={1} MiB", totBytes / 1048576.0, freeB >> 20));
    }

    // Fast coalesced GPU BF16 linear for text_embedder (uses GPU-cached weights if resident, else pinned staging + bf16_linear_fast!)
    static void GpuBf16LinearHost(float[] inp, float[] outp, string wk, string bk, ushort* pW, ushort* pB, int N, int K, int O) {
        ulong dW, dB;
        if (_txtWeightsOnGpu && _gpuTxtW.TryGetValue(wk, out dW)) {
            dB = (bk != null && _gpuTxtW.ContainsKey(bk)) ? _gpuTxtW[bk] : 0UL;
        } else {
            dW = _cdWork;
            dB = _cdWork + (64UL << 20);
            long wBytes = (long)O * K * 2L;
            if (_hPinW[0] != IntPtr.Zero && wBytes <= L_SZ_TOT) {
                Buffer.MemoryCopy(pW, (void*)_hPinW[0], wBytes, wBytes);
                cuMemcpyHtoD_v2(dW, _hPinW[0], (ulong)wBytes);
            } else {
                cuMemcpyHtoD_v2(dW, (IntPtr)pW, (ulong)wBytes);
            }
            if (pB != null) cuMemcpyHtoD_v2(dB, (IntPtr)pB, (ulong)(O * 2));
        }
        ulong dIn  = _cdWork + (80UL << 20);
        ulong dOut = _cdWork + (96UL << 20);
        uint hasB = (pB != null) ? 1U : 0U;
        fixed (float* pIn = inp, pOut = outp) {
            cuMemcpyHtoD_v2(dIn, (IntPtr)pIn, (ulong)((long)N * K * 4L));
            uint uN = (uint)N, uK = (uint)K, uO = (uint)O;
            cuLaunchKernel(_fBf16Fast, uO, (uN + 31) >> 5, 1, 64, 1, 1, 0, _cuStreamComp,
                new[]{(IntPtr)(&dIn),(IntPtr)(&dW),(IntPtr)(&dB),(IntPtr)(&dOut),(IntPtr)(&uN),(IntPtr)(&uK),(IntPtr)(&uO),(IntPtr)(&hasB)}, IntPtr.Zero);
            cuStreamSynchronize(_cuStreamComp);
            cuMemcpyDtoH_v2((IntPtr)pOut, dOut, (ulong)((long)N * O * 4L));
        }
    }

    static void LaunchI8GemmTc(ulong dW, ulong dWsc, ulong dOut, uint N, uint K, uint O) {
        if (_useCublas) {
            int nCu = (int)(((N + 15U) / 16U) * 16U);
            int alphaI = 1, betaI = 0;
            int st = _cbGemmEx(_cbHandle, 1, 0, (int)O, nCu, (int)K,
                (IntPtr)(&alphaI), dW, 3, (int)K, _cdXi8, 3, (int)K,
                (IntPtr)(&betaI), dOut, 10, (int)O, 72, 99);
            if (st != 0) throw new Exception("cublasGemmEx INT8 error: " + st);
            return;
        }
        ulong a0 = _cdXi8, a1 = _cdXsc, a2 = dW, a3 = dWsc, a4 = dOut;
        uint a5 = N, a6 = K, a7 = O;
        int err = cuLaunchKernel(_fI8GemmTc, O / 128, (N + 127) / 128, 1, 256, 1, 1, 0, _cuStreamComp,
            new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2),(IntPtr)(&a3),(IntPtr)(&a4),(IntPtr)(&a5),(IntPtr)(&a6),(IntPtr)(&a7)}, IntPtr.Zero);
        if (err != 0) throw new Exception("int8_gemm_tc launch error: " + err);
    }

    static void RunStepCuda(float[] lat, float[] vel, float[] X_TXT, float[] MOD, float[] HEAD, int nTok, int nImg, int nText,
                            Func<string, IntPtr> PtrOf, string P, int step, int steps) {
        fixed (float* pLat = lat, pTxt = X_TXT, pMod = MOD, pHead = HEAD) {
            cuMemcpyHtoD_v2(_cdLat, (IntPtr)pLat, (ulong)((long)nImg * 128L * 4L));
            cuMemcpyHtoD_v2(_cdX + (ulong)((long)nImg * 3072L * 4L), (IntPtr)pTxt, (ulong)((long)nText * 3072L * 4L));
            cuMemcpyHtoD_v2(_cdMod, (IntPtr)pMod, 18432UL * 4UL);
            cuMemcpyHtoD_v2(_cdHead, (IntPtr)pHead, 6144UL * 4UL);
        }
        {
            ulong a0 = _cdLat, a1 = _cdAuxW + (ulong)A_OFF_VEW, a2 = _cdAuxW + (ulong)A_OFF_VEB, a3 = _cdX;
            uint a4 = (uint)nImg, a5 = 128, a6 = 3072, a7 = 1;
            cuLaunchKernel(_fBf16Lin, (3072 + 15) / 16, (a4 + 15) / 16, 1, 16, 16, 1, 0, _cuStreamComp,
                new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2),(IntPtr)(&a3),(IntPtr)(&a4),(IntPtr)(&a5),(IntPtr)(&a6),(IntPtr)(&a7)}, IntPtr.Zero);
        }

        long nPad = ((nTok + 127L) / 128L) * 128L;
        ulong dQkv  = _cdWork;
        ulong szQkv = (ulong)(nPad * 9216L * 4L);
        ulong szHeadF16 = (ulong)(24L * (long)nTok * 128L * 2L);
        ulong szHeadI8  = (ulong)(24L * (long)nTok * 128L);
        ulong szHeadSc  = (ulong)((24L * (long)nTok * 4L + 255L) & ~255L);
        ulong dQ16  = _cdWork + szQkv;
        ulong dK16  = dQ16 + szHeadF16;
        ulong dV16  = dK16 + szHeadF16;
        ulong dQ8   = _cdWork + szQkv;
        ulong dK8   = dQ8 + szHeadI8;
        ulong dQsc  = dK8 + szHeadI8;
        ulong dKsc  = dQsc + szHeadSc;
        ulong dVs16 = dKsc + szHeadSc;
        ulong dAttn = _cdWork;
        ulong dFfn  = _cdWork;
        uint uN = (uint)nTok, uIsI32 = _useCublas ? 1U : 0U;
        float flashScaleLog2 = (float)(1.0 / Math.Sqrt(128.0) * 1.4426950408889634);

        Action<int, int> asyncUploadLayer = (layerIdx, pinSlot) => {
            ulong dst = (layerIdx < _maxCachedLayers) ? _cdLayerW[layerIdx] : _cdWSlot[pinSlot];
            if (layerIdx >= _maxCachedLayers && _hPinTail[layerIdx] != IntPtr.Zero) {
                // Zero-stall pure hardware DMA from pre-packed pinned host buffer (0 CPU memcpy, 0 cuStreamSynchronize!)
                if (!_tailPacked[layerIdx]) {
                    PackLayerParallel((byte*)_hPinTail[layerIdx], PtrOf, P + "layers." + layerIdx + ".");
                    _tailPacked[layerIdx] = true;
                }
                cuMemcpyHtoDAsync_v2(dst, _hPinTail[layerIdx], (ulong)L_SZ_TOT, _cuStreamCopy);
                cuEventRecord(_evCopyDone[pinSlot], _cuStreamCopy);
                return;
            }
            cuStreamSynchronize(_cuStreamCopy);
            PackLayerParallel((byte*)_hPinW[pinSlot], PtrOf, P + "layers." + layerIdx + ".");
            cuMemcpyHtoDAsync_v2(dst, _hPinW[pinSlot], (ulong)L_SZ_TOT, _cuStreamCopy);
            cuEventRecord(_evCopyDone[pinSlot], _cuStreamCopy);
            if (layerIdx < _maxCachedLayers) _layerCached[layerIdx] = true;
        };

        // Find first layer in this step that isn't already resident in VRAM
        // For pre-packed tail layers, kick off the first uncached layer EARLY (at L=0!) so it arrives long before L=_maxCachedLayers!
        int firstUncached = -1;
        for (int L = 0; L < 42; L++) { if (L >= _maxCachedLayers || !_layerCached[L]) { firstUncached = L; break; } }
        if (firstUncached >= 0) {
            asyncUploadLayer(firstUncached, 0);
            if (firstUncached >= _maxCachedLayers && firstUncached + 1 < 42 && _hPinTail[firstUncached + 1] != IntPtr.Zero) {
                asyncUploadLayer(firstUncached + 1, 1);
            }
        }

        for (int L = 0; L < 42; L++) {
            ulong wBase; int slot = -1;
            if (L < _maxCachedLayers) {
                wBase = _cdLayerW[L];
                if (firstUncached >= 0 && L >= firstUncached) {
                    slot = (L - firstUncached) & 1;
                    cuStreamWaitEvent(_cuStreamComp, _evCopyDone[slot], 0);
                    if (L + 1 < 42 && (L + 1 >= _maxCachedLayers || !_layerCached[L + 1])) {
                        asyncUploadLayer(L + 1, 1 - slot);
                    }
                }
            } else {
                slot = (L - firstUncached) & 1;
                wBase = _cdWSlot[slot];
                cuStreamWaitEvent(_cuStreamComp, _evCopyDone[slot], 0);
                // If we pre-queued slot 0 & slot 1 at step start, only queue L+2 after L finishes!
                bool preQueued2 = (firstUncached >= _maxCachedLayers && firstUncached + 1 < 42 && _hPinTail[firstUncached + 1] != IntPtr.Zero);
                if (!preQueued2 && L + 1 < 42) {
                    int nslot = 1 - slot;
                    if (L > _maxCachedLayers) cuStreamWaitEvent(_cuStreamCopy, _evCompDone[nslot], 0);
                    asyncUploadLayer(L + 1, nslot);
                }
            }

            ulong sBase = _cdSmall + (ulong)((long)L * S_STRIDE);

            // 1. FUSED RMSNorm1 + Mod + Warp-FWHT256 + INT8 Quant
            { ulong a0=_cdX,a1=sBase+S_OFF_N1,a2=_cdMod,a5=_cdXi8,a6=_cdXsc; uint a3=0,a4=3072;
              cuLaunchKernel(_fRmsFwhtQ, uN, 1, 1, 256, 1, 1, 0, _cuStreamComp, new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2),(IntPtr)(&a3),(IntPtr)(&a4),(IntPtr)(&a5),(IntPtr)(&a6)}, IntPtr.Zero); }
            // 2. INT8 IMMA GEMM: QKV (cuBLAS 124 TOPS or Pure PTX fallback)
            LaunchI8GemmTc(wBase + L_OFF_QKV, sBase + S_OFF_SQKV, dQkv, uN, 3072, 9216);
            // 3 & 4. SageAttention-v5 (INT8 Q@K^T 162.6 TOPS + FP16-accum P@V 81.3 TFLOPS -> 3.38 ms/layer!) or FlashAttn-v4 fallback
            if (_useSage) {
                { ulong a0=dQkv,a1=sBase+S_OFF_QN,a2=sBase+S_OFF_KN,a3=_cdRope,a4=dQ8,a5=dK8,a6=dQsc,a7=dKsc,a8=dVs16,a10=_cdXsc,a11=sBase+S_OFF_SQKV; uint a9=uN,a12=uIsI32;
                  cuLaunchKernel(_fQkRopeSage, 24, uN, 1, 64, 1, 1, 0, _cuStreamComp, new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2),(IntPtr)(&a3),(IntPtr)(&a4),(IntPtr)(&a5),(IntPtr)(&a6),(IntPtr)(&a7),(IntPtr)(&a8),(IntPtr)(&a9),(IntPtr)(&a10),(IntPtr)(&a11),(IntPtr)(&a12)}, IntPtr.Zero); }
                { ulong a0=dQ8,a1=dK8,a2=dQsc,a3=dKsc,a4=dVs16,a5=dAttn; uint a6=uN; float a7=flashScaleLog2;
                  cuLaunchKernel(_fSdpaSage, (uN + 63) / 64, 24, 1, 32, 4, 1, 0, _cuStreamComp, new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2),(IntPtr)(&a3),(IntPtr)(&a4),(IntPtr)(&a5),(IntPtr)(&a6),(IntPtr)(&a7)}, IntPtr.Zero); }
            } else {
                { ulong a0=dQkv,a1=sBase+S_OFF_QN,a2=sBase+S_OFF_KN,a3=_cdRope,a4=dQ16,a5=dK16,a6=dV16,a8=_cdXsc,a9=sBase+S_OFF_SQKV; uint a7=uN,a10=uIsI32;
                  cuLaunchKernel(_fQkRopeF16, 24, uN, 1, 64, 1, 1, 0, _cuStreamComp, new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2),(IntPtr)(&a3),(IntPtr)(&a4),(IntPtr)(&a5),(IntPtr)(&a6),(IntPtr)(&a7),(IntPtr)(&a8),(IntPtr)(&a9),(IntPtr)(&a10)}, IntPtr.Zero); }
                { ulong a0=dQ16,a1=dK16,a2=dV16,a3=dAttn; uint a4=uN; float a5=flashScaleLog2;
                  cuLaunchKernel(_fSdpaF16, (uN + 63) / 64, 24, 1, 32, 4, 1, 0, _cuStreamComp, new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2),(IntPtr)(&a3),(IntPtr)(&a4),(IntPtr)(&a5)}, IntPtr.Zero); }
            }
            // 5. Warp-FWHT256 + O Proj + Fused Dequant ResGate
            { ulong a0=dAttn,a1=_cdXi8,a2=_cdXsc; uint a3=3072;
              cuLaunchKernel(_fFwhtQ, uN, 1, 1, 256, 1, 1, 0, _cuStreamComp, new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2),(IntPtr)(&a3)}, IntPtr.Zero); }
            LaunchI8GemmTc(wBase + L_OFF_O, sBase + S_OFF_SO, _cdY, uN, 3072, 3072);
            { ulong a0=_cdX,a1=_cdY,a2=_cdMod,a4=_cdXsc,a5=sBase+S_OFF_SO; uint a3=6144,a6=uIsI32;
              cuLaunchKernel(_fResGate, 12, uN, 1, 256, 1, 1, 0, _cuStreamComp, new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2),(IntPtr)(&a3),(IntPtr)(&a4),(IntPtr)(&a5),(IntPtr)(&a6)}, IntPtr.Zero); }
            // 6. FUSED RMSNorm2 + Mod + Warp-FWHT256 -> FFN Up/Gate -> FUSED Dequant+SiTU+Warp-FWHT256 -> FFN Down + Fused Dequant ResGate
            { ulong a0=_cdX,a1=sBase+S_OFF_N2,a2=_cdMod,a5=_cdXi8,a6=_cdXsc; uint a3=9216,a4=12288;
              cuLaunchKernel(_fRmsFwhtQ, uN, 1, 1, 256, 1, 1, 0, _cuStreamComp, new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2),(IntPtr)(&a3),(IntPtr)(&a4),(IntPtr)(&a5),(IntPtr)(&a6)}, IntPtr.Zero); }
            LaunchI8GemmTc(wBase + L_OFF_UP, sBase + S_OFF_SUP, dFfn, uN, 3072, 16384);
            { ulong a0=dFfn,a1=_cdXi8,a2=_cdXsc,a4=sBase+S_OFF_SUP; uint a3=8192,a5=uIsI32;
              cuLaunchKernel(_fSituFwhtQ, uN, 1, 1, 256, 1, 1, 0, _cuStreamComp, new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2),(IntPtr)(&a3),(IntPtr)(&a4),(IntPtr)(&a5)}, IntPtr.Zero); }
            LaunchI8GemmTc(wBase + L_OFF_DN, sBase + S_OFF_SDN, _cdY, uN, 8192, 3072);
            { ulong a0=_cdX,a1=_cdY,a2=_cdMod,a4=_cdXsc,a5=sBase+S_OFF_SDN; uint a3=15360,a6=uIsI32;
              cuLaunchKernel(_fResGate, 12, uN, 1, 256, 1, 1, 0, _cuStreamComp, new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2),(IntPtr)(&a3),(IntPtr)(&a4),(IntPtr)(&a5),(IntPtr)(&a6)}, IntPtr.Zero); }

            if (slot >= 0 && L >= _maxCachedLayers) {
                cuEventRecord(_evCompDone[slot], _cuStreamComp);
                // When preQueued2 is active, kick off L+2 into this same slot once L's compute finishes!
                bool preQueued2 = (firstUncached >= _maxCachedLayers && firstUncached + 1 < 42 && _hPinTail[firstUncached + 1] != IntPtr.Zero);
                if (preQueued2 && L + 2 < 42) {
                    cuStreamWaitEvent(_cuStreamCopy, _evCompDone[slot], 0);
                    asyncUploadLayer(L + 2, slot);
                }
            }
        }

        // GPU Final Video Norm + Final Linear Video -> dVel [nImg, 128] (ZERO mid-step stalls!)
        { ulong a0=_cdX,a1=_cdY,a2=_cdAuxW+(ulong)A_OFF_FNW,a3=_cdHead; uint a4=0,a5=3072;
          cuLaunchKernel(_fRmsNorm, (uint)nImg, 1, 1, 256, 1, 1, 0, _cuStreamComp, new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2),(IntPtr)(&a3),(IntPtr)(&a4),(IntPtr)(&a5)}, IntPtr.Zero); }
        { ulong a0=_cdY,a1=_cdAuxW+(ulong)A_OFF_FLW,a2=0,a3=_cdVel; uint a4=(uint)nImg,a5=3072,a6=128,a7=0;
          cuLaunchKernel(_fBf16Lin, (128+15)/16, (a4+15)/16, 1, 16, 16, 1, 0, _cuStreamComp, new[]{(IntPtr)(&a0),(IntPtr)(&a1),(IntPtr)(&a2),(IntPtr)(&a3),(IntPtr)(&a4),(IntPtr)(&a5),(IntPtr)(&a6),(IntPtr)(&a7)}, IntPtr.Zero); }
        cuStreamSynchronize(_cuStreamComp);
        fixed (float* pVel = vel) cuMemcpyDtoH_v2((IntPtr)pVel, _cdVel, (ulong)((long)nImg * 128L * 4L));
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

    static bool _useGpu = false, _useGpuSdpa = false;
    static int _chunkN = 1024;
    static IntPtr _clCtx, _clQueue, _clProg, _kI8Gemm, _kBf16Lin, _kSdpaFlash;
    static IntPtr _dXi16, _dXsc, _dXf32, _dOut, _dW, _dWsc, _dBias, _dQkv, _dAttn;

    const string CL_SRC = @"
__kernel void int8_gemm_tiled(__global const short* restrict X, __global const float* restrict XSC,
    __global const char* restrict W, __global const float* restrict WSC, __global float* restrict OUT, const int N, const int K, const int O) {
    int lx=get_local_id(0), ly=get_local_id(1), o0=get_group_id(0)*64+lx*4, n0=get_group_id(1)*64+ly*4;
    __local short sX[64][32]; __local char sW[64][32]; int acc[4][4];
    for(int i=0;i<4;i++) for(int j=0;j<4;j++) acc[i][j]=0;
    int tid=ly*16+lx, r0=tid>>2, c0=(tid&3)<<3;
    for(int kt=0;kt<K;kt+=32){
        int gn=get_group_id(1)*64+r0, go=get_group_id(0)*64+r0;
        if(gn<N){__global const short* xp=X+(long)gn*K+kt+c0;for(int c=0;c<8;c++)sX[r0][c0+c]=xp[c];}else{for(int c=0;c<8;c++)sX[r0][c0+c]=0;}
        if(go<O){__global const char* wp=W+(long)go*K+kt+c0;for(int c=0;c<8;c++)sW[r0][c0+c]=wp[c];}else{for(int c=0;c<8;c++)sW[r0][c0+c]=0;}
        barrier(CLK_LOCAL_MEM_FENCE);
        for(int k=0;k<32;k++){int x0=sX[ly*4][k],x1=sX[ly*4+1][k],x2=sX[ly*4+2][k],x3=sX[ly*4+3][k],w0=sW[lx*4][k],w1=sW[lx*4+1][k],w2=sW[lx*4+2][k],w3=sW[lx*4+3][k];
            acc[0][0]+=x0*w0;acc[0][1]+=x0*w1;acc[0][2]+=x0*w2;acc[0][3]+=x0*w3;acc[1][0]+=x1*w0;acc[1][1]+=x1*w1;acc[1][2]+=x1*w2;acc[1][3]+=x1*w3;
            acc[2][0]+=x2*w0;acc[2][1]+=x2*w1;acc[2][2]+=x2*w2;acc[2][3]+=x2*w3;acc[3][0]+=x3*w0;acc[3][1]+=x3*w1;acc[3][2]+=x3*w2;acc[3][3]+=x3*w3;}
        barrier(CLK_LOCAL_MEM_FENCE);
    }
    for(int i=0;i<4;i++){int gn=n0+i;if(gn>=N)continue;float xsc=XSC[gn];for(int j=0;j<4;j++){int go=o0+j;if(go<O)OUT[(long)gn*O+go]=(float)acc[i][j]*xsc*WSC[go];}}
}
__kernel void bf16_linear(__global const float* restrict X, __global const ushort* restrict W, __global const ushort* restrict B,
    __global float* restrict OUT, const int N, const int K, const int O, const int hasBias) {
    int go=get_global_id(0), gn=get_global_id(1); if(go>=O||gn>=N)return;
    __global const float* xp=X+(long)gn*K; __global const ushort* wp=W+(long)go*K; float s=0.0f;
    for(int k=0;k<K;k++){uint bits=((uint)wp[k])<<16; s+=xp[k]*as_float(bits);}
    if(hasBias){uint bbits=((uint)B[go])<<16; s+=as_float(bbits);} OUT[(long)gn*O+go]=s;
}
__kernel void sdpa24_flash(__global const float* restrict QKV, __global float* restrict ATTN, const int nTok, const int qStart, const int qCount) {
    int lane=get_local_id(0), qy=get_local_id(1), tid=qy*16+lane, h=get_group_id(1);
    int tq=qStart+get_group_id(0)*8+qy, validQ=(tq<qStart+qCount)?1:0, d0=lane*8; float qv[8],acc[8];
    if(validQ){__global const float* qp=QKV+(long)tq*9216+h*128+d0;for(int i=0;i<8;i++){qv[i]=qp[i];acc[i]=0;}}else{for(int i=0;i<8;i++){qv[i]=0;acc[i]=0;}}
    float m_i=-1e30f, l_i=0; __local float sK[16][128],sV[16][128],sPart[8][16][16],sScore[8][16]; int lK=tid>>3, lD=(tid&7)<<4;
    for(int tk0=0;tk0<nTok;tk0+=16){
        int kRem=nTok-tk0; if(kRem>16)kRem=16; int gtk=tk0+lK;
        if(gtk<nTok){__global const float* kp=QKV+(long)gtk*9216+3072+h*128+lD, *vp=QKV+(long)gtk*9216+6144+h*128+lD;for(int i=0;i<16;i++){sK[lK][lD+i]=kp[i];sV[lK][lD+i]=vp[i];}}
        else{for(int i=0;i<16;i++){sK[lK][lD+i]=0;sV[lK][lD+i]=0;}} barrier(CLK_LOCAL_MEM_FENCE);
        for(int k=0;k<kRem;k++){float p=0;for(int i=0;i<8;i++)p+=qv[i]*sK[k][d0+i];sPart[qy][k][lane]=p;} barrier(CLK_LOCAL_MEM_FENCE);
        if(lane<kRem){float dot=0;for(int l=0;l<16;l++)dot+=sPart[qy][lane][l];sScore[qy][lane]=dot*0.088388348f;}else sScore[qy][lane]=-1e30f; barrier(CLK_LOCAL_MEM_FENCE);
        float tmax=-1e30f; for(int k=0;k<kRem;k++)if(sScore[qy][k]>tmax)tmax=sScore[qy][k];
        float m_new=(tmax>m_i)?tmax:m_i, alpha=exp(m_i-m_new); l_i*=alpha; for(int i=0;i<8;i++)acc[i]*=alpha;
        for(int k=0;k<kRem;k++){float w=exp(sScore[qy][k]-m_new);l_i+=w;for(int i=0;i<8;i++)acc[i]+=w*sV[k][d0+i];} m_i=m_new; barrier(CLK_LOCAL_MEM_FENCE);
    }
    if(validQ){float invL=1.0f/l_i; __global float* op=ATTN+(long)tq*3072+h*128+d0; for(int i=0;i<8;i++)op[i]=acc[i]*invL;}
}";

    static void SafeReleaseMem(ref IntPtr m) { if (m != IntPtr.Zero) { clReleaseMemObject(m); m = IntPtr.Zero; } }
    static void ReleaseOpenCL() {
        SafeReleaseMem(ref _dXi16); SafeReleaseMem(ref _dXsc); SafeReleaseMem(ref _dXf32); SafeReleaseMem(ref _dOut);
        SafeReleaseMem(ref _dW); SafeReleaseMem(ref _dWsc); SafeReleaseMem(ref _dBias); SafeReleaseMem(ref _dQkv); SafeReleaseMem(ref _dAttn);
        if (_kI8Gemm != IntPtr.Zero) { clReleaseKernel(_kI8Gemm); _kI8Gemm = IntPtr.Zero; }
        if (_kBf16Lin != IntPtr.Zero) { clReleaseKernel(_kBf16Lin); _kBf16Lin = IntPtr.Zero; }
        if (_kSdpaFlash != IntPtr.Zero) { clReleaseKernel(_kSdpaFlash); _kSdpaFlash = IntPtr.Zero; }
        if (_clProg != IntPtr.Zero) { clReleaseProgram(_clProg); _clProg = IntPtr.Zero; }
        if (_clQueue != IntPtr.Zero) { clReleaseCommandQueue(_clQueue); _clQueue = IntPtr.Zero; }
        if (_clCtx != IntPtr.Zero) { clReleaseContext(_clCtx); _clCtx = IntPtr.Zero; }
        _useGpu = false; _useGpuSdpa = false;
    }

    static bool InitOpenCL(int nTok) {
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
            long wBufBytes = 9216L * 3072L * 2L, fixedBytes = wBufBytes + 18432L * 6L;
            int chunkN = Math.Min(((Math.Max(nTok, 64) + 63) / 64) * 64, 1024);
            long qkvBytes = (long)nTok * 9216L * 4L, attnBytes = (long)nTok * 3072L * 4L;
            bool wantSdpa = ((ulong)qkvBytes <= bestMaxAlloc) && ((ulong)attnBytes <= bestMaxAlloc);
            while (chunkN > 128) {
                long gemmIO = (long)chunkN * (8192L * 2L + 4L + 8192L * 4L + 16384L * 4L);
                long tot = fixedBytes + gemmIO + (wantSdpa ? (qkvBytes + attnBytes) : 0L);
                if ((ulong)(tot >> 20) + 32UL <= safeBudgetMiB && (ulong)((long)chunkN * 16384L * 4L) <= bestMaxAlloc) break;
                chunkN >>= 1;
            }
            long gemmIOFinal = (long)chunkN * (8192L * 2L + 4L + 8192L * 4L + 16384L * 4L);
            if (wantSdpa && (ulong)((fixedBytes + gemmIOFinal + qkvBytes + attnBytes) >> 20) + 32UL > safeBudgetMiB) wantSdpa = false;
            long totalAllocBytes = fixedBytes + gemmIOFinal + (wantSdpa ? (qkvBytes + attnBytes) : 0L);
            if ((ulong)(totalAllocBytes >> 20) + 16UL > safeBudgetMiB || (ulong)wBufBytes > bestMaxAlloc) return false;
            int err;
            _clCtx = clCreateContext(IntPtr.Zero, 1, new[] { bestDev }, IntPtr.Zero, IntPtr.Zero, out err); if (err != 0) { ReleaseOpenCL(); return false; }
            _clQueue = clCreateCommandQueue(_clCtx, bestDev, 0, out err); if (err != 0) { ReleaseOpenCL(); return false; }
            _clProg = clCreateProgramWithSource(_clCtx, 1, new[] { CL_SRC }, null, out err);
            if (clBuildProgram(_clProg, 1, new[] { bestDev }, "-cl-fast-relaxed-math", IntPtr.Zero, IntPtr.Zero) != 0) { ReleaseOpenCL(); return false; }
            int ek1, ek2, ek3;
            _kI8Gemm = clCreateKernel(_clProg, "int8_gemm_tiled", out ek1); _kBf16Lin = clCreateKernel(_clProg, "bf16_linear", out ek2); _kSdpaFlash = clCreateKernel(_clProg, "sdpa24_flash", out ek3);
            if ((ek1|ek2|ek3) != 0) { ReleaseOpenCL(); return false; }
            int e1, e2, e3, e4, e5, e6, e7;
            _dXi16 = clCreateBuffer(_clCtx, 1, (IntPtr)((long)chunkN * 8192L * 2L), IntPtr.Zero, out e1);
            _dXsc  = clCreateBuffer(_clCtx, 1, (IntPtr)((long)chunkN * 4L), IntPtr.Zero, out e2);
            _dXf32 = clCreateBuffer(_clCtx, 1, (IntPtr)((long)chunkN * 8192L * 4L), IntPtr.Zero, out e3);
            _dOut  = clCreateBuffer(_clCtx, 1, (IntPtr)((long)chunkN * 16384L * 4L), IntPtr.Zero, out e4);
            _dW    = clCreateBuffer(_clCtx, 1, (IntPtr)wBufBytes, IntPtr.Zero, out e5);
            _dWsc  = clCreateBuffer(_clCtx, 1, (IntPtr)(18432L * 4L), IntPtr.Zero, out e6);
            _dBias = clCreateBuffer(_clCtx, 1, (IntPtr)(18432L * 2L), IntPtr.Zero, out e7);
            if ((e1|e2|e3|e4|e5|e6|e7) != 0) { ReleaseOpenCL(); return false; }
            if (wantSdpa) {
                int eq, ea; _dQkv = clCreateBuffer(_clCtx, 1, (IntPtr)qkvBytes, IntPtr.Zero, out eq); _dAttn = clCreateBuffer(_clCtx, 1, (IntPtr)attnBytes, IntPtr.Zero, out ea);
                if ((eq|ea) != 0) { SafeReleaseMem(ref _dQkv); SafeReleaseMem(ref _dAttn); wantSdpa = false; totalAllocBytes = fixedBytes + gemmIOFinal; }
            }
            _chunkN = chunkN; _useGpuSdpa = wantSdpa;
            Log("GPU", string.Format("OPENCL STREAMING ACTIVE ({0}) | Alloc={1:F1} MiB / Budget={2} MiB", bestName, totalAllocBytes / 1048576.0, safeBudgetMiB));
            return true;
        } catch { ReleaseOpenCL(); return false; }
    }

    struct TensorInfo { public long Offset; public long Length; public long[] Shape; }
    static Dictionary<string, TensorInfo> ParseSafetensors(string path, out long dataStart) {
        using (var fs = File.OpenRead(path)) {
            byte[] lb = new byte[8]; fs.Read(lb, 0, 8); long hl = BitConverter.ToInt64(lb, 0);
            byte[] hb = new byte[hl]; int rt = 0; while (rt < hl) { int n = fs.Read(hb, rt, (int)(hl - rt)); if (n <= 0) break; rt += n; }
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

    static float Bf16ToF32(ushort u) { uint bits = ((uint)u) << 16; return *(float*)&bits; }
    static void Fwht256InPlace(float* a) {
        for (int len = 1; len < 256; len <<= 2) {
            int step = len << 2;
            for (int i = 0; i < 256; i += step)
                for (int j = 0; j < len; j++) {
                    float a0=a[i+j],a1=a[i+j+len],a2=a[i+j+(len<<1)],a3=a[i+j+len+(len<<1)],s=a0+a1+a2+a3;
                    a[i+j]=s-2f*a3; a[i+j+len]=s-2f*a2; a[i+j+(len<<1)]=s-2f*a1; a[i+j+len+(len<<1)]=s-2f*a0;
                }
        }
        for (int i = 0; i < 256; i++) a[i] *= 0.0625f;
    }

    static ThreadLocal<float[]> _tlsRotBuf = new ThreadLocal<float[]>(() => new float[8192]);
    static void H256RotateAndQuant(float[] inp, short[] xi16, float[] xsc, int N, int K) {
        int nBlocks = K >> 8;
        Parallel.For(0, N, t => {
            float[] tmp = _tlsRotBuf.Value;
            fixed (float* pIn = inp, pTmp = tmp, pSc = xsc) fixed (short* pQ = xi16) {
                Buffer.MemoryCopy(pIn + (long)t * K, pTmp, K * 4, K * 4);
                for (int b = 0; b < nBlocks; b++) Fwht256InPlace(pTmp + b * 256);
                float amax = 1e-6f; for (int i = 0; i < K; i++) { float a = Math.Abs(pTmp[i]); if (a > amax) amax = a; }
                pSc[t] = amax / 1023.0f; float inv = 1023.0f / amax; short* qRow = pQ + (long)t * K;
                for (int i = 0; i < K; i++) qRow[i] = (short)Math.Round(pTmp[i] * inv);
            }
        });
    }

    static void ConvRotInt8Linear(float[] inp, float[] outp, sbyte* pW, float* pWsc, short[] xi16, float[] xsc, int N, int K, int O) {
        H256RotateAndQuant(inp, xi16, xsc, N, K);
        if (_useGpu) {
            int err = 0;
            err |= clEnqueueWriteBuffer(_clQueue, _dW, 0, IntPtr.Zero, (IntPtr)((long)O * K), (IntPtr)pW, 0, null, IntPtr.Zero);
            err |= clEnqueueWriteBuffer(_clQueue, _dWsc, 0, IntPtr.Zero, (IntPtr)(O * 4), (IntPtr)pWsc, 0, null, IntPtr.Zero);
            fixed (short* pQ = xi16) fixed (float* pS = xsc, pOut = outp) {
                for (int n0 = 0; n0 < N; n0 += _chunkN) {
                    int nc = Math.Min(_chunkN, N - n0);
                    err |= clEnqueueWriteBuffer(_clQueue, _dXi16, 1, IntPtr.Zero, (IntPtr)((long)nc * K * 2), (IntPtr)(pQ + (long)n0 * K), 0, null, IntPtr.Zero);
                    err |= clEnqueueWriteBuffer(_clQueue, _dXsc, 1, IntPtr.Zero, (IntPtr)(nc * 4), (IntPtr)(pS + n0), 0, null, IntPtr.Zero);
                    int nA=nc, kA=K, oA=O;
                    clSetKernelArg(_kI8Gemm,0,(IntPtr)IntPtr.Size,ref _dXi16); clSetKernelArg(_kI8Gemm,1,(IntPtr)IntPtr.Size,ref _dXsc);
                    clSetKernelArg(_kI8Gemm,2,(IntPtr)IntPtr.Size,ref _dW); clSetKernelArg(_kI8Gemm,3,(IntPtr)IntPtr.Size,ref _dWsc);
                    clSetKernelArg(_kI8Gemm,4,(IntPtr)IntPtr.Size,ref _dOut); clSetKernelArg(_kI8Gemm,5,(IntPtr)4,ref nA); clSetKernelArg(_kI8Gemm,6,(IntPtr)4,ref kA); clSetKernelArg(_kI8Gemm,7,(IntPtr)4,ref oA);
                    err |= clEnqueueNDRangeKernel(_clQueue, _kI8Gemm, 2, null, new[]{(IntPtr)(((O+63)/64)*16),(IntPtr)(((nc+63)/64)*16)}, new[]{(IntPtr)16,(IntPtr)16}, 0, null, IntPtr.Zero);
                    if (err != 0) { ReleaseOpenCL(); break; }
                    err |= clEnqueueReadBuffer(_clQueue, _dOut, 1, IntPtr.Zero, (IntPtr)((long)nc * O * 4), (IntPtr)(pOut + (long)n0 * O), 0, null, IntPtr.Zero);
                    if (err != 0) { ReleaseOpenCL(); break; }
                }
            }
            if (_useGpu) return;
        }
        Parallel.For(0, O, o => {
            fixed (short* pQ = xi16) fixed (float* pS = xsc, pOut = outp) {
                sbyte* wRow = pW + (long)o * K; float wsc = pWsc[o];
                for (int n = 0; n < N; n++) { short* xRow = pQ + (long)n * K; int acc = 0; for (int k = 0; k < K; k++) acc += xRow[k] * wRow[k]; pOut[(long)n * O + o] = acc * pS[n] * wsc; }
            }
        });
    }

    static void Bf16Linear(float[] inp, int inOff, float[] outp, int outOff, ushort* pW, ushort* pB, int N, int K, int O) {
        long wBytes = (long)O * K * 2L;
        if (_useGpu && N > 1 && (long)N * K * O >= 4000000L && wBytes <= 9216L * 3072L * 2L) {
            int err = 0;
            err |= clEnqueueWriteBuffer(_clQueue, _dW, 0, IntPtr.Zero, (IntPtr)wBytes, (IntPtr)pW, 0, null, IntPtr.Zero);
            int hasB = (pB != null) ? 1 : 0;
            if (hasB == 1) err |= clEnqueueWriteBuffer(_clQueue, _dBias, 0, IntPtr.Zero, (IntPtr)(O * 2), (IntPtr)pB, 0, null, IntPtr.Zero);
            fixed (float* pIn = inp, pOut = outp) {
                for (int n0 = 0; n0 < N; n0 += _chunkN) {
                    int nc = Math.Min(_chunkN, N - n0);
                    err |= clEnqueueWriteBuffer(_clQueue, _dXf32, 1, IntPtr.Zero, (IntPtr)((long)nc * K * 4), (IntPtr)(pIn + inOff + (long)n0 * K), 0, null, IntPtr.Zero);
                    int nA=nc, kA=K, oA=O;
                    clSetKernelArg(_kBf16Lin,0,(IntPtr)IntPtr.Size,ref _dXf32); clSetKernelArg(_kBf16Lin,1,(IntPtr)IntPtr.Size,ref _dW);
                    clSetKernelArg(_kBf16Lin,2,(IntPtr)IntPtr.Size,ref _dBias); clSetKernelArg(_kBf16Lin,3,(IntPtr)IntPtr.Size,ref _dOut);
                    clSetKernelArg(_kBf16Lin,4,(IntPtr)4,ref nA); clSetKernelArg(_kBf16Lin,5,(IntPtr)4,ref kA); clSetKernelArg(_kBf16Lin,6,(IntPtr)4,ref oA); clSetKernelArg(_kBf16Lin,7,(IntPtr)4,ref hasB);
                    err |= clEnqueueNDRangeKernel(_clQueue, _kBf16Lin, 2, null, new[]{(IntPtr)O,(IntPtr)nc}, null, 0, null, IntPtr.Zero);
                    if (err != 0) { ReleaseOpenCL(); break; }
                    err |= clEnqueueReadBuffer(_clQueue, _dOut, 1, IntPtr.Zero, (IntPtr)((long)nc * O * 4), (IntPtr)(pOut + outOff + (long)n0 * O), 0, null, IntPtr.Zero);
                    if (err != 0) { ReleaseOpenCL(); break; }
                }
            }
            if (_useGpu) return;
        }
        Parallel.For(0, O, o => {
            fixed (float* pIn = inp, pOut = outp) {
                ushort* wRow = pW + (long)o * K; float bias = (pB != null) ? Bf16ToF32(pB[o]) : 0f;
                for (int n = 0; n < N; n++) { float* xRow = pIn + inOff + (long)n * K; float s = bias; for (int k = 0; k < K; k++) s += xRow[k] * Bf16ToF32(wRow[k]); pOut[outOff + (long)n * O + o] = s; }
            }
        });
    }

    static void MossRmsNorm(float[] inp, int inOff, float[] outp, int outOff, ushort* normW, float[] mod, int shiftOff, int scaleOff, int N) {
        Parallel.For(0, N, t => {
            fixed (float* pIn = inp, pOut = outp, pMod = mod) {
                float* x = pIn + inOff + (long)t * 3072, y = pOut + outOff + (long)t * 3072;
                float ss = 0f; for (int i = 0; i < 3072; i++) ss += x[i] * x[i];
                float inv = 1.0f / (float)Math.Sqrt(ss / 3072.0f + 1e-6f);
                if (pMod != null && shiftOff >= 0) { float* sh = pMod + shiftOff, sc = pMod + scaleOff; for (int i = 0; i < 3072; i++) y[i] = x[i] * inv * Bf16ToF32(normW[i]) * (1.0f + sc[i]) + sh[i]; }
                else { for (int i = 0; i < 3072; i++) y[i] = x[i] * inv * Bf16ToF32(normW[i]); }
            }
        });
    }

    static void QkNormRope(float[] qkv, ushort* qnW, ushort* knW, float[] rope, int ropeTokOff, int nTok) {
        Parallel.For(0, nTok, t => {
            fixed (float* pQkv = qkv, pRope = rope) {
                float* tok = pQkv + (long)t * 9216, rSin = pRope + (long)(ropeTokOff + t) * 128, rCos = rSin + 64;
                for (int kind = 0; kind < 2; kind++) {
                    ushort* nw = (kind == 0) ? qnW : knW;
                    for (int h = 0; h < 24; h++) {
                        float* ptr = tok + kind * 3072 + h * 128; float ss = 0f; for (int d = 0; d < 128; d++) ss += ptr[d] * ptr[d];
                        float inv = 1.0f / (float)Math.Sqrt(ss * 0.0078125f + 1e-6f);
                        for (int j = 0; j < 64; j++) { float x0 = ptr[j]*inv*Bf16ToF32(nw[j]), x1 = ptr[j+64]*inv*Bf16ToF32(nw[j+64]); float sn = rSin[j], cs = rCos[j]; ptr[j] = x0*cs - x1*sn; ptr[j+64] = x1*cs + x0*sn; }
                    }
                }
            }
        });
    }

    static void Sdpa24(float[] qkv, float[] attn, int nTok) {
        if (_useGpu && _useGpuSdpa && nTok >= 64) {
            int err = 0;
            fixed (float* pQkv = qkv, pAttn = attn) {
                err |= clEnqueueWriteBuffer(_clQueue, _dQkv, 1, IntPtr.Zero, (IntPtr)((long)nTok * 9216L * 4L), (IntPtr)pQkv, 0, null, IntPtr.Zero);
                for (int qs = 0; qs < nTok; qs += 512) {
                    int qc = Math.Min(512, nTok - qs), ntA=nTok, qsA=qs, qcA=qc;
                    clSetKernelArg(_kSdpaFlash,0,(IntPtr)IntPtr.Size,ref _dQkv); clSetKernelArg(_kSdpaFlash,1,(IntPtr)IntPtr.Size,ref _dAttn);
                    clSetKernelArg(_kSdpaFlash,2,(IntPtr)4,ref ntA); clSetKernelArg(_kSdpaFlash,3,(IntPtr)4,ref qsA); clSetKernelArg(_kSdpaFlash,4,(IntPtr)4,ref qcA);
                    err |= clEnqueueNDRangeKernel(_clQueue, _kSdpaFlash, 2, null, new[]{(IntPtr)(((qc+7)/8)*16),(IntPtr)(24*8)}, new[]{(IntPtr)16,(IntPtr)8}, 0, null, IntPtr.Zero);
                    if (err != 0) break;
                }
                if (err == 0) err |= clEnqueueReadBuffer(_clQueue, _dAttn, 1, IntPtr.Zero, (IntPtr)((long)nTok * 3072L * 4L), (IntPtr)pAttn, 0, null, IntPtr.Zero);
            }
            if (err == 0) return; _useGpuSdpa = false;
        }
        Parallel.For(0, nTok * 24, task => {
            int tq = task / 24, h = task % 24; float[] sc = new float[nTok];
            fixed (float* pQkv = qkv, pAttn = attn) {
                float* qPtr = pQkv + (long)tq * 9216 + h * 128; float mx = float.NegativeInfinity;
                for (int tk = 0; tk < nTok; tk++) { float* kPtr = pQkv + (long)tk * 9216 + 3072 + h * 128; float dot = 0f; for (int d = 0; d < 128; d++) dot += qPtr[d] * kPtr[d]; dot *= 0.088388348f; sc[tk] = dot; if (dot > mx) mx = dot; }
                float sum = 0f; for (int tk = 0; tk < nTok; tk++) { float e = (float)Math.Exp(sc[tk]-mx); sc[tk] = e; sum += e; }
                float invSum = 1.0f / sum; float* oPtr = pAttn + (long)tq * 3072 + h * 128; for (int d = 0; d < 128; d++) oPtr[d] = 0f;
                for (int tk = 0; tk < nTok; tk++) { float w = sc[tk]*invSum; float* vPtr = pQkv + (long)tk * 9216 + 6144 + h * 128; for (int d = 0; d < 128; d++) oPtr[d] += w * vPtr[d]; }
            }
        });
    }

    static void SituActivation(float[] ffn, float[] dst, int nTok) {
        Parallel.For(0, nTok, t => {
            fixed (float* pFfn = ffn, pDst = dst) {
                float* h = pFfn + (long)t * 16384, g = h + 8192, o = pDst + (long)t * 8192;
                for (int i = 0; i < 8192; i++) { float hv = 25.0f * (float)Math.Tanh(h[i]*0.04f), gv = g[i]; o[i] = hv * ((4.0f * (float)Math.Tanh(gv*0.25f)) / (1.0f + (float)Math.Exp(-gv))); }
            }
        });
    }

    static void WriteLatentSafetensors(string path, float[] data, int hLat, int wLat, int steps, ulong seed, bool hasCond, int nText) {
        int byteLen = 128 * hLat * wLat * 4;
        string hdr = "{\"__metadata__\":{\"model\":\"TEST_MOSS_INT8_Model_00001_\",\"steps\":\"" + steps +
                     "\",\"seed\":\"0x" + seed.ToString("x16") + "\",\"conditioned\":\"" + (hasCond ? "true" : "false") +
                     "\",\"text_tokens\":\"" + nText + "\"},\"latent\":{\"dtype\":\"F32\",\"shape\":[1,128," + hLat + "," + wLat +
                     "],\"data_offsets\":[0," + byteLen + "]}}";
        byte[] hb = Encoding.UTF8.GetBytes(hdr); int pad = (8 - (hb.Length % 8)) % 8;
        byte[] hbPad = new byte[hb.Length + pad]; Buffer.BlockCopy(hb, 0, hbPad, 0, hb.Length);
        for (int i = hb.Length; i < hbPad.Length; i++) hbPad[i] = 0x20;
        byte[] raw = new byte[byteLen]; Buffer.BlockCopy(data, 0, raw, 0, byteLen);
        using (var fs = File.Create(path)) { fs.Write(BitConverter.GetBytes((ulong)hbPad.Length), 0, 8); fs.Write(hbPad, 0, hbPad.Length); fs.Write(raw, 0, raw.Length); }
    }

    static ulong ResolveSeed(string seedStr, out bool isRandom) {
        isRandom = false;
        string s = (seedStr ?? "").Trim();
        if (string.IsNullOrEmpty(s) || s.Equals("random", StringComparison.OrdinalIgnoreCase) || s.Equals("rand", StringComparison.OrdinalIgnoreCase) || s == "0") {
            isRandom = true;
            byte[] gb = Guid.NewGuid().ToByteArray();
            ulong v = BitConverter.ToUInt64(gb, 0) ^ BitConverter.ToUInt64(gb, 8) ^ (ulong)Stopwatch.GetTimestamp();
            v ^= v >> 30; v *= 0xbf58476d1ce4e5b9UL; v ^= v >> 27; v *= 0x94d049bb133111ebUL; v ^= v >> 31;
            return v == 0 ? 0x517cc1b727220a95UL : v;
        }
        ulong parsed = s.StartsWith("0x", StringComparison.OrdinalIgnoreCase)
            ? ulong.Parse(s.Substring(2), NumberStyles.HexNumber) : ulong.Parse(s);
        return parsed == 0 ? 0x517cc1b727220a95UL : parsed;
    }

    public static void Run(string workDir, int hLat, int wLat, int steps, string seedStr) {
        _swAll = Stopwatch.StartNew();
        string envLog = Environment.GetEnvironmentVariable("PIPELINE_LOG");
        bool appendLog = !string.IsNullOrEmpty(envLog);
        string logPath = appendLog ? envLog : Path.Combine(workDir, "pipeline.log");
        _log = new StreamWriter(logPath, appendLog, new UTF8Encoding(false));
        try {
            bool isRandSeed;
            ulong seed = ResolveSeed(seedStr, out isRandSeed);

            Log("INIT", "================================================================");
            Log("INIT", "NODE 2: MOSS-IMAGE-SFT 5B INT8 DIFFUSION ENGINE (EXTREME v5)");
            Log("INIT", string.Format("Latent  : 1x128x{0}x{1} (Target PNG: {2}x{3})", hLat, wLat, hLat * 16, wLat * 16));
            Log("INIT", string.Format("Steps   : {0} | Shift: 5.0 | Seed: 0x{1:x16} ({2})", steps, seed, isRandSeed ? "random" : "fixed"));
            Log("INIT", "CPU     : " + Environment.ProcessorCount + " logical cores");
            Log("INIT", "================================================================");

            string modelPath = Path.Combine(workDir, "TEST_MOSS_INT8_Model_00001_.safetensors");
            string ctxPath   = Path.Combine(workDir, "qwen_context.safetensors");
            string outPath   = Path.Combine(workDir, "moss_latent.safetensors");
            if (!File.Exists(modelPath)) throw new FileNotFoundException("Missing model file: " + modelPath);

            float[] qctx; int nText; bool hasCond = false; string txtSig = "EMPTY";
            if (File.Exists(ctxPath)) {
                var fiCtx = new FileInfo(ctxPath);
                txtSig = fiCtx.Length + "|" + fiCtx.LastWriteTimeUtc.Ticks;
                long ctxDS; var ctxMap = ParseSafetensors(ctxPath, out ctxDS);
                TensorInfo ti; if (!ctxMap.TryGetValue("context", out ti)) throw new Exception("Invalid qwen_context.safetensors");
                nText = Math.Max(1, Math.Min(256, (int)(ti.Length / (4096 * 4))));
                qctx = (_cachedTxtSig == txtSig && _cachedXTxt != null && _cachedTxtN == nText) ? null : new float[nText * 4096];
                if (qctx != null) {
                    byte[] raw = new byte[nText * 4096 * 4];
                    using (var fs = File.OpenRead(ctxPath)) { fs.Seek(ti.Offset, SeekOrigin.Begin); int rt = 0; while (rt < raw.Length) { int n = fs.Read(raw, rt, raw.Length - rt); if (n <= 0) break; rt += n; } }
                    Buffer.BlockCopy(raw, 0, qctx, 0, raw.Length);
                }
                hasCond = true;
                Log("COND", string.Format("Loaded qwen_context.safetensors | Shape=[{0}, 4096] F32{1}", nText, qctx == null ? " (text_embedder CACHED)" : ""));
            } else {
                nText = 1; qctx = new float[4096];
                Log("COND", "qwen_context.safetensors NOT found -> using EMPTY conditioning (T=1, zeros [1, 4096])");
            }

            int nImg = hLat * wLat, nTok = nImg + nText;
            Log("CFG", string.Format("Tokens: nImg={0} + nText={1} = nTok={2}", nImg, nText, nTok));

            Dictionary<string, TensorInfo> tensors; long dataStart;
            if (_cachedMossTensors != null && _cachedMossPath == modelPath) {
                tensors = _cachedMossTensors; dataStart = _cachedMossDataStart;
            } else {
                tensors = ParseSafetensors(modelPath, out dataStart);
                _cachedMossTensors = tensors; _cachedMossDataStart = dataStart; _cachedMossPath = modelPath;
                Log("MMAP", string.Format("Parsed {0} tensors from safetensors header", tensors.Count));
            }

            _useCuda = InitCuda(nTok, nImg);
            if (!_useCuda) {
                _useGpu = InitOpenCL(nTok);
                if (!_useGpu) Log("CPU", "Running on multi-threaded CPU engine (" + Environment.ProcessorCount + " threads)");
            }

            float[] rope = new float[nTok * 128]; double[] bandFreq = new double[16];
            for (int b = 0; b < 16; b++) bandFreq[b] = Math.Pow(10000.0, -(double)b / 16.0);
            float hHalf = (hLat - 1) * 0.5f, wHalf = (wLat - 1) * 0.5f;
            for (int t = 0; t < nTok; t++) {
                float c0 = 0f, c1, c2, c3;
                if (t < nImg) { c1 = (float)nText; c2 = (t / wLat) - hHalf; c3 = (t % wLat) - wHalf; }
                else { c1 = (float)(t - nImg); c2 = 0f; c3 = 0f; }
                float[] coords = new[] { c0, c1, c2, c3 }; int rBase = t * 128;
                for (int band = 0; band < 4; band++)
                    for (int k = 0; k < 16; k++) { double ang = coords[band] * bandFreq[k]; rope[rBase+band*16+k] = (float)Math.Sin(ang); rope[rBase+64+band*16+k] = (float)Math.Cos(ang); }
            }
            if (_useCuda) { fixed (float* pR = rope) cuMemcpyHtoD_v2(_cdRope, (IntPtr)pR, (ulong)(rope.Length * 4)); }

            float shift = 5.0f; float[] sigmas = new float[steps + 1];
            for (int i = 0; i < steps; i++) {
                float tLin = (steps == 1) ? 1.0f : 1.0f - (float)i * (1.0f - 0.001f) / (float)(steps - 1);
                sigmas[i] = (float)Math.Round(((shift * tLin) / (1.0f + (shift - 1.0f) * tLin)) * 1000.0f) / 1000.0f;
            }
            sigmas[steps] = 0.0f;
            Log("SCHED", "Sigmas: [" + string.Join(", ", Array.ConvertAll(sigmas, v => v.ToString("F3"))) + "]");

            float[] lat = new float[nImg * 128]; ulong rng = seed;
            for (int i = 0; i < lat.Length; i++) {
                float sum12 = 0f;
                for (int u = 0; u < 12; u++) { rng ^= rng >> 12; rng ^= rng << 25; rng ^= rng >> 27; uint bits = (uint)((rng * 0x2545F4914F6CDD1DUL) >> 41) | 0x3F800000U; sum12 += (*(float*)&bits) - 1.0f; }
                lat[i] = sum12 - 6.0f;
            }

            float[] vel  = new float[nImg * 128];
            float[] X    = _useCuda ? null : new float[nTok * 3072];
            float[] Y    = _useCuda ? null : new float[nTok * 3072];
            float[] QKV  = new float[_useCuda ? (nText * 9216) : (nTok * 9216)];
            float[] ATTN = new float[_useCuda ? (nText * 8192) : Math.Max(nTok * 3072, nText * 8192)];
            float[] FFN  = _useCuda ? null : new float[nTok * 16384];
            float[] TXT  = new float[Math.Max(3072, nText * 3072)];
            float[] TXT2 = new float[nText * 8192];
            float[] TEMB = new float[3072], MOD = new float[18432], HEAD = new float[6144];
            short[] XI16 = _useCuda ? null : new short[nTok * 8192];
            float[] XSC  = _useCuda ? null : new float[nTok];
            double[] teFreq = new double[128]; for (int k = 0; k < 128; k++) teFreq[k] = Math.Pow(10000.0, -(double)k / 128.0);

            bool ownMmap = false;
            MemoryMappedFile locMmf = null; MemoryMappedViewAccessor locView = null; byte* basePtr = null;
            if (_cudaPersistent) {
                if (_persMmf == null || _persMmfPath != modelPath) {
                    ReleasePersistentMmap();
                    _persMmf = MemoryMappedFile.CreateFromFile(modelPath, FileMode.Open, null, 0, MemoryMappedFileAccess.Read);
                    _persView = _persMmf.CreateViewAccessor(0, 0, MemoryMappedFileAccess.Read);
                    _persView.SafeMemoryMappedViewHandle.AcquirePointer(ref _persBase);
                    _persMmfPath = modelPath;
                }
                basePtr = _persBase;
            } else {
                ownMmap = true;
                locMmf = MemoryMappedFile.CreateFromFile(modelPath, FileMode.Open, null, 0, MemoryMappedFileAccess.Read);
                locView = locMmf.CreateViewAccessor(0, 0, MemoryMappedFileAccess.Read);
                locView.SafeMemoryMappedViewHandle.AcquirePointer(ref basePtr);
            }
            try {
                Func<string, IntPtr> PtrOf = (key) => { TensorInfo ti; if (!tensors.TryGetValue(key, out ti)) throw new Exception("Missing tensor: " + key); return (IntPtr)(basePtr + ti.Offset); };
                const string P = "model.diffusion_model.";
                if (_useCuda && !_staticWeightsUploaded) {
                    UploadStaticGpuWeights(PtrOf, P);
                    TryCacheTextEmbedderGpu(tensors, basePtr, P);
                    _staticWeightsUploaded = true;
                }

                // Precompute text_embedder ONCE (cached in RAM when qwen_context unchanged -> 0.0 ms on cached turns, ~4 ms on new prompt when TxtGPU=ON!)
                var swTxt = Stopwatch.StartNew();
                float[] X_TXT;
                if (_cachedTxtSig == txtSig && _cachedXTxt != null && _cachedTxtN == nText) {
                    X_TXT = _cachedXTxt;
                    Log("TXT", string.Format("CACHE HIT text_embedder (T={0}) in 0.0 ms", nText));
                } else {
                    X_TXT = new float[nText * 3072];
                    Action<float[], float[], string, string, int, int> txtLin = (src, dst, wk, bk, kIn, oOut) => {
                        ushort* pW = (ushort*)PtrOf(wk); ushort* pB = bk != null ? (ushort*)PtrOf(bk) : null;
                        if (_useCuda && nText >= 4) GpuBf16LinearHost(src, dst, wk, bk, pW, pB, nText, kIn, oOut);
                        else Bf16Linear(src, 0, dst, 0, pW, pB, nText, kIn, oOut);
                    };
                    txtLin(qctx, X_TXT, P + "text_embedder.proj.weight", P + "text_embedder.proj.bias", 4096, 3072);
                    for (int b = 0; b < 2; b++) {
                        string bp = P + "text_embedder.blocks." + b + ".";
                        MossRmsNorm(X_TXT, 0, TXT, 0, (ushort*)PtrOf(bp + "norm1.weight"), null, -1, -1, nText);
                        txtLin(TXT, QKV, bp + "qkv.weight", bp + "qkv.bias", 3072, 9216);
                        QkNormRope(QKV, (ushort*)PtrOf(bp + "q_norm.weight"), (ushort*)PtrOf(bp + "k_norm.weight"), rope, nImg, nText);
                        Sdpa24(QKV, ATTN, nText);
                        txtLin(ATTN, TXT, bp + "proj.weight", bp + "proj.bias", 3072, 3072);
                        for (int i = 0; i < nText * 3072; i++) X_TXT[i] += TXT[i];
                        MossRmsNorm(X_TXT, 0, TXT, 0, (ushort*)PtrOf(bp + "norm2.weight"), null, -1, -1, nText);
                        txtLin(TXT, TXT2, bp + "ffn_gate.weight", bp + "ffn_gate.bias", 3072, 8192);
                        txtLin(TXT, ATTN, bp + "ffn_up.weight",   bp + "ffn_up.bias",   3072, 8192);
                        for (int i = 0; i < nText * 8192; i++) { float hv = 25.0f * (float)Math.Tanh(ATTN[i]*0.04f), gv = TXT2[i]; TXT2[i] = hv * ((4.0f * (float)Math.Tanh(gv*0.25f)) / (1.0f + (float)Math.Exp(-gv))); }
                        txtLin(TXT2, TXT, bp + "ffn_down.weight", bp + "ffn_down.bias", 8192, 3072);
                        for (int i = 0; i < nText * 3072; i++) X_TXT[i] += TXT[i];
                    }
                    _cachedTxtSig = txtSig; _cachedXTxt = X_TXT; _cachedTxtN = nText;
                    Log("TXT", string.Format("Precomputed text_embedder (2 blocks, T={0}, {1}) once in {2:F1} ms", nText, _txtWeightsOnGpu ? "GPU-RESIDENT" : (_useCuda && nText >= 4 ? "GPU" : "CPU"), swTxt.Elapsed.TotalMilliseconds));
                }

                for (int step = 0; step < steps; step++) {
                    var swStep = Stopwatch.StartNew();
                    float timestep = sigmas[step] * 1000.0f;
                    Log("STEP", string.Format("---- Step {0}/{1} | sigma={2:F3} -> {3:F3} (t={4:F1}) ----", step + 1, steps, sigmas[step], sigmas[step + 1], timestep));

                    float[] teIn = new float[256];
                    for (int k = 0; k < 128; k++) { double ang = timestep * teFreq[k]; teIn[k] = (float)Math.Cos(ang); teIn[k+128] = (float)Math.Sin(ang); }
                    Bf16Linear(teIn, 0, TXT, 0, (ushort*)PtrOf(P + "time_embedding.0.weight"), (ushort*)PtrOf(P + "time_embedding.0.bias"), 1, 256, 3072);
                    for (int i = 0; i < 3072; i++) TXT[i] = TXT[i] / (1.0f + (float)Math.Exp(-TXT[i]));
                    Bf16Linear(TXT, 0, TEMB, 0, (ushort*)PtrOf(P + "time_embedding.2.weight"), (ushort*)PtrOf(P + "time_embedding.2.bias"), 1, 3072, 3072);
                    Bf16Linear(TEMB, 0, MOD,  0, (ushort*)PtrOf(P + "shared_block_modulation.weight"), (ushort*)PtrOf(P + "shared_block_modulation.bias"), 1, 3072, 18432);
                    Bf16Linear(TEMB, 0, HEAD, 0, (ushort*)PtrOf(P + "video_head_modulation.weight"),   (ushort*)PtrOf(P + "video_head_modulation.bias"),   1, 3072, 6144);

                    if (_useCuda) {
                        RunStepCuda(lat, vel, X_TXT, MOD, HEAD, nTok, nImg, nText, PtrOf, P, step, steps);
                    } else {
                        Bf16Linear(lat, 0, X, 0, (ushort*)PtrOf(P + "video_embedder.weight"), (ushort*)PtrOf(P + "video_embedder.bias"), nImg, 128, 3072);
                        Array.Copy(X_TXT, 0, X, nImg * 3072, nText * 3072);
                        for (int L = 0; L < 42; L++) {
                            string lp = P + "layers." + L + ".";
                            MossRmsNorm(X, 0, Y, 0, (ushort*)PtrOf(lp + "norm1.weight"), MOD, 0, 3072, nTok);
                            ConvRotInt8Linear(Y, QKV, (sbyte*)PtrOf(lp + "proj.qkv.weight"), (float*)PtrOf(lp + "proj.qkv.weight_scale"), XI16, XSC, nTok, 3072, 9216);
                            QkNormRope(QKV, (ushort*)PtrOf(lp + "q_norm.weight"), (ushort*)PtrOf(lp + "k_norm.weight"), rope, 0, nTok);
                            Sdpa24(QKV, ATTN, nTok);
                            ConvRotInt8Linear(ATTN, Y, (sbyte*)PtrOf(lp + "proj.o.weight"), (float*)PtrOf(lp + "proj.o.weight_scale"), XI16, XSC, nTok, 3072, 3072);
                            Parallel.For(0, nTok, t => { int off = t * 3072; for (int i = 0; i < 3072; i++) X[off + i] += Y[off + i] * MOD[6144 + i]; });
                            MossRmsNorm(X, 0, Y, 0, (ushort*)PtrOf(lp + "norm2.weight"), MOD, 9216, 12288, nTok);
                            ConvRotInt8Linear(Y, FFN, (sbyte*)PtrOf(lp + "proj.ffn_up_gate.weight"), (float*)PtrOf(lp + "proj.ffn_up_gate.weight_scale"), XI16, XSC, nTok, 3072, 16384);
                            SituActivation(FFN, QKV, nTok);
                            ConvRotInt8Linear(QKV, Y, (sbyte*)PtrOf(lp + "proj.ffn_down.weight"), (float*)PtrOf(lp + "proj.ffn_down.weight_scale"), XI16, XSC, nTok, 8192, 3072);
                            Parallel.For(0, nTok, t => { int off = t * 3072; for (int i = 0; i < 3072; i++) X[off + i] += Y[off + i] * MOD[15360 + i]; });
                            if (L == 0 || L == 20 || L == 41) Log("DIT", string.Format("Step {0}/{1} | Layer {2:00}/41 | X[0]={3:F4}", step + 1, steps, L, X[0]));
                        }
                        MossRmsNorm(X, 0, Y, 0, (ushort*)PtrOf(P + "final_norm_video.weight"), HEAD, 0, 3072, nImg);
                        Bf16Linear(Y, 0, vel, 0, (ushort*)PtrOf(P + "final_linear_video.weight"), null, nImg, 3072, 128);
                    }

                    float dt = sigmas[step + 1] - sigmas[step];
                    for (int i = 0; i < lat.Length; i++) lat[i] += dt * vel[i];
                    Log("STEP", string.Format("Step {0}/{1} completed in {2:F2} s | Lat[0]={3:F5}", step + 1, steps, swStep.Elapsed.TotalSeconds, lat[0]));
                }

                float[] latOut = new float[128 * nImg];
                for (int t = 0; t < nImg; t++) for (int c = 0; c < 128; c++) latOut[c * nImg + t] = lat[t * 128 + c];
                double sum = 0, sq = 0; float mn = float.MaxValue, mx = float.MinValue; int nans = 0;
                for (int i = 0; i < latOut.Length; i++) { float v = latOut[i]; if (float.IsNaN(v) || float.IsInfinity(v)) { nans++; continue; } sum += v; if (v < mn) mn = v; if (v > mx) mx = v; }
                double mean = sum / latOut.Length;
                for (int i = 0; i < latOut.Length; i++) { double d = latOut[i] - mean; sq += d * d; }
                double std = Math.Sqrt(sq / latOut.Length);

                WriteLatentSafetensors(outPath, latOut, hLat, wLat, steps, seed, hasCond, nText);
                Log("DONE", string.Format("Saved moss_latent.safetensors | Shape=[1, 128, {0}, {1}] F32 | Size={2:N0} bytes", hLat, wLat, new FileInfo(outPath).Length));
                Log("STAT", string.Format("Mean={0:F4} | Std={1:F4} | Min={2:F3} | Max={3:F3} | NaN={4} | Elapsed={5:F2}s", mean, std, mn, mx, nans, _swAll.Elapsed.TotalSeconds));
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

$cp = New-Object System.CodeDom.Compiler.CompilerParameters
$cp.GenerateInMemory = $true
$cp.CompilerOptions = "/unsafe /optimize+"
[void]$cp.ReferencedAssemblies.Add("System.dll")
[void]$cp.ReferencedAssemblies.Add("System.Core.dll")
[void]$cp.ReferencedAssemblies.Add("System.Web.Extensions.dll")
Add-Type -TypeDefinition $csCode -CompilerParameters $cp
[MossNodeEngine]::Run($PWD.Path, $HLat, $WLat, $Steps, $SeedStr)
