#!/usr/bin/env bash
# ==============================================================================
# dupecheck.sh
#
# Scans the current directory for video files, records each file's duration
# (rounded to the nearest whole second) in a CSV with a live progress indicator,
# logs any files sharing an identical whole-second duration to a summary TXT
# file, and moves those potential duplicates into a dedicated subdirectory.
# ==============================================================================

# Exit immediately on:
#   -e : any command returning a non-zero exit status
#   -u : referencing an unset variable
#   -o pipefail : any command in a pipeline failing (not just the last one)
set -euo pipefail

# ------------------------------------------------------------------------------
# Configuration
# ------------------------------------------------------------------------------
CSV_OUT="durations.csv"
SUMMARY_OUT="possible_dupes_summary.txt"
DUPE_DIR="possible_dupe"

# ------------------------------------------------------------------------------
# Dependency checks
# Verify required CLI tools are available in PATH before doing any work.
# ------------------------------------------------------------------------------
command -v ffprobe >/dev/null 2>&1 || { echo "Error: ffprobe not found." >&2; exit 1; }
command -v awk >/dev/null 2>&1     || { echo "Error: awk not found." >&2; exit 1; }

# ------------------------------------------------------------------------------
# Step 1: Collect matching video files into an array so we know the total count
# ------------------------------------------------------------------------------
# nullglob   : expand unmatched globs (e.g., no .flv files) to nothing instead of
#              the literal string "*.flv"
# nocaseglob : match extensions case-insensitively (.MP4, .mkv, .Mov, etc.)
shopt -s nullglob nocaseglob

files=()
for candidate in *.mp4 *.mkv *.mov *.avi *.webm *.flv *.m4v *.mpeg *.mpg *.rm *.rmvb *.wmv; do
  # Only include regular files (skip directories named e.g. "test.mp4")
  [ -f "$candidate" ] && files+=("$candidate")
done

# Restore default globbing behavior
shopt -u nullglob nocaseglob

total=${#files[@]}
if [ "$total" -eq 0 ]; then
  echo "No matching video files found in $(pwd)."
  exit 0
fi

# ------------------------------------------------------------------------------
# Step 2: Extract whole-second durations to CSV with progress percentage
# ------------------------------------------------------------------------------
# Overwrite/initialize the CSV with a header row.
# Putting duration first makes parsing commas inside filenames simpler in awk.
echo "duration_sec,filename" > "$CSV_OUT"

count=0
for f in "${files[@]}"; do
  count=$((count + 1))
  pct=$((count * 100 / total))

  # Print an in-place progress line using carriage return (\r) and ANSI clear-to-EOL (\033[K)
  # Truncate long filenames visually so the line doesn't wrap and break \r redraws
  display_name="$f"
  if [ "${#display_name}" -gt 50 ]; then
    display_name="${display_name:0:47}..."
  fi
  printf '\r\033[K[%d/%d] %3d%% - %s' "$count" "$total" "$pct" "$display_name"

  # Extract raw container duration in seconds (e.g., "142.384000").
  # -v error : suppress banners/warnings, print only fatal errors
  # -show_entries format=duration : read duration from the container metadata
  # -of default=noprint_wrappers=1:nokey=1 : output only the bare numeric value
  # `|| true` prevents `set -e` from aborting the script on a single corrupt file
  raw_dur=$(ffprobe -v error -show_entries format=duration \
    -of default=noprint_wrappers=1:nokey=1 "$f" || true)

  # Skip files where ffprobe returned nothing or "N/A" (unreadable/missing header)
  [ -n "$raw_dur" ] && [ "$raw_dur" != "N/A" ] || continue

  # Normalize duration to whole seconds using awk:
  #   "%.0f" rounds to the nearest whole second (e.g., 120.6 -> 121, 120.4 -> 120)
  #   "%d"   would truncate/drop decimals instead (e.g., 120.9 -> 120)
  dur=$(awk -v d="$raw_dur" 'BEGIN { printf "%.0f", d }')

  # Append duration and double-quoted filename to CSV (quotes protect spaces/commas)
  printf '%s,"%s"\n' "$dur" "$f" >> "$CSV_OUT"
done

# Move to a new line once the progress loop finishes
printf '\n'

# ------------------------------------------------------------------------------
# Step 3: Identify matching durations, write summary TXT, and move duplicates
# ------------------------------------------------------------------------------
# Ensure the destination directory exists and start with an empty summary file
mkdir -p "$DUPE_DIR"
: > "$SUMMARY_OUT"

# Quick sanity check so you can confirm how many rows (including header) were captured
line_count=$(wc -l < "$CSV_OUT")
echo "Read $line_count lines from $CSV_OUT (including header)."

# Parse the CSV with awk:
#   -F','       : split fields on commas
#   -v summary= : pass the shell variable SUMMARY_OUT safely into awk
#   NR > 1      : skip the header row
#
# Using "\n" instead of "\0" works reliably on both mawk (Ubuntu/WSL default)
# and gawk, assuming filenames do not contain literal newlines.
awk -F',' -v summary="$SUMMARY_OUT" 'NR > 1 {
  # Strip trailing Windows carriage return (\r) if the CSV was ever edited on Windows
  sub(/\r$/, "", $0)

  dur = $1

  # Reconstruct everything after the first comma so filenames that contain
  # commas are preserved intact, then strip the surrounding double quotes.
  file = substr($0, length(dur) + 2)
  gsub(/^"|"$/, "", file)

  # Skip blank/malformed lines
  if (file == "") next

  # Track how many files share this exact whole-second duration and append each name
  count[dur]++
  files[dur] = (files[dur] == "" ? file : files[dur] "\n" file)
}
END {
  # Iterate over every unique duration recorded
  for (d in count) {
    # Only flag durations shared by 2 or more files
    if (count[d] > 1) {
      # Write the group header to the human-readable summary TXT file
      printf "Duration: %ss (%d files)\n", d, count[d] >> summary

      # Split the newline-delimited filename list into an array
      n = split(files[d], arr, "\n")
      for (i = 1; i <= n; i++) {
        # Log the filename under its duration group in the summary TXT
        printf "  - %s\n", arr[i] >> summary

        # Print the bare filename to stdout so the downstream while loop moves it
        print arr[i]
      }

      # Add a blank line between duration groups for readability
      print "" >> summary
    }
  }
}' "$CSV_OUT" | while IFS= read -r target; do
  # Skip empty lines, if any
  [ -n "$target" ] || continue

  # Use `--` to ensure filenames starting with a hyphen (-) are not parsed as flags.
  mv -- "$target" "$DUPE_DIR/"
done

echo "Done."
echo "  CSV report : $CSV_OUT"
echo "  TXT summary: $SUMMARY_OUT"
echo "  Moved dir  : $DUPE_DIR/"
