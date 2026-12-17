#!/bin/sh
# HOS ServerVM PRE / R03 / R04 v1. Android load is controlled manually.
# No configuration changes. Only child tasks inherit the requested affinity.
set -eu
umask 077
export LC_ALL=C
export PATH="/debug/usr/bin:$PATH"
cpu=${1:-3}
case "$cpu" in 0|1|2|3|4|5) ;; *) echo 'Usage: sh hos_aba.sh [0-5]' >&2; exit 2;; esac
[ "$#" -le 1 ] || exit 2
lat=${LAT_MEM_RD:-lat_mem_rd}
for tool in "$lat" awk taskset date mkdir cat; do
    command -v "$tool" >/dev/null 2>&1 || { echo "Missing $tool" >&2; exit 2; }
done
mask=$(printf '%x' "$((1 << cpu))")
probe() {
    taskset "$@" awk '/^Cpus_allowed_list:/ {print $2}' /proc/self/status
}
if got=$(probe -c "$cpu" 2>/dev/null) && [ "$got" = "$cpu" ]; then
    method=list
elif got=$(probe "$mask" 2>/dev/null) && [ "$got" = "$cpu" ]; then
    method=mask
else
    echo "Cannot verify binding on guest CPU $cpu. No benchmark started." >&2
    exit 2
fi
run_pinned() {
    if [ "$method" = list ]; then taskset -c "$cpu" "$@"
    else taskset "$mask" "$@"
    fi
}
out=${OUT_DIR:-"./hos_aba_cpu${cpu}_$(date +%Y%m%d_%H%M%S)_$$"}
case "$out" in /*|./*|../*) ;; *) out="./$out";; esac
mkdir "$out" || { echo 'Use a new output directory.' >&2; exit 2; }
echo "Output: $out"
echo "guest_cpu=$cpu binding=$method lat=$(command -v "$lat") 128 128 4096" > "$out/info.txt"
echo 'PRE idle / R03 original Android load / R04 recovery. States confirmed by operator.' >> "$out/info.txt"
{
    if command -v uname >/dev/null 2>&1; then uname -r || :; fi
    if command -v sha256sum >/dev/null 2>&1; then sha256sum "$(command -v "$lat")" || :; fi
    if [ -r /sys/kernel/mm/transparent_hugepage/enabled ]; then
        cat /sys/kernel/mm/transparent_hugepage/enabled || :
    fi
} > "$out/environment.txt" 2>>"$out/errors.txt"
echo "stage,exit_code,log" > "$out/runs.csv"
snap() {
    for item in stat interrupts softirqs uptime; do
        if ! cat "/proc/$item" > "$out/$1.$item" 2>>"$out/errors.txt"; then
            echo "Cannot read $item" >> "$out/errors.txt"
        fi
    done
    {
        date
        for file in /sys/devices/system/cpu/cpufreq/policy*/scaling_cur_freq \
                    /sys/devices/system/cpu/cpufreq/policy*/cpuinfo_cur_freq \
                    /sys/class/thermal/thermal_zone*/temp; do
            if [ -r "$file" ]; then
                IFS= read -r val 2>>"$out/errors.txt" < "$file" || val=NA
                echo "$file $val"
            fi
        done
    } > "$out/$1.platform"
}
echo 'Keep Android idle for warmup and PRE. No added load yet.'
for phase in warmup PRE R03 R04; do
    if [ "$phase" != warmup ]; then
        case "$phase" in
            PRE) echo 'PRE: Android online and idle.' ;;
            R03) echo 'R03: Start original ./thrash on Android now. Wait until stable. Keep it running through R03.' ;;
            R04) echo 'R04: Stop Android thrash. Wait for recovery. Confirm R03 was fully covered. If invalid, enter n.' ;;
        esac
        echo 'Optional HOS before snapshot. Enter y when ready, anything else to stop.'
        if ! read -r ans || [ "$ans" != y ]; then echo "Stopped. See $out"; exit 1; fi
    fi
    echo "Starting $phase on guest CPU $cpu"
    snap "$phase.before"
    rc=0
    run_pinned sh -c '
        actual=$(awk "/^Cpus_allowed_list:/ {print \$2}" /proc/self/status)
        echo "$actual" > "$3"
        [ "$actual" = "$1" ] || exit 125
        exec "$2" 128 128 4096
    ' sh "$cpu" "$lat" "$out/$phase.cpu" > "$out/$phase.log" 2>&1 || rc=$?
    snap "$phase.after"
    echo "$phase,$rc,$phase.log" >> "$out/runs.csv"
    if [ "$rc" -ne 0 ]; then
        echo "$phase failed, rc=$rc. Stop any Android load manually. See $out/$phase.log" >&2
        exit "$rc"
    fi
    if [ "$phase" != warmup ]; then echo "$phase complete. Take HOS after snapshot."; fi
done

if ! awk '
function fail(msg) { print "Invalid data: " FILENAME " " msg; bad=1 }
BEGIN {
    number="^[+]?[0-9]*[.]?[0-9]+([eE][-+]?[0-9]+)?$"
    split("0.03125 4 6 16 24 32 48 64 96 128 0",p," ")
}
FNR==1 { f++; s=0 }
{
    sub(/\r$/,"")
    if ($0 ~ /^[[:space:]]*$/) next
    if ($0 ~ /^[[:space:]]*"?stride[[:space:]]*=/) {
        sub(/^[[:space:]]*"?stride[[:space:]]*=[[:space:]]*/,"")
        sub(/[[:space:]]*"?[[:space:]]*$/,"")
        if ($0 !~ /^(128|4096)$/) {fail("bad stride"); next}
        s=$0+0
        if (++headers[f,s]!=1) fail("repeated stride")
        next
    }
    if (!s || NF!=2 || $1 !~ number || $2 !~ number) {fail("unexpected line"); next}
    m=$1+0; v=$2+0
    if (m<=0 || m>128 || v<=0 || ++seen[f,s,m]!=1) {fail("bad or repeated size/value"); next}
    if (f>1 && !seen[1,s,m]) fail("different grids")
    points[f,s]++
    a[f,s,m]=v
    if (m==16 || m==24 || m==32 || m==48 || m==64 || m==96 || m==128) {
        a[f,s,0]+=v/7; count[f,s]++
    }
}
END {
    if (f!=3) fail("need three complete scans")
    for (s=128;s<=4096;s*=32) {
        for (i=1;i<=3;i++) {
            if (points[i,s]!=(s==128?35:31)) fail("unexpected grid size")
            if (!seen[i,s,1] || count[i,s]!=7) fail("missing 1 MiB or required large sizes")
            for (j=1;j<=11;j++) if (a[i,s,p[j]+0]<=0) fail("missing reference point")
        }
    }
    if (bad) exit 1
    print "stride_B  MiB        PRE_ns     R03_ns     R04_ns   B_vs_PRE   B_vs_R04  R04_vs_PRE"
    for (s=128;s<=4096;s*=32) for (j=1;j<=11;j++) {
        m=p[j]+0; x=a[1,s,m]; y=a[2,s,m]; z=a[3,s,m]
        printf "%8d  %-7s %9.5f  %9.5f  %9.5f  %+8.3f%%  %+8.3f%%  %+9.3f%%\n",s,(m==0?"16-128":m),x,y,z,100*(y-x)/x,100*(y-z)/z,100*(z-x)/x
    }
}' "$out/PRE.log" "$out/R03.log" "$out/R04.log" > "$out/compare.txt"; then
    echo "Cannot compare. Inspect $out/compare.txt and all raw logs." >&2
    exit 1
fi
{
    cat "$out/info.txt" "$out/runs.csv" "$out/compare.txt"
    echo '16-128 = mean of 16,24,32,48,64,96,128 MiB. B = R03. Check PRE vs R04 first.'
} > "$out/summary.txt"
cat "$out/summary.txt"
echo "Save the whole directory: $out"
