#!/bin/sh
# HOS guest preflight v1. Use "sh hos_env.sh" from a writable directory.
# No load generators, affinity writes, register writes or system tuning.
set -eu
umask 077
export LC_ALL=C
export PATH="/debug/usr/bin:$PATH"
role=${1:-server}
case "$role" in server|android) ;; *) echo "Usage: sh hos_env.sh [server|android] [seconds_per_window]" >&2; exit 2;; esac
secs=${2:-5}
case "$secs" in [1-9]|[1-5][0-9]|60) ;; *) echo 'Use 1..60 seconds per window.' >&2; exit 2;; esac
[ "$#" -le 2 ] || { echo 'Too many arguments' >&2; exit 2; }
for util in cat mkdir sleep date uname; do
    command -v "$util" >/dev/null 2>&1 || { echo "Missing $util" >&2; exit 2; }
done
proc=/proc
sys=/sys
cpu="$sys/devices/system/cpu"
out=${OUT_DIR:-"./hos_env_${role}_$(date +%Y%m%d_%H%M%S)_$$"}
case "$out" in /*|./*|../*) ;; *) out="./$out";; esac
mkdir "$out" || { echo "Use a fresh OUT_DIR in a writable directory." >&2; exit 2; }
echo "Collecting $role guest, 2 x ${secs}s. Output: $out"
exec 2>"$out/errors.txt"
trap 'echo "Interrupted. Incomplete data in $out"; exit 130' HUP INT TERM

# Read a single sysfs/proc line. Some guest kernels hide or deny these files.
one() {
    if [ -r "$1" ] && IFS= read -r value < "$1" && [ -n "$value" ]; then
        printf '%s' "$value"
    else
        printf 'NA'
    fi
}
allowed() {
    if [ -r "$1" ]; then
        while read -r key val; do
            case "$key" in Cpus_allowed_list:) printf '%s' "$val"; return;; esac
        done < "$1"
    fi
    printf 'NA'
}
dump() {
    if [ ! -r "$1" ] || ! cat "$1" > "$2" || [ ! -s "$2" ]; then
        echo "NA $1" >&2
        echo NA > "$2"
    fi
}
tool() {
    if command -v "$1" 2>/dev/null; then return; fi
    if [ -x "./$1" ] && [ -f "./$1" ]; then echo "./$1"; else echo NA; fi
}
{
    printf 'HOS guest preflight v1  %s  %s  %s\n' "$role" "$(uname -srm)" "$(date '+%Y-%m-%d %H:%M:%S %z')"
    echo "online=$(one "$cpu/online")  allowed=$(allowed "$proc/$$/status")  possible=$(one "$cpu/possible")"
    pages=$(getconf PAGESIZE 2>/dev/null || :)
    echo "page_bytes=${pages:-NA}  THP=$(one "$sys/kernel/mm/transparent_hugepage/enabled")"
    echo "taskset=$(tool taskset)  awk=$(tool awk)  lat_mem_rd=$(tool lat_mem_rd)"
    echo "stress-ng=$(tool stress-ng)  thrash=$(tool thrash)  perf=$(tool perf)  pmud=$(tool pmud)"
    if [ -r ./latmem_slc.sh ]; then echo 'latmem_slc.sh=present in cwd'; else echo 'latmem_slc.sh=not in cwd'; fi
} > "$out/info.txt"
{
    for d in "$cpu"/cpu[0-9]*; do
        [ -d "$d/topology" ] || continue
        printf '%s cluster=%s core=%s siblings=%s cluster_cpus=%s\n' "${d##*/}" \
            "$(one "$d/topology/cluster_id")" "$(one "$d/topology/core_id")" \
            "$(one "$d/topology/thread_siblings_list")" "$(one "$d/topology/cluster_cpus_list")"
    done
    echo "isolated=$(one "$cpu/isolated")"
} > "$out/topology.txt"

# Do no process enumeration inside the timing windows.
sample() {
    tag=$1
    one "$proc/uptime" > "$out/$tag.uptime"
    echo >> "$out/$tag.uptime"
    dump "$proc/stat" "$out/$tag.stat"
    dump "$proc/interrupts" "$out/$tag.irq"
    dump "$proc/softirqs" "$out/$tag.soft"
    echo "$(one "$cpu/online") $(allowed "$proc/$$/status")" > "$out/$tag.cpus"
    {
        for d in "$cpu"/cpufreq/policy[0-9]*; do
            [ -d "$d" ] || continue
            printf '%s cpus=%s governor=%s scaling_cur_kHz=%s feedback_kHz=%s min=%s max=%s\n' \
                "${d##*/}" "$(one "$d/related_cpus")" "$(one "$d/scaling_governor")" \
                "$(one "$d/scaling_cur_freq")" "$(one "$d/cpuinfo_cur_freq")" \
                "$(one "$d/scaling_min_freq")" "$(one "$d/scaling_max_freq")"
        done
        for d in "$sys"/class/thermal/thermal_zone[0-9]*; do
            [ -d "$d" ] || continue
            printf '%s type=%s temp_raw=%s\n' "${d##*/}" "$(one "$d/type")" "$(one "$d/temp")"
        done
    } > "$out/$tag.platform"
}
sample t0
sleep "$secs"
sample t1
sleep "$secs"
sample t2

# Only matching visible process names, never argv or environment variables.
{
    visible=0
    for dir in "$proc"/[0-9]*; do
        [ -r "$dir/comm" ] && IFS= read -r comm < "$dir/comm" || continue
        visible=$((visible+1))
        case "$comm" in
            *thrash*|stress-ng*|lat_mem_rd*|*dsm*|*DSM*|*ioreq*|*ccm*|*virtio*|pmud*)
                echo "pid=${dir##*/} comm=$comm allowed=$(allowed "$dir/status")";;
        esac
    done
    echo "Visible process leaders checked: $visible"
} > "$out/processes.txt"

# Match CPU labels (including sparse IDs). Use elapsed uptime, not requested sleep.
# Do not turn inaccessible, incomplete, reset or hotplugged counters into zeros.
mode=raw
if command -v awk >/dev/null 2>&1; then
    if awk '
function addcpu(id) {
    if (!(id in known)) { known[id]=1; ids[++nc]=id }
}
function permitted(id,list,  n,j,p,z) {
    if (list=="" || list=="NA") return "NA"
    n=split(list,p,",")
    for (j=1;j<=n;j++) {
        split(p[j],z,"-")
        if (id+0==z[1]+0 || (z[2]!="" && id+0>=z[1]+0 && id+0<=z[2]+0)) return "yes"
    }
    return "no"
}
function busy(t,c,   j,d,all,b) {
    if (!statok[t,c] || !statok[t-1,c]) return "NA"
    for (j=2;j<=9;j++) {
        d=ticks[t,c,j]-ticks[t-1,c,j]
        if (d<0) return "NA"
        all+=d
        if (j==2 || j==3 || j==4 || j==7 || j==8) b+=d
    }
    if (all<=0) return "NA"
    return sprintf("%.1f",100*b/all)
}
function rate(t,c,k,   j,r,v,total) {
    if (!present[t,c,k] || !present[t-1,c,k] || !nr[t,k] ||
        nr[t,k]!=nr[t-1,k] || malformed[t,k] || malformed[t-1,k] || elapsed[t]<=0) return "NA"
    for (j=1;j<=nr[t,k];j++) {
        r=labels[t,k,j]
        if (!((t-1) SUBSEP k SUBSEP r SUBSEP c in cnt)) return "NA"
        v=cnt[t,k,r,c]-cnt[t-1,k,r,c]
        if (v<0) return "NA"
        total+=v
    }
    return sprintf("%.1f",total/elapsed[t])
}
FNR==1 {
    m=split(FILENAME,tmp,"/")
    split(tmp[m],a,/[.]/)
    t=substr(a[1],2)+0; k=a[2]
}
k=="cpus" { state[t]=$0; allowed[t]=$2; next }
k=="uptime" { if ($1 ~ /^[0-9]+([.][0-9]+)?$/) up[t]=$1+0; next }
k=="stat" && $1 ~ /^cpu[0-9]+$/ {
    c=substr($1,4)+0; addcpu(c)
    statok[t,c]=(NF>=9)
    for (j=2;j<=9;j++) {
        if ($j !~ /^[0-9]+$/) statok[t,c]=0
        ticks[t,c,j]=$j+0
    }
    next
}
k=="irq" || k=="soft" {
    if (FNR==1) {
        for (j=1;j<=NF;j++) {
            if ($j !~ /^CPU[0-9]+$/) {malformed[t,k]=1; next}
            c=substr($j,4)+0
            if (present[t,c,k]) malformed[t,k]=1
            col[t,k,j]=c; present[t,c,k]=1; addcpu(c)
        }
        width[t,k]=NF; next
    }
    if ($1 !~ /:$/ || $1 ~ /^(Err|ERR|MIS|BAD):$/) next
    n=width[t,k]
    if (!n || NF<n+1 || duplicate[t,k,$1]++) {malformed[t,k]=1; next}
    r=$1; labels[t,k,++nr[t,k]]=r
    for (j=1;j<=n;j++) {
        if ($(j+1) !~ /^[0-9]+$/) malformed[t,k]=1
        cnt[t,k,r,col[t,k,j]]=$(j+1)+0
    }
}
END {
    if (state[0]!=state[1] || state[1]!=state[2]) {
        print "CPU set changed during sampling. Retry with a stable CPU set."; exit 3
    }
    if (!nc) { print "No visible per-CPU data. See errors.txt."; exit 3 }
    for (t=1;t<=2;t++) {
        if ((t in up) && ((t-1) in up)) elapsed[t]=up[t]-up[t-1]
    }
    printf "Intervals (s)  %s / %s\n",(elapsed[1]>0?elapsed[1]:"NA"),(elapsed[2]>0?elapsed[2]:"NA")
    print "CPU  allow   busy1%  busy2%    irq1/s   irq2/s   soft1/s  soft2/s"
    for (j=1;j<=nc;j++) {
        c=ids[j]
        printf "%3d  %5s  %7s %7s  %8s %8s  %8s %8s\n",c,permitted(c,allowed[0]), \
            busy(1,c),busy(2,c),rate(1,c,"irq"),rate(2,c,"irq"),rate(1,c,"soft"),rate(2,c,"soft")
    }
}' "$out"/t[012].* > "$out/windows.txt"; then
        mode=table
    else
        echo "CPU table unavailable. See raw files." >> "$out/windows.txt"
    fi
else
    echo "awk unavailable. Raw snapshots saved." > "$out/windows.txt"
fi

{
    cat "$out/info.txt"
    cat "$out/windows.txt"
    echo "NA = unavailable, invalid or changed counters. CPU numbers are guest-local."
    echo "Final visible cpufreq policies (kHz)"
    found=0
    while IFS= read -r line; do
        case "$line" in policy*) echo "$line"; found=1;; esac
    done < "$out/t2.platform"
    if [ "$found" -eq 0 ]; then echo NA; fi
    echo "Related process names (visible leaders only)"
    n=0
    while IFS= read -r line; do
        case "$line" in
            pid=*) n=$((n+1)); if [ "$n" -le 8 ]; then printf '%s\n' "$line"; fi;;
            *) echo "$line";;
        esac
    done < "$out/processes.txt"
    echo "Matching leaders: $n. Details: processes.txt"
    if [ -s "$out/errors.txt" ]; then echo 'Some inputs unavailable. See errors.txt.'; fi
    echo "Output mode: $mode"
} > "$out/summary.txt"
cat "$out/summary.txt"
echo "Saved: $out/summary.txt"
if [ "$role" = server ]; then
    echo "Separate HOS console: vcpu list / hos cpu stats / hos irq count"
fi
