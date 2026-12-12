#!/usr/bin/env bash
# Host health report for Linux servers. Run with --help for options.
set -euo pipefail

DISK_WARN=80
CPU_WARN=90
MEM_WARN=85
CRITICAL=95
LOG=health_log.txt
MAX_SIZE=$((5 * 1024 * 1024))
KEEP=5
JSON=false
PROC=${HEALTH_PROC:-/proc}
SAMPLE=${HEALTH_SAMPLE_SECONDS:-1}

usage() {
  cat <<USAGE
Usage: system_health.sh [options]
  --disk N        warn when a filesystem is over N% full (default $DISK_WARN)
  --cpu N         warn when CPU usage is over N% (default $CPU_WARN)
  --mem N         warn when memory usage is over N% (default $MEM_WARN)
  --critical N    anything over N% is critical (default $CRITICAL)
  --log FILE      file to append to (default ./$LOG)
  --max-size N    rotate the log above N bytes (default $MAX_SIZE)
  --keep N        rotated logs to keep (default $KEEP)
  --json          write one JSON object per run
  -h, --help      show this help
Exit codes: 0 healthy, 1 warning, 2 critical, 3 usage or runtime error.
USAGE
}

die() {
  echo "system_health.sh: $*" >&2
  exit 3
}
trap 'die "failed at line $LINENO"' ERR

number() { [[ ${2:-} =~ ^[0-9]+$ ]] || die "$1 needs a whole number"; }

while (($#)); do
  case $1 in
    --disk) number "$@"; DISK_WARN=$2; shift 2 ;;
    --cpu) number "$@"; CPU_WARN=$2; shift 2 ;;
    --mem) number "$@"; MEM_WARN=$2; shift 2 ;;
    --critical) number "$@"; CRITICAL=$2; shift 2 ;;
    --max-size) number "$@"; MAX_SIZE=$2; shift 2 ;;
    --keep) number "$@"; KEEP=$2; shift 2 ;;
    --log) [[ -n ${2:-} ]] || die "--log needs a file"; LOG=$2; shift 2 ;;
    --json) JSON=true; shift ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "unknown option: $1" ;;
  esac
done

# Prints "busy total" jiffies from the aggregate cpu line.
cpu_sample() {
  awk '$1 == "cpu" { total = 0; for (i = 2; i <= 9; i++) total += $i; print total - $5 - $6, total }' "$PROC/stat"
}

read -r busy1 total1 <<<"$(cpu_sample)"
sleep "$SAMPLE"
read -r busy2 total2 <<<"$(cpu_sample)"
cpu=$((total2 > total1 ? 100 * (busy2 - busy1) / (total2 - total1) : 0))
mem=$(awk '/^MemTotal:/ { t = $2 } /^MemAvailable:/ { a = $2 } END { printf "%d", 100 * (t - a) / t }' "$PROC/meminfo")
read -r load1 load5 load15 _ <"$PROC/loadavg"

# "percent mountpoint" per real filesystem. df exits non-zero for unreadable mounts but still lists the rest.
disks=$({ df -PT -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null || true; } |
  awk 'NR > 1 && $6 ~ /%$/ { pct = $6; sub(/%/, "", pct); $1 = $2 = $3 = $4 = $5 = $6 = ""; sub(/^ +/, ""); print pct, $0 }')
[[ -n $disks ]] || die "df returned no filesystems"
# "pid rss_kb mem% command" for the five largest.
processes=$(ps -eo pid,rss,pmem,comm --sort=-rss | awk 'NR > 1 && NR <= 6')

code=0
warnings=()
check() { # check <label> <value> <warn-threshold>
  local level=0
  if (($2 > CRITICAL)); then
    level=2
  elif (($2 > $3)); then
    level=1
  else
    return 0
  fi
  warnings+=("$1 is at $2% (threshold $3%, critical $CRITICAL%)")
  if ((level > code)); then code=$level; fi
}

check cpu "$cpu" "$CPU_WARN"
check memory "$mem" "$MEM_WARN"
while read -r pct mount; do
  check "disk $mount" "$pct" "$DISK_WARN"
done <<<"$disks"

status=(healthy warning critical)
now=$(date -u +%Y-%m-%dT%H:%M:%SZ)

json_string() {
  local s=${1//\\/\\\\}
  s=${s//\"/\\\"}
  printf '"%s"' "${s//[$'\t\r\n']/ }"
}

report_json() {
  local sep="" pct mount pid rss pmem comm w
  printf '{"timestamp":"%s","host":%s,"status":"%s",' "$now" "$(json_string "$(uname -n)")" "${status[code]}"
  printf '"cpu_percent":%d,"memory_percent":%d,"load":[%s,%s,%s],"disks":[' "$cpu" "$mem" "$load1" "$load5" "$load15"
  while read -r pct mount; do
    printf '%s{"mount":%s,"used_percent":%d}' "$sep" "$(json_string "$mount")" "$pct"
    sep=,
  done <<<"$disks"
  printf '],"top_processes":['
  sep=""
  while read -r pid rss pmem comm; do
    printf '%s{"pid":%d,"rss_kb":%d,"mem_percent":%s,"command":%s}' "$sep" "$pid" "$rss" "$pmem" "$(json_string "$comm")"
    sep=,
  done <<<"$processes"
  printf '],"warnings":['
  sep=""
  for w in ${warnings[@]+"${warnings[@]}"}; do
    printf '%s%s' "$sep" "$(json_string "$w")"
    sep=,
  done
  printf ']}\n'
}

report_text() {
  local pct mount w
  echo "=== $now $(uname -n): ${status[code]} ==="
  echo "CPU: $cpu%  Memory: $mem%  Load: $load1 $load5 $load15"
  echo "Disks:"
  while read -r pct mount; do
    echo "  $mount $pct%"
  done <<<"$disks"
  echo "Top processes by memory (pid rss_kb mem% command):"
  awk '{ $1 = $1; print "  " $0 }' <<<"$processes"
  for w in ${warnings[@]+"${warnings[@]}"}; do
    echo "[WARNING] $w"
  done
}

rotate() {
  [[ -f $LOG ]] && (($(wc -c <"$LOG") >= MAX_SIZE)) || return 0
  local i
  for ((i = KEEP - 1; i >= 1; i--)); do
    if [[ -f $LOG.$i ]]; then mv -f "$LOG.$i" "$LOG.$((i + 1))"; fi
  done
  if ((KEEP > 0)); then mv -f "$LOG" "$LOG.1"; else rm -f "$LOG"; fi
}

if $JSON; then
  report=$(report_json)
  # stdout stays pure JSON, so warnings are repeated on stderr for people and cron mail.
  for w in ${warnings[@]+"${warnings[@]}"}; do
    echo "[WARNING] $w" >&2
  done
else
  report=$(report_text)
fi

mkdir -p "$(dirname "$LOG")"
rotate
printf '%s\n' "$report" >>"$LOG"
printf '%s\n' "$report"
exit "$code"
