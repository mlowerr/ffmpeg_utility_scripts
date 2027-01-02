#!/bin/bash
# Video Transcode-All Driver Script
# =================================
# Runs the AVI, FLV, MOV, M4V, MPG, MPEG, RM, RMVB, WMV, and MP4 H.264 transcode
# scripts, then the one-level-recursive file type report. By default the whole
# pass loops continually until interrupted (Ctrl+C); pass --once to run a single
# pass and exit. MKV-to-HEVC is opt-in via --include-mkv.
#
# USAGE:
#   ./transcode_all_video.sh      # Process current directory only (loops until Ctrl+C)
#   ./transcode_all_video.sh --once  # Single pass, then exit
#   ./transcode_all_video.sh --once --include-mkv  # Single pass including MKV-to-HEVC
#   ./transcode_all_video.sh -r   # Process recursively from current directory
#   ./transcode_all_video.sh -n   # Use NVIDIA NVENC in child scripts
#   ./transcode_all_video.sh -n --cuda-decode  # Request CUDA decode with NVENC
#   ./transcode_all_video.sh -r --quality 24 --skip-dir ./archive
#
# Supported child-wrapper options are cascaded to each child script.
# After each pass, cross-platform/one-level-recursive-file-type-report.py is run
# from the current directory. If a pass finds no eligible files of any in-scope
# type, the driver sleeps 10 seconds before the next pass.

set -u
shopt -s nullglob nocaseglob

FAILED_COUNT=0
RECURSE=false
LOOP=true
INCLUDE_MKV=false
IDLE_SLEEP_SECONDS=10
HW="software"
THREADS=""
QUALITY=""
CONFIG=""
CUDA_DECODE=false
RESUME=false
SEGMENT_DURATION=""
SKIP_DIRS=()

usage() {
    echo "Usage: $0 [-r] [-q|-n|-a] [-t threads] [--quality n] [--config path] [--skip-dir path] [-c|--cuda-decode] [--resume] [--segment-duration seconds] [--include-mkv] [--once]"
}

need_value() {
    if [[ $# -lt 2 || -z "${2:-}" ]]; then
        printf 'Error: %s requires a value.\n' "$1" >&2
        usage >&2
        exit 1
    fi
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -r|--recurse) RECURSE=true; shift ;;
        -q) HW="qsv"; shift ;;
        -n) HW="nvenc"; shift ;;
        -a) HW="amf"; shift ;;
        -t|--threads) need_value "$1" "${2-}"; THREADS="$2"; shift 2 ;;
        --quality) need_value "$1" "${2-}"; QUALITY="$2"; shift 2 ;;
        --config) need_value "$1" "${2-}"; CONFIG="$2"; shift 2 ;;
        --skip-dir) need_value "$1" "${2-}"; SKIP_DIRS+=("$2"); shift 2 ;;
        -c|--cuda-decode) CUDA_DECODE=true; shift ;;
        --resume) RESUME=true; shift ;;
        --segment-duration) need_value "$1" "${2-}"; SEGMENT_DURATION="$2"; shift 2 ;;
        --include-mkv) INCLUDE_MKV=true; shift ;;
        --once) LOOP=false; shift ;;
        -h|--help) usage; exit 0 ;;
        *) usage >&2; exit 1 ;;
    esac
done

# Resolve the driver location so child scripts are loaded next to this file,
# even when the driver is invoked from another working directory or via symlink.
resolve_script_dir() {
    local source="${BASH_SOURCE[0]}"

    while [[ -L "$source" ]]; do
        local source_dir
        source_dir=$(cd -P -- "$(dirname -- "$source")" && pwd)
        source=$(readlink "$source")

        if [[ "$source" != /* ]]; then
            source="$source_dir/$source"
        fi
    done

    cd -P -- "$(dirname -- "$source")" && pwd
}

script_dir=""
script_dir=$(resolve_script_dir)

# Fail fast if the per-pass file type report cannot be run: check for the
# report script and python3 before any transcoding starts.
REPORT_SCRIPT="$script_dir/../../cross-platform/one-level-recursive-file-type-report.py"
if [[ ! -f "$REPORT_SCRIPT" ]]; then
    printf 'Error: Required file type report script not found: %s\n' "$REPORT_SCRIPT" >&2
    exit 1
fi
if ! command -v python3 >/dev/null 2>&1; then
    printf 'Error: python3 not found on PATH. Install Python 3 and ensure python3 is available.\n' >&2
    exit 1
fi

trap 'exit 130' INT
trap 'exit 143' TERM

child_args=()
if [[ "$RECURSE" == true ]]; then
    child_args+=("-r")
fi
case "$HW" in
    qsv) child_args+=("-q") ;;
    nvenc) child_args+=("-n") ;;
    amf) child_args+=("-a") ;;
esac
if [[ -n "$THREADS" ]]; then
    child_args+=("--threads" "$THREADS")
fi
if [[ -n "$QUALITY" ]]; then
    child_args+=("--quality" "$QUALITY")
fi
if [[ -n "$CONFIG" ]]; then
    child_args+=("--config" "$CONFIG")
fi
if [[ "$CUDA_DECODE" == true ]]; then
    child_args+=("--cuda-decode")
fi
if [[ "$RESUME" == true ]]; then
    child_args+=("--resume")
fi
if [[ -n "$SEGMENT_DURATION" ]]; then
    child_args+=("--segment-duration" "$SEGMENT_DURATION")
fi
for d in "${SKIP_DIRS[@]}"; do
    child_args+=("--skip-dir" "$d")
done

run_child_script() {
    local script_name="$1"
    local script_path="$script_dir/$script_name"
    local status=0

    if [[ ! -f "$script_path" ]]; then
        printf 'Error: Required child script not found: %s\n' "$script_path" >&2
        ((FAILED_COUNT++))
        return
    fi

    if [[ ! -x "$script_path" ]]; then
        printf 'Warning: Child script is not executable; running with bash: %s\n' "$script_path" >&2
    fi

    printf '\n=== Running %s ===\n' "$script_name"
    # Child output must inherit the terminal untouched: piping it (e.g. via
    # tee) strips the TTY, breaking transcode_cli.py's compact progress view
    # and delaying its buffered stdout progress lines.
    if bash "$script_path" "${child_args[@]}"; then
        printf '=== Completed %s successfully ===\n' "$script_name"
    else
        status=$?
        printf 'Error: %s exited with status %s. Continuing with remaining scripts.\n' "$script_name" "$status" >&2
        ((FAILED_COUNT++))
    fi
}

# Idle detection without capturing child output (which would break the
# children's TTY-dependent progress): scan for any source file a child would
# still attempt, mirroring transcode_cli.py's eligibility filters for the
# profiles this driver runs (extension, already-reduced suffix, temporary
# outputs, checkpoint trees, CLI skip dirs, and existing converted output).
test_any_in_scope_file() {
    local root="$PWD"
    local -a find_args=()
    local file_path=""
    local name=""
    local dir=""
    local base=""
    local lower_name=""
    local lower_suffix=""
    local output_suffix=""
    local extension=""
    local skip_path=""
    local is_skipped=false

    if [[ "$RECURSE" == true ]]; then
        find_args+=(-type f)
    else
        find_args+=(-maxdepth 1 -type f)
    fi

    while IFS= read -r -d '' file_path; do
        name=$(basename "$file_path")
        if [[ "$name" == *$'\n'* || "$name" == *$'\r'* ]]; then
            continue
        fi
        case "$file_path" in
            */.transcode-checkpoint-*/*) continue ;;
        esac

        is_skipped=false
        if [[ ${#SKIP_DIRS[@]} -gt 0 ]]; then
            for skip_dir in "${SKIP_DIRS[@]}"; do
                case "$skip_dir" in
                    /*) skip_path="$skip_dir" ;;
                    *) skip_path="$root/$skip_dir" ;;
                esac
                while [[ "$skip_path" == */ && "$skip_path" != "/" ]]; do
                    skip_path="${skip_path%/}"
                done
                case "$file_path" in
                    "$skip_path"/*) is_skipped=true; break ;;
                esac
            done
        fi
        if [[ "$is_skipped" == true ]]; then
            continue
        fi

        lower_name=$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')
        output_suffix=""
        lower_suffix=""
        case "$lower_name" in
            *.avi|*.flv|*.mov|*.mpg|*.wmv|*.mp4)
                output_suffix="_REDU.mp4"; lower_suffix="_redu.mp4" ;;
            *.m4v)
                output_suffix="_REDU.m4v"; lower_suffix="_redu.m4v" ;;
            *.mpeg)
                output_suffix="_REDU.mpeg"; lower_suffix="_redu.mpeg" ;;
            *.rm|*.rmvb)
                output_suffix="_REDU.mpg"; lower_suffix="_redu.mpg" ;;
            *.mkv)
                if [[ "$INCLUDE_MKV" == true ]]; then
                    output_suffix="_HEVC_REDU.mkv"; lower_suffix="_hevc_redu.mkv"
                fi
                ;;
            *) continue ;;
        esac
        if [[ -z "$output_suffix" ]]; then
            continue
        fi

        extension=".${lower_name##*.}"
        case "$lower_name" in
            *".tmp${extension}") continue ;;
            *"${lower_suffix}") continue ;;
        esac
        if [[ "$extension" == ".mpg" && "$lower_name" == *_redu.mpg ]]; then
            continue
        fi

        dir="${file_path%/*}"
        base="${name%.*}"
        if [[ -e "$dir/${base}${output_suffix}" ]]; then
            continue
        fi

        return 0
    done < <(find "$root" "${find_args[@]}" -print0 2>/dev/null)

    return 1
}

run_file_type_report() {
    local status=0

    printf '\n=== Running one-level-recursive-file-type-report.py ===\n'
    python3 "$REPORT_SCRIPT"
    status=$?
    if [[ "$status" -ne 0 ]]; then
        printf 'Error: one-level-recursive-file-type-report.py exited with status %s.\n' "$status" >&2
        ((FAILED_COUNT++))
        return 1
    fi
    printf '=== Completed one-level-recursive-file-type-report.py successfully ===\n'
}

ITERATION=0
while true; do
    ITERATION=$((ITERATION + 1))
    printf '\n=== Transcode-all pass %s (loop=%s, include-mkv=%s) ===\n' "$ITERATION" "$LOOP" "$INCLUDE_MKV"

    run_child_script "h264-avi-transcode.sh"
    run_child_script "h264-flv-transcode.sh"
    run_child_script "h264-mov-transcode.sh"
    run_child_script "h264-m4v-transcode.sh"
    run_child_script "h264-mpg-transcode.sh"
    run_child_script "h264-mpeg-transcode.sh"
    run_child_script "h264-rm-transcode.sh"
    run_child_script "h264-rmvb-transcode.sh"
    run_child_script "h264-wmv-transcode.sh"
    run_child_script "h264-transcode.sh"
    if [[ "$INCLUDE_MKV" == true ]]; then
        run_child_script "hevc-mkv-transcode.sh"
    fi

    PASS_FOUND=false
    if test_any_in_scope_file; then
        PASS_FOUND=true
    fi

    # Fail fast: a failed report stops the driver, even in loop mode.
    if ! run_file_type_report; then
        exit 1
    fi

    if [[ "$LOOP" == false ]]; then
        break
    fi
    if [[ "$PASS_FOUND" == false ]]; then
        printf '\nNo eligible files found for any in-scope type. Sleeping %s seconds before the next pass (Ctrl+C to stop).\n' "$IDLE_SLEEP_SECONDS"
        sleep "$IDLE_SLEEP_SECONDS"
    fi
done

exit $(( FAILED_COUNT > 0 ? 1 : 0 ))
