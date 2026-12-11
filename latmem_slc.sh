#!/bin/sh
# Usage: sh latmem_slc.sh [label] [rounds]
# Optional: LAT_MEM_RD=/path/to/lat_mem_rd OUT_DIR=/new/output/directory
# Groups follow the user's convention, not hardware cache-hit classification.
set -eu
export LC_ALL=C
export PATH="/debug/usr/bin:$PATH"

label=${1:-test}
rounds=${2:-10}
case "$label" in ''|*[!A-Za-z0-9_.-]*) echo "Invalid label: use letters, digits, _, . or -" >&2; exit 2;; esac
case "$rounds" in ''|*[!0-9]*) echo "Rounds must be a positive integer." >&2; exit 2;; esac
[ "$rounds" -gt 0 ] && [ "$#" -le 2 ] || { echo "Usage: sh $0 [label] [rounds>0]" >&2; exit 2; }
lat=${LAT_MEM_RD:-lat_mem_rd}
command -v "$lat" >/dev/null 2>&1 || { echo "Cannot find lat_mem_rd; set LAT_MEM_RD=/path/to/lat_mem_rd" >&2; exit 2; }
command -v awk >/dev/null 2>&1 || { echo "awk is required." >&2; exit 2; }

out=${OUT_DIR:-"./latmem_${label}_$(date +%Y%m%d_%H%M%S)_$$"}
case "$out" in /*|./*|../*) ;; *) out="./$out";; esac
mkdir "$out" || { echo "Output directory must be new: $out" >&2; exit 2; }
printf 'Output: %s\n' "$out"
{
    printf 'label=%s\nrounds=%s\n' "$label" "$rounds"
    printf 'command=%s 128 128 4096\n' "$(command -v "$lat")"
    printf 'started=%s\n' "$(date)"
    printf 'groups: cache <=1 MiB; memory (1,128] MiB; equal weight per size\n'
    uname -a
    if [ -r /proc/self/status ]; then
        awk '/^Cpus_allowed_list:/ {print "caller_" $0}' /proc/self/status
    fi
} > "$out/info.txt"
printf 'round,exit_code,raw_log\n' > "$out/runs.csv"

run=1
while [ "$run" -le "$rounds" ]; do
    name=$(printf 'run_%03d.log' "$run")
    printf 'Round %s/%s ...\n' "$run" "$rounds"
    if "$lat" 128 128 4096 > "$out/$name" 2>&1; then rc=0; else rc=$?; fi
    printf '%s,%s,%s\n' "$run" "$rc" "$name" >> "$out/runs.csv"
    if [ "$rc" -ne 0 ]; then
        echo "Benchmark failed (exit $rc). Raw output: $out/$name" >&2
        exit 1
    fi
    run=$((run + 1))
done

# Read complete logs only after every command has succeeded. Do not publish
# averages unless each size has one observation in every round.
if awk -v expected="$rounds" -v label="$label" -v dir="$out" '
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
    }
    for (s=128; s<=4096; s*=32)
        if (!n[s,"cache"] || !n[s,"memory"]) fail("empty group")
    if (bad) exit 1

    points=dir "/points.csv"
    summary=dir "/summary.csv"
    print "stride_B,working_set_MiB,rounds,mean_ns" > points
    for (i=1; i<=np; i++) {
        k=order[i]
        printf "%d,%.8f,%d,%.9f\n",strides[k],sizes[k],count[k],total[k]/count[k] > points
    }
    print "label,stride_B,group,points,rounds,mean_ns" > summary
    printf "\n%-10s %-21s %7s %7s %14s\n","Stride(B)","Group","Points","Rounds","Mean(ns)"
    for (s=128; s<=4096; s*=32) {
        for (g=0; g<2; g++) {
            group=(g==0 ? "cache" : "memory")
            description=(g==0 ? "cache <=1MiB" : "memory (1,128]MiB")
            mean=sum[s,group]/n[s,group]
            printf "%s,%d,%s,%d,%d,%.9f\n",label,s,group,n[s,group],expected,mean > summary
            printf "%-10d %-21s %7d %7d %14.6f\n",s,description,n[s,group],expected,mean
        }
    }
    close(points); close(summary)
}' "$out"/run_*.log > "$out/report.txt"; then
    cat "$out/report.txt"
    printf '\nSaved: %s/summary.csv (plus points.csv and raw logs)\n' "$out"
else
    cat "$out/report.txt" >&2
    echo "Incomplete/invalid data: no valid summary produced. See $out" >&2
    exit 1
fi
