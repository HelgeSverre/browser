# Shared build/test concurrency and memory-aware slot helpers for agent/test and agent/layout-atlas.
#
# Environment variables:
#   BROWSER_BUILD_JOBS         Positive integer passed as -j to swift build / swift test / swiftc.
#                              Defaults to 4 (capped to detected CPU count when lower).
#   BROWSER_BUILD_SLOTS        Maximum concurrent compile slots.
#                              Defaults to min(max(1, ncpu / jobs), max(1, (mem_gb - 8) / 8)).
#                              On a 32 GB / 12-core Mac with -j 4, that allows 3 concurrent builds.
#   BROWSER_TEST_SLOTS         Maximum concurrent test-execution slots.
#                              Defaults to max(2, ncpu / 2) (6 on a 12-core Mac).
#   BROWSER_BUILD_MIN_FREE_PCT Minimum memory_pressure free % to admit build slot 2 (default 25).
#                              Each additional slot k >= 2 requires min_free + (k - 2) * 15 (capped at 85).
#   BROWSER_BUILD_LOCK         Path override for lock files.
#                              Defaults to <worktree-pool>/build-locks (respects BROWSER_WORKTREE_POOL).
#                              Set to an empty string (BROWSER_BUILD_LOCK=) to disable locking.
#                              An explicit file path uses <path> as the slot base so parallel tests isolate.
#   BROWSER_BUILD_LOCK_HELD    Internal re-entrancy guard (colon-separated canonical pool keys).
#   BROWSER_TOOLCHAIN          Identifier of the toolchain to build with. Defaults to the one named in
#                              agent/toolchain when it is installed. Set to an empty string to keep
#                              whatever TOOLCHAINS already selects.
#   BROWSER_BUILD_CACHE        Folder of the build cache all worktrees share. Defaults to
#                              <worktree-pool>/build-cache. Set to an empty string to build without it.
#   BROWSER_BUILD_CACHE_LIMIT  Size limit of that cache (default 10G).
#   BROWSER_MEMORY_STATE_CMD   Optional command printing "<pressure_level> <free_pct>" (for tests).
#   BROWSER_SLOT_LABEL         What a waiting command reports for this holder. Defaults to the command line.
#   BROWSER_SLOT_REPORT_AFTER  Seconds to wait before the first waiting report (default 5).
#   BROWSER_BUILD_RECORDS      File that gets one JSON line per command run under a slot: time waited,
#                              time run, peak memory, exit status. Defaults to
#                              <worktree-pool>/build-records/<date>.jsonl, or <path>.records.jsonl with an
#                              explicit BROWSER_BUILD_LOCK. Set to an empty string to write none.
#                              agent/build-records summarizes them.

if [[ -n ${ZSH_VERSION:-} ]]; then
    # %x is the file being sourced, including when the caller is a function.
    browser_tools_dir=${${(%):-%x}:A:h}
else
    browser_tools_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
fi

# Selects the toolchain in agent/toolchain for every Swift command the caller runs. Build output of two
# compilers cannot share a build directory, so all commands in a checkout must agree on one.
browser_select_toolchain() {
    local wanted plist
    if [[ ${BROWSER_TOOLCHAIN+x} ]]; then
        wanted=$BROWSER_TOOLCHAIN
    else
        wanted=$(head -n 1 "$browser_tools_dir/toolchain" 2>/dev/null) || wanted=
    fi
    [[ -n $wanted && ${TOOLCHAINS:-} != "$wanted" ]] || return 0
    # Either toolchain directory may be empty. Keep the caller's glob options intact.
    if [[ -n ${ZSH_VERSION:-} ]]; then setopt localoptions nullglob; fi
    for plist in "$HOME"/Library/Developer/Toolchains/*.xctoolchain/Info.plist \
        /Library/Developer/Toolchains/*.xctoolchain/Info.plist; do
        [[ -f $plist ]] || continue
        if grep -qF ">$wanted<" "$plist"; then
            export TOOLCHAINS=$wanted
            return 0
        fi
    done
    echo "${0##*/}: toolchain $wanted is not installed; building with $(swift --version 2>&1 | head -n 1)." \
        "See agent/README.md." >&2
}
browser_select_toolchain

# Prints the `swift build` arguments, one per line, that share compiled output between worktrees.
# Empty for a toolchain without the build cache (before Swift 6.5).
browser_build_cache_args() {
    local folder common main
    if [[ ${BROWSER_BUILD_CACHE+x} ]]; then
        folder=$BROWSER_BUILD_CACHE
    else
        common=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 0
        main=$(dirname "$common")
        folder=${BROWSER_WORKTREE_POOL:-$main/.worktrees}/build-cache
    fi
    [[ -n $folder ]] || return 0
    swift build --help 2>/dev/null | grep -q -- --enable-build-caching || return 0
    printf '%s\n' --enable-build-caching --build-cache-path "$folder" \
        --build-cache-size-limit "${BROWSER_BUILD_CACHE_LIMIT:-10G}"
}

browser_detected_cpus() {
    local ncpu
    if ncpu=$(sysctl -n hw.ncpu 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null) \
        && [[ $ncpu =~ ^[1-9][0-9]*$ ]]; then
        printf '%s\n' "$ncpu"
    else
        printf '4\n'
    fi
}

browser_detected_mem_gb() {
    local mem_bytes
    if mem_bytes=$(sysctl -n hw.memsize 2>/dev/null) && [[ $mem_bytes =~ ^[1-9][0-9]*$ ]]; then
        printf '%s\n' "$((mem_bytes / 1073741824))"
    else
        printf '16\n'
    fi
}

browser_validate_positive_int() {
    local name=$1 value=$2
    if [[ ! $value =~ ^[1-9][0-9]*$ ]]; then
        echo "${0##*/}: $name must be a positive integer (got '$value')" >&2
        exit 64
    fi
}

browser_build_jobs() {
    local default_jobs=4 ncpu jobs
    ncpu=$(browser_detected_cpus)
    if ((ncpu < default_jobs)); then
        default_jobs=$ncpu
    fi
    jobs=${BROWSER_BUILD_JOBS:-$default_jobs}
    browser_validate_positive_int BROWSER_BUILD_JOBS "$jobs"
    printf '%s\n' "$jobs"
}

browser_build_slots() {
    local jobs ncpu mem_gb cpu_cap ram_cap default_slots slots
    if [[ -n ${BROWSER_BUILD_SLOTS:-} ]]; then
        browser_validate_positive_int BROWSER_BUILD_SLOTS "$BROWSER_BUILD_SLOTS"
        printf '%s\n' "$BROWSER_BUILD_SLOTS"
        return 0
    fi
    jobs=$(browser_build_jobs)
    ncpu=$(browser_detected_cpus)
    mem_gb=$(browser_detected_mem_gb)
    cpu_cap=$((ncpu / jobs))
    ((cpu_cap >= 1)) || cpu_cap=1
    ram_cap=$(((mem_gb - 8) / 8))
    ((ram_cap >= 1)) || ram_cap=1
    default_slots=$cpu_cap
    ((ram_cap < default_slots)) && default_slots=$ram_cap
    slots=$default_slots
    printf '%s\n' "$slots"
}

browser_test_slots() {
    local ncpu default_slots
    if [[ -n ${BROWSER_TEST_SLOTS:-} ]]; then
        browser_validate_positive_int BROWSER_TEST_SLOTS "$BROWSER_TEST_SLOTS"
        printf '%s\n' "$BROWSER_TEST_SLOTS"
        return 0
    fi
    ncpu=$(browser_detected_cpus)
    default_slots=$((ncpu / 2))
    ((default_slots >= 2)) || default_slots=2
    printf '%s\n' "$default_slots"
}

browser_build_min_free_pct() {
    local pct=${BROWSER_BUILD_MIN_FREE_PCT:-25}
    if [[ ! $pct =~ ^[0-9]+$ ]] || ((pct > 100)); then
        echo "${0##*/}: BROWSER_BUILD_MIN_FREE_PCT must be an integer 0..100 (got '$pct')" >&2
        exit 64
    fi
    printf '%s\n' "$pct"
}

# Prints "<pressure_level> <free_pct>" where pressure_level is macOS kern.memorystatus_vm_pressure_level
# (1=normal, 2=warn, 4=critical) and free_pct is system-wide memory free percentage (0..100).
browser_memory_state() {
    local out pressure=1 free=100
    if [[ -n ${BROWSER_MEMORY_STATE_CMD:-} ]]; then
        out=$(bash -c "$BROWSER_MEMORY_STATE_CMD" 2>/dev/null) || out=""
        if [[ $out =~ ^([0-9]+)[[:space:]]+([0-9]+)$ ]]; then
            printf '%s %s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
            return 0
        fi
    fi
    pressure=$(sysctl -n kern.memorystatus_vm_pressure_level 2>/dev/null || echo 1)
    [[ $pressure =~ ^[0-9]+$ ]] || pressure=1
    free=$(memory_pressure -Q 2>/dev/null \
        | sed -n 's/.*free percentage:[[:space:]]*\([0-9][0-9]*\)%.*/\1/p' \
        | head -n 1)
    [[ $free =~ ^[0-9]+$ ]] || free=100
    printf '%s %s\n' "$pressure" "$free"
}

# Computes how many slots in 1..max_slots are currently eligible given memory pressure & free %.
browser_allowed_slots() {
    local kind=$1 max_slots=$2 pressure=$3 free=$4
    if ((pressure >= 4)); then
        printf '0\n'
        return 0
    fi
    if [[ $kind == test ]]; then
        if ((pressure >= 2 && max_slots > 2)); then
            printf '2\n'
        else
            printf '%s\n' "$max_slots"
        fi
        return 0
    fi
    local min_free allowed=1 k req
    min_free=$(browser_build_min_free_pct)
    for ((k = 2; k <= max_slots; k++)); do
        req=$((min_free + (k - 2) * 15))
        ((req <= 85)) || req=85
        if ((pressure == 1 && free >= req)); then
            allowed=$k
        else
            break
        fi
    done
    printf '%s\n' "$allowed"
}

# Prints the canonical lock base path, or empty when locking is disabled.
# Default: <worktree-pool>/build-locks (a directory holding build-<k>.lock and test-<k>.lock).
# Override: explicit BROWSER_BUILD_LOCK path uses that path as the base prefix.
browser_build_lock_base() {
    if [[ ${BROWSER_BUILD_LOCK+x} ]]; then
        [[ -n $BROWSER_BUILD_LOCK ]] || return 0
        local parent base
        mkdir -p "$(dirname "$BROWSER_BUILD_LOCK")"
        parent=$(cd "$(dirname "$BROWSER_BUILD_LOCK")" && pwd -P)
        base=$(basename "$BROWSER_BUILD_LOCK")
        printf '%s/%s\n' "$parent" "$base"
        return 0
    fi
    local common main pool lock_dir
    if common=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null); then
        main=$(dirname "$common")
    else
        main=$PWD
    fi
    pool=${BROWSER_WORKTREE_POOL:-$main/.worktrees}
    mkdir -p "$pool"
    [[ -f $pool/.gitignore ]] || printf '*\n' >"$pool/.gitignore"
    lock_dir=$pool/build-locks
    mkdir -p "$lock_dir"
    printf '%s\n' "$(cd "$lock_dir" && pwd -P)"
}

browser_slot_lock_file() {
    local base=$1 kind=$2 slot=$3
    if [[ -d $base ]]; then
        printf '%s/%s-%s.lock\n' "$base" "$kind" "$slot"
    else
        printf '%s.%s-%s.lock\n' "$base" "$kind" "$slot"
    fi
}

# Prints a duration in seconds as 42s, 3m05s or 1h02m.
browser_format_duration() {
    local secs=$1
    if ((secs < 60)); then
        printf '%ss\n' "$secs"
    elif ((secs < 3600)); then
        printf '%sm%02ds\n' "$((secs / 60))" "$((secs % 60))"
    else
        printf '%sh%02dm\n' "$((secs / 3600))" "$((secs % 3600 / 60))"
    fi
}

# Prints one line for each slot this command just failed to take: its checkout, age and label.
# A holder writes its record after taking the lock, so a record is current only while the lock is held;
# the caller passes only slots whose lock was busy, and a killed holder's record is never shown.
browser_report_holders() {
    local base=$1 kind=$2 now pid started checkout label slot record
    shift 2
    now=$(date +%s)
    for slot in "$@"; do
        record=$(browser_slot_lock_file "$base" "$kind" "$slot").holder
        IFS=$'\t' read -r pid started checkout label <"$record" 2>/dev/null || continue
        [[ $started =~ ^[0-9]+$ ]] || continue
        echo "    $kind slot $slot: $checkout, $(browser_format_duration $((now - started))), $label (pid $pid)" >&2
    done
}

# Prints the file that takes this run's record, or nothing when records are off.
browser_records_file() {
    local base=$1
    if [[ ${BROWSER_BUILD_RECORDS+x} ]]; then
        printf '%s\n' "$BROWSER_BUILD_RECORDS"
    elif [[ -d $base ]]; then
        mkdir -p "$(dirname "$base")/build-records"
        printf '%s/build-records/%s.jsonl\n' "$(dirname "$base")" "$(date +%F)"
    else
        printf '%s.records.jsonl\n' "$base"
    fi
}

browser_json_string() {
    local text=$1
    text=${text//\\/\\\\}
    text=${text//\"/\\\"}
    printf '"%s"' "$text"
}

# Appends one line; a short O_APPEND write does not interleave with another process's line.
browser_write_record() {
    local file=$1 kind=$2 slot=$3 checkout=$4 label=$5 waited=$6 ran=$7 peak=$8 code=$9 free=${10}
    [[ -n $file ]] || return 0
    printf '{"time":"%s","kind":"%s","slot":%s,"checkout":%s,"label":%s,"waited":%s,"ran":%s,"peak_mb":%s,"exit":%s,"free_pct":%s,"load":%s}\n' \
        "$(date -u +%FT%TZ)" "$kind" "$slot" "$(browser_json_string "$checkout")" \
        "$(browser_json_string "$label")" "$waited" "$ran" "$peak" "$code" "$free" \
        "$(sysctl -n vm.loadavg 2>/dev/null | awk '{ print ($2 ~ /^[0-9.,]+$/) ? $2 : 0 }' | tr , .)" \
        >>"$file" 2>/dev/null || true
}

browser_held_locks_with() {
    printf '%s\n' "${BROWSER_BUILD_LOCK_HELD:+$BROWSER_BUILD_LOCK_HELD:}$1"
}

# Runs a command while holding one slot in the named memory-aware lockf(1) pool.
# Uses a flag file to distinguish lockf -t 0 contention (exit 75 without running) from a command exiting 75.
browser_run_with_slot_pool() {
    local kind=$1 max_slots=$2
    shift 2
    local base key
    base=$(browser_build_lock_base) || return $?
    if [[ -z $base ]] || ! command -v lockf >/dev/null 2>&1; then
        "$@"
        return $?
    fi
    key="$kind:$base"
    case ":${BROWSER_BUILD_LOCK_HELD:-}:" in
        *":$key:"*)
            "$@"
            return $?
            ;;
    esac
    local new_held
    new_held=$(browser_held_locks_with "$key")
    (
        flag=$(mktemp "${TMPDIR:-/tmp}/browser-slot.XXXXXX") || exit 1
        trap 'rm -f "$flag" "$flag.peak"' EXIT
        records=$(browser_records_file "$base")
        sampler=
        [[ -z $records ]] || sampler=$browser_tools_dir/slot-sampler
        start_secs=$SECONDS
        report_after=${BROWSER_SLOT_REPORT_AFTER:-5}
        next_report=$report_after
        checkout=$(git rev-parse --show-toplevel 2>/dev/null || pwd -P)
        label=${BROWSER_SLOT_LABEL:-$*}
        label=${label//[$'\t\n']/ }
        ((${#label} <= 120)) || label=${label:0:117}...
        while true; do
            read -r pressure free < <(browser_memory_state)
            allowed=$(browser_allowed_slots "$kind" "$max_slots" "$pressure" "$free")
            if ((allowed > 0)); then
                for ((slot = 1; slot <= allowed; slot++)); do
                    lock_file=$(browser_slot_lock_file "$base" "$kind" "$slot")
                    rc=0
                    # The command says how long it waited once it holds the slot, if that was long.
                    notice=
                    waited=$((SECONDS - start_secs))
                    if ((waited >= report_after)); then
                        notice="${0##*/}: $kind-slots: ran after waiting $(browser_format_duration "$waited")"
                    fi
                    began=$SECONDS
                    lockf -s -k -t 0 "$lock_file" \
                        env BROWSER_BUILD_LOCK_HELD="$new_held" \
                        bash -c '
                            printf 1 >"$1"
                            printf "%s\t%s\t%s\t%s\n" "$$" "$(date +%s)" "$3" "$4" >"$2.holder"
                            [[ -z $5 ]] || echo "$5" >&2
                            # Background only the redirected command. A background
                            # conditional list keeps a copy of the output pipe open.
                            if [[ -x $6 ]]; then
                                "$6" "$$" "$1.peak" </dev/null >/dev/null 2>&1 &
                            fi
                            shift 6
                            exec "$@"
                        ' _ "$flag" "$lock_file" "$checkout" "$label" "$notice" "$sampler" "$@" || rc=$?
                    if [[ -s $flag ]]; then
                        peak=$(cat "$flag.peak" 2>/dev/null) || peak=0
                        browser_write_record "$records" "$kind" "$slot" "$checkout" "$label" \
                            "$waited" "$((SECONDS - began))" "${peak:-0}" "$rc" "$free"
                        exit "$rc"
                    fi
                done
            fi
            elapsed=$((SECONDS - start_secs))
            if ((elapsed >= next_report)); then
                waited=$(browser_format_duration "$elapsed")
                if ((allowed == 0)); then
                    echo "${0##*/}: $kind-slots: waited $waited, paused by critical memory pressure (pressure $pressure, free ${free}%)" >&2
                elif ((allowed < max_slots)); then
                    echo "${0##*/}: $kind-slots: waited $waited, throttled by memory (pressure $pressure, free ${free}%, $allowed/$max_slots slots eligible)" >&2
                else
                    echo "${0##*/}: $kind-slots: waited $waited ($max_slots/$max_slots busy, pressure $pressure, free ${free}%)" >&2
                fi
                # Every slot up to $allowed was busy a moment ago.
                ((allowed == 0)) || browser_report_holders "$base" "$kind" $(seq 1 "$allowed")
                next_report=$((elapsed + 15))
            fi
            sleep 0.3
        done
    )
}

browser_run_with_build_lock() {
    local max_slots
    max_slots=$(browser_build_slots) || return $?
    browser_run_with_slot_pool build "$max_slots" "$@"
}

browser_run_with_test_lock() {
    local max_slots
    max_slots=$(browser_test_slots) || return $?
    browser_run_with_slot_pool test "$max_slots" "$@"
}

# Backwards-compatible helper: runs the command under a build slot and exits with its status.
browser_reexec_with_build_lock() {
    browser_run_with_build_lock "$@"
    exit $?
}
