#!/usr/bin/env bash
#
# Tests for system_health.sh. Plain Bash, no test framework needed:
#
#   ./scripts/tests/system_health_test.sh
#
# Needs jq to validate the JSON output.
set -euo pipefail

script="$(cd "$(dirname "$0")/.." && pwd)/system_health.sh"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

passed=0
failed=0

# check <description> <expected exit code> <command...>
check() {
  local description="$1" expected="$2" actual=0
  shift 2
  "$@" >"$work/stdout" 2>"$work/stderr" || actual=$?
  if [[ "$actual" -eq "$expected" ]]; then
    passed=$((passed + 1))
    echo "ok    $description"
  else
    failed=$((failed + 1))
    echo "FAIL  $description (expected exit $expected, got $actual)"
    sed 's/^/        /' "$work/stderr"
  fi
}

# expect <description> <command...> : the command must succeed
expect() {
  local description="$1"
  shift
  if "$@" >/dev/null 2>&1; then
    passed=$((passed + 1))
    echo "ok    $description"
  else
    failed=$((failed + 1))
    echo "FAIL  $description"
  fi
}

log="$work/health_log.txt"

# --- options ----------------------------------------------------------------
check "--help exits 0" 0 "$script" --help
expect "--help documents the exit codes" grep -q 'Exit codes' "$work/stdout"
check "--version exits 0" 0 "$script" --version
check "unknown option exits 3" 3 "$script" --nope
check "threshold above 100 is rejected" 3 "$script" --disk 150 --log-file "$log"
check "non-numeric threshold is rejected" 3 "$script" --cpu abc --log-file "$log"
check "option without a value is rejected" 3 "$script" --mem
check "warning above explicit critical is rejected" 3 "$script" --disk 90 --disk-crit 80 --log-file "$log"
expect "no log is written when options are invalid" test ! -e "$log"

# --- exit codes -------------------------------------------------------------
# Thresholds of 100% cannot be exceeded, so the result is always healthy.
all_max=(--cpu 100 --mem 100 --disk 100 --cpu-crit 100 --mem-crit 100 --disk-crit 100)
check "healthy when nothing exceeds a threshold" 0 "$script" "${all_max[@]}" --log-file "$log"
expect "healthy entry is logged" grep -q 'status=HEALTHY' "$log"

# Memory is always above 1%, never above 100%: a guaranteed warning.
check "warning when memory exceeds the warning threshold" 1 \
  "$script" "${all_max[@]}" --mem 1 --log-file "$log"
expect "[WARNING] line is printed" grep -q '^\[WARNING\] memory usage is ' "$work/stdout"
expect "[WARNING] line is logged" grep -q '^\[WARNING\] memory usage is ' "$log"

# Memory above both thresholds: critical.
check "critical when memory exceeds the critical threshold" 2 \
  "$script" "${all_max[@]}" --mem 1 --mem-crit 2 --log-file "$log"
expect "[CRITICAL] line is printed" grep -q '^\[CRITICAL\] memory usage is ' "$work/stdout"

check "--quiet prints only the alert lines" 1 "$script" "${all_max[@]}" --mem 1 --quiet --log-file "$log"
expect "--quiet output has no report header" bash -c "! grep -q '=====' '$work/stdout'"

# --- content ----------------------------------------------------------------
check "text run for content checks" 0 "$script" "${all_max[@]}" --log-file "$log"
for section in 'CPU usage:' 'Memory usage:' 'Load average:' 'Disk usage' 'Top 5 processes by memory:'; do
  expect "text entry contains '$section'" grep -q "$section" "$work/stdout"
done
expect "entry starts with an ISO 8601 timestamp" \
  grep -Eq '^===== [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}[+-][0-9]{4} ' "$work/stdout"

# --- JSON -------------------------------------------------------------------
jlog="$work/health.jsonl"
check "--json exits 0 when healthy" 0 "$script" "${all_max[@]}" --json --log-file "$jlog"
expect "--json prints valid JSON" jq -e . "$work/stdout"
expect "JSON has every section" jq -e \
  '.timestamp and .host and .status == "HEALTHY" and (.cpu.usage_percent | type == "number")
   and (.memory.usage_percent | type == "number") and (.load."1m" | type == "number")
   and (.disk.filesystems | length >= 1) and (.top_processes | length == 5)' "$work/stdout"
check "--json warning run" 1 "$script" "${all_max[@]}" --mem 1 --json --log-file "$jlog"
expect "JSON carries the alert and exit code" jq -e '.exit_code == 1 and (.alerts | length == 1)' "$work/stdout"
expect "every line of the JSON log is valid JSON" bash -c "jq -e . '$jlog' >/dev/null && [[ \$(wc -l <'$jlog') -eq 2 ]]"

# --- rotation ---------------------------------------------------------------
rlog="$work/rotate/health_log.txt"
mkdir -p "$work/rotate"
head -c 4096 /dev/zero | tr '\0' 'x' >"$rlog"   # 4 kB: over the 1 kB limit below
check "run that triggers rotation" 0 "$script" "${all_max[@]}" --max-size-kb 1 --keep 2 --log-file "$rlog"
expect "old log moved to .1" test -f "$rlog.1"
expect "new log holds only the new entry" bash -c "[[ \$(grep -c '=====' '$rlog') -eq 1 ]]"

for _ in 1 2 3; do
  head -c 4096 /dev/zero | tr '\0' 'x' >>"$rlog"
  "$script" "${all_max[@]}" --max-size-kb 1 --keep 2 --log-file "$rlog" >/dev/null
done
expect "rotated logs are capped at --keep" bash -c "[[ -f '$rlog.2' && ! -e '$rlog.3' ]]"

head -c 4096 /dev/zero | tr '\0' 'x' >"$work/keep0.txt"
check "run with --keep 0" 0 "$script" "${all_max[@]}" --max-size-kb 1 --keep 0 --log-file "$work/keep0.txt"
expect "--keep 0 truncates instead of rotating" \
  bash -c "[[ ! -e '$work/keep0.txt.1' ]] && ! grep -q xxxx '$work/keep0.txt' && grep -q '=====' '$work/keep0.txt'"
expect "log directory is created when missing" "$script" "${all_max[@]}" --log-file "$work/new/dir/health_log.txt"

# --- failure handling -------------------------------------------------------
check "unwritable log file is reported as unknown" 3 "$script" "${all_max[@]}" --log-file /proc/nope/health_log.txt

echo
echo "passed: $passed  failed: $failed"
[[ "$failed" -eq 0 ]]
