#!/bin/sh
# Four scenarios, three repetitions each by default.
# Usage: sh latmem_slc.sh [all|no_slc_idle|no_slc_load|slc_idle|slc_load] [repeats]
# Optional: LAT_MEM_RD=/path/to/lat_mem_rd OUT_DIR=/new/result/directory
set -eu
export LC_ALL=C
export PATH="/debug/usr/bin:$PATH"
mode=${1:-all}
repeats=${2:-3}
case "$mode" in
    all) scenarios="no_slc_idle no_slc_load slc_idle slc_load"; stages=4;;
    no_slc_idle|no_slc_load|slc_idle|slc_load) scenarios=$mode; stages=1;;
    *) echo "Usage: sh $0 [all|no_slc_idle|no_slc_load|slc_idle|slc_load] [repeats]" >&2; exit 2;;
esac
case "$repeats" in ''|*[!0-9]*) echo "Repeats must be a positive integer." >&2; exit 2;; esac
[ "$repeats" -gt 0 ] && [ "$#" -le 2 ] || { echo "Invalid arguments." >&2; exit 2; }
lat=${LAT_MEM_RD:-lat_mem_rd}
command -v "$lat" >/dev/null 2>&1 || { echo "Cannot find lat_mem_rd; set LAT_MEM_RD=/path/to/lat_mem_rd" >&2; exit 2; }
command -v awk >/dev/null 2>&1 || { echo "awk is required." >&2; exit 2; }
root=${OUT_DIR:-"./latmem_suite_$(date +%Y%m%d_%H%M%S)_$$"}
case "$root" in /*|./*|../*) ;; *) root="./$root";; esac
mkdir "$root" || { echo "Output directory must be new: $root" >&2; exit 2; }
printf 'Output: %s\n' "$root"
{
    printf 'mode=%s\nscenarios=%s\nrepeats_per_scenario=%s\n' "$mode" "$scenarios" "$repeats"
    printf 'command=%s 128 128 4096\n' "$(command -v "$lat")"
    printf 'started=%s\n' "$(date)"
    printf 'groups: cache <=1 MiB; memory (1,128] MiB\n'
    printf 'ALL: pool all stride/size points with equal weight after repeat averaging\n'
    printf 'SLC and pressure states are operator-confirmed, not detected automatically.\n'
    uname -a
    if [ -r /proc/self/status ]; then
        awk '/^Cpus_allowed_list:/ {print "caller_" $0}' /proc/self/status
    fi
} > "$root/info.txt"

run_scenario() {
    label=$1
    out="$root/$label"
    mkdir "$out"
    printf 'confirmed_at=%s\nslc=%s\npressure=%s\n' "$(date)" "$slc" "$pressure" > "$out/state.txt"
    printf 'repeat,exit_code,raw_log\n' > "$out/runs.csv"
    run=1
    while [ "$run" -le "$repeats" ]; do
        name=$(printf 'run_%03d.log' "$run")
        printf '%s: measurement %s/%s ...\n' "$label" "$run" "$repeats"
        if "$lat" 128 128 4096 > "$out/$name" 2>&1; then rc=0; else rc=$?; fi
        printf '%s,%s,%s\n' "$run" "$rc" "$name" >> "$out/runs.csv"
        if [ "$rc" -ne 0 ]; then
            echo "Benchmark failed (exit $rc). Raw output: $out/$name" >&2
            return 1
        fi
        run=$((run + 1))
    done

# Read complete logs only after every command has succeeded. Do not publish
# averages unless each size has one observation in every round.
if awk -v expected="$repeats" -v label="$label" -v dir="$out" '
function fail(msg) {
    print "ERROR: " FILENAME ":" FNR ": " msg
    bad=1
}
BEGIN {
    number="^[+]?[0-9]*[.]?[0-9]+([eE][-+]?[0-9]+)?$"
}
FNR==1 { files[++nf]=FILENAME; stride=0 }
{
    sub(/\r$/, "")
    if ($0 ~ /^[[:space:]]*"?stride[[:space:]]*=/) {
        text=$0
        sub(/^[[:space:]]*"?stride[[:space:]]*=[[:space:]]*/, "", text)
        sub(/[[:space:]]*"*[[:space:]]*$/, "", text)
        if (text != "128" && text != "4096") {
            fail("unsupported stride header"); stride=0; next
        }
        stride=text+0
        if (++headers[FILENAME,stride] != 1) fail("duplicate stride header")
        next
    }
    if ($0 ~ /^[[:space:]]*$/) next
    if (!stride || NF!=2 || $1 !~ number || $2 !~ number) {
        fail("unrecognized data line"); next
    }
    size=$1+0; ns=$2+0
    if (size<=0 || size>128 || ns<=0) { fail("invalid size/latency"); next }
    key=stride SUBSEP sprintf("%.8f",size)
    if (++seen[FILENAME,key] != 1) { fail("duplicate size"); next }
    if (!(key in count)) {
        order[++np]=key; strides[key]=stride; sizes[key]=size
    }
    count[key]++; total[key]+=ns
    rg=(size<=1 ? "cache" : "memory")
    rn[FILENAME,stride,rg]++; rs[FILENAME,stride,rg]+=ns
    rn[FILENAME,"ALL",rg]++; rs[FILENAME,"ALL",rg]+=ns
    if (size==1) at1[FILENAME,stride]=1
    if (size==128) at128[FILENAME,stride]=1
}
END {
    if (nf!=expected) fail("wrong number of run logs")
    for (f=1; f<=nf; f++) {
        for (s=128; s<=4096; s*=32) {
            if (headers[files[f],s]!=1 || !at1[files[f],s] || !at128[files[f],s])
                fail("missing stride or 1/128 MiB endpoint in " files[f])
        }
    }
    for (i=1; i<=np; i++) {
        k=order[i]
        if (count[k]!=expected) fail("size grid differs between rounds")
        group=(sizes[k]<=1 ? "cache" : "memory")
        n[strides[k],group]++
        sum[strides[k],group]+=total[k]/count[k]
        n["ALL",group]++
        sum["ALL",group]+=total[k]/count[k]
    }
    for (s=128; s<=4096; s*=32)
        if (!n[s,"cache"] || !n[s,"memory"]) fail("empty group")
    if (bad) exit 1

    points=dir "/points.csv"
    summary=dir "/summary.csv"
    print "stride_B,working_set_MiB,repeats,mean_ns" > points
    for (i=1; i<=np; i++) {
        k=order[i]
        printf "%d,%.8f,%d,%.9f\n",strides[k],sizes[k],count[k],total[k]/count[k] > points
    }
    print "label,stride_B,group,points,repeats,mean_ns" > summary
    printf "\n%-10s %-21s %7s %7s %14s\n","Stride(B)","Group","Points","Repeats","Mean(ns)"
    for (j=0; j<3; j++) {
        s=(j==0 ? "128" : (j==1 ? "4096" : "ALL"))
        for (g=0; g<2; g++) {
            group=(g==0 ? "cache" : "memory")
            description=(g==0 ? "cache <=1MiB" : "memory (1,128]MiB")
            mean=sum[s,group]/n[s,group]
            printf "%s,%s,%s,%d,%d,%.9f\n",label,s,group,n[s,group],expected,mean > summary
            printf "%-10s %-21s %7d %7d %14.6f\n",s,description,n[s,group],expected,mean
        }
    }
    repeat_file=dir "/repeat_summary.csv"
    print "repeat,stride_B,group,points,mean_ns" > repeat_file
    for (f=1; f<=nf; f++) {
        for (j=0; j<3; j++) {
            s=(j==0 ? "128" : (j==1 ? "4096" : "ALL"))
            for (g=0; g<2; g++) {
                group=(g==0 ? "cache" : "memory")
                printf "%d,%s,%s,%d,%.9f\n",f,s,group,rn[files[f],s,group],rs[files[f],s,group]/rn[files[f],s,group] > repeat_file
            }
        }
    }
    close(repeat_file)
    close(points); close(summary)
}' "$out"/run_*.log > "$out/report.txt"; then
    cat "$out/report.txt"
    printf '\nSaved: %s/summary.csv (plus points.csv and raw logs)\n' "$out"
else
    cat "$out/report.txt" >&2
    echo "Incomplete/invalid data: no valid summary produced. See $out" >&2
    exit 1
fi

}

stage=0
for scenario in $scenarios; do
    stage=$((stage + 1))
    case "$scenario" in no_slc_*) slc=off;; *) slc=on;; esac
    case "$scenario" in *_load) pressure=on;; *) pressure=off;; esac
    printf '\nStage %s/%s: %s | SLC partition=%s | Android pressure=%s\n' "$stage" "$stages" "$scenario" "$slc" "$pressure"
    printf 'Set these states manually; keep CPU and eLRU unchanged. Type y when ready: '
    if ! IFS= read -r reply; then echo "No confirmation; stopped." >&2; exit 1; fi
    case "$reply" in y|Y|yes|YES) ;; *) echo "Stopped; completed scenario files are retained." >&2; exit 1;; esac
    run_scenario "$scenario"
done

# Reject a suite comparison if the size grids differ between scenarios.
if ! awk -F, -v expected="$stages" '
FNR==1 { files++; next }
{ count[$1 SUBSEP $2]++ }
END {
    if (files!=expected) exit 1
    for (k in count) if (count[k]!=expected) exit 1
}' "$root"/*/points.csv; then
    echo "Scenario size grids differ; no suite summary published." >&2
    exit 1
fi

awk -F, -v repeats="$repeats" '
FNR==1 { next }
{
    name=$1
    if (!(name in seen)) { seen[name]=1; names[++n]=name }
    value[name,$2,$3]=$6
}
END {
    print "scenario,slc_partition,pressure,repeats,cache_128_ns,memory_128_ns,cache_4096_ns,memory_4096_ns,cache_all_ns,memory_all_ns"
    for (i=1;i<=n;i++) {
        name=names[i]
        slc=(name ~ /^no_slc_/ ? "off" : "on")
        pressure=(name ~ /_load$/ ? "on" : "off")
        printf "%s,%s,%s,%d,%s,%s,%s,%s,%s,%s\n",name,slc,pressure,repeats,value[name,"128","cache"],value[name,"128","memory"],value[name,"4096","cache"],value[name,"4096","memory"],value[name,"ALL","cache"],value[name,"ALL","memory"]
    }
}' "$root"/*/summary.csv > "$root/suite_summary.csv"

printf '\nCompleted %s scenario(s), %s measurements each.\n' "$stages" "$repeats"
awk -F, '
NR==1 {
    printf "%-15s %14s %14s\n","Scenario","ALL cache(ns)","ALL memory(ns)"
    next
}
{ printf "%-15s %14.6f %14.6f\n",$1,$9,$10 }
' "$root/suite_summary.csv"
printf 'Full six-metric comparison: %s/suite_summary.csv\n' "$root"
