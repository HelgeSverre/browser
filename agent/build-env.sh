# Shared build-concurrency and lock helpers for agent/test and agent/layout-atlas.
#
# Environment variables:
#   BROWSER_BUILD_JOBS       Positive integer passed as -j to swift build / swift test / swiftc.
#                            Defaults to 4 (capped to detected CPU count when lower).
#   BROWSER_BUILD_LOCK       Path to the shared lockf(1) lock file.
#                            Defaults to <worktree-pool>/build.lock (respects BROWSER_WORKTREE_POOL).
#                            Set to an empty string (BROWSER_BUILD_LOCK=) to disable locking.
#   BROWSER_BUILD_LOCK_HELD  Internal re-entrancy guard (colon-separated canonical lock paths).

browser_build_jobs() {
    local default_jobs=4 ncpu jobs
    if ncpu=$(sysctl -n hw.ncpu 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null) \
        && [[ $ncpu =~ ^[1-9][0-9]*$ ]] \
        && ((ncpu < default_jobs)); then
        default_jobs=$ncpu
    fi
    jobs=${BROWSER_BUILD_JOBS:-$default_jobs}
    if [[ ! $jobs =~ ^[1-9][0-9]*$ ]]; then
        echo "${0##*/}: BROWSER_BUILD_JOBS must be a positive integer (got '$jobs')" >&2
        exit 64
    fi
    printf '%s\n' "$jobs"
}

browser_build_lock_path() {
    if [[ ${BROWSER_BUILD_LOCK+x} ]]; then
        printf '%s\n' "$BROWSER_BUILD_LOCK"
        return 0
    fi
    local common main pool
    if common=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null); then
        main=$(dirname "$common")
    else
        main=$PWD
    fi
    pool=${BROWSER_WORKTREE_POOL:-$main/.worktrees}
    mkdir -p "$pool"
    [[ -f $pool/.gitignore ]] || printf '*\n' >"$pool/.gitignore"
    printf '%s/build.lock\n' "$pool"
}

# Sets BROWSER_ACTIVE_BUILD_LOCK to the canonical lock path to acquire, or empty if disabled/held.
browser_resolve_active_lock() {
    BROWSER_ACTIVE_BUILD_LOCK=
    local lock
    lock=$(browser_build_lock_path) || return $?
    [[ -n $lock ]] && command -v lockf >/dev/null 2>&1 || return 0
    mkdir -p "$(dirname "$lock")"
    lock="$(cd "$(dirname "$lock")" && pwd -P)/$(basename "$lock")"
    case ":${BROWSER_BUILD_LOCK_HELD:-}:" in
        *":$lock:"*) return 0 ;;
    esac
    BROWSER_ACTIVE_BUILD_LOCK=$lock
}

browser_held_locks_with() {
    printf '%s\n' "${BROWSER_BUILD_LOCK_HELD:+$BROWSER_BUILD_LOCK_HELD:}$1"
}

browser_run_with_build_lock() {
    local BROWSER_ACTIVE_BUILD_LOCK=
    browser_resolve_active_lock || return $?
    if [[ -z $BROWSER_ACTIVE_BUILD_LOCK ]]; then
        "$@"
        return $?
    fi
    lockf -k "$BROWSER_ACTIVE_BUILD_LOCK" \
        env BROWSER_BUILD_LOCK_HELD="$(browser_held_locks_with "$BROWSER_ACTIVE_BUILD_LOCK")" \
        "$@"
}

browser_reexec_with_build_lock() {
    local BROWSER_ACTIVE_BUILD_LOCK=
    browser_resolve_active_lock || return $?
    if [[ -z $BROWSER_ACTIVE_BUILD_LOCK ]]; then
        return 0
    fi
    exec lockf -k "$BROWSER_ACTIVE_BUILD_LOCK" \
        env BROWSER_BUILD_LOCK_HELD="$(browser_held_locks_with "$BROWSER_ACTIVE_BUILD_LOCK")" \
        "$@"
}
