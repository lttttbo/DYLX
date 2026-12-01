#!/usr/bin/env bash
set -euo pipefail
export LC_ALL=C

if (( $# > 1 )); then
    printf '用法: %s [结果父目录]\n' "$0" >&2
    exit 2
fi

export PATH="/debug/usr/bin:$PATH"
lat_mem_rd_bin=${LAT_MEM_RD:-lat_mem_rd}
for binary in stress-ng "$lat_mem_rd_bin"; do
    if ! command -v -- "$binary" >/dev/null 2>&1; then
        printf '找不到可执行命令: %s\n' "$binary" >&2
        exit 2
    fi
done

repetitions=10
hdd_interval_s=120
output_parent=${1:-.}
mkdir -p -- "$output_parent"
output_parent=$(cd -- "$output_parent" && pwd -P)
output_dir=$(mktemp -d "$output_parent/benchmark-results.XXXXXXXX")
raw_log=$output_dir/raw_results.log
summary=$output_dir/summary.csv
run_log=$output_dir/.run.log
samples=$output_dir/.samples.tsv
trap 'rm -f -- "$run_log" "$samples"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
: > "$samples"
failed_runs=0

parse_stress_ng() {
    awk -v test="$1" -v stressor="$2" '
        BEGIN {
            OFS = "\t"
            split("bogo_ops real_time_s user_time_s system_time_s bogo_ops_per_real_s bogo_ops_per_cpu_s cpu_used_per_instance_pct rss_max_kb", names)
        }
        {
            sub(/^stress-ng:[[:space:]]+[^:]+:[[:space:]]+\[[0-9]+\][[:space:]]*/, "")
        }
        $1 == stressor && NF >= 7 && $2 ~ /^[0-9]+$/ {
            rows++
            columns = NF < 9 ? NF : 9
            for (i = 2; i <= columns; i++) {
                if ($i !~ /^[0-9]+([.][0-9]+)?([eE][+-]?[0-9]+)?$/) {
                    invalid = 1
                }
                values[i] = $i
            }
        }
        END {
            if (rows != 1 || invalid) exit 1
            for (i = 2; i <= columns; i++) {
                print test, names[i - 1], "", "", values[i]
            }
        }
    ' "$run_log"
}

parse_lat_mem_rd() {
    awk '
        BEGIN { OFS = "\t" }
        /^[[:space:]]*"?stride=[[:digit:]]+/ {
            stride = $0
            sub(/^[[:space:]]*"?stride=/, "", stride)
            sub(/[^0-9].*$/, "", stride)
            next
        }
        (stride == 128 || stride == 4096) && NF == 2 &&
        $1 ~ /^[0-9]+([.][0-9]+)?$/ && $2 ~ /^[0-9]+([.][0-9]+)?$/ {
            # Keep the size as a string so small working sets retain all printed digits.
            key = stride SUBSEP $1
            if (key in seen) invalid = 1
            seen[key] = 1
            counts[stride]++
            if ($1 + 0 == 128) reached_max[stride] = 1
            lines[++size] = "lat_mem_rd" OFS "latency_ns" OFS stride OFS $1 OFS $2
        }
        END {
            if (invalid || !counts[128] || !counts[4096] ||
                !reached_max[128] || !reached_max[4096]) exit 1
            for (i = 1; i <= size; i++) print lines[i]
        }
    ' "$run_log"
}

wait_between_hdd_runs() {
    printf 'HDD 轮间等待 %d 秒\n' "$hdd_interval_s" | tee -a "$raw_log" >&2
    sleep "$hdd_interval_s"
}

run_test() {
    local test=$1 stressor=$2
    shift 2
    local run status
    local -a pipeline_status

    for ((run = 1; run <= repetitions; run++)); do
        if [[ $stressor == hdd ]] && (( run > 1 )); then
            wait_between_hdd_runs
        fi
        printf '%s %d/%d\n' "$test" "$run" "$repetitions" >&2
        {
            printf '\n===== %s %d/%d =====\n' "$test" "$run" "$repetitions"
            printf 'Command:'
            printf ' %q' "$@"
            printf '\n'
        } >> "$raw_log"

        pipeline_status=()
        "$@" 2>&1 | tee -a "$raw_log" > "$run_log" || pipeline_status=("${PIPESTATUS[@]}")
        status=${pipeline_status[0]:-0}
        if (( ${pipeline_status[1]:-0} != 0 )); then
            printf '写入原始日志失败: %s\n' "$raw_log" >&2
            exit 1
        fi
        printf '\nExit status: %d\n' "$status" >> "$raw_log"

        if (( status != 0 )); then
            printf '测试失败: %s 第 %d 次，退出码 %d\n' "$test" "$run" "$status" >&2
        elif [[ $stressor == lat_mem_rd ]]; then
            if parse_lat_mem_rd >> "$samples"; then continue; fi
            printf '无法解析完整输出: %s 第 %d 次\n' "$test" "$run" >&2
        else
            if parse_stress_ng "$test" "$stressor" >> "$samples"; then continue; fi
            printf '无法解析指标: %s 第 %d 次\n' "$test" "$run" >&2
        fi
        ((++failed_runs))
    done
}

printf '结果目录: %s\n' "$output_dir" >&2
stress_options=(--timeout 10s --metrics-brief)
run_test cpu_float cpu stress-ng --cpu 4 --cpu-method float "${stress_options[@]}"
run_test hdd_1g hdd stress-ng --hdd 4 --hdd-bytes 1G "${stress_options[@]}"
wait_between_hdd_runs
run_test hdd_256m hdd stress-ng --hdd 4 --hdd-bytes 256M "${stress_options[@]}"
run_test vm_512m vm stress-ng --vm 4 --vm-bytes 512M "${stress_options[@]}"
run_test malloc_256m malloc stress-ng --malloc 2 --malloc-bytes 256M "${stress_options[@]}"
run_test sock sock stress-ng --sock 2 "${stress_options[@]}"
run_test lat_mem_rd lat_mem_rd "$lat_mem_rd_bin" 128 128 4096

if awk -F '\t' -v expected="$repetitions" '
    BEGIN { print "test,metric,stride_bytes,working_set_mib,samples,mean,max,min,range,range_pct_of_min" }
    {
        key = $1 SUBSEP $2 SUBSEP $3 SUBSEP $4
        value = $5 + 0
        if (!(key in count)) {
            keys[++size] = key
            minimum[key] = maximum[key] = value
        }
        if (value < minimum[key]) minimum[key] = value
        if (value > maximum[key]) maximum[key] = value
        total[key] += value
        count[key]++
    }
    END {
        for (i = 1; i <= size; i++) {
            key = keys[i]
            split(key, group, SUBSEP)
            mean = total[key] / count[key]
            range = maximum[key] - minimum[key]
            range_pct = minimum[key] == 0 ? "" : sprintf("%.2f%%", 100 * range / minimum[key])
            printf "%s,%s,%s,%s,%d,%.12g,%.12g,%.12g,%.12g,%s\n",
                group[1], group[2], group[3], group[4], count[key],
                mean, maximum[key], minimum[key], range, range_pct
            if (count[key] != expected) incomplete = 1
        }
        if (incomplete) exit 1
    }
' "$samples" > "$summary"; then
    incomplete=0
else
    incomplete=1
fi

printf '原始结果: %s\n统计汇总: %s\n' "$raw_log" "$summary"
if (( failed_runs > 0 || incomplete )); then
    printf '结果不完整。失败或无法解析的轮次: %d。请查看原始日志和 CSV 的 samples 列。\n' "$failed_runs" >&2
    exit 1
fi
