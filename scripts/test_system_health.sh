#!/usr/bin/env bash
# Self-check for system_health.sh with a fake /proc, df and ps.
set -euo pipefail

dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
mkdir "$dir/bin" "$dir/proc"
script="$(dirname "$0")/system_health.sh"

echo 'cpu  100 0 100 800 0 0 0 0 0 0' > "$dir/proc/stat"
echo '0.10 0.20 0.30 1/100 42' > "$dir/proc/loadavg"
printf 'MemTotal: 1000 kB\nMemAvailable: 600 kB\n' > "$dir/proc/meminfo"

cat > "$dir/bin/df" <<'STUB'
#!/usr/bin/env bash
echo 'Filesystem Type 1024-blocks Used Available Capacity Mounted on'
echo "/dev/sda1 ext4 100 50 50 ${DISK:-50}% /"
echo '/dev/sdb1 ext4 100 10 90 10% /mnt/with "quote" space'
STUB
cat > "$dir/bin/ps" <<'STUB'
#!/usr/bin/env bash
echo '    PID   RSS %MEM COMMAND'
for i in 1 2 3 4 5 6 7; do echo "     $i  ${i}00  1.$i proc $i"; done
STUB
chmod +x "$dir/bin/"*
export PATH="$dir/bin:$PATH" HEALTH_PROC="$dir/proc" HEALTH_SAMPLE_SECONDS=0

fail() { echo "FAIL: $*" >&2; exit 1; }
expect() { # expect <exit-code> <args...>
  local want=$1 got=0
  shift
  out=$(bash "$script" --log "$dir/health_log.txt" "$@" 2>&1) || got=$?
  [[ $got == "$want" ]] || fail "args '$*': exit $got, wanted $want: $out"
}

expect 0
[[ $out == *'Memory: 40%'* && $out == *'/mnt/with "quote" space 10%'* ]] || fail "report: $out"
[[ $(grep -c ' proc ' <<<"$out") == 5 ]] || fail "top 5 processes: $out"
[[ $out != *'[WARNING]'* ]] || fail "unexpected warning"
grep -q 'Load: 0.10 0.20 0.30' "$dir/health_log.txt" || fail "nothing appended to the log"

DISK=85 expect 1
[[ $out == *'[WARNING] disk / is at 85%'* ]] || fail "disk warning: $out"
expect 1 --mem 30
DISK=96 expect 2
DISK=85 expect 0 --disk 90

: > "$dir/health_log.txt"
DISK=85 expect 1 --json
json=$(cat "$dir/health_log.txt")
[[ $(wc -l < "$dir/health_log.txt") == 1 ]] || fail "JSON must be one line per entry"
if command -v python3 >/dev/null; then
  python3 -c 'import json,sys; d=json.loads(sys.argv[1]); assert d["status"]=="warning" and d["disks"][1]["mount"]=="/mnt/with \"quote\" space" and len(d["top_processes"])==5' "$json"
fi

expect 0 --max-size 10 --keep 2
expect 0 --max-size 10 --keep 2
expect 0 --max-size 10 --keep 2
[[ -f $dir/health_log.txt.1 && -f $dir/health_log.txt.2 && ! -f $dir/health_log.txt.3 ]] || fail "rotation"

expect 3 --disk abc
expect 3 --nope
expect 0 --help

echo "system_health.sh: ok"
