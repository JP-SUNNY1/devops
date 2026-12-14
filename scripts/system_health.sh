#!/usr/bin/env bash
#
# system_health.sh - one-shot health check for a Linux server.
#
# Collects CPU, memory, disk and load figures plus the top memory consumers,
# appends a timestamped entry to a log file, prints [WARNING] / [CRITICAL]
# lines for every threshold that is exceeded and reports the overall state
# through its exit code, so cron, systemd or a monitoring agent can act on it.
#
# Exit codes (the Nagios plugin convention):
#   0  healthy   every metric is below its warning threshold
#   1  warning   at least one metric is above its warning threshold
#   2  critical  at least one metric is above its critical threshold
#   3  unknown   the check itself could not run (bad option, missing tool)
#
# Run with --help for the options.

set -euo pipefail

readonly VERSION="1.0.0"
readonly EXIT_OK=0 EXIT_WARNING=1 EXIT_CRITICAL=2 EXIT_UNKNOWN=3

# Pseudo and container filesystems are not disks that can fill up in a way
# an operator can act on, so they are left out of the disk check.
readonly EXCLUDED_FS_TYPES=(tmpfs devtmpfs squashfs overlay efivarfs ramfs iso9660)

# --- defaults (each can be overridden by a flag or an environment variable) --
cpu_warn="${HEALTH_CPU_WARN:-90}"
mem_warn="${HEALTH_MEM_WARN:-85}"
disk_warn="${HEALTH_DISK_WARN:-80}"
cpu_crit="${HEALTH_CPU_CRIT:-97}"
mem_crit="${HEALTH_MEM_CRIT:-95}"
disk_crit="${HEALTH_DISK_CRIT:-90}"
log_file="${HEALTH_LOG_FILE:-health_log.txt}"
max_size_kb="${HEALTH_LOG_MAX_KB:-1024}"
keep="${HEALTH_LOG_KEEP:-5}"
interval="${HEALTH_CPU_INTERVAL:-1}"
webhook_url="${HEALTH_WEBHOOK_URL:-}"
json=false
quiet=false
# Remember which critical thresholds were chosen by the caller, so that a
# warning threshold above the default critical one can lift it.
cpu_crit_set=false mem_crit_set=false disk_crit_set=false

usage() {
  cat <<EOF
system_health.sh ${VERSION} - check CPU, memory, disk and load, log the result.

Usage: system_health.sh [options]

Thresholds (percent, whole numbers from 1 to 100):
  --cpu N          warn when CPU usage is above N            (default ${cpu_warn})
  --mem N          warn when memory usage is above N         (default ${mem_warn})
  --disk N         warn when any filesystem is above N       (default ${disk_warn})
  --cpu-crit N     critical when CPU usage is above N        (default ${cpu_crit})
  --mem-crit N     critical when memory usage is above N     (default ${mem_crit})
  --disk-crit N    critical when any filesystem is above N   (default ${disk_crit})

Output:
  --json           write the entry as one JSON object per line instead of text
  --log-file PATH  file the entry is appended to             (default ${log_file})
  --max-size-kb N  rotate the log when it is larger than N kB (default ${max_size_kb})
  --keep N         number of rotated logs to keep            (default ${keep})
  --quiet          print only [WARNING] / [CRITICAL] lines, not the full entry
  --interval N     seconds over which CPU usage is measured  (default ${interval})

Other:
  -h, --help       show this help
  --version        show the version

Environment:
  HEALTH_WEBHOOK_URL  Slack or Discord incoming-webhook URL. When set, a
                      message is sent whenever the result is warning or
                      critical. The URL is a secret: keep it out of scripts
                      and crontabs, for example in /etc/default/system-health.
  Every option also has an environment variable: HEALTH_CPU_WARN,
  HEALTH_MEM_WARN, HEALTH_DISK_WARN, HEALTH_CPU_CRIT, HEALTH_MEM_CRIT,
  HEALTH_DISK_CRIT, HEALTH_LOG_FILE, HEALTH_LOG_MAX_KB, HEALTH_LOG_KEEP,
  HEALTH_CPU_INTERVAL. Flags win over the environment.

Exit codes:
  0 healthy   1 warning   2 critical   3 the check could not run

Examples:
  system_health.sh
  system_health.sh --disk 80 --cpu 90 --mem 85
  system_health.sh --json --log-file /var/log/system-health/health_log.txt
EOF
}

die() {
  echo "system_health.sh: $*" >&2
  exit "$EXIT_UNKNOWN"
}

# --- option parsing -------------------------------------------------------------
need_value() {
  [[ $# -ge 2 && -n "$2" ]] || die "option $1 needs a value (see --help)"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --cpu) need_value "$@"; cpu_warn="$2"; shift 2 ;;
    --mem) need_value "$@"; mem_warn="$2"; shift 2 ;;
    --disk) need_value "$@"; disk_warn="$2"; shift 2 ;;
    --cpu-crit) need_value "$@"; cpu_crit="$2"; cpu_crit_set=true; shift 2 ;;
    --mem-crit) need_value "$@"; mem_crit="$2"; mem_crit_set=true; shift 2 ;;
    --disk-crit) need_value "$@"; disk_crit="$2"; disk_crit_set=true; shift 2 ;;
    --log-file) need_value "$@"; log_file="$2"; shift 2 ;;
    --max-size-kb) need_value "$@"; max_size_kb="$2"; shift 2 ;;
    --keep) need_value "$@"; keep="$2"; shift 2 ;;
    --interval) need_value "$@"; interval="$2"; shift 2 ;;
    --json) json=true; shift ;;
    --quiet) quiet=true; shift ;;
    -h | --help) usage; exit "$EXIT_OK" ;;
    --version) echo "system_health.sh ${VERSION}"; exit "$EXIT_OK" ;;
    *) die "unknown option: $1 (see --help)" ;;
  esac
done

is_percent() { [[ "$1" =~ ^[0-9]{1,3}$ ]] && ((10#$1 >= 1 && 10#$1 <= 100)); }
is_count() { [[ "$1" =~ ^[0-9]{1,9}$ ]]; }

for pair in "cpu:$cpu_warn" "mem:$mem_warn" "disk:$disk_warn" \
  "cpu-crit:$cpu_crit" "mem-crit:$mem_crit" "disk-crit:$disk_crit"; do
  is_percent "${pair#*:}" || die "--${pair%%:*} must be a whole number from 1 to 100, got '${pair#*:}'"
done
if ! is_count "$max_size_kb" || ((max_size_kb < 1)); then
  die "--max-size-kb must be a whole number of at least 1"
fi
is_count "$keep" || die "--keep must be a whole number (0 keeps no rotated logs)"
if ! is_count "$interval" || ((interval < 1 || interval > 60)); then
  die "--interval must be between 1 and 60 seconds"
fi

# A warning threshold above the critical one makes no sense. If the caller
# set only the warning value, lift the default critical value to match; if
# they set both the wrong way round, say so.
reconcile() { # name warn crit crit_was_set -> prints the critical value to use
  if (($2 > $3)); then
    [[ "$4" == false ]] || die "--$1 ($2) must not be higher than --$1-crit ($3)"
    echo "$2"
  else
    echo "$3"
  fi
}
cpu_crit="$(reconcile cpu "$cpu_warn" "$cpu_crit" "$cpu_crit_set")"
mem_crit="$(reconcile mem "$mem_warn" "$mem_crit" "$mem_crit_set")"
disk_crit="$(reconcile disk "$disk_warn" "$disk_crit" "$disk_crit_set")"

for tool in awk df ps date; do
  command -v "$tool" >/dev/null 2>&1 || die "required command not found: $tool"
done
[[ -r /proc/stat && -r /proc/meminfo && -r /proc/loadavg ]] || die "/proc is not available (Linux only)"

# --- collectors -------------------------------------------------------------------
# CPU usage: /proc/stat holds counters since boot, so usage "right now" is the
# difference between two samples. Busy = everything except idle and iowait.
read_cpu_counters() { # prints "<busy> <total>"
  awk '/^cpu / { idle = $5 + $6; total = 0; for (i = 2; i <= 9; i++) total += $i; print total - idle, total; exit }' /proc/stat
}

collect_cpu() {
  local busy1 total1 busy2 total2
  read -r busy1 total1 < <(read_cpu_counters)
  sleep "$interval"
  read -r busy2 total2 < <(read_cpu_counters)
  awk -v b="$((busy2 - busy1))" -v t="$((total2 - total1))" 'BEGIN { if (t <= 0) print "0.0"; else printf "%.1f", 100 * b / t }'
}

# Memory usage: MemAvailable is the kernel's own estimate of what new
# workloads can still get, so page cache does not count as "used".
collect_memory() { # prints "<used_pct> <used_mb> <total_mb>"
  awk '
    /^MemTotal:/     { total = $2 }
    /^MemAvailable:/ { avail = $2 }
    END {
      if (total <= 0) exit 1
      printf "%.1f %d %d\n", 100 * (total - avail) / total, (total - avail) / 1024, total / 1024
    }' /proc/meminfo
}

# Disk usage of every mounted filesystem, one line each:
#   <use_pct>|<used_mb>|<size_mb>|<fstype>|<mountpoint>
collect_disks() {
  local -a args=(-P -T -k)
  local fs
  for fs in "${EXCLUDED_FS_TYPES[@]}"; do
    args+=(-x "$fs")
  done
  # df exits non-zero when one mount is unreadable (a stale NFS mount, a
  # FUSE mount of another user) but still reports the others; keep going.
  { df "${args[@]}" 2>/dev/null || true; } | awk '
    NR > 1 && $3 > 0 {
      mount = $7
      for (i = 8; i <= NF; i++) mount = mount " " $i
      pct = $6; sub(/%/, "", pct)
      printf "%d|%d|%d|%s|%s\n", pct, $4 / 1024, $3 / 1024, $2, mount
    }'
}

# Top five processes by resident memory, one line each:
#   <pid>|<user>|<mem_pct>|<rss_mb>|<command>
collect_top_processes() {
  # awk reads all of ps's output; `head` would close the pipe early and fail
  # the pipeline under `set -o pipefail`.
  ps -eo pid=,user=,pmem=,rss=,comm= --sort=-rss | awk '
    NR <= 5 {
      cmd = $5
      for (i = 6; i <= NF; i++) cmd = cmd " " $i
      printf "%d|%s|%.1f|%d|%s\n", $1, $2, $3, $4 / 1024, cmd
    }'
}

json_escape() { # escapes a string for use inside a JSON string literal
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\t'/\\t}"
  s="${s//$'\r'/\\r}"
  # Drop any remaining control characters rather than emit invalid JSON.
  printf '%s' "${s//[$'\001'-$'\037']/}"
}

# is_above <value> <threshold> : true when value > threshold (decimals allowed)
is_above() { awk -v v="$1" -v t="$2" 'BEGIN { exit !(v > t) }'; }

# --- collect ----------------------------------------------------------------------
timestamp="$(date +%Y-%m-%dT%H:%M:%S%z)"
host="$(hostname 2>/dev/null || cat /proc/sys/kernel/hostname)"
cores="$(grep -c '^processor' /proc/cpuinfo 2>/dev/null || echo 1)"
read -r load1 load5 load15 _ </proc/loadavg
cpu_pct="$(collect_cpu)"
read -r mem_pct mem_used_mb mem_total_mb < <(collect_memory)
mapfile -t disks < <(collect_disks)
mapfile -t processes < <(collect_top_processes)

# --- evaluate ---------------------------------------------------------------------
status="$EXIT_OK"
alerts=()

evaluate() { # label value warn crit
  if is_above "$2" "$4"; then
    alerts+=("[CRITICAL] $1 is $2% (critical threshold $4%)")
    status="$EXIT_CRITICAL"
  elif is_above "$2" "$3"; then
    alerts+=("[WARNING] $1 is $2% (warning threshold $3%)")
    ((status >= EXIT_WARNING)) || status="$EXIT_WARNING"
  fi
}

evaluate "CPU usage" "$cpu_pct" "$cpu_warn" "$cpu_crit"
evaluate "memory usage" "$mem_pct" "$mem_warn" "$mem_crit"
for line in "${disks[@]}"; do
  IFS='|' read -r pct _ _ _ mount <<<"$line"
  evaluate "disk usage on $mount" "$pct" "$disk_warn" "$disk_crit"
done

case "$status" in
  "$EXIT_OK") status_name="HEALTHY" ;;
  "$EXIT_WARNING") status_name="WARNING" ;;
  *) status_name="CRITICAL" ;;
esac

# --- render -----------------------------------------------------------------------
render_text() {
  local line pct used size fstype mount pid user pmem rss cmd
  printf '===== %s host=%s status=%s =====\n' "$timestamp" "$host" "$status_name"
  printf 'CPU usage:     %s%% (warn %s%%, critical %s%%)\n' "$cpu_pct" "$cpu_warn" "$cpu_crit"
  printf 'Memory usage:  %s%% (%s MB of %s MB; warn %s%%, critical %s%%)\n' \
    "$mem_pct" "$mem_used_mb" "$mem_total_mb" "$mem_warn" "$mem_crit"
  printf 'Load average:  %s %s %s (1, 5, 15 min; %s CPU cores)\n' "$load1" "$load5" "$load15" "$cores"
  printf 'Disk usage (warn %s%%, critical %s%%):\n' "$disk_warn" "$disk_crit"
  for line in "${disks[@]}"; do
    IFS='|' read -r pct used size fstype mount <<<"$line"
    printf '  %3s%%  %8s MB of %8s MB  %-8s %s\n' "$pct" "$used" "$size" "$fstype" "$mount"
  done
  printf 'Top 5 processes by memory:\n'
  printf '  %7s  %-12s %5s  %8s  %s\n' PID USER MEM% RSS_MB COMMAND
  for line in "${processes[@]}"; do
    IFS='|' read -r pid user pmem rss cmd <<<"$line"
    printf '  %7s  %-12s %5s  %8s  %s\n' "$pid" "$user" "$pmem" "$rss" "$cmd"
  done
  for line in "${alerts[@]}"; do
    printf '%s\n' "$line"
  done
}

render_json() {
  local line pct used size fstype mount pid user pmem rss cmd sep
  printf '{"timestamp":"%s","host":"%s","status":"%s","exit_code":%s' \
    "$timestamp" "$(json_escape "$host")" "$status_name" "$status"
  printf ',"cpu":{"usage_percent":%s,"warning":%s,"critical":%s}' "$cpu_pct" "$cpu_warn" "$cpu_crit"
  printf ',"memory":{"usage_percent":%s,"used_mb":%s,"total_mb":%s,"warning":%s,"critical":%s}' \
    "$mem_pct" "$mem_used_mb" "$mem_total_mb" "$mem_warn" "$mem_crit"
  printf ',"load":{"1m":%s,"5m":%s,"15m":%s,"cpu_cores":%s}' "$load1" "$load5" "$load15" "$cores"
  printf ',"disk":{"warning":%s,"critical":%s,"filesystems":[' "$disk_warn" "$disk_crit"
  sep=""
  for line in "${disks[@]}"; do
    IFS='|' read -r pct used size fstype mount <<<"$line"
    printf '%s{"mount":"%s","fstype":"%s","usage_percent":%s,"used_mb":%s,"size_mb":%s}' \
      "$sep" "$(json_escape "$mount")" "$(json_escape "$fstype")" "$pct" "$used" "$size"
    sep=","
  done
  printf ']},"top_processes":['
  sep=""
  for line in "${processes[@]}"; do
    IFS='|' read -r pid user pmem rss cmd <<<"$line"
    printf '%s{"pid":%s,"user":"%s","memory_percent":%s,"rss_mb":%s,"command":"%s"}' \
      "$sep" "$pid" "$(json_escape "$user")" "$pmem" "$rss" "$(json_escape "$cmd")"
    sep=","
  done
  printf '],"alerts":['
  sep=""
  for line in "${alerts[@]}"; do
    printf '%s"%s"' "$sep" "$(json_escape "$line")"
    sep=","
  done
  printf ']}\n'
}

if [[ "$json" == true ]]; then
  entry="$(render_json)"
else
  entry="$(render_text)"
fi

# --- log, with rotation -------------------------------------------------------------
# health_log.txt -> health_log.txt.1 -> ... -> health_log.txt.<keep>; the
# oldest file is dropped. Done before appending, so one entry is never
# split across two files.
rotate_log() {
  local size_kb i
  [[ -f "$log_file" ]] || return 0
  size_kb=$(($(wc -c <"$log_file") / 1024))
  ((size_kb >= max_size_kb)) || return 0
  if ((keep == 0)); then
    : >"$log_file"
    return 0
  fi
  rm -f -- "${log_file}.${keep}"
  for ((i = keep - 1; i >= 1; i--)); do
    if [[ -f "${log_file}.${i}" ]]; then
      mv -f -- "${log_file}.${i}" "${log_file}.$((i + 1))"
    fi
  done
  mv -f -- "$log_file" "${log_file}.1"
}

write_log() {
  rotate_log
  printf '%s\n' "$entry" >>"$log_file"
}

# Two runs at once (cron overlapping a manual run) must not rotate or append
# at the same moment. flock is used when it is installed; the lock is held on
# a separate <log file>.lock so that rotation can rename the log itself.
log_written=true
log_dir="$(dirname -- "$log_file")"
if [[ ! -d "$log_dir" ]] && ! mkdir -p -- "$log_dir" 2>/dev/null; then
  log_written=false
elif command -v flock >/dev/null 2>&1; then
  ( flock -w 10 9 && write_log ) 9>>"${log_file}.lock" 2>/dev/null || log_written=false
else
  write_log 2>/dev/null || log_written=false
fi

# --- report -----------------------------------------------------------------------
if [[ "$quiet" == true ]]; then
  for line in "${alerts[@]}"; do
    printf '%s\n' "$line"
  done
else
  printf '%s\n' "$entry"
fi

# --- optional chat alert ------------------------------------------------------------
# "text" is the field Slack reads and "content" the one Discord reads; each
# ignores the other, so one payload works for both.
send_webhook() {
  local message payload
  message="$(printf '%s on %s\n' "$status_name" "$host"; printf '%s\n' "${alerts[@]}")"
  message="$(json_escape "$message")"
  payload="{\"text\":\"${message}\",\"content\":\"${message}\"}"
  # The URL is passed through a config read from stdin so that it does not
  # show up in the process list.
  curl --silent --show-error --fail --max-time 10 --retry 2 \
    -H 'Content-Type: application/json' --data "$payload" --config - \
    >/dev/null <<<"url = \"${webhook_url}\""
}

if [[ -n "$webhook_url" && "$status" -ne "$EXIT_OK" ]]; then
  if ! command -v curl >/dev/null 2>&1; then
    echo "system_health.sh: HEALTH_WEBHOOK_URL is set but curl is not installed" >&2
  elif ! send_webhook; then
    # A failed notification must not hide the health result.
    echo "system_health.sh: could not deliver the webhook alert" >&2
  fi
fi

if [[ "$log_written" == false ]]; then
  # The check ran but its result could not be recorded: report that as
  # "unknown" unless the host is already in a worse state.
  echo "system_health.sh: could not write to ${log_file}" >&2
  ((status >= EXIT_WARNING)) || status="$EXIT_UNKNOWN"
fi

exit "$status"
