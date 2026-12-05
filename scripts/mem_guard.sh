#!/usr/bin/env bash
# Memory guard — runs a command and watches the memory its whole process tree
# uses while it runs. If the run reaches either limit it is stopped at once:
#
#   GPU : >= MEM_GUARD_GPU_PCT (default 90) % of any one GPU's total memory
#   RAM : >= MEM_GUARD_RAM_PCT (default 50) % of the machine's total RAM
#
# A run that hits a limit is killed (whole process tree) and the guard exits
# with code 86 (MEM_GUARD_EXIT_CODE), distinct from an ordinary test failure,
# so the calling agent knows to optimize the code's memory use and re-run
# rather than debug a logic error. A run that stays under both limits finishes
# normally and the guard exits with the command's own exit code.
#
# Only the run's OWN usage counts — memory other users' jobs hold on the same
# GPU (common on wcgpu) is not attributed to it. RAM is measured as PSS
# (/proc/<pid>/smaps_rollup) so forked workers (e.g. DataLoader) sharing pages
# are not double-counted; falls back to RSS where PSS is unreadable. GPU usage
# comes from nvidia-smi; on a machine without it, only RAM is guarded.
#
# run_in_watcher.sh wraps every command in this guard; agents do not call it
# directly. Usage: mem_guard.sh <command> [args...]
set -uo pipefail

GPU_LIMIT="${MEM_GUARD_GPU_PCT:-90}"
RAM_LIMIT="${MEM_GUARD_RAM_PCT:-50}"
INTERVAL="${MEM_GUARD_INTERVAL:-1}"
EXIT_OVER=86

[[ $# -gt 0 ]] || { echo "Usage: mem_guard.sh <command> [args...]" >&2; exit 2; }

log() { echo "[mem-guard] $*"; }

ram_total_kb=$(awk '/^MemTotal:/ { print $2 }' /proc/meminfo)

declare -A gpu_total_mib gpu_index
have_gpu=0
if command -v nvidia-smi >/dev/null 2>&1; then
    while IFS=, read -r idx uuid total; do
        [[ -z "$uuid" ]] && continue
        gpu_total_mib[$uuid]=$total
        gpu_index[$uuid]=$idx
        have_gpu=1
    done < <(nvidia-smi --query-gpu=index,uuid,memory.total \
                 --format=csv,noheader,nounits 2>/dev/null | tr -d ' ')
fi

# All pids in the tree rooted at $1 (space-separated, root included).
tree_pids() {
    ps -e -o pid=,ppid= | awk -v root="$1" '
        { kids[$2] = kids[$2] " " $1 }
        END {
            queue = root; out = ""
            while (queue != "") {
                n = split(queue, a, " "); queue = ""
                for (i = 1; i <= n; i++) {
                    out = out " " a[i]
                    if (a[i] in kids) queue = queue kids[a[i]]
                }
            }
            print out
        }'
}

# Sum of PSS (fallback RSS) in kB over the given pids.
ram_kb() {
    local p kb total=0
    for p in "$@"; do
        kb=$(awk '/^Pss:/ { print $2; exit }' "/proc/$p/smaps_rollup" 2>/dev/null)
        [[ -z "$kb" ]] && kb=$(ps -o rss= -p "$p" 2>/dev/null | tr -d ' ')
        total=$(( total + ${kb:-0} ))
    done
    echo "$total"
}

# Prints "<pct> <gpu-index>" for the GPU this tree uses the most of (by % of
# that GPU's total memory), or "0 -" if it uses none.
gpu_usage() {
    (( have_gpu )) || { echo "0 -"; return; }
    local pids=" $* "
    declare -A used=()
    local pid uuid mib
    while IFS=, read -r pid uuid mib; do
        [[ "$pids" == *" $pid "* ]] || continue
        [[ "$mib" =~ ^[0-9]+$ ]] || continue
        used[$uuid]=$(( ${used[$uuid]:-0} + mib ))
    done < <(nvidia-smi --query-compute-apps=pid,gpu_uuid,used_memory \
                 --format=csv,noheader,nounits 2>/dev/null | tr -d ' ')
    local best="0" best_idx="-" pct
    for uuid in "${!used[@]}"; do
        [[ -n "${gpu_total_mib[$uuid]:-}" ]] || continue
        pct=$(awk -v u="${used[$uuid]}" -v t="${gpu_total_mib[$uuid]}" \
                  'BEGIN { printf "%.1f", 100 * u / t }')
        if awk -v a="$pct" -v b="$best" 'BEGIN { exit !(a > b) }'; then
            best=$pct; best_idx=${gpu_index[$uuid]}
        fi
    done
    echo "$best $best_idx"
}

ge() { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a >= b) }'; }

alive() {
    local st
    st=$(awk '{ print $3 }' "/proc/$1/stat" 2>/dev/null) || return 1
    [[ -n "$st" && "$st" != "Z" ]]
}

kill_tree() {
    local pids
    pids=$(tree_pids "$1")
    # shellcheck disable=SC2086
    kill -TERM -- -"$1" $pids 2>/dev/null
    for _ in 1 2 3 4 5 6; do
        alive "$1" || break
        sleep 0.5
    done
    # shellcheck disable=SC2086
    kill -KILL -- -"$1" $pids 2>/dev/null
}

log "limits: GPU >= ${GPU_LIMIT}% of any one GPU, RAM >= ${RAM_LIMIT}% of $(( ram_total_kb / 1024 / 1024 )) GiB" \
    "$( (( have_gpu )) || echo '(no nvidia-smi: RAM only)')"

# Own process group, so the whole run can be stopped in one signal.
set -m
"$@" &
child=$!
set +m
trap 'kill_tree "$child"; exit 130' INT TERM

peak_ram=0.0; peak_gpu=0.0; peak_gpu_idx="-"
while alive "$child"; do
    # shellcheck disable=SC2046
    pids=$(tree_pids "$child")
    # shellcheck disable=SC2086
    ram_pct=$(awk -v u="$(ram_kb $pids)" -v t="$ram_total_kb" 'BEGIN { printf "%.1f", 100 * u / t }')
    # shellcheck disable=SC2086
    read -r gpu_pct gpu_idx < <(gpu_usage $pids)

    ge "$ram_pct" "$peak_ram" && peak_ram=$ram_pct
    if ge "$gpu_pct" "$peak_gpu" && [[ "$gpu_idx" != "-" ]]; then
        peak_gpu=$gpu_pct; peak_gpu_idx=$gpu_idx
    fi

    reason=""
    ge "$gpu_pct" "$GPU_LIMIT" && reason="GPU ${gpu_idx} memory at ${gpu_pct}% (limit ${GPU_LIMIT}%)"
    ge "$ram_pct" "$RAM_LIMIT" && reason="${reason:+$reason; }RAM at ${ram_pct}% of total (limit ${RAM_LIMIT}%)"
    if [[ -n "$reason" ]]; then
        kill_tree "$child"
        wait "$child" 2>/dev/null
        log "=================================================================="
        log "MEMORY LIMIT HIT — run STOPPED: $reason"
        log "This is not a test result. Optimize the code's memory use, then"
        log "re-run. Do not run it to completion until it stays under the limits."
        log "=================================================================="
        exit "$EXIT_OVER"
    fi
    sleep "$INTERVAL"
done

wait "$child"
rc=$?
log "done (exit $rc) — peak RAM ${peak_ram}%, peak GPU ${peak_gpu}%$([[ $peak_gpu_idx != - ]] && echo " (GPU $peak_gpu_idx)")"
exit "$rc"
