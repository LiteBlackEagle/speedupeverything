@echo off
chcp 65001 >nul
setlocal
cd /d "%~dp0"
title MOSS-IMAGE 1024x1024 TURBO AUTONOMOUS PIPELINE [QWEN3.5-9B / MOSS 4-STEP / FLUX2 VAE]

set "CLI_PROMPT=%~1"
set "H_LAT=%~2"
set "W_LAT=%~3"
set "STEPS=%~4"
set "SEED=%~5"
REM Khai bao prompt enhanced (noi vao dau prompt de tang chat luong; de trong "" neu muon tat)
set "PROMPT_ENHANCED= "
if "%H_LAT%"=="" set "H_LAT=64"
if "%W_LAT%"=="" set "W_LAT=64"
if "%STEPS%"=="" set "STEPS=4"
if "%SEED%"=="" set "SEED=random"

powershell -NoProfile -ExecutionPolicy Bypass -Command "$lines=[IO.File]::ReadAllLines('%~f0'); $idx=[Array]::IndexOf($lines,'::PS_RUNNER_START::'); $code=($lines[($idx+1)..($lines.Length-1)] -join [Environment]::NewLine); & ([ScriptBlock]::Create($code))"
exit /b %errorlevel%

::PS_RUNNER_START::
$ErrorActionPreference = 'Stop'
[Console]::InputEncoding  = [Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)

$workDir = $PWD.Path
$hLat    = [int]$env:H_LAT
$wLat    = [int]$env:W_LAT
$steps   = [int]$env:STEPS
$seedStr = $env:SEED
$cliPrompt = $env:CLI_PROMPT
$enhancedPrompt = if ($null -ne $env:PROMPT_ENHANCED) { $env:PROMPT_ENHANCED.Trim() } else { "" }
$runOnce = ($env:RUN_ONCE -eq '1')
$imgW    = $wLat * 16
$imgH    = $hLat * 16

# Remove legacy split logs so only ONE unified pipeline.log exists per turn
foreach ($oldLog in @("qwen_encode.log", "moss_4step.log", "vae_decode.log")) {
    $p = Join-Path $workDir $oldLog
    if (Test-Path $p) { Remove-Item $p -Force -ErrorAction SilentlyContinue }
}

# Ensure Qwen tokenizer cache exists once
$cacheDir = Join-Path $env:LOCALAPPDATA "MOSS_Pipeline"
if (-not (Test-Path $cacheDir)) { New-Item -ItemType Directory -Force -Path $cacheDir | Out-Null }
$tokPath = Join-Path $cacheDir "qwen_tokenizer.json"
if (-not (Test-Path $tokPath)) {
    Write-Host "[PIPELINE][INIT ] Downloading Qwen3.5-9B tokenizer.json to local cache..." -ForegroundColor Cyan
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    Invoke-WebRequest -Uri "https://huggingface.co/Qwen/Qwen3.5-9B/resolve/main/tokenizer.json" -OutFile $tokPath
}

# Compile all 3 node engines ONCE in memory (zero per-node PowerShell/C# startup overhead!)
$swBoot = [Diagnostics.Stopwatch]::StartNew()
Write-Host "[PIPELINE][BOOT ] Pre-compiling 3 node engines in memory (once per session)..."
function Extract-CsClass([string]$batPath) {
    $txt = [IO.File]::ReadAllText($batPath, [Text.Encoding]::UTF8)
    $mark = '$csCode = @'''
    $i0 = $txt.IndexOf($mark)
    if ($i0 -lt 0) { throw "Failed to locate C# start in $batPath" }
    $i0 = $txt.IndexOf("`n", $i0) + 1
    $i1 = $txt.LastIndexOf("'@")
    if ($i1 -le $i0) { throw "Failed to locate C# end in $batPath" }
    $body = $txt.Substring($i0, $i1 - $i0)
    $clsIdx = $body.IndexOf("public unsafe class ")
    if ($clsIdx -lt 0) { throw "Failed to locate class declaration in $batPath" }
    return $body.Substring($clsIdx)
}

$csHdr = @"
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.IO.MemoryMappedFiles;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
"@

$csAll = $csHdr + "`n" +
         (Extract-CsClass (Join-Path $workDir "01_qwen_encode.bat")) + "`n" +
         (Extract-CsClass (Join-Path $workDir "02_moss_4step.bat"))  + "`n" +
         (Extract-CsClass (Join-Path $workDir "03_vae_decode.bat"))

$cp = New-Object System.CodeDom.Compiler.CompilerParameters
$cp.GenerateInMemory = $true
$cp.CompilerOptions = "/unsafe /optimize+"
[void]$cp.ReferencedAssemblies.Add("System.dll")
[void]$cp.ReferencedAssemblies.Add("System.Core.dll")
[void]$cp.ReferencedAssemblies.Add("System.Drawing.dll")
[void]$cp.ReferencedAssemblies.Add("System.Web.Extensions.dll")
Add-Type -TypeDefinition $csAll -CompilerParameters $cp
$swBoot.Stop()
Write-Host ("[PIPELINE][BOOT ] Ready in {0:F2}s (subsequent runs have 0.00s startup overhead!)" -f $swBoot.Elapsed.TotalSeconds)

# Multiline / paste-safe / Unicode-safe prompt reader (drains pasted bursts automatically!)
function Read-PromptSafely([string]$hasLastPrompt = "") {
    if ([string]::IsNullOrEmpty($hasLastPrompt)) {
        Write-Host -NoNewline "Enter prompt (paste multiline/spaces OK | 'empty' = uncond | 'exit' = quit): "
    } else {
        Write-Host -NoNewline "Enter prompt (Enter = reuse last | 'empty' = uncond | 'exit' = quit): "
    }
    $first = [Console]::ReadLine()
    if ($null -eq $first) { return $null }
    $lines = New-Object System.Collections.Generic.List[string]
    $lines.Add($first)
    if (-not [Console]::IsInputRedirected) {
        # Detect multi-line paste burst: while buffered keys keep arriving within 45ms, capture all lines
        Start-Sleep -Milliseconds 45
        while ([Console]::KeyAvailable) {
            $next = [Console]::ReadLine()
            if ($null -eq $next) { break }
            $lines.Add($next)
            Start-Sleep -Milliseconds 25
        }
    }
    return ($lines -join "`n").TrimStart([char]0xFEFF).Trim()
}

$logPath = Join-Path $workDir "pipeline.log"
$env:PIPELINE_LOG = $logPath
if (-not $env:PERSIST_VRAM) { $env:PERSIST_VRAM = "1" }
$runIdx = 0
$lastPrompt = ""

try {
while ($true) {
    $runIdx++
    $prompt = ""

    if (-not [string]::IsNullOrEmpty($cliPrompt)) {
        $prompt = $cliPrompt.Replace("`r`n", "`n").Replace("`r", "`n").Trim()
        $cliPrompt = ""
    } else {
        $enhState = if ([string]::IsNullOrWhiteSpace($enhancedPrompt)) { "OFF" } else { "ON" }
        Write-Host ""
        Write-Host "============================================================================"
        Write-Host ("  MOSS-IMAGE {0}x{1} EXTREME v6 PIPELINE  [Run #{2}]" -f $imgW, $imgH, $runIdx)
        Write-Host ("  Latent : 1x128x{0}x{1} | Steps: {2} | Seed: {3} | PersistVRAM: {4} | Enhance: {5}" -f $hLat, $wLat, $steps, $seedStr, $env:PERSIST_VRAM, $enhState)
        Write-Host "  Engine : Auto 100% GPU Qwen-v6 / cuBLAS INT8 / SageAttn-v5 / cuDNN9 -> OpenCL -> CPU"
        Write-Host "============================================================================"
        while ($true) {
            $prompt = Read-PromptSafely $lastPrompt
            if ($null -eq $prompt) { Write-Host "[PIPELINE][EXIT ] EOF received."; break }
            if ($prompt -ieq "exit" -or $prompt -ieq "quit") {
                Write-Host "[PIPELINE][EXIT ] Session ended by user."
                $prompt = $null
                break
            }
            if ([string]::IsNullOrWhiteSpace($prompt)) {
                if (-not [string]::IsNullOrEmpty($lastPrompt)) {
                    $prompt = $lastPrompt
                    Write-Host "[PIPELINE][INFO ] Reusing previous prompt."
                    break
                }
                Write-Host "[PIPELINE][WARN ] Prompt is empty and no previous prompt exists. Type a prompt, 'empty' for uncond, or 'exit'."
                continue
            }
            break
        }
        if ($null -eq $prompt) { break }
    }

    # Luu prompt goc (chua noi enhanced) de tai su dung khong bi noi trung lap
    $lastPrompt = $prompt
    $isEmptyCond = ($prompt -ieq "empty")
    $isEnhancedApplied = $false
    $finalPrompt = $prompt
    if (-not $isEmptyCond -and -not [string]::IsNullOrWhiteSpace($enhancedPrompt)) {
        $isEnhancedApplied = $true
        if ($enhancedPrompt.EndsWith(",") -or $enhancedPrompt.EndsWith(".") -or $enhancedPrompt.EndsWith(";") -or $enhancedPrompt.EndsWith(":")) {
            $finalPrompt = "$enhancedPrompt $prompt"
        } else {
            $finalPrompt = "$enhancedPrompt, $prompt"
        }
    }

    $swTurn = [Diagnostics.Stopwatch]::StartNew()
    $ts = [DateTime]::Now.ToString("yyyy-MM-dd HH:mm:ss")
    $pLines = ($finalPrompt -split "`n").Count

    # Start ONE fresh unified detailed pipeline.log for this turn
    $hdrLines = @(
        "============================================================================",
        ("[PIPELINE][TURN ] Run #{0} | Timestamp: {1}" -f $runIdx, $ts),
        ("[PIPELINE][CFG  ] Resolution: {0}x{1} | Latent: [1,128,{2},{3}] | Steps: {4} | Seed: {5}" -f $imgW, $imgH, $hLat, $wLat, $steps, $seedStr),
        ("[PIPELINE][HOST ] OS: {0} | CPU: {1} logical cores | Dir: {2}" -f [Environment]::OSVersion.VersionString, [Environment]::ProcessorCount, $workDir),
        ("[PIPELINE][INP  ] Mode: {0} | Enhanced: {1} | Length: {2} chars | Lines: {3}" -f ($(if($isEmptyCond){"EMPTY-UNCOND"}else{"TEXT-COND"}), $(if($isEnhancedApplied){"ON"}else{"OFF"}), $finalPrompt.Length, $pLines)),
        "[PIPELINE][TEXT ] --- PROMPT BEGIN ---",
        $finalPrompt,
        "[PIPELINE][TEXT ] --- PROMPT END ---",
        "============================================================================"
    )
    [IO.File]::WriteAllLines($logPath, $hdrLines, [Text.UTF8Encoding]::new($false))
    foreach ($hl in $hdrLines) { Write-Host $hl }

    $t1 = 0.0; $t2 = 0.0; $t3 = 0.0
    $failed = $false

    try {
        $ctxFile = Join-Path $workDir "qwen_context.safetensors"
        if ($isEmptyCond) {
            if (Test-Path $ctxFile) { Remove-Item $ctxFile -Force }
            $msg = "[PIPELINE][1/3  ] Empty conditioning mode -> skipped Node 1 (Qwen)"
            Write-Host $msg; [IO.File]::AppendAllText($logPath, $msg + "`r`n", [Text.UTF8Encoding]::new($false))
        } else {
            $sw1 = [Diagnostics.Stopwatch]::StartNew()
            [QwenNodeEngine]::Run($workDir, $finalPrompt, $tokPath)
            $t1 = $sw1.Elapsed.TotalSeconds
        }

        $sw2 = [Diagnostics.Stopwatch]::StartNew()
        [MossNodeEngine]::Run($workDir, $hLat, $wLat, $steps, $seedStr)
        $t2 = $sw2.Elapsed.TotalSeconds

        $sw3 = [Diagnostics.Stopwatch]::StartNew()
        [VaeNodeEngine]::Run($workDir, "moss_out.png")
        $t3 = $sw3.Elapsed.TotalSeconds
    } catch {
        $failed = $true
        $errLine = "[PIPELINE][FAIL ] " + $_.Exception.ToString()
        Write-Host $errLine -ForegroundColor Red
        [IO.File]::AppendAllText($logPath, $errLine + "`r`n", [Text.UTF8Encoding]::new($false))
    }

    $swTurn.Stop()
    $outPng = Join-Path $workDir "moss_out.png"
    $outSz = if (Test-Path $outPng) { (Get-Item $outPng).Length } else { 0 }
    $ftrLines = @(
        "============================================================================",
        ("[PIPELINE][{0}] Run #{1} | Total: {2:F2}s (Node1={3:F2}s | Node2={4:F2}s | Node3={5:F2}s)" -f ($(if($failed){"FAIL "}else{"DONE "}), $runIdx, $swTurn.Elapsed.TotalSeconds, $t1, $t2, $t3)),
        ("[PIPELINE][OUT  ] Image: moss_out.png ({0:N0} bytes) | Unified Log: pipeline.log" -f $outSz),
        "============================================================================"
    )
    [IO.File]::AppendAllText($logPath, ($ftrLines -join "`r`n") + "`r`n", [Text.UTF8Encoding]::new($false))
    foreach ($fl in $ftrLines) { Write-Host $fl }

    # ALWAYS reset prompt to empty before next turn (never keep/show old prompt!)
    $prompt = ""
    if ($runOnce) { if ($failed) { throw "Pipeline failed." }; break }
}
} finally {
    try { [VaeNodeEngine]::CleanupPersistent() } catch { }
    try { [MossNodeEngine]::CleanupPersistent() } catch { }
    try { [QwenNodeEngine]::CleanupPersistent() } catch { }
}