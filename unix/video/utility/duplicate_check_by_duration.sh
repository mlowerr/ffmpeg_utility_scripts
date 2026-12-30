#!/usr/bin/env bash
# ==============================================================================
# duplicate_check_by_duration.sh
#
# Scans a directory for video files, records each file's whole-second duration
# (rounded to the nearest second), groups files sharing an identical rounded
# duration, and writes CSV + TXT reports of the potential duplicates.
#
# Files are only reported by default (dry-run). They are moved into a dedicated
# subdirectory only when --apply/--move is given, and those moves are journaled
# so an interrupted run leaves a record of what may have been moved.
# ==============================================================================

# Exit immediately on:
#   -e : any command returning a non-zero exit status
#   -u : referencing an unset variable
#   -o pipefail : any command in a pipeline failing (not just the last one)
set -euo pipefail

TAB=$'\t'

# ------------------------------------------------------------------------------
# Configuration (command-line defaults; each can be overridden by an option)
# ------------------------------------------------------------------------------
DEFAULT_SCAN_DIR="."
DEFAULT_DUPE_DIR="possible_dupe"
DEFAULT_CSV_OUT="durations.csv"
DEFAULT_SUMMARY_OUT="possible_dupes_summary.txt"
# Alphabetical order, so the default (:16 usage text) is easy to eyeball.
DEFAULT_EXTENSIONS="avi,flv,m4v,mkv,mov,mp4,mpeg,mpg,rm,rmvb,webm,wmv"

# ------------------------------------------------------------------------------
# Grouping programs (shared by the duplicate-detection and summary steps)
# ------------------------------------------------------------------------------
# Both programs consume tab-separated records sorted by duration, so files
# with the same duration arrive consecutively: when the duration changes (or
# at END) the buffered group is flushed. Record format is:
#   duration<TAB>filename[<TAB>status]
AWK_DUPES_PROGRAM='
function flush_group(    i) {
  # Only durations shared by 2 or more files are potential duplicates;
  # unique durations are dropped here and never reach the move step.
  if (group_count > 1)
    for (i = 1; i <= group_count; i++) printf "%s\t%s\n", group_dur, group_file[i]
  group_count = 0
}
{
  # A changed duration closes the previous group.
  if (group_count > 0 && $1 != group_dur) flush_group()
  if (group_count == 0) group_dur = $1
  group_file[++group_count] = $2
}
END { flush_group() }
'

AWK_SUMMARY_PROGRAM='
function flush_group(    i) {
  if (group_count == 0) return
  # One header line per duration group, then one status-tagged line per file.
  printf "Duration: %ss (%d files)\n", group_dur, group_count
  for (i = 1; i <= group_count; i++)
    printf "  - [%s] %s\n", group_status[i], group_file[i]
  # Blank line between groups for readability.
  print ""
  group_count = 0
}
{
  # A changed duration closes the previous group.
  if (group_count > 0 && $1 != group_dur) flush_group()
  if (group_count == 0) group_dur = $1
  group_status[++group_count] = $3
  group_file[group_count] = $2
}
END { flush_group() }
'

# ------------------------------------------------------------------------------
# Script state
# ------------------------------------------------------------------------------
# Option values (set from the defaults above, then overwritten by parse_args):
scan_dir="$DEFAULT_SCAN_DIR"
dupe_dir="$DEFAULT_DUPE_DIR"
csv_out="$DEFAULT_CSV_OUT"
summary_out="$DEFAULT_SUMMARY_OUT"
ext_arg="$DEFAULT_EXTENSIONS"
apply=0

# Runtime state filled in as main() progresses, in roughly this order:
extensions=()              # validated extensions, from parse_extensions
input_canonical_paths=()   # every glob match, both canonical forms (see collect_files)
files=()                   # glob matches accepted for probing
temp_files=()              # preflighted report temps, removed by the EXIT trap if unused
csv_tmp=""
summary_tmp=""
workdir=""                 # private mktemp directory holding the TSV pipeline files
skipped_tsv=""
records_file=""
sorted_records=""
dupes_tsv=""
results_tsv=""
# Canonical report paths in two forms: as named (parent resolved, final
# component untouched) and with a final symlink resolved. Both forms are
# collision-checked, because a rename acts on the named path while the
# safety invariant also covers the symlink target.
csv_canon=""
csv_resolved=""
summary_canon=""
summary_resolved=""
journal_file=""
journal_canon=""
journal_resolved=""
JOURNAL_ACTIVE=0           # 1 only after this run created the apply journal
dupe_canon=""
show_progress=0            # 1 only when stdout is a TTY
progress_drawn=0           # 1 while a "\r" progress line is on screen
SKIPPED_COUNT=0            # collection skips + probe skips, total
COLLECT_SKIPPED_COUNT=0    # snapshot after collection (probe skips are inside the file total)
MOVE_FAILED_COUNT=0
MOVED_COUNT=0
PLANNED_COUNT=0
duplicate_file_count=0

# Print a controlled "Error: ..." message (no traceback) and exit 1.
# Used for every user-facing failure, so `set -e` aborts never leak shell noise.
die() {
  printf 'Error: %s\n' "$*" >&2
  exit 1
}

# Print the --help text. Uses the printf builtin (not cat) so that --help works
# even before the external dependency check in main() has run.
usage() {
  printf '%s\n' \
    "Usage: duplicate_check_by_duration.sh [OPTIONS]" \
    "" \
    "Scan video files in a directory by whole-second duration, report potential" \
    "duplicates, and optionally move them into a destination directory." \
    "" \
    "Options:" \
    "  --dir DIR          Directory to scan (default: ${DEFAULT_SCAN_DIR})" \
    "  --ext LIST         Comma-separated extensions (default: ${DEFAULT_EXTENSIONS})" \
    "  --dupe-dir DIR     Destination for duplicates (default: ${DEFAULT_DUPE_DIR})" \
    "  --csv FILE         CSV report path (default: ${DEFAULT_CSV_OUT})" \
    "  --summary FILE     Summary report path (default: ${DEFAULT_SUMMARY_OUT})" \
    "  --apply, --move    Move duplicate files (default is dry-run)" \
    "  --dry-run          Report duplicates without moving files (default)" \
    "  -h, --help         Show this help" \
    "" \
    "Relative paths are resolved relative to the directory being scanned" \
    "(\"..\" may escape it); missing report parent directories are created." \
    "Hidden files matching the extensions are scanned. Directories matching" \
    "a video extension are ignored; non-regular entries such as broken" \
    "symlinks are reported as skipped. Reports must not target existing" \
    "directories or collide (including via symlink targets) with scanned" \
    "inputs, each other, or --dupe-dir. Moving requires an mv implementing" \
    "-n (GNU coreutils, BSD/macOS mv). On --apply, outcomes are journaled to" \
    "<summary>.journal until the run completes; an interrupted run leaves" \
    "that journal in place, and a rerun refuses to overwrite it. Exit" \
    "status is 1 if any file could not be" \
    "processed, moved, or reported."
}

# EXIT trap: remove the preflighted report temps that were never renamed into
# place and the private work directory. The apply journal is deliberately NOT
# removed here: if this run created it and it is still present, the run did not
# complete cleanly, so warn that the journal (the record of any moves) remains.
cleanup() {
  local f
  if [ "$JOURNAL_ACTIVE" -eq 1 ] && [ -f "$journal_file" ]; then
    if [ -n "$journal_canon" ]; then
      printf 'Warning: apply journal preserved at %s\n' "$journal_canon" >&2
    else
      printf 'Warning: apply journal preserved at %s\n' "$journal_file" >&2
    fi
  fi
  if [ "${#temp_files[@]}" -gt 0 ]; then
    for f in "${temp_files[@]}"; do
      if [ -e "$f" ] || [ -L "$f" ]; then rm -f -- "$f" 2>/dev/null || true; fi
    done
  fi
  if [ -n "$workdir" ] && [ -d "$workdir" ]; then rm -rf -- "$workdir" 2>/dev/null || true; fi
  return 0
}

trap cleanup EXIT
# Convert SIGINT/SIGTERM into a normal exit (128 + signal number, the usual
# shell convention) so the EXIT trap above still runs: temps are cleaned up,
# while a preserved apply journal survives in the scan directory.
trap 'exit 130' INT
trap 'exit 143' TERM

# Validate the --ext list into the global `extensions` array. Each entry may
# carry one leading dot (".mp4" == "mp4"); anything beyond bare alphanumerics
# is rejected, which also keeps entries safe to embed in glob patterns.
# Duplicates are dropped case-insensitively so a file is never collected twice.
parse_extensions() {
  local raw="$1" ext lower
  local -a parts=()
  local seen="|"

  [ -n "$raw" ] || die "Option --ext requires at least one extension"
  # Empty entries (leading/trailing/doubled commas) are user errors, not
  # something to silently ignore.
  case "$raw" in ,*|*,|*,,*) die "Empty extension in --ext" ;; esac
  IFS=',' read -r -a parts <<< "$raw"
  [ "${#parts[@]}" -gt 0 ] || die "Option --ext requires at least one extension"
  extensions=()
  for ext in "${parts[@]}"; do
    ext="${ext#.}"
    [ -n "$ext" ] || die "Empty extension in --ext"
    [[ "$ext" =~ ^[A-Za-z0-9]+$ ]] || die "Invalid extension in --ext: $ext"
    lower=$(printf '%s' "$ext" | tr '[:upper:]' '[:lower:]')
    case "$seen" in *"|${lower}|"*) continue ;; esac
    seen="${seen}${lower}|"
    extensions+=("$ext")
  done
}

# Parse the command line into the option globals. Value options accept both
# "--opt value" and "--opt=value" forms. --apply/--move and --dry-run are
# last-one-wins. There are deliberately no positional arguments (use --dir),
# and "--" must be last. Under `set -u`, the value is checked for presence
# BEFORE $2 is ever read, so a missing value is a controlled usage error
# instead of an "unbound variable" abort.
parse_args() {
  local opt value
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -h|--help) usage; exit 0 ;;
      --apply|--move) apply=1; shift; continue ;;
      --dry-run) apply=0; shift; continue ;;
      --) shift; [ "$#" -eq 0 ] || die "Unexpected argument: $1"; continue ;;
      --dir=*|--ext=*|--dupe-dir=*|--csv=*|--summary=*)
        opt="${1%%=*}"; value="${1#*=}"; shift ;;
      --dir|--ext|--dupe-dir|--csv|--summary)
        [ "$#" -ge 2 ] || die "Option $1 requires a value"
        opt="$1"; value="$2"; shift 2 ;;
      -*) die "Unknown option: $1" ;;
      *) die "Unexpected argument: $1" ;;
    esac
    [ -n "$value" ] || die "Option $opt requires a non-empty value"
    case "$opt" in
      --dir) scan_dir="$value" ;;
      --ext) ext_arg="$value" ;;
      --dupe-dir) dupe_dir="$value" ;;
      --csv) csv_out="$value" ;;
      --summary) summary_out="$value" ;;
    esac
  done
}

# Truncate a filename for the in-place progress line so long names do not
# wrap and break the carriage-return redraws (see Step 2 in main).
truncate_for_display() {
  local name="$1"
  if [ "${#name}" -gt 50 ]; then
    printf '%s...' "${name:0:47}"
  else
    printf '%s' "$name"
  fi
}

# Print the whole-second duration of one file, or return a reason code:
#   1 = ffprobe failed (unreadable/corrupt container)
#   2 = duration missing or not a plain non-negative number ("N/A", text, ...)
#   3 = duration could not be rounded safely (absurd magnitude)
# Returning codes (instead of dying) lets the caller skip one bad file and
# keep processing the rest of the directory.
probe_duration() {
  local file="$1" raw="" int_part="" frac_part=""
  # LC_ALL=C pins the decimal point to "." regardless of the caller's locale.
  # -v error : suppress banners/warnings, print only fatal errors
  # -show_entries format=duration : read duration from the container metadata
  # -of default=noprint_wrappers=1:nokey=1 : output only the bare numeric value
  # "./$file" keeps a leading-dash filename from looking like a flag, and
  # stderr is discarded so ffprobe noise cannot garble the progress line.
  raw=$(LC_ALL=C ffprobe -v error -show_entries format=duration \
    -of default=noprint_wrappers=1:nokey=1 "./$file" 2>/dev/null) || return 1
  # Strip a trailing CR in case ffprobe ever emits CRLF line endings.
  raw="${raw%$'\r'}"
  [[ "$raw" =~ ^[0-9]+([.][0-9]+)?$ ]] || return 2
  # Round half-up in Bash (no per-file awk subprocess needed):
  #   120.4 -> 120, 120.5 -> 121, 120.6 -> 121
  # The first fraction digit decides: 5-9 means the fraction is >= 0.5.
  int_part="${raw%%.*}"
  # Strip leading zeros first: Bash arithmetic treats "0120" as octal.
  while [[ "$int_part" == 0?* ]]; do int_part="${int_part#0}"; done
  # 18 digits always fits in Bash signed arithmetic; anything longer is
  # treated as unroundable rather than risking silent overflow wrap.
  [ "${#int_part}" -le 18 ] || return 3
  case "$raw" in
    *.*) frac_part="${raw#*.}" ;;
  esac
  case "${frac_part:0:1}" in
    5|6|7|8|9) int_part=$((int_part + 1)) ;;
  esac
  printf '%s\n' "$int_part"
}

# ------------------------------------------------------------------------------
# Path canonicalization and output validation
# ------------------------------------------------------------------------------
# Collision checks must compare paths the way the filesystem sees them, not
# as typed: "./a.csv" and "a.csv", absolute vs relative, and paths through
# symlinked parents must all compare equal when they name the same file.
#
# Canonicalize a path component by component: existing directory components
# are resolved physically (cd/pwd -P, following symlinks), while "." / ".."
# and not-yet-existing components are handled logically (so report parents
# that do not exist yet still canonicalize, for the later mkdir -p).
# The final component is returned unresolved; see resolved_final_path for
# the resolved form. The final report rename acts on the named path, so both
# forms matter: the named form is where the report lands, the resolved form
# is what must not collide with a scanned input.
canonicalize_path() {
  local path="$1" rest="" comp="" cur="" candidate=""
  # Reject empty paths, trailing slashes, and paths naming a directory itself
  # ("." or ".." as the final component): none of those is a usable file path.
  case "$path" in ""|*/|*/.|*/..|.|..) return 1 ;; esac
  case "$path" in
    /*) cur="/" ;;
    *) cur=$(pwd -P) || return 1 ;;
  esac
  rest="$path"
  while [ -n "$rest" ]; do
    case "$rest" in
      */*) comp="${rest%%/*}"; rest="${rest#*/}" ;;
      *) comp="$rest"; rest="" ;;
    esac
    case "$comp" in
      ""|".") continue ;;
      "..")
        # Pop one level. Works for both physical prefixes (after a symlink
        # was resolved above) and logical not-yet-existing suffixes.
        cur=$(dirname -- "$cur") || return 1
        ;;
      *)
        if [ "$cur" = "/" ]; then candidate="/$comp"; else candidate="$cur/$comp"; fi
        if [ -d "$candidate" ]; then
          # Existing directory: resolve it (and any symlinks in it) for real.
          cur=$(cd -- "$candidate" && pwd -P) || return 1
        else
          # Missing or non-directory component: keep it logical for now.
          cur="$candidate"
        fi
        ;;
    esac
  done
  printf '%s\n' "$cur"
}

# Canonical form with a final-component symlink chain resolved (for paths
# that may not exist yet, only existing symlink components are followed).
# Relative targets are resolved against the directory containing the link;
# the guard bound turns a symlink loop into a plain failure, and callers
# fall back to the unresolved form.
resolved_final_path() {
  local p="$1" target="" dirpart="" guard=0
  while [ -L "$p" ]; do
    guard=$((guard + 1))
    [ "$guard" -le 40 ] || return 1
    target=$(readlink -- "$p") || return 1
    case "$target" in
      /*) p="$target" ;;
      *)
        dirpart=$(dirname -- "$p") || return 1
        p="$dirpart/$target"
        ;;
    esac
  done
  canonicalize_path "$p"
}

# True when $2 is $1 itself or lives underneath $1. The ancestor is quoted in
# the case pattern so glob characters in real path names stay literal; the
# root "/" needs its own branch because "//*" would never match "/x".
path_within() {
  local ancestor="$1" child="$2"
  if [ "$ancestor" = "/" ]; then
    case "$child" in /*) return 0 ;; esac
    return 1
  fi
  [ "$child" = "$ancestor" ] && return 0
  case "$child" in
    "$ancestor"/*) return 0 ;;
  esac
  return 1
}

# Cheap shape checks on one report path before canonicalization: no trailing
# slash, not an existing directory ([ -d ] follows symlinks, so a symlink to
# a directory is rejected too), and not an existing special file such as a
# FIFO or device. An existing symlink to a regular file is allowed here;
# target collisions are caught by the canonical-form checks below.
validate_output_target() {
  local label="$1" path="$2"
  case "$path" in */) die "$label output path must not end with /: $path" ;; esac
  [ ! -d "$path" ] || die "$label output path is an existing directory: $path"
  if [ -e "$path" ] && [ ! -f "$path" ] && [ ! -L "$path" ]; then
    die "$label output path is not a regular file: $path"
  fi
}

# Validate every output path (CSV, summary, and on --apply the journal and
# dupe directory) against each other and against the scanned inputs, BEFORE
# anything is probed or moved. All comparisons use both canonical forms, so
# aliases ("./a.csv" vs "a.csv"), symlinked parents, and final-component
# symlink targets are all caught. This runs before preflight, so a bad path
# is a clean error with the filesystem untouched.
validate_output_paths() {
  local p q dupe_norm
  validate_output_target "CSV" "$csv_out"
  validate_output_target "Summary" "$summary_out"
  csv_canon=$(canonicalize_path "$csv_out") || die "Invalid CSV output path: $csv_out"
  summary_canon=$(canonicalize_path "$summary_out") || die "Invalid summary output path: $summary_out"
  csv_resolved=$(resolved_final_path "$csv_out") || csv_resolved="$csv_canon"
  summary_resolved=$(resolved_final_path "$summary_out") || summary_resolved="$summary_canon"
  # The CSV and summary must be different files in every form combination,
  # otherwise the second report rename would silently overwrite the first.
  for p in "$csv_canon" "$csv_resolved"; do
    for q in "$summary_canon" "$summary_resolved"; do
      [ "$p" != "$q" ] || die "CSV and summary paths must differ"
    done
  done
  journal_canon=""
  journal_resolved=""
  if [ "$apply" -eq 1 ]; then
    journal_canon=$(canonicalize_path "$journal_file") || die "Invalid apply journal path: $journal_file"
    journal_resolved=$(resolved_final_path "$journal_file") || journal_resolved="$journal_canon"
    for p in "$journal_canon" "$journal_resolved"; do
      for q in "$csv_canon" "$csv_resolved" "$summary_canon" "$summary_resolved"; do
        [ "$p" != "$q" ] || die "Apply journal path collides with a report path: $journal_file"
      done
    done
    # A non-empty journal is the record of an interrupted earlier run.
    # Refuse to start (rather than truncating it in init_journal) so that
    # record survives until a human has inspected it.
    if [ -s "$journal_file" ]; then
      die "Preserved apply journal exists; inspect or remove it before re-running --apply: ${journal_canon:-$journal_file}"
    fi
  fi
  # No output may overwrite a scanned input, in either canonical form. This
  # is the check that keeps even a dry run from destroying a video file when
  # --csv/--summary (or their symlink targets) point at one.
  if [ "${#input_canonical_paths[@]}" -gt 0 ]; then
    for p in "${input_canonical_paths[@]}"; do
      for q in "$csv_canon" "$csv_resolved"; do
        [ "$q" != "$p" ] || die "CSV output path collides with scanned input: $csv_out"
      done
      for q in "$summary_canon" "$summary_resolved"; do
        [ "$q" != "$p" ] || die "Summary output path collides with scanned input: $summary_out"
      done
      if [ "$apply" -eq 1 ]; then
        for q in "$journal_canon" "$journal_resolved"; do
          [ "$q" != "$p" ] || die "Apply journal path collides with scanned input: $journal_file"
        done
      fi
    done
  fi
  if [ "$apply" -eq 1 ]; then
    # Normalize trailing slashes (except the root, which canonicalize_path
    # rejects) so "dupes/" and "dupes" compare the same.
    dupe_norm="$dupe_dir"
    while [[ "$dupe_norm" == */ && "$dupe_norm" != "/" ]]; do dupe_norm="${dupe_norm%/}"; done
    dupe_canon=$(canonicalize_path "$dupe_norm") || die "Invalid duplicate directory path: $dupe_dir"
    if [ -e "$dupe_dir" ] || [ -L "$dupe_dir" ]; then
      [ -d "$dupe_dir" ] || die "Duplicate path exists and is not a directory: $dupe_dir"
    fi
    # Reports and the journal live outside the dupe directory: the final
    # renames must not drop report files among the moved videos, and the
    # dupe directory must not sit underneath a report path. Both directions
    # and both canonical forms are checked.
    for p in "$csv_canon" "$csv_resolved" "$summary_canon" "$summary_resolved" "$journal_canon" "$journal_resolved"; do
      if path_within "$dupe_canon" "$p"; then
        die "Output paths must not be inside --dupe-dir: $dupe_dir"
      fi
      if path_within "$p" "$dupe_canon"; then
        die "Output paths must not contain --dupe-dir: $dupe_dir"
      fi
    done
  fi
}

# Create an empty hidden temp file next to a report target. Same-directory
# placement matters: the final `mv` onto the target is then a same-filesystem
# rename (atomic) instead of a copy that can leave a half-written report.
# Missing parent directories are created here (mkdir -p).
make_temp_beside() {
  local target="$1" dir base tmp
  dir=$(dirname -- "$target") || return 1
  base=$(basename -- "$target") || return 1
  mkdir -p -- "$dir" || return 1
  tmp=$(mktemp "${dir}/.${base}.XXXXXX") || return 1
  : > "$tmp" || { rm -f -- "$tmp" 2>/dev/null || true; return 1; }
  printf '%s\n' "$tmp"
}

# Create both report temps BEFORE any probing or moving. If a report path
# turns out to be unwritable, the script dies here with every input file
# untouched, instead of discovering it after --apply already moved files.
# mktemp creates mode-0600 files, so permissions are reset to what a plain
# redirection would have produced (0666 & ~umask) before the final rename.
preflight_reports() {
  local umask_value="" mode_octal=""
  csv_tmp=$(make_temp_beside "$csv_out") || die "Failed to create temporary CSV report beside: $csv_out"
  temp_files+=("$csv_tmp")
  summary_tmp=$(make_temp_beside "$summary_out") || die "Failed to create temporary summary report beside: $summary_out"
  temp_files+=("$summary_tmp")
  umask_value=$(umask) || die "Failed to determine file-creation mask"
  mode_octal=$(printf '%o' "$(( (~8#$umask_value) & 0666 ))") || die "Failed to determine report permissions"
  chmod "$mode_octal" "$csv_tmp" "$summary_tmp" || die "Failed to set report permissions"
}

# Checked truncation with a labelled error, so a full/unwritable temp
# directory fails with a clear message instead of a bare `set -e` abort.
init_temp_file() {
  local path="$1" label="$2"
  : > "$path" || die "Failed to initialize $label"
}

# Create the private work directory and the tab-separated pipeline files.
# Record formats (tab-separated so filenames may contain commas and spaces;
# control characters in names are rejected during collection, see below):
#   skipped.tsv        reason<TAB>display-name
#   records.tsv        duration<TAB>filename          (as probed, unsorted)
#   records.sorted.tsv duration<TAB>filename          (by duration, then name)
#   dupes.tsv          duration<TAB>filename          (only groups of 2+)
#   results.tsv        duration<TAB>filename<TAB>status (planned/moved/failed...)
# The CSV report is generated from these records at the end; it is an output
# artifact and is never parsed back.
init_workdir() {
  workdir=$(mktemp -d "${TMPDIR:-/tmp}/dupecheck.XXXXXX") || die "Failed to create temporary directory"
  skipped_tsv="$workdir/skipped.tsv"
  records_file="$workdir/records.tsv"
  sorted_records="$workdir/records.sorted.tsv"
  dupes_tsv="$workdir/dupes.tsv"
  results_tsv="$workdir/results.tsv"
  init_temp_file "$skipped_tsv" "skipped log"
  init_temp_file "$records_file" "scan records"
  init_temp_file "$results_tsv" "results log"
}

# Record one skipped file: count it, append it to the skipped log (later
# rendered into the summary), and warn on stderr. If a TTY progress line is
# currently drawn, finish that line first so the warning does not overwrite
# or garble it; the next file redraws a fresh progress line.
record_skip() {
  local reason="$1" display="$2"
  SKIPPED_COUNT=$((SKIPPED_COUNT + 1))
  if [ "$show_progress" -eq 1 ] && [ "$progress_drawn" -eq 1 ]; then
    printf '\n' || true
    progress_drawn=0
  fi
  printf '%s\t%s\n' "$reason" "$display" >> "$skipped_tsv" || die "Failed to write skipped log"
  printf 'Warning: skipping %s (%s)\n' "$display" "$reason" >&2
}

# Start (or refuse to restart) the apply journal. The refuse-overwrite check
# here is a backstop for the one in validate_output_paths, covering a journal
# created between validation and the move loop. JOURNAL_ACTIVE marks that
# THIS run created the journal, so cleanup/finalization only ever touch a
# journal this run owns. The header row documents the record format:
# duration<TAB>filename<TAB>status, same as results.tsv below.
init_journal() {
  if [ -s "$journal_file" ]; then
    die "Preserved apply journal exists; inspect or remove it before re-running --apply: ${journal_canon:-$journal_file}"
  fi
  JOURNAL_ACTIVE=1
  : > "$journal_file" || die "Failed to initialize apply journal: $journal_file"
  printf '# duration\tfilename\tstatus\n' >> "$journal_file" || \
    die "Failed to initialize apply journal: $journal_file"
}

# Append one journal line and check it: mid-apply, a failed append must be
# loud, and the journal written so far is left in place for inspection.
journal_append() {
  local status="$1" dur="$2" file="$3"
  printf '%s\t%s\t%s\n' "$dur" "$file" "$status" >> "$journal_file" || \
    die "Failed to write apply journal: ${journal_canon:-$journal_file} (partial moves may have occurred; journal preserved where written)"
}

# Collect glob matches into `files` (accepted for probing), while recording
# EVERY match in `input_canonical_paths` for the report-collision checks.
# nullglob   : expand unmatched globs (e.g., no .flv files) to nothing instead of
#              the literal string "*.flv"
# nocaseglob : match extensions case-insensitively (.MP4, .mkv, .Mov, etc.)
# dotglob    : also match hidden files (.hidden.mp4), not just visible ones
collect_files() {
  local scan_phys="$1" ext candidate escaped resolved_input=""
  files=() input_canonical_paths=()
  shopt -s nullglob nocaseglob dotglob
  for ext in "${extensions[@]}"; do
    for candidate in *."$ext"; do
      # Record both canonical forms of every match up front -- including
      # entries that will be skipped below -- so a report path can never
      # collide with any scanned entry, symlink targets included.
      input_canonical_paths+=("${scan_phys}/$candidate")
      if [ -L "$candidate" ]; then
        if resolved_input=$(resolved_final_path "${scan_phys}/$candidate"); then
          input_canonical_paths+=("$resolved_input")
        fi
      fi
      # Directories named e.g. "test.mp4" are ignored entirely (documented
      # policy), unlike the non-regular entries skipped with a reason below.
      if [ -d "$candidate" ]; then continue; fi
      # Control characters (newline/CR/tab/ESC/...) would corrupt the
      # tab-separated records and terminal output, so reject the name here
      # and log it %q-escaped to keep the summary printable.
      if [[ "$candidate" =~ [[:cntrl:]] ]]; then
        escaped=$(printf '%q' "$candidate")
        record_skip "invalid filename (control characters)" "$escaped"
        continue
      fi
      # -L true but -e false: the link target does not exist.
      if [ -L "$candidate" ] && [ ! -e "$candidate" ]; then
        record_skip "broken symlink" "$candidate"
        continue
      fi
      # FIFOs, sockets, devices, etc. that happen to end in a video extension.
      if [ ! -f "$candidate" ]; then
        record_skip "not a regular file" "$candidate"
        continue
      fi
      files+=("$candidate")
    done
  done
  # Snapshot the collection-time skip count: probe failures later are already
  # inside the `files` total, so the displayed Scanned count can add this
  # without double-counting.
  COLLECT_SKIPPED_COUNT=$SKIPPED_COUNT
  # Restore default globbing behavior
  shopt -u nullglob nocaseglob dotglob
}

# The move step relies on `mv -n` (never overwrite) because POSIX does not
# standardize that flag. Prove it behaves on THIS system before any real file
# is moved: a normal move must succeed, and a move onto an existing file must
# leave both files untouched (contents verified, not just existence).
detect_mv_no_clobber() {
  local test_dir="$workdir/mvtest" src_text="" dst_text=""
  mkdir -p -- "$test_dir" || return 1
  printf 'src\n' > "$test_dir/src" || return 1
  printf 'dst\n' > "$test_dir/dst" || return 1
  # A plain move to a fresh name must work (and -n must be accepted at all).
  mv -n -- "$test_dir/src" "$test_dir/moved" 2>/dev/null || return 1
  if [ -e "$test_dir/src" ] || [ ! -f "$test_dir/moved" ]; then return 1; fi
  # Moving onto the existing "dst" must be a no-op for both files. (Some mv
  # builds exit non-zero here, some exit 0 -- either way, contents decide.)
  mv -n -- "$test_dir/moved" "$test_dir/dst" 2>/dev/null || true
  if [ ! -f "$test_dir/moved" ] || [ ! -f "$test_dir/dst" ]; then return 1; fi
  IFS= read -r src_text < "$test_dir/moved" || return 1
  IFS= read -r dst_text < "$test_dir/dst" || return 1
  [ "$src_text" = "src" ] && [ "$dst_text" = "dst" ]
}

# Generate the CSV report from the sorted records into the preflighted temp
# file (renamed into place by main). Duration comes first and filenames are
# double-quoted with embedded quotes doubled (RFC 4180 quoting), so names
# containing commas, quotes, or spaces survive any CSV reader. The CSV is an
# output artifact only -- nothing parses it back.
write_csv_report() {
  LC_ALL=C awk -F "$TAB" '
    BEGIN { print "duration_sec,filename" }
    { file = $2; gsub(/"/, "\"\"", file); printf "%s,\"%s\"\n", $1, file }
  ' "$sorted_records" > "$csv_tmp" || die "Failed to write CSV report: $csv_out"
}

# Generate the human-readable summary into the preflighted temp file: the
# run mode, one group per duplicate duration with per-file statuses
# (planned/moved/failed), and finally every skipped file with its reason.
write_summary_report() {
  local reason display msg mode_line
  msg="Failed to write summary report: $summary_out"
  if [ "$apply" -eq 1 ]; then mode_line='Mode: apply'; else mode_line='Mode: dry-run (no files moved)'; fi
  printf '%s\n\n' "$mode_line" >> "$summary_tmp" || die "$msg"
  if [ -s "$results_tsv" ]; then
    LC_ALL=C awk -F "$TAB" "$AWK_SUMMARY_PROGRAM" "$results_tsv" >> "$summary_tmp" || die "$msg"
  else
    printf 'No duplicate durations found.\n' >> "$summary_tmp" || die "$msg"
  fi
  if [ -s "$skipped_tsv" ]; then
    printf '\nSkipped files:\n' >> "$summary_tmp" || die "$msg"
    while IFS=$'\t' read -r reason display; do
      printf '  - [%s] %s\n' "$reason" "$display" >> "$summary_tmp" || die "$msg"
    done < "$skipped_tsv"
  fi
}

# ------------------------------------------------------------------------------
# Main flow
# ------------------------------------------------------------------------------
#   Step 1: collect candidate files and validate every output path
#   Step 2: probe durations, sort, and identify duplicate-duration groups
#   Step 3: (only with --apply) move duplicates, journaling each outcome
#   Step 4: write both reports to their preflighted temps and rename in place
# Report paths and the dupe directory are validated and preflighted BEFORE
# any probing cost is spent or any file is moved, so predictable failures
# (bad report path, unsupported `mv -n`, preserved journal) abort cleanly.
main() {
  local total count f duration status reason pct display_name scan_phys dest
  parse_args "$@"

  # Dependency checks before doing any work. This runs after parse_args so
  # --help works on a bare system, but before parse_extensions (uses tr).
  for tool in ffprobe awk sort mktemp mkdir mv dirname basename rm tr readlink chmod; do
    command -v "$tool" >/dev/null 2>&1 || die "Required command not found: $tool"
  done
  parse_extensions "$ext_arg"
  # The journal always sits beside the summary report.
  journal_file="${summary_out}.journal"
  [ -d "$scan_dir" ] || die "Not a directory: $scan_dir"
  # Relative report/dupe paths resolve inside the scanned directory, so work
  # from there; scan_phys (physical, symlinks resolved) anchors the canonical
  # input paths recorded during collection.
  cd -- "$scan_dir" || die "Cannot enter directory: $scan_dir"
  scan_phys=$(pwd -P) || die "Cannot resolve scan directory: $scan_dir"

  # Step 1: collect + validate. Validation needs the canonical input paths
  # from collection, and must precede preflight so the EXIT trap has no
  # report temps to clean up for a simple usage error.
  init_workdir
  collect_files "$scan_phys"
  validate_output_paths

  total=${#files[@]}
  # Nothing probed and nothing skipped: a genuinely empty scan is success
  # (exit 0) and writes no reports at all.
  if [ "$total" -eq 0 ] && [ "$SKIPPED_COUNT" -eq 0 ]; then
    echo "No matching video files found in $scan_phys."
    exit 0
  fi
  # Preflight the report temps now (see preflight_reports), then prove the
  # `mv -n` move primitive works before spending time probing a large tree.
  preflight_reports
  if [ "$apply" -eq 1 ]; then
    detect_mv_no_clobber || die "mv -n is not supported; refusing to move files without no-clobber protection"
  fi
  # Live \r progress only on a TTY; redirected output stays clean.
  if [ -t 1 ]; then show_progress=1; fi

  # Step 2: probe each file's whole-second duration into the records file.
  # One bad file never aborts the scan: probe_duration's return code becomes
  # the skip reason logged by record_skip.
  if [ "$total" -gt 0 ]; then
    count=0
    for f in "${files[@]}"; do
      count=$((count + 1))
      if [ "$show_progress" -eq 1 ]; then
        pct=$((count * 100 / total))
        # Print an in-place progress line using carriage return (\r) and
        # ANSI clear-to-EOL (\033[K). Truncating long names keeps the line
        # from wrapping and breaking the \r redraws.
        display_name=$(truncate_for_display "$f")
        printf '\r\033[K[%d/%d] %3d%% - %s' "$count" "$total" "$pct" "$display_name"
        progress_drawn=1
      fi
      duration=""
      if duration=$(probe_duration "$f"); then
        printf '%s\t%s\n' "$duration" "$f" >> "$records_file" || die "Failed to write scan record for: $f"
      else
        status=$?
        case "$status" in
          1) reason="ffprobe failed" ;;
          2) reason="invalid duration" ;;
          *) reason="duration rounding failed" ;;
        esac
        record_skip "$reason" "$f"
      fi
    done
    # Move to a new line once the progress loop finishes (a skip warning
    # above may already have ended the line and reset progress_drawn).
    if [ "$show_progress" -eq 1 ] && [ "$progress_drawn" -eq 1 ]; then
      printf '\n'
      progress_drawn=0
    fi
  fi

  # Sort records numerically by duration, then by filename (byte order under
  # LC_ALL=C), so group order and report order are deterministic. The dupes
  # program then keeps only durations shared by 2 or more files.
  LC_ALL=C sort -t "$TAB" -k1,1n -k2,2 -- "$records_file" > "$sorted_records" || \
    die "Failed to sort duration records"
  LC_ALL=C awk -F "$TAB" "$AWK_DUPES_PROGRAM" "$sorted_records" > "$dupes_tsv" || \
    die "Failed to identify duplicate durations"

  # Step 3a (--apply): move each duplicate into the dupe directory. The
  # destination directory (and journal) are only created when duplicates
  # actually exist, so a no-duplicate apply leaves no empty directory behind.
  # Every file is attempted even after a failure; failures are counted and
  # reflected in the final exit status instead of aborting mid-loop.
  if [ "$apply" -eq 1 ]; then
    if [ -s "$dupes_tsv" ]; then
      mkdir -p -- "$dupe_dir" || die "Failed to create duplicate directory: $dupe_dir"
      init_journal
    fi
    while IFS=$'\t' read -r duration f; do
      duplicate_file_count=$((duplicate_file_count + 1))
      dest="$dupe_dir/$f"
      if [ -e "$dest" ] || [ -L "$dest" ]; then
        # Pre-check: never overwrite an existing destination (mv -n below
        # is the second line of defense if the destination appears in a race).
        status="failed: destination exists"
        MOVE_FAILED_COUNT=$((MOVE_FAILED_COUNT + 1))
      else
        # Journal "pending" BEFORE the move: if the run is interrupted after
        # the move but before the final line, the pending entry marks this
        # file as the uncertain one to inspect manually.
        journal_append "pending" "$duration" "$f"
        # Use `--` so filenames starting with a hyphen are not parsed as flags.
        if mv -n -- "$f" "$dupe_dir/"; then
          # Post-check: destination present AND source really gone. This
          # separates a real move from an `mv -n` silent no-op (destination
          # created by a race after the pre-check above).
          if { [ -e "$dest" ] || [ -L "$dest" ]; } && [ ! -e "$f" ] && [ ! -L "$f" ]; then
            status="moved"
            MOVED_COUNT=$((MOVED_COUNT + 1))
          else
            status="failed: move did not complete"
            MOVE_FAILED_COUNT=$((MOVE_FAILED_COUNT + 1))
          fi
        else
          status="failed: mv error"
          MOVE_FAILED_COUNT=$((MOVE_FAILED_COUNT + 1))
        fi
      fi
      # Journal the durable outcome first, then the results-log line the
      # summary is rendered from.
      journal_append "$status" "$duration" "$f"
      printf '%s\t%s\t%s\n' "$duration" "$f" "$status" >> "$results_tsv" || die "Failed to write results log"
    done < "$dupes_tsv"
  else
    # Step 3b (dry-run, the default): record every duplicate as "planned"
    # without touching any file or creating the dupe directory.
    while IFS=$'\t' read -r duration f; do
      duplicate_file_count=$((duplicate_file_count + 1))
      PLANNED_COUNT=$((PLANNED_COUNT + 1))
      printf '%s\t%s\tplanned\n' "$duration" "$f" >> "$results_tsv" || die "Failed to write results log"
    done < "$dupes_tsv"
  fi

  # Step 4: render both reports into the preflighted same-directory temps,
  # then rename them over the destinations (atomic same-filesystem replace).
  # If either write/rename dies, the journal (on --apply) is left in place:
  # cleanup() warns about it, and the next run refuses to overwrite it.
  write_csv_report
  write_summary_report
  mv -f -- "$csv_tmp" "$csv_out" || die "Failed to write CSV report: $csv_out"
  mv -f -- "$summary_tmp" "$summary_out" || die "Failed to write summary report: $summary_out"
  # Both reports are in place, so the journal has served its purpose: remove
  # it and clear the flag so the EXIT trap does not warn about it.
  if [ "$JOURNAL_ACTIVE" -eq 1 ]; then
    if rm -f -- "$journal_file"; then
      JOURNAL_ACTIVE=0
    else
      printf 'Warning: could not remove apply journal: %s\n' "$journal_file" >&2
      JOURNAL_ACTIVE=0
    fi
  fi

  # Console summary. Scanned counts probed files plus collection-time skips
  # (probe failures are already inside the probed total). Report paths are
  # printed in canonical form so they locate the files even with --dir.
  echo "Done."
  echo "  Scanned    : $((total + COLLECT_SKIPPED_COUNT))"
  echo "  Duplicates : $duplicate_file_count"
  if [ "$apply" -eq 1 ]; then
    echo "  Moved      : $MOVED_COUNT"
    if [ "$MOVE_FAILED_COUNT" -gt 0 ]; then echo "  Move errors: $MOVE_FAILED_COUNT"; fi
  else
    echo "  Planned    : $PLANNED_COUNT (dry-run; use --apply to move)"
  fi
  if [ "$SKIPPED_COUNT" -gt 0 ]; then echo "  Skipped    : $SKIPPED_COUNT"; fi
  echo "  CSV report : $csv_canon"
  echo "  TXT summary: $summary_canon"
  # Only claim a moved dir when at least one file actually moved into it
  # (a pre-existing directory from an earlier run is not evidence of a move).
  if [ "$apply" -eq 1 ] && [ "$MOVED_COUNT" -gt 0 ]; then echo "  Moved dir  : $dupe_canon/"; fi

  # Exit 1 if anything was skipped or failed to move (controlled die() paths
  # above also exit 1); exit 0 only for a fully clean run.
  if [ "$SKIPPED_COUNT" -gt 0 ] || [ "$MOVE_FAILED_COUNT" -gt 0 ]; then exit 1; fi
  exit 0
}

# Run the program with all command-line arguments.
main "$@"
