# AGENTS.md - FFmpeg Utility Scripts

## Project Overview

Cross-platform FFmpeg utility scripts that convert video files to H.264 or HEVC/H.265 format with hardware acceleration support and convert FLAC/WAV audio files to 256k MP3. `unix/video/utility/duplicate_check_by_duration.sh` is an additional Unix-only utility that reports (and optionally moves) potential duplicate videos by whole-second duration using ffprobe only; it does not transcode.

### Directory Structure
```
ffmpeg_utility_scripts/
├── cross-platform/
│   ├── transcode_cli.py          # Shared transcoding CLI used by shell/PS wrappers
│   ├── hevc-mkv-transcode.py     # HEVC/H.265 MKV transcoding (Python)
│   ├── file-type-report.py       # File type counting utility
│   ├── files-by-extension.py     # Extension path listing utility
│   ├── recursive-file-type-report.py # Per-folder type reports
│   └── one-level-recursive-file-type-report.py # Combined child-folder reports
├── unix/
│   ├── mkv-shrink                # Preserve-source MKV-to-small-MP4 workflow
│   ├── video/
│   │   ├── h264-transcode.sh
│   │   ├── h264-avi-transcode.sh
│   │   ├── h264-mov-transcode.sh
│   │   ├── h264-m4v-transcode.sh
│   │   ├── h264-mpg-transcode.sh
│   │   ├── h264-mpeg-transcode.sh
│   │   ├── h264-flv-transcode.sh
│   │   ├── h264-rm-transcode.sh
│   │   ├── h264-rmvb-transcode.sh
│   │   ├── h264-wmv-transcode.sh
│   │   ├── hevc-transcode.sh
│   │   ├── hevc-mkv-transcode.sh
│   │   ├── transcode_all_video.sh
│   │   └── utility/
│   │       └── duplicate_check_by_duration.sh  # Duplicate-by-duration report/move utility (dry-run default)
│   └── audio/
│       ├── flac-to-mp3.sh
│       ├── wav-to-mp3.sh
│       └── transcode_all_audio.sh
└── windows/
    ├── mkv-shrink.ps1
    ├── video/
    │   ├── h264-transcode.ps1
    │   ├── h264-avi-transcode.ps1
    │   ├── h264-mov-transcode.ps1
    │   ├── h264-m4v-transcode.ps1
    │   ├── h264-mpg-transcode.ps1
    │   ├── h264-mpeg-transcode.ps1
    │   ├── h264-flv-transcode.ps1
    │   ├── h264-rm-transcode.ps1
    │   ├── h264-rmvb-transcode.ps1
    │   ├── h264-wmv-transcode.ps1
    │   ├── hevc-transcode.ps1
    │   ├── hevc-mkv-transcode.ps1
    │   └── transcode_all_video.ps1
    └── audio/
        ├── flac-to-mp3.ps1
        ├── wav-to-mp3.ps1
        └── transcode_all_audio.ps1
├── tests/
│   ├── test_*.py                              # Python unit tests (unittest)
│   └── test_duplicate_check_by_duration.sh    # Bash end-to-end suite for the duplicate utility (mock ffprobe)
```

## Critical Coding Standards

### Bash Scripts (unix/)

#### 1. Strict Mode Requirements
All scripts MUST use these settings:
```bash
set -u  # Fail on unbound variables
shopt -s nullglob    # Globs that match nothing expand to empty
shopt -s nocaseglob  # Case-insensitive glob matching
```

**Sanctioned additions:** `duplicate_check_by_duration.sh` uses the stricter `set -euo pipefail`, and enables `dotglob` locally inside its collection function (restored with `shopt -u` afterward) so hidden video files are scanned. Treat these as accepted variants, not violations.

**CRITICAL**: With `set -u`, you cannot:
- Use `local` outside of functions (causes "local: can only be used in a function")
- Reference variables before assignment
- Use `declare -a array` without initializing (use `array=()` instead)

#### 2. Variable Initialization
```bash
# GOOD: Initialize arrays at global scope
files_to_process=()

# BAD: This fails with set -u
local -a files_to_process=()  # Only valid inside functions
declare -a files_to_process   # Doesn't count as assignment for set -u
```

#### 3. Array Usage Patterns
```bash
# Initialize
files_to_process=()

# Append (always quote)
files_to_process+=("$f")

# Iterate (always quote)
for f in "${files_to_process[@]}"; do
    process_file "$f"
done

# Get length
total_files=${#files_to_process[@]}
```

#### 4. Glob Expansion Safety
The scripts use `nullglob` which means:
```bash
for f in *.mp4; do
    # If no .mp4 files exist, this loop doesn't run at all
    # (instead of running once with literal "*.mp4")
done
```

Always check `[[ -f "$f" ]]` before processing in case nullglob is disabled.

#### 5. Quoting Rules

**ALWAYS quote:**
- Filename/path variables: `"$f"`, `"$output"`, `"$temp_out"`
- Variables in test expressions: `[[ "$f" == *_REDU.mp4 ]]`
- Command substitution using filenames: `base_name=$(basename "$f")`

**Never quote (intentional word splitting):**
- `$QUALITY_OPTS` in ffmpeg command (disabled via `# shellcheck disable=SC2086`)

#### 6. Stream Map Selector Quoting
Stream selectors with `?` MUST be quoted to prevent glob expansion:
```bash
# GOOD
-map "0:v:0?" -map "0:a?"

# BAD - ? gets expanded by shell with nullglob
-map 0:v:0? -map 0:a?
```

#### 7. Case-Insensitive Extension Handling
Use parameter expansion for case-insensitive extension stripping:
```bash
# GOOD: Handles .mp4, .MP4, .Mp4, etc.
base_name=$(basename "$f")
base_name="${base_name%.[Mm][Pp]4}"

# BAD: Only handles lowercase .mp4
base_name=$(basename "$f" .mp4)
```

#### 8. Race Condition Prevention
Use atomic operations instead of test-then-act:
```bash
# GOOD: Atomic, no TOCTOU race
if ! mv -n -v -- "$f" "$new_name" 2>/dev/null; then
    echo "Failed to rename (target exists)"
fi

# BAD: Race condition between check and move
if [[ ! -e "$new_name" ]]; then
    mv -- "$f" "$new_name"  # Target could be created here!
fi
```

#### 9. Error Handling
Track failures for proper exit codes:
```bash
# At top of script
FAILED_COUNT=0

# On error
((FAILED_COUNT++))

# At end
exit $(( FAILED_COUNT > 0 ? 1 : 0 ))
```

Check exit codes of critical operations:
```bash
if mv -- "$temp_out" "$output"; then
    if rm -- "$f"; then
        echo "Success"
    else
        echo "Warning: Failed to remove source" >&2
        ((FAILED_COUNT++))
    fi
else
    echo "Error: Move failed" >&2
    ((FAILED_COUNT++))
fi
```

#### 10. Scope Management
```bash
# Inside functions - use local
process_file() {
    local f="$1"
    local output="$dir/${base_name}_REDU.mp4"
    local base_name
    base_name=$(basename "$f")
}

# Main body - no local keyword (loops do not create a Bash local scope)
files_to_process=()
for f in *.mp4; do
    output="${f%.*}_REDU.mp4"
done
```

### FFmpeg Command Patterns

#### Hardware Acceleration
```bash
# Representative Intel QSV settings (use the selected profile quality)
VIDEO_CODEC="h264_qsv"  # or "hevc_qsv"
QUALITY_OPTS="-global_quality 26"
PRESET="fast"

# NVIDIA NVENC (Maxwell+)
VIDEO_CODEC="h264_nvenc"  # or "hevc_nvenc"
QUALITY_OPTS="-rc vbr -cq 26"
PRESET="p4"

# AMD AMF (Polaris+)
VIDEO_CODEC="h264_amf"  # or "hevc_amf"
QUALITY_OPTS="-qp_p 26 -qp_i 26"
PRESET="speed"

# Software fallback
VIDEO_CODEC="libx264"  # or "libx265"
QUALITY_OPTS="-crf 26"
PRESET="veryfast"
```

**WMV exception:** For WMV-specific H.264 scripts (`h264-wmv-transcode.sh` and `h264-wmv-transcode.ps1`), use quality level `24` (software and hardware paths) instead of `26`.

#### Stream Mapping
```bash
# Optional stream selection (file can still process if stream missing)
-map "0:v:0?" -map "0:a?"

# Audio copy (may fail with incompatible codecs like DTS)
-c:a copy

# Metadata stripping (prevents stream mismatch errors)
-map_metadata -1
```

### Validation Requirements

#### Audio Stream Count Validation
Always verify audio streams weren't dropped:
```bash
input_audio_streams=$(ffprobe -v error -select_streams a -show_entries stream=index -of csv=p=0 "$f" 2>/dev/null | wc -l)
output_audio_streams=$(ffprobe -v error -select_streams a -show_entries stream=index -of csv=p=0 "$temp_out" 2>/dev/null | wc -l)

if [[ "$input_audio_streams" -gt 0 && "$output_audio_streams" -lt "$input_audio_streams" ]]; then
    echo "Error: Audio stream count mismatch" >&2
    ((FAILED_COUNT++))
fi
```

#### File Integrity Checks
```bash
# Verify ffprobe can parse the output
if ffprobe -v error "$temp_out" >/dev/null 2>&1; then
    # File is valid
fi

# Verify file is non-empty
if [[ -s "$temp_out" ]]; then
    # File has content
fi
```

## Testing Changes

### Syntax Validation
```bash
bash -n unix/video/h264-transcode.sh
bash -n unix/video/hevc-transcode.sh
bash -n unix/audio/flac-to-mp3.sh
bash -n unix/audio/wav-to-mp3.sh
bash -n unix/video/utility/duplicate_check_by_duration.sh
bash -n tests/test_duplicate_check_by_duration.sh
python3 -m py_compile cross-platform/hevc-mkv-transcode.py
```

### ShellCheck
```bash
shellcheck unix/video/h264-transcode.sh
shellcheck unix/video/hevc-transcode.sh
shellcheck unix/audio/flac-to-mp3.sh
shellcheck unix/audio/wav-to-mp3.sh
shellcheck unix/video/utility/duplicate_check_by_duration.sh
shellcheck tests/test_duplicate_check_by_duration.sh
```

### Running the Test Suites
```bash
bash tests/test_duplicate_check_by_duration.sh   # 328 assertions, mock ffprobe, no real media needed (~30s; includes an interrupt test)
python3 -m unittest discover -s tests             # Python unit tests
```
Note: the launcher tests are platform-specific (Unix launcher tests need an executable POSIX checkout; Windows launcher tests need PowerShell), so a discover run on the "other" platform is expected to error on those cases.

### Test Scenarios
When modifying scripts, verify these edge cases:
1. Empty directory (no .mp4 files)
2. Directory with only already-processed files
3. Files with spaces in names
4. Files with mixed-case extensions (.MP4, .Mp4)
5. Files with newlines in names (should be rejected)
6. Files with incompatible audio codecs (DTS in MKV container)
7. Video-only files (no audio)
8. Audio-only files (no video)
9. Interrupt during processing (Ctrl+C)

For `duplicate_check_by_duration.sh`, additionally verify: output-path collisions (including via symlink targets), destination collisions on `--apply`, hidden files, control-character filenames, preserved-journal refusal on rerun, and journal preservation on interrupt. These are covered by `tests/test_duplicate_check_by_duration.sh`.

## Known Limitations

1. **Audio Copy Compatibility**: Legacy H.264 profiles first try `-c:a copy` and retry recognized container-compatibility failures with AAC. Unrecognized FFmpeg failures remain hard failures rather than being masked by a retry.

2. **Metadata Stripping**: `-map_metadata -1` removes ALL metadata including rotation tags. Mobile videos may lose orientation.

3. **Subtitle Loss**: Subtitle streams are not mapped and will be lost.

4. **Hardware Compatibility**: Hardware encoders require specific CPU/GPU generations. Script falls back to software encoding only if not requested.

5. **Duplicate-check heuristic**: `duplicate_check_by_duration.sh` groups by rounded whole-second container duration (`format=duration`) only. Equal durations are *potential* duplicates, not proven identical content — hence dry-run by default, with moves requiring `--apply`. Files whose container duration ffprobe cannot report are skipped, filenames containing control characters are rejected, and the scan is top-level only (non-recursive, Unix-only).

6. **Duplicate-check moves**: `--apply` requires an `mv` implementing `-n` (verified at runtime before moving). Moves are journaled to `<summary>.journal`; an interrupted run preserves that journal, and a rerun refuses to overwrite it until it is inspected/removed.

## Common Pitfalls

### Don't Use `local` in Main Body
```bash
# WRONG - will error with "local: can only be used in a function"
local -a files_to_process=()

# CORRECT
files_to_process=()
```

### Don't Use `local` in Main-Body Loops
```bash
# CORRECT - a loop does not introduce a local scope
for f in *.mp4; do
    output="${f%.*}_REDU.mp4"
done

# WRONG - `local` is valid only in a function
for f in *.mp4; do
    local output
    output="${f%.*}_REDU.mp4"
done
```

### Quote Stream Selectors
```bash
# WRONG - ? gets glob-expanded
-map 0:v:0?

# CORRECT
-map "0:v:0?"
```

## Script Suffix Conventions

- H.264 output: `_REDU.mp4`
- HEVC shared-CLI output: `_HEVC_REDU.mp4` / `_HEVC_REDU.mkv`
- Legacy `hevc-mkv-transcode.py` compatibility output: `_HEVC.mkv`
- MKV shrink output: `_small.mp4` (the source is preserved)
- Audio output: `.mp3` at 256 kbps
- Temp files: `_REDU.tmp.mp4`, `_HEVC.tmp.mp4`, `_HEVC.tmp.mkv`, or `.tmp.mp3`
- Duplicate-check reports: `durations.csv`, `possible_dupes_summary.txt` (moved duplicates keep their original names under `possible_dupe/`; an interrupted `--apply` leaves `<summary>.journal` beside the summary)
- Duplicate-check temp files: hidden `.<report>.XXXXXX` beside each report, plus a `dupecheck.*` work directory under `${TMPDIR:-/tmp}`

## Exit Codes

- `0`: Success (all files processed, or no eligible files found)
- `1`: Failure (one or more files failed to process, or invalid arguments)
- `130` / `143`: Interrupted by SIGINT/SIGTERM (`duplicate_check_by_duration.sh` only; an active apply journal is preserved)

## Related Documentation

- FFmpeg codecs: https://ffmpeg.org/ffmpeg-codecs.html
- Hardware acceleration: https://trac.ffmpeg.org/wiki/HWAccelIntro
- Bash strict mode: http://redsymbol.net/articles/unofficial-bash-strict-mode/


#### 11. Wrapper Option Forwarding
For `transcode_cli.py`-backed wrappers (`unix/video/*-transcode.sh`, `unix/audio/*-to-mp3.sh`, and matching `windows/video/*.ps1` + `windows/audio/*.ps1` scripts):
- Support forwarding for `--quality`/`-Quality`, `--skip-dir`/`-SkipDir`, and `--config`/`-ConfigPath` where implemented.
- Under Bash `set -u`, always guard option values before reading positional `$2` (for example, `--quality`, `--skip-dir`, `--config`, and `--threads`) and emit a controlled usage error when missing.
- Config-provided quality values must be validated to the same range as CLI quality (`0..51`) and reported as `Error: ...` without traceback.

#### 12. New Profile Parity Checklist (Required)
When adding a new `transcode_cli.py` profile (example: adding a new legacy video extension), you MUST update all related parity points in the same change:
- **Audio copy fallback parity**: If the new format is a legacy H.264 flow using `-c:a copy`, include its extension in the incompatible-audio retry gate so it can retry with AAC instead of hard-failing.
- **Wrapper parity**: Add/align both Unix and Windows wrappers and make sure they forward `quality/config/skip-dir` options consistently with existing wrappers.
- **Driver parity**: If format-specific drivers are orchestrated by `transcode_all_video.*`, add the new wrapper there too.

This specific class of bug (new profile added without fallback-gate parity) has happened multiple times; treat this as a release-blocking checklist item.

**Exclusion:** `unix/video/utility/duplicate_check_by_duration.sh` is intentionally outside this checklist. It is a standalone Unix-only Bash utility — not a `transcode_cli.py` profile, with no Windows counterpart and no entry in `transcode_all_video.*`. Do not add wrapper/driver parity entries for it.
