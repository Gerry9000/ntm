#!/usr/bin/env bash
# weave-sync-push.sh — lefthook post-commit hook
# Pushes local .weave/state.automerge to weave-state repo (project branch).
#
# Runs synchronously (2-3s) so lefthook doesn't kill the push mid-flight.
# If push fails, the commit still succeeds — next pre-commit will pull and merge.
#
# Exit 0 always (advisory mode).

set -uo pipefail

# --- Self-update preamble (do not edit — maintained via weave-state main) ---
_WEAVE_HOOK_VERSION=0.1
_WEAVE_REEXEC="${_WEAVE_REEXEC:-0}"

_weave_try_self_update() {
    [[ "$_WEAVE_REEXEC" -ge 1 ]] && return 0

    local ws_repo="${WEAVE_STATE_REPO:-${HOME}/Dev/weave-state}"
    local hook_name
    hook_name="$(basename "${BASH_SOURCE[0]}")"

    [[ -d "$ws_repo/.git" ]] || return 0

    # Throttle: one check per 10 minutes per hook
    local tfile="${TMPDIR:-/tmp}/.weave-update-${hook_name}"
    local now
    now=$(date +%s)
    if [[ -f "$tfile" ]]; then
        local prev
        prev=$(cat "$tfile" 2>/dev/null || echo 0)
        (( now - prev < 600 )) && return 0
    fi
    printf '%s' "$now" > "$tfile" 2>/dev/null

    # Post-commit: compare local copy to canonical (no fetch — pre-commit freshens main)
    local cv
    cv=$(git -C "$ws_repo" show "main:hooks/${hook_name}" 2>/dev/null |
         sed -n 's/^_WEAVE_HOOK_VERSION=\([0-9.][0-9.]*\)$/\1/p' | head -1)
    [[ -z "$cv" ]] && return 0
    # Version compare using sort -V (handles semver)
    [[ "$cv" == "$_WEAVE_HOOK_VERSION" ]] && return 0
    local oldest
    oldest=$(printf '%s\n%s\n' "$cv" "$_WEAVE_HOOK_VERSION" | sort -V | head -1)
    [[ "$oldest" == "$cv" ]] && return 0

    # Copy canonical version over local (atomic via tmp+mv)
    local self
    self="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/${hook_name}"
    if git -C "$ws_repo" show "main:hooks/${hook_name}" > "${self}.tmp" 2>/dev/null; then
        mv "${self}.tmp" "$self" && chmod +x "$self"
        echo -e "\033[0;36m[weave]\033[0m ${hook_name} updated v${_WEAVE_HOOK_VERSION} -> v${cv}" >&2
        export _WEAVE_REEXEC=1
        exec bash "$self" "$@"
    fi
    rm -f "${self}.tmp" 2>/dev/null
}

_weave_try_self_update "$@"
# --- End self-update preamble ---

# --- Configuration ---
REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null)"
PROJECT_NAME="$(basename "$REPO_ROOT")"
WEAVE_DIR="${REPO_ROOT}/.weave"
STATE_FILE="${WEAVE_DIR}/state.automerge"
WEAVE_STATE_REPO="${WEAVE_STATE_REPO:-${HOME}/Dev/weave-state}"
WEAVE_STATE_REMOTE="${WEAVE_STATE_REMOTE:-git@gitlab.com:shipitfullsend/sifs/weave-state.git}"

# Colors
CYAN='\033[0;36m'
YELLOW='\033[0;33m'
NC='\033[0m'

log_info() { echo -e "${CYAN}[weave]${NC} $*" >&2; }
log_warn() { echo -e "${YELLOW}[weave]${NC} $*" >&2; }

# Skip if no weave state to push
if [[ ! -f "$STATE_FILE" ]]; then
    exit 0
fi

# Skip if weave-state repo doesn't exist
if [[ ! -d "$WEAVE_STATE_REPO/.git" ]]; then
    exit 0
fi

# Save current dir to restore after
ORIG_DIR="$(pwd)"

cd "$WEAVE_STATE_REPO" || exit 0

if ! git remote get-url origin &>/dev/null; then
    git remote add origin "$WEAVE_STATE_REMOTE" 2>/dev/null
fi

# Create or switch to project branch
if ! git rev-parse --verify "$PROJECT_NAME" &>/dev/null; then
    git checkout --orphan "$PROJECT_NAME" 2>/dev/null
    git rm -rf --quiet . 2>/dev/null || true
else
    git checkout --quiet "$PROJECT_NAME" 2>/dev/null
fi

# Copy state file
cp "$STATE_FILE" ./state.automerge

# Commit if changed
git add state.automerge
if ! git diff --cached --quiet; then
    git commit --quiet -m "sync: ${PROJECT_NAME} $(date -u +%Y-%m-%dT%H:%M:%SZ)"

    # Push (retry once on conflict)
    if ! git push --quiet origin "$PROJECT_NAME" 2>/dev/null; then
        # Pull, merge (CRDT), and retry
        git fetch --quiet origin "$PROJECT_NAME" 2>/dev/null
        if git merge --quiet "origin/${PROJECT_NAME}" --no-edit 2>/dev/null; then
            git push --quiet origin "$PROJECT_NAME" 2>/dev/null || \
                log_warn "weave-state push failed — will retry on next commit"
        fi
    fi
fi

# Return to main so we don't leave the repo on a project branch
git checkout --quiet main 2>/dev/null || true

cd "$ORIG_DIR" 2>/dev/null || true
exit 0
