# Video Transcode-All Driver Script
# =================================
# Runs the AVI, FLV, MOV, M4V, MPG, MPEG, RM, RMVB, WMV, and MP4 H.264 transcode
# scripts, then the one-level-recursive file type report. By default the whole
# pass loops continually until interrupted (Ctrl+C); pass -Once to run a single
# pass and exit. MKV-to-HEVC is opt-in via -IncludeMKV.
#
# USAGE:
#   .\transcode_all_video.ps1           # Process current directory only (loops until Ctrl+C)
#   .\transcode_all_video.ps1 -Once     # Single pass, then exit
#   .\transcode_all_video.ps1 -Once -IncludeMKV  # Single pass including MKV-to-HEVC
#   .\transcode_all_video.ps1 -Recurse  # Process recursively from current directory
#   .\transcode_all_video.ps1 -n        # Use NVIDIA NVENC in child scripts
#   .\transcode_all_video.ps1 -n -c     # Request CUDA decode with NVENC
#   .\transcode_all_video.ps1 -q -Quality 24 -SkipDir .\archive
#
# Supported child-wrapper options are cascaded to each child script.
# After each pass, cross-platform\one-level-recursive-file-type-report.py is run
# from the current directory. If a pass finds no eligible files of any in-scope
# type, the driver sleeps 10 seconds before the next pass.

param(
    [switch]$Recurse,
    [Alias("n")]
    [switch]$UseNVENC,
    [Alias("q")]
    [switch]$UseQuickSync,
    [Alias("a")]
    [switch]$UseAMF,
    [Alias("c")]
    [switch]$CudaDecode,
    [Alias("t")]
    [int]$Threads,
    [string[]]$SkipDir,
    [int]$Quality,
    [string]$ConfigPath,
    [switch]$Resume,
    [double]$SegmentDuration,
    [switch]$IncludeMKV,
    [switch]$Once
)

$hardwareSelectionCount = @($UseQuickSync, $UseNVENC, $UseAMF).Where({ $_ }).Count
if ($hardwareSelectionCount -gt 1) {
    Write-Error "UseQuickSync, UseNVENC, and UseAMF are mutually exclusive. Select at most one hardware encoder."
    exit 1
}

$ErrorActionPreference = "Continue"
$failedCount = 0
$reportSucceeded = $true
$passFound = $false
$idleSleepSeconds = 10
$loopEnabled = -not $Once
# Resolve the driver location so child scripts are loaded next to this file,
# even when the driver is invoked from another working directory.
$scriptPath = if (-not [string]::IsNullOrWhiteSpace($PSCommandPath)) {
    $PSCommandPath
}
elseif ($MyInvocation.MyCommand.Path) {
    $MyInvocation.MyCommand.Path
}
else {
    throw "Unable to determine transcode_all_video.ps1 script path."
}
$resolvedScriptPath = (Resolve-Path -LiteralPath $scriptPath).ProviderPath
$scriptDir = Split-Path -Parent $resolvedScriptPath
$powerShellCommand = Get-Command pwsh, powershell.exe, powershell -ErrorAction SilentlyContinue | Select-Object -First 1
if ($null -eq $powerShellCommand) {
    Write-Error "No PowerShell executable found. Install PowerShell and ensure pwsh or powershell is on PATH."
    exit 1
}

# Fail fast if the per-pass file type report cannot be run: check for the
# report script and a Python launcher before any transcoding starts.
$reportScript = Join-Path $scriptDir "..\..\cross-platform\one-level-recursive-file-type-report.py"
if (-not (Test-Path -LiteralPath $reportScript -PathType Leaf)) {
    Write-Error "Required file type report script not found: $reportScript"
    exit 1
}
$pythonCommand = Get-Command py, python3, python -ErrorAction SilentlyContinue | Select-Object -First 1
if ($null -eq $pythonCommand) {
    Write-Error "Python launcher not found. Install Python and ensure py, python3, or python is on PATH."
    exit 1
}

$childArgs = @()
if ($Recurse) {
    $childArgs += "-Recurse"
}
if ($UseQuickSync) {
    $childArgs += "-UseQuickSync"
}
if ($UseNVENC) {
    $childArgs += "-UseNVENC"
}
if ($UseAMF) {
    $childArgs += "-UseAMF"
}
if ($PSBoundParameters.ContainsKey("Threads")) {
    $childArgs += @("-Threads", $Threads)
}
if ($PSBoundParameters.ContainsKey("Quality")) {
    $childArgs += @("-Quality", $Quality)
}
if ($PSBoundParameters.ContainsKey("ConfigPath")) {
    $childArgs += @("-ConfigPath", $ConfigPath)
}
if ($SkipDir) {
    $childArgs += "-SkipDir"
    $childArgs += $SkipDir
}
if ($CudaDecode) {
    $childArgs += "-CudaDecode"
}
if ($Resume) {
    $childArgs += "-Resume"
}
if ($PSBoundParameters.ContainsKey("SegmentDuration")) {
    $childArgs += @("-SegmentDuration", $SegmentDuration)
}

function Invoke-ChildTranscodeScript {
    param(
        [Parameter(Mandatory = $true)]
        [string]$ScriptName
    )

    $scriptPath = Join-Path $scriptDir $ScriptName

    if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) {
        Write-Error "Required child script not found: $scriptPath"
        $script:failedCount++
        return
    }

    Write-Host ""
    Write-Host "=== Running $ScriptName ==="

    $processArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $scriptPath) + $childArgs
    try {
        # Child output must inherit the console untouched: piping it through
        # PowerShell (e.g. Tee-Object with 2>&1) would strip the TTY, breaking
        # transcode_cli.py's compact progress view and rendering ffmpeg's
        # stderr lines as red NativeCommandError records.
        & $powerShellCommand.Source @processArgs
        $invocationSucceeded = $?
        $status = $LASTEXITCODE
    }
    catch {
        # An interrupt (Ctrl+C) must stop the loop, not be swallowed as a
        # per-child launch failure.
        $exception = $_.Exception
        while ($null -ne $exception) {
            if ($exception -is [System.Management.Automation.PipelineStoppedException]) {
                throw
            }
            $exception = $exception.InnerException
        }
        Write-Error "Failed to launch ${ScriptName}: $_"
        $script:failedCount++
        return
    }
    if (-not $invocationSucceeded -or $null -eq $status) {
        Write-Error "Failed to launch ${ScriptName}: PowerShell did not return a process exit status."
        $script:failedCount++
        return
    }

    if ($status -eq 0) {
        Write-Host "=== Completed $ScriptName successfully ==="
    }
    else {
        Write-Warning "$ScriptName reported one or more file failures (status $status). See its failure summary above. Continuing with remaining scripts."
        $script:failedCount++
    }
}

function Invoke-FileTypeReport {
    $script:reportSucceeded = $true

    Write-Host ""
    Write-Host "=== Running one-level-recursive-file-type-report.py ==="

    $reportArgs = @($reportScript)
    if ($pythonCommand.Name -eq "py") {
        $reportArgs = @("-3", $reportScript)
    }
    try {
        & $pythonCommand.Source @reportArgs
        $invocationSucceeded = $?
        $status = $LASTEXITCODE
    }
    catch {
        # An interrupt (Ctrl+C) must stop the driver, not be swallowed here.
        $exception = $_.Exception
        while ($null -ne $exception) {
            if ($exception -is [System.Management.Automation.PipelineStoppedException]) {
                throw
            }
            $exception = $exception.InnerException
        }
        Write-Error "Failed to launch one-level-recursive-file-type-report.py: $_"
        $script:failedCount++
        $script:reportSucceeded = $false
        return
    }
    if (-not $invocationSucceeded -or $null -eq $status) {
        Write-Error "Failed to launch one-level-recursive-file-type-report.py: Python did not return a process exit status."
        $script:failedCount++
        $script:reportSucceeded = $false
        return
    }

    if ($status -eq 0) {
        Write-Host "=== Completed one-level-recursive-file-type-report.py successfully ==="
    }
    else {
        Write-Error "one-level-recursive-file-type-report.py exited with status $status."
        $script:failedCount++
        $script:reportSucceeded = $false
    }
}

# Idle detection without capturing child output (which would break the
# children's TTY-dependent progress): scan for any source file a child would
# still attempt, mirroring transcode_cli.py's eligibility filters for the
# profiles this driver runs (extension, already-reduced suffix, temporary
# outputs, checkpoint trees, CLI skip dirs, and existing converted output).
function Test-AnyInScopeFile {
    $extToOutputSuffix = @{
        ".avi"  = "_REDU.mp4"
        ".flv"  = "_REDU.mp4"
        ".mov"  = "_REDU.mp4"
        ".m4v"  = "_REDU.m4v"
        ".mpg"  = "_REDU.mp4"
        ".mpeg" = "_REDU.mpeg"
        ".rm"   = "_REDU.mpg"
        ".rmvb" = "_REDU.mpg"
        ".wmv"  = "_REDU.mp4"
        ".mp4"  = "_REDU.mp4"
    }
    if ($IncludeMKV) {
        $extToOutputSuffix[".mkv"] = "_HEVC_REDU.mkv"
    }

    $rootPath = (Get-Location).ProviderPath
    $skipRoots = @()
    if ($SkipDir) {
        foreach ($skipDir in $SkipDir) {
            if ([string]::IsNullOrWhiteSpace($skipDir)) {
                continue
            }
            $candidateRoot = if ([System.IO.Path]::IsPathRooted($skipDir)) { $skipDir } else { Join-Path $rootPath $skipDir }
            $skipRoots += [System.IO.Path]::GetFullPath($candidateRoot).TrimEnd("\", "/")
        }
    }

    $candidateFiles = if ($Recurse) {
        Get-ChildItem -LiteralPath $rootPath -Recurse -File -ErrorAction SilentlyContinue
    }
    else {
        Get-ChildItem -LiteralPath $rootPath -File -ErrorAction SilentlyContinue
    }

    foreach ($candidateFile in $candidateFiles) {
        $extension = $candidateFile.Extension.ToLowerInvariant()
        if (-not $extToOutputSuffix.ContainsKey($extension)) {
            continue
        }
        $outputSuffix = $extToOutputSuffix[$extension]
        $lowerName = $candidateFile.Name.ToLowerInvariant()
        if ($lowerName.EndsWith(".tmp" + $extension)) {
            continue
        }
        if ($lowerName.EndsWith($outputSuffix.ToLowerInvariant())) {
            continue
        }
        if ($extension -eq ".mpg" -and $lowerName.EndsWith("_redu.mpg")) {
            continue
        }
        if ($candidateFile.Name.Contains("`n") -or $candidateFile.Name.Contains("`r")) {
            continue
        }

        $inCheckpointTree = $false
        foreach ($segment in ($candidateFile.FullName -split "[\\/]")) {
            if ($segment -like "*.transcode-checkpoint-*") {
                $inCheckpointTree = $true
                break
            }
        }
        if ($inCheckpointTree) {
            continue
        }

        $inSkipDir = $false
        foreach ($skipRoot in $skipRoots) {
            $skipPrefix = $skipRoot + [System.IO.Path]::DirectorySeparatorChar
            if ($candidateFile.FullName.StartsWith($skipPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
                $inSkipDir = $true
                break
            }
        }
        if ($inSkipDir) {
            continue
        }

        $baseName = $candidateFile.Name.Substring(0, $candidateFile.Name.Length - $candidateFile.Extension.Length)
        $outputPath = Join-Path $candidateFile.DirectoryName ($baseName + $outputSuffix)
        if (Test-Path -LiteralPath $outputPath -PathType Leaf) {
            continue
        }

        return $true
    }

    return $false
}

$iteration = 0
while ($true) {
    $iteration++
    Write-Host ""
    Write-Host "=== Transcode-all pass $iteration (loop=$loopEnabled, IncludeMKV=$IncludeMKV) ==="

    $script:passFound = $false

    Invoke-ChildTranscodeScript -ScriptName "h264-avi-transcode.ps1"
    Invoke-ChildTranscodeScript -ScriptName "h264-flv-transcode.ps1"
    Invoke-ChildTranscodeScript -ScriptName "h264-mov-transcode.ps1"
    Invoke-ChildTranscodeScript -ScriptName "h264-m4v-transcode.ps1"
    Invoke-ChildTranscodeScript -ScriptName "h264-mpg-transcode.ps1"
    Invoke-ChildTranscodeScript -ScriptName "h264-mpeg-transcode.ps1"
    Invoke-ChildTranscodeScript -ScriptName "h264-rm-transcode.ps1"
    Invoke-ChildTranscodeScript -ScriptName "h264-rmvb-transcode.ps1"
    Invoke-ChildTranscodeScript -ScriptName "h264-wmv-transcode.ps1"
    Invoke-ChildTranscodeScript -ScriptName "h264-transcode.ps1"
    if ($IncludeMKV) {
        Invoke-ChildTranscodeScript -ScriptName "hevc-mkv-transcode.ps1"
    }

    $script:passFound = Test-AnyInScopeFile

    # Fail fast: a failed report stops the driver, even in loop mode.
    Invoke-FileTypeReport
    if (-not $script:reportSucceeded) {
        exit 1
    }

    if (-not $loopEnabled) {
        break
    }
    if (-not $script:passFound) {
        Write-Host ""
        Write-Host "No eligible files found for any in-scope type. Sleeping $idleSleepSeconds seconds before the next pass (Ctrl+C to stop)."
        Start-Sleep -Seconds $idleSleepSeconds
    }
}

if ($failedCount -gt 0) {
    exit 1
}

exit 0
