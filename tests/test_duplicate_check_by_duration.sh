#!/usr/bin/env bash
# ==============================================================================
# End-to-end tests for duplicate_check_by_duration.sh
#
# Run from anywhere with: bash tests/test_duplicate_check_by_duration.sh
# Uses a mock ffprobe (no real media needed) and creates all
# fixtures/reports inside a temporary directory.
# ==============================================================================

set -u

TEST_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd -- "$TEST_DIR/.." && pwd)
TARGET="${TARGET:-$REPO_ROOT/unix/video/utility/duplicate_check_by_duration.sh}"

if [ ! -f "$TARGET" ]; then
  printf 'Target script not found: %s\n' "$TARGET" >&2
  exit 2
fi

TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/dupe_review_tests.XXXXXX") || exit 2
MOCK_BIN="$TEST_ROOT/mock-bin"
LOG_DIR="$TEST_ROOT/logs"
mkdir -p -- "$MOCK_BIN" "$LOG_DIR" || exit 2

OUT_FILE="$LOG_DIR/stdout"
ERR_FILE="$LOG_DIR/stderr"
LAST_RC=0
CASE_SEQ=0
CASE_DIR=""
TOTAL_COUNT=0
PASS_COUNT=0
FAIL_COUNT=0

cleanup() {
  rm -rf -- "$TEST_ROOT" 2>/dev/null || true
}
trap cleanup EXIT

export PATH="$MOCK_BIN:$PATH"
export LC_ALL=C

# Deterministic ffprobe mock:
#   * token _DUR_<number>_ in the filename is returned as the duration
#   * failprobe* exits nonzero
#   * baddur* prints N/A
#   * nonnumeric* prints abc
#   * negative* prints -12.3
#   * nonexistent paths (including broken symlinks) fail like real ffprobe
cat > "$MOCK_BIN/ffprobe" <<'MOCK_FFPROBE'
#!/usr/bin/env bash
set -u

last=""
for arg in "$@"; do
  last="$arg"
done
[ -n "$last" ] || exit 1
[ -e "$last" ] || exit 1

base="${last##*/}"
lower="${base,,}"

case "$lower" in
  *failprobe*) exit 1 ;;
  *baddur*) printf 'N/A\n'; exit 0 ;;
  *nonnumeric*) printf 'abc\n'; exit 0 ;;
  *negative*) printf '%s\n' '-12.3'; exit 0 ;;
esac

if [[ "$base" =~ _DUR_([0-9]+([.][0-9]+)?)_ ]]; then
  printf '%s\n' "${BASH_REMATCH[1]}"
  exit 0
fi

printf '10.0\n'
MOCK_FFPROBE
chmod +x "$MOCK_BIN/ffprobe" || exit 2

# ------------------------------------------------------------------------------
# Helpers
# ------------------------------------------------------------------------------

new_case() {
  CASE_SEQ=$((CASE_SEQ + 1))
  CASE_DIR="$TEST_ROOT/case_$CASE_SEQ"
  mkdir -p -- "$CASE_DIR" || {
    printf 'Failed to create test case directory: %s\n' "$CASE_DIR" >&2
    exit 2
  }
}

make_file() {
  local dir="$1" name="$2" content="${3:-test-content}"
  printf '%s' "$content" > "$dir/$name" || {
    printf 'Failed to create fixture file: %s/%s\n' "$dir" "$name" >&2
    exit 2
  }
}

run_target() {
  local cwd="$1"
  shift
  rm -f -- "$OUT_FILE" "$ERR_FILE"
  ( cd -- "$cwd" && bash "$TARGET" "$@" ) >"$OUT_FILE" 2>"$ERR_FILE"
  LAST_RC=$?
  return 0
}

record_pass() {
  TOTAL_COUNT=$((TOTAL_COUNT + 1))
  PASS_COUNT=$((PASS_COUNT + 1))
  printf 'ok %d - %s\n' "$TOTAL_COUNT" "$1"
}

record_fail() {
  TOTAL_COUNT=$((TOTAL_COUNT + 1))
  FAIL_COUNT=$((FAIL_COUNT + 1))
  printf 'not ok %d - %s\n' "$TOTAL_COUNT" "$1"
  shift
  local detail
  for detail in "$@"; do
    printf '#   %s\n' "$detail" >&2
  done
}

assert_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    record_pass "$desc"
  else
    record_fail "$desc" "expected: [$expected]" "actual:   [$actual]"
  fi
}

assert_nonempty() {
  local desc="$1" value="$2"
  if [ -n "$value" ]; then
    record_pass "$desc"
  else
    record_fail "$desc" "value was empty"
  fi
}

assert_rc_zero() {
  local desc="$1"
  if [ "$LAST_RC" -eq 0 ]; then
    record_pass "$desc"
  else
    record_fail "$desc" \
      "exit status: $LAST_RC" \
      "stderr: $(head -c 500 "$ERR_FILE" 2>/dev/null | tr '\n' ' ')"
  fi
}

assert_rc_exact() {
  local desc="$1" expected="$2"
  if [ "$LAST_RC" -eq "$expected" ]; then
    record_pass "$desc"
  else
    record_fail "$desc" \
      "expected exit status: $expected" \
      "actual exit status:   $LAST_RC" \
      "stderr: $(head -c 500 "$ERR_FILE" 2>/dev/null | tr '\n' ' ')"
  fi
}

assert_rc_nonzero() {
  local desc="$1"
  if [ "$LAST_RC" -ne 0 ]; then
    record_pass "$desc"
  else
    record_fail "$desc" \
      "expected nonzero exit status, got 0" \
      "stdout: $(head -c 500 "$OUT_FILE" 2>/dev/null | tr '\n' ' ')"
  fi
}

assert_file_exists() {
  local desc="$1" file="$2"
  if [ -f "$file" ]; then
    record_pass "$desc"
  else
    record_fail "$desc" "missing file: $file"
  fi
}

assert_path_absent() {
  local desc="$1" path="$2"
  if [ ! -e "$path" ] && [ ! -L "$path" ]; then
    record_pass "$desc"
  else
    record_fail "$desc" "unexpected path exists: $path"
  fi
}

assert_dir_exists() {
  local desc="$1" dir="$2"
  if [ -d "$dir" ]; then
    record_pass "$desc"
  else
    record_fail "$desc" "missing directory: $dir"
  fi
}

assert_dir_empty() {
  local desc="$1" dir="$2"
  if [ -d "$dir" ] && [ -z "$(find "$dir" -mindepth 1 -print -quit 2>/dev/null)" ]; then
    record_pass "$desc"
  else
    record_fail "$desc" "directory missing or not empty: $dir"
  fi
}

assert_is_symlink() {
  local desc="$1" path="$2"
  if [ -L "$path" ]; then
    record_pass "$desc"
  else
    record_fail "$desc" "not a symlink: $path"
  fi
}

assert_files_equal() {
  local desc="$1" first="$2" second="$3"
  if [ -f "$first" ] && [ -f "$second" ] && cmp -s -- "$first" "$second"; then
    record_pass "$desc"
  else
    record_fail "$desc" "files differ or are missing: $first vs $second"
  fi
}

assert_file_text() {
  local desc="$1" file="$2" expected="$3"
  if [ -f "$file" ] && [ "$(cat -- "$file")" = "$expected" ]; then
    record_pass "$desc"
  else
    record_fail "$desc" "expected content: [$expected]" "file: $file"
  fi
}

assert_file_contains() {
  local desc="$1" file="$2" text="$3"
  if [ -f "$file" ] && grep -Fq -- "$text" "$file"; then
    record_pass "$desc"
  else
    record_fail "$desc" "missing text [$text] in file: $file"
  fi
}

assert_file_not_contains() {
  local desc="$1" file="$2" text="$3"
  if [ -f "$file" ] && ! grep -Fq -- "$text" "$file"; then
    record_pass "$desc"
  else
    record_fail "$desc" "file missing or unexpectedly contains [$text]: $file"
  fi
}

assert_file_matches() {
  local desc="$1" file="$2" regex="$3"
  if [ -f "$file" ] && grep -Eq -- "$regex" "$file"; then
    record_pass "$desc"
  else
    record_fail "$desc" "missing regex [$regex] in file: $file"
  fi
}

assert_line_before() {
  local desc="$1" file="$2" first="$3" second="$4"
  local first_line="" second_line=""
  if [ -f "$file" ]; then
    first_line=$(grep -nF -- "$first" "$file" | head -n 1 | cut -d: -f1)
    second_line=$(grep -nF -- "$second" "$file" | head -n 1 | cut -d: -f1)
  fi
  if [ -n "$first_line" ] && [ -n "$second_line" ] && [ "$first_line" -lt "$second_line" ]; then
    record_pass "$desc"
  else
    record_fail "$desc" \
      "line for [$first]: ${first_line:-not found}" \
      "line for [$second]: ${second_line:-not found}" \
      "file: $file"
  fi
}

line_count() {
  awk 'END { print NR }' "$1"
}

extract_label_path() {
  local label="$1" file="$2"
  sed -n "s/^[[:space:]]*${label}[[:space:]]*:[[:space:]]*//p" "$file" \
    | tr -d '\r' \
    | sed 's/[[:space:]]*$//' \
    | tail -n 1
}

resolve_from() {
  local base="$1" path="$2"
  case "$path" in
    /*) realpath -m -- "$path" ;;
    *) realpath -m -- "$base/$path" ;;
  esac
}

extract_group_block() {
  local summary="$1" header="$2"
  awk -v header="$header" '
    $0 == header { found = 1; next }
    found && ($0 == "" || $0 ~ /^Duration: / || $0 ~ /^Skipped files:/ || $0 ~ /^Mode:/) { exit }
    found { print }
  ' "$summary"
}

extract_skipped_block() {
  local summary="$1"
  awk '
    index($0, "Skipped files:") == 1 { found = 1; next }
    found { print }
  ' "$summary"
}

# Accept properly quoted RFC-style rows, and also tolerate unquoted simple names.
assert_csv_row() {
  local desc="$1" csv="$2" line_no="$3" duration="$4" filename="$5"
  local actual="" escaped="" quoted=""
  if [ -f "$csv" ]; then
    actual=$(sed -n "${line_no}p" "$csv")
  fi
  escaped=$(printf '%s' "$filename" | sed 's/"/""/g')
  quoted="${duration},\"${escaped}\""
  if [ "$actual" = "$quoted" ]; then
    record_pass "$desc"
    return
  fi
  case "$filename" in
    *,*|*\"*)
      ;;
    *)
      if [ "$actual" = "${duration},${filename}" ]; then
        record_pass "$desc"
        return
      fi
      ;;
  esac
  record_fail "$desc" "expected: $quoted" "actual:   $actual"
}

# ------------------------------------------------------------------------------
# Tests
# ------------------------------------------------------------------------------

test_help_and_cli_errors() {
  new_case
  local case_dir="$CASE_DIR"
  local help_flat="$LOG_DIR/help.flat.txt"

  run_target "$case_dir" --help
  assert_rc_zero "--help exits 0"
  assert_file_contains "--help prints usage" "$OUT_FILE" "Usage:"
  local opt
  for opt in --dir --ext --dupe-dir --csv --summary --apply --dry-run; do
    assert_file_contains "--help documents $opt" "$OUT_FILE" "$opt"
  done
  tr '\n' ' ' < "$OUT_FILE" > "$help_flat"
  assert_file_contains \
    "--help shows default extensions in alphabetical order" \
    "$help_flat" \
    "avi,flv,m4v,mkv,mov,mp4,mpeg,mpg,rm,rmvb,webm,wmv"

  run_target "$case_dir" -h
  assert_rc_zero "-h exits 0"
  assert_file_contains "-h prints usage" "$OUT_FILE" "Usage:"

  run_target "$case_dir" --bogus
  assert_rc_exact "unknown option exits 1" 1

  run_target "$case_dir" --dir
  assert_rc_exact "missing --dir value exits 1" 1
  run_target "$case_dir" --ext
  assert_rc_exact "missing --ext value exits 1" 1
  run_target "$case_dir" --dupe-dir
  assert_rc_exact "missing --dupe-dir value exits 1" 1
  run_target "$case_dir" --csv
  assert_rc_exact "missing --csv value exits 1" 1
  run_target "$case_dir" --summary
  assert_rc_exact "missing --summary value exits 1" 1

  run_target "$case_dir" --dir ""
  assert_rc_exact "empty --dir value exits 1" 1
  run_target "$case_dir" --ext ""
  assert_rc_exact "empty --ext value exits 1" 1
  run_target "$case_dir" --dupe-dir ""
  assert_rc_exact "empty --dupe-dir value exits 1" 1
  run_target "$case_dir" --csv ""
  assert_rc_exact "empty --csv value exits 1" 1
  run_target "$case_dir" --summary ""
  assert_rc_exact "empty --summary value exits 1" 1
  run_target "$case_dir" --ext=
  assert_rc_exact "empty --ext= value exits 1" 1

  run_target "$case_dir" stray-positional
  assert_rc_exact "unexpected positional argument exits 1" 1

  run_target "$case_dir" --dir "$case_dir/does-not-exist"
  assert_rc_exact "nonexistent scan directory exits 1" 1
}

test_default_dry_run() {
  new_case
  local scan="$CASE_DIR/scan"
  local parent="$CASE_DIR"
  mkdir -p -- "$scan"

  make_file "$scan" "b_dup_DUR_120.4_.mp4" "B"
  make_file "$scan" "a_dup_DUR_120.4_.MKV" "A"
  make_file "$scan" "u_DUR_200.1_.mov" "U"
  make_file "$scan" "ignored_DUR_200.1_.txt" "IGNORED"

  # Truly default invocation from inside the scanned directory.
  run_target "$scan"
  assert_rc_zero "default invocation is dry-run and exits 0"
  assert_file_exists "default dry-run leaves duplicate b in place" "$scan/b_dup_DUR_120.4_.mp4"
  assert_file_exists "default dry-run leaves duplicate a in place" "$scan/a_dup_DUR_120.4_.MKV"
  assert_file_exists "default dry-run leaves unique file in place" "$scan/u_DUR_200.1_.mov"
  assert_path_absent "default dry-run does not create possible_dupe" "$scan/possible_dupe"
  assert_file_exists "default CSV report written inside scan dir" "$scan/durations.csv"
  assert_file_exists "default summary report written inside scan dir" "$scan/possible_dupes_summary.txt"

  assert_eq "default CSV header is exact" "duration_sec,filename" "$(sed -n '1p' "$scan/durations.csv")"
  assert_eq "default CSV has one row per valid scanned file" "4" "$(line_count "$scan/durations.csv")"
  assert_csv_row "default CSV row 1 sorted by duration/name" "$scan/durations.csv" 2 120 "a_dup_DUR_120.4_.MKV"
  assert_csv_row "default CSV row 2 sorted by duration/name" "$scan/durations.csv" 3 120 "b_dup_DUR_120.4_.mp4"
  assert_csv_row "default CSV includes unique file after duplicates" "$scan/durations.csv" 4 200 "u_DUR_200.1_.mov"

  local summary="$scan/possible_dupes_summary.txt"
  assert_file_matches "default summary has dry-run Mode line" "$summary" "^Mode:.*dry-run"
  assert_file_contains "default summary shows duration group" "$summary" "Duration: 120s (2 files)"
  assert_file_contains "default summary tags duplicate a as planned" "$summary" "[planned] a_dup_DUR_120.4_.MKV"
  assert_file_contains "default summary tags duplicate b as planned" "$summary" "[planned] b_dup_DUR_120.4_.mp4"
  assert_file_not_contains "default summary omits unique duration group" "$summary" "Duration: 200s"
  assert_file_not_contains "default summary omits ignored non-default extension" "$summary" "ignored_DUR_200.1_.txt"
  assert_file_not_contains "dry-run summary has no moved tag" "$summary" "[moved]"
  assert_file_not_contains "dry-run summary has no failed tag" "$summary" "[failed:"

  # Explicit --dry-run with relative report paths: everything stays inside scan dir.
  run_target "$parent" --dir "$scan" --dry-run --dupe-dir explicit_dupes \
    --csv explicit.csv --summary explicit.txt
  assert_rc_zero "explicit --dry-run exits 0"
  assert_file_exists "explicit dry-run report resolved inside scanned dir" "$scan/explicit.csv"
  assert_file_exists "explicit dry-run summary resolved inside scanned dir" "$scan/explicit.txt"
  assert_path_absent "explicit dry-run report not written in caller cwd" "$parent/explicit.csv"
  assert_path_absent "explicit dry-run summary not written in caller cwd" "$parent/explicit.txt"
  assert_path_absent "explicit dry-run creates no dupe dir" "$scan/explicit_dupes"
  assert_file_exists "explicit dry-run does not move duplicate a" "$scan/a_dup_DUR_120.4_.MKV"
  assert_file_exists "explicit dry-run does not move duplicate b" "$scan/b_dup_DUR_120.4_.mp4"
  assert_file_matches "explicit dry-run summary Mode line" "$scan/explicit.txt" "^Mode:.*dry-run"
}

test_default_extensions() {
  new_case
  local scan="$CASE_DIR/scan"
  local parent="$CASE_DIR"
  mkdir -p -- "$scan"

  local exts=(avi flv m4v mkv mov mp4 mpeg mpg rm rmvb webm wmv)
  local ext use_ext
  for ext in "${exts[@]}"; do
    use_ext="$ext"
    case "$ext" in
      mkv|mpeg|webm|wmv) use_ext="${ext^^}" ;;
    esac
    make_file "$scan" "def_${ext}_DUR_77_.${use_ext}" "$ext"
  done
  make_file "$scan" "ignored_DUR_77_.xyz" "ignored"
  make_file "$scan" "failprobe_DUR_77_.xyz" "must not be probed"

  run_target "$parent" --dir "$scan" --csv report.csv --summary summary.txt
  assert_rc_zero "default extension scan ignores non-default failing file"
  assert_file_exists "default extension report exists" "$scan/report.csv"
  assert_eq "all 12 default extensions are scanned exactly once" "13" "$(line_count "$scan/report.csv")"

  for ext in "${exts[@]}"; do
    assert_file_contains "default extension .$ext is recognized" "$scan/report.csv" "def_${ext}_DUR_77_."
  done
  assert_file_not_contains "non-default extension file is excluded" "$scan/report.csv" "ignored_DUR_77_.xyz"
  assert_file_not_contains "non-default failing file is not probed" "$scan/report.csv" "failprobe"

  local summary="$scan/summary.txt"
  assert_file_contains "all default-extension files form one duration group" "$summary" "Duration: 77s (12 files)"
  assert_file_not_contains "non-default extension is absent from summary" "$summary" "ignored_DUR"
  assert_file_not_contains "default extension scan has no skips" "$summary" "Skipped files:"
}

test_rounding_half_up() {
  new_case
  local scan="$CASE_DIR/scan"
  local parent="$CASE_DIR"
  mkdir -p -- "$scan"

  make_file "$scan" "low_a_DUR_120.4_.mp4" "content"
  make_file "$scan" "low_b_DUR_120.4_.mp4" "content"
  make_file "$scan" "half_c_DUR_120.5_.mp4" "content"
  make_file "$scan" "high_a_DUR_120.6_.mp4" "content"
  make_file "$scan" "high_b_DUR_120.6_.mp4" "content"

  run_target "$parent" --dir "$scan" --csv report.csv --summary summary.txt
  assert_rc_zero "rounding fixture dry-run exits 0"
  assert_eq "rounding CSV has header plus five rows" "6" "$(line_count "$scan/report.csv")"
  assert_csv_row "120.4 rounds down to 120 (first file)" "$scan/report.csv" 2 120 "low_a_DUR_120.4_.mp4"
  assert_csv_row "120.4 rounds down to 120 (second file)" "$scan/report.csv" 3 120 "low_b_DUR_120.4_.mp4"
  assert_csv_row "120.5 rounds half up to 121" "$scan/report.csv" 4 121 "half_c_DUR_120.5_.mp4"
  assert_csv_row "120.6 rounds up to 121 (first file)" "$scan/report.csv" 5 121 "high_a_DUR_120.6_.mp4"
  assert_csv_row "120.6 rounds up to 121 (second file)" "$scan/report.csv" 6 121 "high_b_DUR_120.6_.mp4"

  local summary="$scan/summary.txt"
  assert_file_contains "rounded group 120 has 2 files" "$summary" "Duration: 120s (2 files)"
  assert_file_contains "rounded group 121 has 3 files" "$summary" "Duration: 121s (3 files)"
  assert_file_not_contains "fractional durations are not used as group labels" "$summary" "Duration: 120.4s"
  assert_file_not_contains "fractional durations are not used as group labels (120.6)" "$summary" "Duration: 120.6s"
}

test_csv_ordering_and_quoting() {
  new_case
  local scan="$CASE_DIR/scan"
  local parent="$CASE_DIR"
  mkdir -p -- "$scan"

  # Deliberately create in an unsorted order.
  make_file "$scan" "z_DUR_120.4_.mp4" "content"
  make_file "$scan" "t_DUR_1000_.mp4" "content"
  make_file "$scan" 'q"uote_DUR_120.4_.mp4' "content"
  make_file "$scan" "s_DUR_99_.mp4" "content"
  make_file "$scan" "comma,name_DUR_120.4_.mp4" "content"
  make_file "$scan" "d2_DUR_90_.mp4" "content"
  make_file "$scan" "m_DUR_120.4_.mp4" "content"
  make_file "$scan" "a_DUR_120.4_.mp4" "content"
  make_file "$scan" "d1_DUR_90_.mp4" "content"

  run_target "$parent" --dir "$scan" --csv sorted.csv --summary summary.txt
  assert_rc_zero "sorting/quoting fixture dry-run exits 0"

  local csv="$scan/sorted.csv"
  assert_eq "CSV header is exact" "duration_sec,filename" "$(sed -n '1p' "$csv")"
  assert_eq "CSV contains header plus nine rows" "10" "$(line_count "$csv")"
  assert_csv_row "CSV sorts duration numerically and names lexicographically (90/1)" "$csv" 2 90 "d1_DUR_90_.mp4"
  assert_csv_row "CSV sorts duration numerically and names lexicographically (90/2)" "$csv" 3 90 "d2_DUR_90_.mp4"
  assert_csv_row "CSV places duration 99 before 120" "$csv" 4 99 "s_DUR_99_.mp4"
  assert_csv_row "CSV sorts names inside duration 120 (a)" "$csv" 5 120 "a_DUR_120.4_.mp4"
  assert_csv_row "CSV quotes filenames containing a comma" "$csv" 6 120 "comma,name_DUR_120.4_.mp4"
  assert_csv_row "CSV sorts names inside duration 120 (m)" "$csv" 7 120 "m_DUR_120.4_.mp4"
  assert_csv_row "CSV doubles embedded quotes in filenames" "$csv" 8 120 'q"uote_DUR_120.4_.mp4'
  assert_csv_row "CSV sorts names inside duration 120 (z)" "$csv" 9 120 "z_DUR_120.4_.mp4"
  assert_csv_row "CSV sorts 1000 after 120 numerically" "$csv" 10 1000 "t_DUR_1000_.mp4"

  local summary="$scan/summary.txt"
  assert_file_matches "sorting summary has dry-run Mode line" "$summary" "^Mode:.*dry-run"
  assert_file_contains "summary contains 90s duplicate group" "$summary" "Duration: 90s (2 files)"
  assert_file_contains "summary contains 120s duplicate group" "$summary" "Duration: 120s (5 files)"
  assert_file_not_contains "summary omits unique 99s duration" "$summary" "Duration: 99s"
  assert_file_not_contains "summary omits unique 1000s duration" "$summary" "Duration: 1000s"
  assert_line_before "summary orders duration groups numerically" \
    "$summary" "Duration: 90s (2 files)" "Duration: 120s (5 files)"

  local block90="$LOG_DIR/block90.txt"
  local block120="$LOG_DIR/block120.txt"
  extract_group_block "$summary" "Duration: 90s (2 files)" > "$block90"
  extract_group_block "$summary" "Duration: 120s (5 files)" > "$block120"

  assert_file_contains "90s summary group includes d1" "$block90" "[planned] d1_DUR_90_.mp4"
  assert_file_contains "90s summary group includes d2" "$block90" "[planned] d2_DUR_90_.mp4"
  assert_line_before "90s summary group respects filename order" "$block90" "d1_DUR_90_.mp4" "d2_DUR_90_.mp4"

  assert_line_before "120s summary group respects filename order (a < comma)" "$block120" \
    "a_DUR_120.4_.mp4" "comma,name_DUR_120.4_.mp4"
  assert_line_before "120s summary group respects filename order (comma < m)" "$block120" \
    "comma,name_DUR_120.4_.mp4" "m_DUR_120.4_.mp4"
  assert_line_before "120s summary group respects filename order (m < quote)" "$block120" \
    "m_DUR_120.4_.mp4" 'q"uote_DUR_120.4_.mp4'
  assert_line_before "120s summary group respects filename order (quote < z)" "$block120" \
    'q"uote_DUR_120.4_.mp4' "z_DUR_120.4_.mp4"
}

test_custom_extensions_dedupe() {
  new_case
  local scan="$CASE_DIR/scan"
  local parent="$CASE_DIR"
  mkdir -p -- "$scan"

  make_file "$scan" "a_DUR_120.4_.mp4" "content"
  make_file "$scan" "b_DUR_120.4_.MP4" "content"
  make_file "$scan" "c_DUR_120.4_.Mp4" "content"
  make_file "$scan" "x_DUR_120.4_.mkv" "content"

  # Exact case-insensitive dedupe example from the contract (without dots).
  run_target "$parent" --dir "$scan" --ext 'mp4,.MP4' --csv report.csv --summary summary.txt
  assert_rc_zero "custom --ext dedupe fixture exits 0"
  local csv="$scan/report.csv"
  assert_eq "case-insensitive --ext dedupe avoids duplicate CSV rows" "4" "$(line_count "$csv")"
  assert_csv_row "custom ext includes lowercase .mp4" "$csv" 2 120 "a_DUR_120.4_.mp4"
  assert_csv_row "custom ext includes uppercase .MP4" "$csv" 3 120 "b_DUR_120.4_.MP4"
  assert_csv_row "custom ext includes mixed-case .Mp4" "$csv" 4 120 "c_DUR_120.4_.Mp4"
  assert_file_not_contains "custom ext excludes unlisted extension" "$csv" "x_DUR_120.4_.mkv"
  assert_file_contains "custom ext summary counts each file once" "$scan/summary.txt" "Duration: 120s (3 files)"

  # Leading dots are accepted and deduped the same way.
  run_target "$parent" --dir "$scan" --ext '.mp4,.MP4' --csv report_dots.csv --summary summary_dots.txt
  assert_rc_zero "custom --ext with leading dots exits 0"
  assert_eq "leading-dot custom ext avoids duplicate rows" "4" "$(line_count "$scan/report_dots.csv")"
  assert_file_contains "leading-dot custom ext summary counts each file once" \
    "$scan/summary_dots.txt" "Duration: 120s (3 files)"
}

test_apply_move_success() {
  new_case
  local scan="$CASE_DIR/scan"
  local parent="$CASE_DIR"
  mkdir -p -- "$scan"

  make_file "$scan" "a_DUR_50.2_.mp4" "A-original"
  make_file "$scan" "b_DUR_50.2_.mkv" "B-original"
  make_file "$scan" "u_DUR_80_.mp4" "U-original"

  run_target "$parent" --dir "$scan" --move --dupe-dir dupes --csv report.csv --summary summary.txt
  assert_rc_zero "--move full success exits 0"

  assert_path_absent "moved duplicate a leaves scan root" "$scan/a_DUR_50.2_.mp4"
  assert_path_absent "moved duplicate b leaves scan root" "$scan/b_DUR_50.2_.mkv"
  assert_file_exists "duplicate a moved to relative dupe dir inside scan" "$scan/dupes/a_DUR_50.2_.mp4"
  assert_file_exists "duplicate b moved to relative dupe dir inside scan" "$scan/dupes/b_DUR_50.2_.mkv"
  assert_file_text "moved duplicate a retains content" "$scan/dupes/a_DUR_50.2_.mp4" "A-original"
  assert_file_text "moved duplicate b retains content" "$scan/dupes/b_DUR_50.2_.mkv" "B-original"
  assert_file_exists "unique file remains in scan root" "$scan/u_DUR_80_.mp4"
  assert_path_absent "unique file is not moved to dupe dir" "$scan/dupes/u_DUR_80_.mp4"
  assert_path_absent "relative dupe dir was not created in caller cwd" "$parent/dupes"

  assert_file_exists "apply CSV report resolved inside scanned dir" "$scan/report.csv"
  assert_file_exists "apply summary resolved inside scanned dir" "$scan/summary.txt"
  assert_path_absent "apply CSV report not written in caller cwd" "$parent/report.csv"
  assert_path_absent "apply summary not written in caller cwd" "$parent/summary.txt"

  local csv="$scan/report.csv"
  assert_eq "apply CSV contains header and all valid rows" "4" "$(line_count "$csv")"
  assert_csv_row "apply CSV row 1" "$csv" 2 50 "a_DUR_50.2_.mp4"
  assert_csv_row "apply CSV row 2" "$csv" 3 50 "b_DUR_50.2_.mkv"
  assert_csv_row "apply CSV includes unique row" "$csv" 4 80 "u_DUR_80_.mp4"

  local summary="$scan/summary.txt"
  assert_file_matches "apply summary has apply Mode line" "$summary" "^Mode:.*apply"
  assert_file_contains "apply summary has duration group" "$summary" "Duration: 50s (2 files)"
  assert_file_contains "apply summary tags duplicate a moved" "$summary" "[moved] a_DUR_50.2_.mp4"
  assert_file_contains "apply summary tags duplicate b moved" "$summary" "[moved] b_DUR_50.2_.mkv"
  assert_file_not_contains "apply summary has no planned tags" "$summary" "[planned]"
  assert_file_not_contains "apply summary has no failed tags" "$summary" "[failed:"
  assert_file_not_contains "apply summary omits unique duration group" "$summary" "Duration: 80s"
  assert_path_absent "completed apply removes its journal" "$scan/summary.txt.journal"
}

test_apply_no_duplicates_no_dupe_dir() {
  new_case
  local scan="$CASE_DIR/scan"
  local parent="$CASE_DIR"
  mkdir -p -- "$scan"

  make_file "$scan" "a_DUR_10_.mp4" "A"
  make_file "$scan" "b_DUR_20_.mp4" "B"

  run_target "$parent" --dir "$scan" --apply --csv report.csv --summary summary.txt
  assert_rc_zero "apply with no duplicate durations exits 0"
  assert_file_exists "unique a remains after apply" "$scan/a_DUR_10_.mp4"
  assert_file_exists "unique b remains after apply" "$scan/b_DUR_20_.mp4"
  assert_path_absent "apply with no duplicates creates no default dupe dir" "$scan/possible_dupe"
  assert_file_exists "apply/no-dupes CSV written" "$scan/report.csv"
  assert_file_exists "apply/no-dupes summary written" "$scan/summary.txt"
  assert_eq "apply/no-dupes CSV has header plus two rows" "3" "$(line_count "$scan/report.csv")"
  assert_csv_row "apply/no-dupes CSV row 1" "$scan/report.csv" 2 10 "a_DUR_10_.mp4"
  assert_csv_row "apply/no-dupes CSV row 2" "$scan/report.csv" 3 20 "b_DUR_20_.mp4"
  assert_file_not_contains "apply/no-dupes summary omits duration groups" "$scan/summary.txt" "Duration:"
  assert_file_not_contains "apply/no-dupes summary has no moved tags" "$scan/summary.txt" "[moved]"
}

test_apply_destination_exists_failure() {
  new_case
  local scan="$CASE_DIR/scan"
  local parent="$CASE_DIR"
  mkdir -p -- "$scan/possible_dupe"

  make_file "$scan" "a_DUR_60_.mp4" "A-source"
  make_file "$scan" "b_DUR_60_.mp4" "B-source"
  make_file "$scan/possible_dupe" "a_DUR_60_.mp4" "KEEP-EXISTING"

  run_target "$parent" --dir "$scan" --apply --csv report.csv --summary summary.txt
  assert_rc_exact "destination collision makes apply exit 1" 1

  assert_file_exists "colliding source a is left in place" "$scan/a_DUR_60_.mp4"
  assert_file_text "colliding source a content unchanged" "$scan/a_DUR_60_.mp4" "A-source"
  assert_file_text "existing destination a is not overwritten" \
    "$scan/possible_dupe/a_DUR_60_.mp4" "KEEP-EXISTING"
  assert_path_absent "other duplicate b was still moved away from source" "$scan/b_DUR_60_.mp4"
  assert_file_text "other duplicate b moved to default dupe dir" \
    "$scan/possible_dupe/b_DUR_60_.mp4" "B-source"

  local summary="$scan/summary.txt"
  assert_file_exists "summary still written after partial move failure" "$summary"
  assert_file_exists "CSV still written after partial move failure" "$scan/report.csv"
  assert_file_matches "summary Mode line for partial apply" "$summary" "^Mode:.*apply"
  assert_file_contains "summary shows duplicate duration group on failure" "$summary" "Duration: 60s (2 files)"
  assert_file_matches "summary marks colliding file with failed status" \
    "$summary" '\[failed:[^]]*\].*a_DUR_60_\.mp4'
  assert_file_matches "summary marks moved file with moved status" \
    "$summary" '\[moved\].*b_DUR_60_\.mp4'
}

test_skipped_files_and_control_filenames() {
  new_case
  local scan="$CASE_DIR/scan"
  local parent="$CASE_DIR"
  mkdir -p -- "$scan"

  make_file "$scan" "ok_a_DUR_120_.mp4" "content"
  make_file "$scan" "ok_b_DUR_120_.mp4" "content"
  make_file "$scan" "failprobe_DUR_120_.mp4" "content"
  make_file "$scan" "baddur_DUR_120_.mp4" "content"
  make_file "$scan" "nonnumeric_DUR_120_.mp4" "content"
  make_file "$scan" "negative_DUR_120_.mp4" "content"
  make_file "$scan" $'bad\nname_DUR_120_.mp4' "content"
  make_file "$scan" $'bad\rname_DUR_120_.mp4' "content"
  make_file "$scan" $'bad\tname_DUR_120_.mp4' "content"
  mkdir -p -- "$scan/folder.mp4"

  run_target "$parent" --dir "$scan" --csv report.csv --summary summary.txt
  assert_rc_exact "skipped files cause exit 1" 1

  assert_file_exists "valid duplicate a still present in dry-run" "$scan/ok_a_DUR_120_.mp4"
  assert_file_exists "valid duplicate b still present in dry-run" "$scan/ok_b_DUR_120_.mp4"
  assert_file_exists "summary exists despite skipped files" "$scan/summary.txt"
  assert_file_exists "CSV exists despite skipped files" "$scan/report.csv"

  local summary="$scan/summary.txt"
  local csv="$scan/report.csv"
  assert_file_contains "skipped summary still reports valid duplicate group" "$summary" "Duration: 120s (2 files)"
  assert_file_contains "skipped summary tags valid a planned" "$summary" "[planned] ok_a_DUR_120_.mp4"
  assert_file_contains "skipped summary tags valid b planned" "$summary" "[planned] ok_b_DUR_120_.mp4"
  assert_file_contains "summary has Skipped files section" "$summary" "Skipped files:"
  assert_file_not_contains "directory named like video is ignored, not skipped/listed" "$summary" "folder.mp4"

  assert_eq "CSV contains only valid files plus header" "3" "$(line_count "$csv")"
  assert_csv_row "CSV excludes skipped files (row 1)" "$csv" 2 120 "ok_a_DUR_120_.mp4"
  assert_csv_row "CSV excludes skipped files (row 2)" "$csv" 3 120 "ok_b_DUR_120_.mp4"
  assert_file_not_contains "CSV omits ffprobe-failure file" "$csv" "failprobe"
  assert_file_not_contains "CSV omits N/A duration file" "$csv" "baddur"
  assert_file_not_contains "CSV omits nonnumeric duration file" "$csv" "nonnumeric"
  assert_file_not_contains "CSV omits negative duration file" "$csv" "negative"
  assert_file_not_contains "CSV omits control-character-named files" "$csv" "name_DUR_120_.mp4"

  local skipped_block="$LOG_DIR/skipped_block.txt"
  extract_skipped_block "$summary" > "$skipped_block"
  assert_file_contains "Skipped section lists ffprobe failure filename" "$skipped_block" "failprobe_DUR_120_.mp4"
  assert_file_contains "Skipped section lists N/A duration filename" "$skipped_block" "baddur_DUR_120_.mp4"
  assert_file_contains "Skipped section lists nonnumeric duration filename" "$skipped_block" "nonnumeric_DUR_120_.mp4"
  assert_file_contains "Skipped section lists negative duration filename" "$skipped_block" "negative_DUR_120_.mp4"

  local skipped_entries ffprobe_entries duration_entries filename_entries
  skipped_entries=$(grep -Ec '^[[:space:]]*[-*][[:space:]]+' "$skipped_block")
  ffprobe_entries=$(grep -Eic 'ffprobe' "$skipped_block")
  duration_entries=$(grep -Eic 'duration' "$skipped_block")
  filename_entries=$(grep -Eic 'filename|newline|CR|tab' "$skipped_block")

  assert_eq "Skipped files has 7 entries (ffprobe, 3 invalid durations, 3 bad names)" "7" "$skipped_entries"
  assert_eq "Skipped files gives one ffprobe failure reason" "1" "$ffprobe_entries"
  assert_eq "Skipped files gives three invalid duration reasons" "3" "$duration_entries"
  assert_eq "Skipped files gives three invalid filename reasons" "3" "$filename_entries"
}

test_broken_symlink_skipped() {
  new_case
  local scan="$CASE_DIR/scan"
  local parent="$CASE_DIR"
  mkdir -p -- "$scan"

  make_file "$scan" "ok_a_DUR_42_.mp4" "content"
  make_file "$scan" "ok_b_DUR_42_.mp4" "content"
  ln -s "missing_target_for_test" "$scan/broken_link.mp4"

  run_target "$parent" --dir "$scan" --csv report.csv --summary summary.txt
  assert_rc_exact "matching broken symlink causes exit 1" 1
  assert_is_symlink "dry-run leaves broken symlink in place" "$scan/broken_link.mp4"
  assert_file_exists "summary written with broken symlink skip" "$scan/summary.txt"
  assert_file_contains "summary records broken symlink in skipped section" "$scan/summary.txt" "Skipped files:"

  local skipped_block="$LOG_DIR/skipped_broken.txt"
  extract_skipped_block "$scan/summary.txt" > "$skipped_block"
  assert_file_contains "skipped section lists matching broken symlink" "$skipped_block" "broken_link.mp4"

  local csv="$scan/report.csv"
  assert_eq "broken symlink is not included as a valid CSV record" "3" "$(line_count "$csv")"
  assert_file_not_contains "broken symlink absent from CSV" "$csv" "broken_link.mp4"
  assert_file_contains "valid duplicate group still reported" "$scan/summary.txt" "Duration: 42s (2 files)"
}

test_directory_named_like_video_ignored() {
  new_case
  local scan="$CASE_DIR/scan"
  local parent="$CASE_DIR"
  mkdir -p -- "$scan/folder.mp4"

  make_file "$scan" "a_DUR_55_.mp4" "content"
  make_file "$scan" "b_DUR_55_.mp4" "content"

  run_target "$parent" --dir "$scan" --csv report.csv --summary summary.txt
  assert_rc_zero "directory named like video is ignored without error"
  assert_file_not_contains "ignored directory not in summary" "$scan/summary.txt" "folder.mp4"
  assert_file_not_contains "ignored directory does not create skipped section" "$scan/summary.txt" "Skipped files:"
  assert_eq "ignored directory does not add CSV row" "3" "$(line_count "$scan/report.csv")"
  assert_file_contains "valid files still grouped normally" "$scan/summary.txt" "Duration: 55s (2 files)"
}

test_no_files_no_reports() {
  new_case
  local case_dir="$CASE_DIR"
  local empty="$case_dir/empty"
  local ignored="$case_dir/ignored"
  mkdir -p -- "$empty" "$ignored"
  make_file "$ignored" "notes.txt" "not a video"

  run_target "$case_dir" --dir "$empty" --csv report.csv --summary summary.txt --dupe-dir dupes
  assert_rc_zero "empty scanned directory exits 0"
  assert_path_absent "empty dir writes no CSV report" "$empty/report.csv"
  assert_path_absent "empty dir writes no summary report" "$empty/summary.txt"
  assert_path_absent "empty dir creates no dupe dir" "$empty/dupes"
  assert_path_absent "empty dir does not write report into caller cwd" "$case_dir/report.csv"
  assert_path_absent "empty dir does not write summary into caller cwd" "$case_dir/summary.txt"

  run_target "$case_dir" --dir "$ignored" --csv report.csv --summary summary.txt --dupe-dir dupes
  assert_rc_zero "non-matching-extension-only directory exits 0"
  assert_path_absent "ignored-only dir writes no CSV report" "$ignored/report.csv"
  assert_path_absent "ignored-only dir writes no summary report" "$ignored/summary.txt"
  assert_path_absent "ignored-only dir creates no dupe dir" "$ignored/dupes"

  run_target "$case_dir" --dir "$empty"
  assert_rc_zero "empty directory with default report paths exits 0"
  assert_path_absent "empty dir writes no default CSV" "$empty/durations.csv"
  assert_path_absent "empty dir writes no default summary" "$empty/possible_dupes_summary.txt"
  assert_path_absent "empty dir creates no default dupe dir" "$empty/possible_dupe"
}

test_relative_paths_and_printed_report_locations() {
  new_case
  local parent="$CASE_DIR"
  local scan="$CASE_DIR/sub"
  mkdir -p -- "$scan"

  make_file "$scan" "a_DUR_75_.mp4" "A"
  make_file "$scan" "b_DUR_75_.mkv" "B"
  make_file "$scan" "u_DUR_90_.mp4" "U"

  run_target "$parent" --dir sub
  assert_rc_zero "relative --dir sub default dry-run exits 0"
  assert_file_exists "default CSV created inside sub, not caller cwd" "$scan/durations.csv"
  assert_file_exists "default summary created inside sub, not caller cwd" "$scan/possible_dupes_summary.txt"
  assert_path_absent "default CSV not created in caller cwd" "$parent/durations.csv"
  assert_path_absent "default summary not created in caller cwd" "$parent/possible_dupes_summary.txt"
  assert_path_absent "dry-run does not create possible_dupe inside sub" "$scan/possible_dupe"

  local csv_printed summary_printed expected_csv expected_summary
  csv_printed=$(extract_label_path "CSV report" "$OUT_FILE")
  summary_printed=$(extract_label_path "TXT summary" "$OUT_FILE")
  expected_csv=$(realpath -m -- "$scan/durations.csv")
  expected_summary=$(realpath -m -- "$scan/possible_dupes_summary.txt")

  assert_nonempty "stdout prints a CSV report path with --dir sub" "$csv_printed"
  assert_nonempty "stdout prints a summary report path with --dir sub" "$summary_printed"
  if [ -n "$csv_printed" ]; then
    assert_eq "printed CSV path locates actual report from caller cwd" \
      "$expected_csv" "$(resolve_from "$parent" "$csv_printed")"
  fi
  if [ -n "$summary_printed" ]; then
    assert_eq "printed summary path locates actual report from caller cwd" \
      "$expected_summary" "$(resolve_from "$parent" "$summary_printed")"
  fi

  # Apply with all relative paths: scan dir, dupe dir, and both reports resolve inside sub.
  run_target "$parent" --dir sub --apply --dupe-dir dupes --csv report.csv --summary summary.txt
  assert_rc_zero "relative apply with relative custom paths exits 0"
  assert_path_absent "relative apply moves duplicate a out of scan root" "$scan/a_DUR_75_.mp4"
  assert_path_absent "relative apply moves duplicate b out of scan root" "$scan/b_DUR_75_.mkv"
  assert_file_exists "relative dupe dir created under scan dir (a)" "$scan/dupes/a_DUR_75_.mp4"
  assert_file_exists "relative dupe dir created under scan dir (b)" "$scan/dupes/b_DUR_75_.mkv"
  assert_file_exists "unique file stays in scan root after relative apply" "$scan/u_DUR_90_.mp4"
  assert_path_absent "relative dupe dir not created in caller cwd" "$parent/dupes"
  assert_path_absent "unique file not moved into dupe dir" "$scan/dupes/u_DUR_90_.mp4"
  assert_file_exists "relative apply CSV resolved inside scan dir" "$scan/report.csv"
  assert_file_exists "relative apply summary resolved inside scan dir" "$scan/summary.txt"
  assert_path_absent "relative apply CSV not written in caller cwd" "$parent/report.csv"
  assert_path_absent "relative apply summary not written in caller cwd" "$parent/summary.txt"
  assert_file_contains "relative apply summary reports moved group" "$scan/summary.txt" "Duration: 75s (2 files)"
  assert_file_contains "relative apply summary has moved tag" "$scan/summary.txt" "[moved]"

  csv_printed=$(extract_label_path "CSV report" "$OUT_FILE")
  summary_printed=$(extract_label_path "TXT summary" "$OUT_FILE")
  expected_csv=$(realpath -m -- "$scan/report.csv")
  expected_summary=$(realpath -m -- "$scan/summary.txt")
  assert_nonempty "apply stdout prints CSV report path" "$csv_printed"
  assert_nonempty "apply stdout prints summary report path" "$summary_printed"
  if [ -n "$csv_printed" ]; then
    assert_eq "apply printed CSV path locates actual report from caller cwd" \
      "$expected_csv" "$(resolve_from "$parent" "$csv_printed")"
  fi
  if [ -n "$summary_printed" ]; then
    assert_eq "apply printed summary path locates actual report from caller cwd" \
      "$expected_summary" "$(resolve_from "$parent" "$summary_printed")"
  fi
}

test_non_tty_stdout_no_progress_escapes() {
  new_case
  local scan="$CASE_DIR/scan"
  local parent="$CASE_DIR"
  mkdir -p -- "$scan"

  make_file "$scan" "p1_DUR_10_.mp4" "content"
  make_file "$scan" "p2_DUR_10_.mp4" "content"
  make_file "$scan" "p3_DUR_10_.mp4" "content"
  make_file "$scan" "p4_DUR_10_.mp4" "content"
  make_file "$scan" "p5_DUR_20_.mp4" "content"

  # run_target always redirects stdout to a regular file, so stdout is non-TTY.
  run_target "$parent" --dir "$scan" --csv report.csv --summary summary.txt
  assert_rc_zero "non-TTY capture run exits 0"

  if LC_ALL=C grep -Fq -- $'\r' "$OUT_FILE"; then
    record_fail "non-TTY stdout contains no carriage-return bytes" "found CR byte in stdout"
  else
    record_pass "non-TTY stdout contains no carriage-return bytes"
  fi
  if LC_ALL=C grep -Fq -- $'\033[K' "$OUT_FILE"; then
    record_fail "non-TTY stdout contains no progress erase escape" "found ESC[K in stdout"
  else
    record_pass "non-TTY stdout contains no progress erase escape"
  fi
}

test_input_video_report_collision() {
  new_case
  local case_dir="$CASE_DIR"
  local scan="$CASE_DIR/scan"
  mkdir -p -- "$scan"

  make_file "$scan" "a_DUR_120.4_.mp4" "ORIGINAL_A_VIDEO_BYTES"
  make_file "$scan" "b_DUR_120.4_.mp4" "ORIGINAL_B_VIDEO_BYTES"
  cp -- "$scan/a_DUR_120.4_.mp4" "$case_dir/a_original.bin"

  # 1) Absolute --csv equals an input video, dry-run.
  run_target "$case_dir" --dir "$scan" \
    --csv "$scan/a_DUR_120.4_.mp4" --summary "$scan/summary1.txt"
  assert_rc_nonzero "dry-run --csv targeting input video exits nonzero"
  assert_files_equal "dry-run --csv collision leaves input bytes intact" \
    "$case_dir/a_original.bin" "$scan/a_DUR_120.4_.mp4"
  assert_file_exists "dry-run --csv collision does not delete input video" "$scan/a_DUR_120.4_.mp4"

  # 2) Absolute --summary equals an input video, dry-run.
  run_target "$case_dir" --dir "$scan" \
    --summary "$scan/a_DUR_120.4_.mp4" --csv "$scan/report2.csv"
  assert_rc_nonzero "dry-run --summary targeting input video exits nonzero"
  assert_files_equal "dry-run --summary collision leaves input bytes intact" \
    "$case_dir/a_original.bin" "$scan/a_DUR_120.4_.mp4"

  # 3) Relative --csv resolves inside scanned dir and still collides with input.
  run_target "$case_dir" --dir "$scan" \
    --csv "a_DUR_120.4_.mp4" --summary "$scan/summary3.txt"
  assert_rc_nonzero "relative dry-run --csv targeting input video exits nonzero"
  assert_files_equal "relative CSV collision leaves input bytes intact" \
    "$case_dir/a_original.bin" "$scan/a_DUR_120.4_.mp4"

  # 4) Apply with --csv colliding with input video must not move/alter the input.
  run_target "$case_dir" --dir "$scan" --apply --dupe-dir dupes \
    --csv "$scan/a_DUR_120.4_.mp4" --summary "$scan/summary4.txt"
  assert_rc_nonzero "apply --csv targeting input video exits nonzero"
  assert_file_exists "apply --csv collision keeps input video at original path" "$scan/a_DUR_120.4_.mp4"
  assert_files_equal "apply --csv collision leaves input bytes intact" \
    "$case_dir/a_original.bin" "$scan/a_DUR_120.4_.mp4"
  assert_path_absent "apply --csv collision does not move input into dupe dir" \
    "$scan/dupes/a_DUR_120.4_.mp4"
}

test_aliased_report_targets() {
  new_case
  local case_dir="$CASE_DIR"
  local scan="$CASE_DIR/scan"
  mkdir -p -- "$scan"

  make_file "$scan" "a_DUR_130_.mp4" "content"
  make_file "$scan" "b_DUR_130_.mp4" "content"

  # Exact contract example: ./a.csv and a.csv are the same destination inside scan dir.
  run_target "$case_dir" --dir "$scan" --csv ./a.csv --summary a.csv
  assert_rc_nonzero "aliased ./a.csv and a.csv report targets exit nonzero"
  assert_path_absent "aliased report targets write no report before failing" "$scan/a.csv"

  # If the aliased destination already exists, it must be left untouched.
  printf 'SENTINEL\n' > "$scan/a.csv"
  cp -- "$scan/a.csv" "$case_dir/a_sentinel.expected"
  run_target "$case_dir" --dir "$scan" --csv ./a.csv --summary a.csv
  assert_rc_nonzero "aliased existing report target exits nonzero"
  assert_files_equal "aliased existing report target is not overwritten" \
    "$case_dir/a_sentinel.expected" "$scan/a.csv"

  # Absolute/relative aliases must be caught as well.
  run_target "$case_dir" --dir "$scan" --csv "$scan/b.csv" --summary ./b.csv
  assert_rc_nonzero "absolute/relative aliased report targets exit nonzero"
  assert_path_absent "absolute/relative alias writes no report before failing" "$scan/b.csv"
}

test_existing_directory_report_targets() {
  new_case
  local case_dir="$CASE_DIR"
  local scan="$CASE_DIR/scan"
  mkdir -p -- "$scan/report_dir" "$scan/report_dir2"

  make_file "$scan" "a_DUR_135_.mp4" "content"
  make_file "$scan" "b_DUR_135_.mp4" "content"

  run_target "$case_dir" --dir "$scan" \
    --csv "$scan/report_dir" --summary "$scan/summary_valid.txt"
  assert_rc_nonzero "--csv pointing at existing directory exits nonzero"
  assert_dir_exists "--csv directory target remains a directory" "$scan/report_dir"
  assert_dir_empty "--csv directory target does not receive temp/report file" "$scan/report_dir"
  assert_file_exists "dry-run directory collision leaves source a in place" "$scan/a_DUR_135_.mp4"

  run_target "$case_dir" --dir "$scan" \
    --csv "$scan/report_valid.csv" --summary "$scan/report_dir2"
  assert_rc_nonzero "--summary pointing at existing directory exits nonzero"
  assert_dir_exists "--summary directory target remains a directory" "$scan/report_dir2"
  assert_dir_empty "--summary directory target does not receive temp/report file" "$scan/report_dir2"
  assert_file_exists "dry-run directory collision leaves source b in place" "$scan/b_DUR_135_.mp4"
}

test_apply_invalid_report_paths_before_moves() {
  # 1) --csv parent component is a regular file (invalid/unwritable report path).
  new_case
  local case_dir="$CASE_DIR"
  local scan="$CASE_DIR/scan"
  mkdir -p -- "$scan"

  make_file "$scan" "a_DUR_140_.mp4" "A"
  make_file "$scan" "b_DUR_140_.mp4" "B"
  make_file "$scan" "u_DUR_160_.mp4" "U"
  make_file "$scan" "blocker" "I am a regular file"

  run_target "$case_dir" --dir "$scan" --apply --dupe-dir dupes \
    --csv "$scan/blocker/report.csv" --summary "$scan/summary.txt"
  assert_rc_nonzero "--apply with invalid CSV report path exits nonzero"
  assert_file_exists "invalid CSV path leaves duplicate a in source dir" "$scan/a_DUR_140_.mp4"
  assert_file_exists "invalid CSV path leaves duplicate b in source dir" "$scan/b_DUR_140_.mp4"
  assert_file_exists "invalid CSV path leaves unique file in source dir" "$scan/u_DUR_160_.mp4"
  assert_path_absent "invalid CSV path creates no file below blocker" "$scan/blocker/report.csv"

  local moved_count=0
  if [ -d "$scan/dupes" ]; then
    moved_count=$(find "$scan/dupes" -mindepth 1 -maxdepth 1 -print | wc -l | tr -d '[:space:]')
  fi
  assert_eq "invalid CSV path leaves destination dir without moved duplicates" "0" "$moved_count"

  # 2) --summary parent component is a regular file: same preflight-before-move rule.
  new_case
  case_dir="$CASE_DIR"
  scan="$CASE_DIR/scan"
  mkdir -p -- "$scan"

  make_file "$scan" "a_DUR_141_.mp4" "A"
  make_file "$scan" "b_DUR_141_.mp4" "B"
  make_file "$scan" "u_DUR_161_.mp4" "U"
  make_file "$scan" "blocker" "I am a regular file"

  run_target "$case_dir" --dir "$scan" --apply --dupe-dir dupes \
    --csv "$scan/report.csv" --summary "$scan/blocker/summary.txt"
  assert_rc_nonzero "--apply with invalid summary report path exits nonzero"
  assert_file_exists "invalid summary path leaves duplicate a in source dir" "$scan/a_DUR_141_.mp4"
  assert_file_exists "invalid summary path leaves duplicate b in source dir" "$scan/b_DUR_141_.mp4"
  assert_file_exists "invalid summary path leaves unique file in source dir" "$scan/u_DUR_161_.mp4"
  assert_path_absent "invalid summary path creates no file below blocker" "$scan/blocker/summary.txt"

  moved_count=0
  if [ -d "$scan/dupes" ]; then
    moved_count=$(find "$scan/dupes" -mindepth 1 -maxdepth 1 -print | wc -l | tr -d '[:space:]')
  fi
  assert_eq "invalid summary path leaves destination dir without moved duplicates" "0" "$moved_count"
}

test_hidden_files_scanned() {
  new_case
  local scan="$CASE_DIR/scan"
  local parent="$CASE_DIR"
  mkdir -p -- "$scan"

  make_file "$scan" ".hidden_DUR_33_.mp4" "content"
  make_file "$scan" "visible_DUR_33_.mp4" "content"

  run_target "$parent" --dir "$scan" --csv report.csv --summary summary.txt
  assert_rc_zero "hidden matching file is scanned and exits 0"
  assert_file_contains "hidden file appears in CSV" "$scan/report.csv" ".hidden_DUR_33_.mp4"
  assert_file_contains "hidden file groups with visible duplicate" \
    "$scan/summary.txt" "Duration: 33s (2 files)"
}

test_final_symlink_collisions() {
  new_case
  local case_dir="$CASE_DIR"
  local scan="$CASE_DIR/scan"
  local outside="$CASE_DIR/outside"
  mkdir -p -- "$scan" "$outside" "$scan/reports"

  make_file "$scan" "a_DUR_120_.mp4" "A-original"
  make_file "$scan" "b_DUR_120_.mp4" "B-original"
  printf 'REAL' > "$outside/real.mp4"
  ln -s "$outside/real.mp4" "$scan/link.mp4"

  # Report path equals the resolved target of a scanned symlink input.
  run_target "$case_dir" --dir "$scan" \
    --csv "$outside/real.mp4" --summary "$scan/summary1.txt"
  assert_rc_nonzero "--csv targeting scanned symlink target exits nonzero"
  assert_file_text "symlink target bytes are preserved" "$outside/real.mp4" "REAL"

  # Report path is a symlink whose target is a scanned input.
  ln -s "a_DUR_120_.mp4" "$scan/reportlink.csv"
  run_target "$case_dir" --dir "$scan" \
    --csv "$scan/reportlink.csv" --summary "$scan/summary2.txt"
  assert_rc_nonzero "--csv symlink to scanned input exits nonzero"
  assert_file_text "input behind report symlink is preserved" \
    "$scan/a_DUR_120_.mp4" "A-original"
  assert_is_symlink "report symlink itself is left in place" "$scan/reportlink.csv"

  # Dupe dir is a symlink to the directory holding the reports.
  ln -s reports "$scan/dupe_link"
  run_target "$case_dir" --dir "$scan" --apply --dupe-dir dupe_link \
    --csv "$scan/reports/r.csv" --summary "$scan/reports/s.txt"
  assert_rc_nonzero "reports inside symlinked dupe dir exit nonzero"
  assert_dir_empty "symlinked dupe containment failure writes no reports" "$scan/reports"
  assert_file_exists "symlinked dupe containment failure leaves source a" "$scan/a_DUR_120_.mp4"
  assert_file_exists "symlinked dupe containment failure leaves source b" "$scan/b_DUR_120_.mp4"
}

test_dotdot_report_path_and_permissions() {
  new_case
  local scan="$CASE_DIR/scan"
  local parent="$CASE_DIR"
  mkdir -p -- "$scan"

  make_file "$scan" "a_DUR_88_.mp4" "content"
  make_file "$scan" "b_DUR_88_.mp4" "content"

  local old_umask
  old_umask=$(umask)
  umask 022
  run_target "$parent" --dir "$scan" --csv "newdir/../out.csv" --summary "summary.txt"
  umask "$old_umask"

  assert_rc_zero "report path with missing dotdot intermediate succeeds"
  assert_file_exists "dotdot report written at scan root" "$scan/out.csv"

  local csv_printed expected_csv
  csv_printed=$(extract_label_path "CSV report" "$OUT_FILE")
  expected_csv=$(realpath -m -- "$scan/out.csv")
  assert_eq "printed dotdot CSV path resolves to actual report" \
    "$expected_csv" "$(resolve_from "$parent" "$csv_printed")"

  local csv_mode summary_mode
  csv_mode=$(stat -c '%a' "$scan/out.csv" 2>/dev/null || printf 'stat-failed')
  summary_mode=$(stat -c '%a' "$scan/summary.txt" 2>/dev/null || printf 'stat-failed')
  assert_eq "CSV report mode respects umask 022" "644" "$csv_mode"
  assert_eq "summary report mode respects umask 022" "644" "$summary_mode"
}

test_apply_journal_preserved_on_interrupt() {
  new_case
  local scan="$CASE_DIR/scan"
  local parent="$CASE_DIR"
  local fakebin="$CASE_DIR/fakebin"
  mkdir -p -- "$scan" "$fakebin"

  make_file "$scan" "a_DUR_44_.mp4" "A-original"
  make_file "$scan" "b_DUR_44_.mp4" "B-original"

  local real_mv
  real_mv=$(command -v mv)
  {
    printf '%s\n' '#!/usr/bin/env bash'
    printf '%s\n' 'case " $* " in *" dupes/"*) sleep 5;; esac'
    printf 'exec %s "$@"\n' "$real_mv"
  } > "$fakebin/mv" || exit 2
  chmod +x "$fakebin/mv" || exit 2

  set -m
  ( cd -- "$parent" && PATH="$fakebin:$PATH" exec bash "$TARGET" \
      --dir "$scan" --apply --dupe-dir dupes --csv report.csv --summary summary.txt \
      >"$LOG_DIR/journal.out" 2>"$LOG_DIR/journal.err" ) &
  local journal_pid=$!
  set +m

  local journal="$scan/summary.txt.journal"
  local found=0 tries=0
  while [ "$tries" -lt 50 ]; do
    if [ -f "$journal" ] && grep -Fq 'pending' "$journal"; then
      found=1
      break
    fi
    sleep 0.1
    tries=$((tries + 1))
  done
  assert_eq "apply journal records pending before first move" "1" "$found"

  kill -TERM "$journal_pid" 2>/dev/null || true
  wait "$journal_pid"
  local journal_rc=$?
  if [ "$journal_rc" -ne 0 ]; then
    record_pass "interrupted apply exits nonzero"
  else
    record_fail "interrupted apply exits nonzero" "exit status was 0"
  fi

  assert_file_exists "interrupted apply preserves journal" "$journal"
  assert_file_contains "preserved journal contains pending entry" "$journal" "pending"
  assert_file_contains "preserved journal names first duplicate" "$journal" "a_DUR_44_.mp4"
  assert_path_absent "interrupted apply writes no final summary" "$scan/summary.txt"
  assert_file_exists "interrupted apply leaves second duplicate unmoved" "$scan/b_DUR_44_.mp4"
  assert_file_contains "interrupted apply warns journal preserved" \
    "$LOG_DIR/journal.err" "journal preserved"
}

test_control_character_filenames_rejected() {
  new_case
  local scan="$CASE_DIR/scan"
  local parent="$CASE_DIR"
  mkdir -p -- "$scan"

  make_file "$scan" "ok_a_DUR_66_.mp4" "content"
  make_file "$scan" "ok_b_DUR_66_.mp4" "content"
  make_file "$scan" $'esc\033ape_DUR_66_.mp4' "content"
  make_file "$scan" $'vt\vdur_DUR_66_.mp4' "content"

  run_target "$parent" --dir "$scan" --csv report.csv --summary summary.txt
  assert_rc_exact "control-character filenames cause exit 1" 1
  assert_eq "CSV excludes control-character files" "3" "$(line_count "$scan/report.csv")"
  assert_file_contains "valid duplicates still grouped" "$scan/summary.txt" "Duration: 66s (2 files)"
  assert_file_contains "skipped section explains control characters" \
    "$scan/summary.txt" "control characters"
}

test_apply_refuses_preserved_journal() {
  new_case
  local scan="$CASE_DIR/scan"
  local parent="$CASE_DIR"
  mkdir -p -- "$scan"

  make_file "$scan" "a_DUR_55_.mp4" "A-original"
  make_file "$scan" "b_DUR_55_.mp4" "B-original"
  printf 'PRESERVED-PREVIOUS-RUN\n' > "$scan/summary.txt.journal"

  run_target "$parent" --dir "$scan" --apply --dupe-dir dupes \
    --csv report.csv --summary summary.txt
  assert_rc_nonzero "apply with preserved journal exits nonzero"
  assert_file_text "preserved journal is not overwritten" \
    "$scan/summary.txt.journal" "PRESERVED-PREVIOUS-RUN"
  assert_file_exists "refused rerun leaves source a unmoved" "$scan/a_DUR_55_.mp4"
  assert_file_exists "refused rerun leaves source b unmoved" "$scan/b_DUR_55_.mp4"
  assert_path_absent "refused rerun creates no dupe dir" "$scan/dupes"
  assert_path_absent "refused rerun writes no CSV report" "$scan/report.csv"
  assert_path_absent "refused rerun writes no summary" "$scan/summary.txt"
  assert_file_contains "refused rerun explains preserved journal" \
    "$ERR_FILE" "Preserved apply journal"
}

# ------------------------------------------------------------------------------
# Run all tests
# ------------------------------------------------------------------------------

test_help_and_cli_errors
test_default_dry_run
test_default_extensions
test_rounding_half_up
test_csv_ordering_and_quoting
test_custom_extensions_dedupe
test_apply_move_success
test_apply_no_duplicates_no_dupe_dir
test_apply_destination_exists_failure
test_skipped_files_and_control_filenames
test_broken_symlink_skipped
test_directory_named_like_video_ignored
test_no_files_no_reports
test_relative_paths_and_printed_report_locations
test_non_tty_stdout_no_progress_escapes
test_input_video_report_collision
test_aliased_report_targets
test_existing_directory_report_targets
test_apply_invalid_report_paths_before_moves
test_hidden_files_scanned
test_final_symlink_collisions
test_dotdot_report_path_and_permissions
test_apply_journal_preserved_on_interrupt
test_control_character_filenames_rejected
test_apply_refuses_preserved_journal

printf '\n# %d passed, %d failed, %d total assertions\n' \
  "$PASS_COUNT" "$FAIL_COUNT" "$TOTAL_COUNT"

if [ "$FAIL_COUNT" -eq 0 ]; then
  exit 0
fi
exit 1

