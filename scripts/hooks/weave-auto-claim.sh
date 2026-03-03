#!/usr/bin/env bash
# weave-auto-claim.sh — lefthook pre-commit hook
# Automatically claims modified entities via weave-mcp, warns on conflicts.
#
# Flow:
#   1. Self-update from weave-state canonical (if newer version available)
#   2. Pull latest weave-state for this project
#   3. Merge remote CRDT state with local .weave/state.automerge
#   4. For each staged file, find entities and claim them
#   5. Warn (non-blocking) if another agent already claimed an entity
#
# Exit 0 always (warn-only mode). Set WEAVE_CLAIM_BLOCK=1 to fail on conflicts.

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

    # Pre-commit: freshen main ref from remote (~200ms, fail-safe)
    git -C "$ws_repo" fetch --quiet origin main:main 2>/dev/null || true

    # Read canonical version from git object store (no checkout needed)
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
AGENT_ID="${WEAVE_AGENT_ID:-$(hostname -s)-$(whoami)}"
BRANCH="$(git symbolic-ref --short HEAD 2>/dev/null || echo 'detached')"
BLOCK_ON_CONFLICT="${WEAVE_CLAIM_BLOCK:-0}"

# Colors
YELLOW='\033[0;33m'
RED='\033[0;31m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
NC='\033[0m'

log_warn()  { echo -e "${YELLOW}[weave]${NC} $*" >&2; }
log_err()   { echo -e "${RED}[weave]${NC} $*" >&2; }
log_ok()    { echo -e "${GREEN}[weave]${NC} $*" >&2; }
log_info()  { echo -e "${CYAN}[weave]${NC} $*" >&2; }

# Check if weave-mcp is available
if ! command -v weave-mcp &>/dev/null; then
    exit 0
fi

# --- Step 1: Sync weave-state ---
sync_remote_state() {
    if [[ ! -d "$WEAVE_STATE_REPO/.git" ]]; then
        git clone --quiet "$WEAVE_STATE_REMOTE" "$WEAVE_STATE_REPO" 2>/dev/null || return 0
    fi

    (
        cd "$WEAVE_STATE_REPO" || return 0
        git fetch --quiet origin "$PROJECT_NAME" 2>/dev/null || return 0
    )

    if git -C "$WEAVE_STATE_REPO" rev-parse --verify "origin/${PROJECT_NAME}" &>/dev/null; then
        local remote_state="/tmp/weave-remote-state.automerge"
        git -C "$WEAVE_STATE_REPO" show "origin/${PROJECT_NAME}:state.automerge" > "$remote_state" 2>/dev/null || return 0

        mkdir -p "$WEAVE_DIR"
        if [[ -f "$STATE_FILE" ]] && [[ -f "$remote_state" ]] && [[ -s "$remote_state" ]]; then
            local merge_script="${WEAVE_STATE_REPO}/automerge-merge.mjs"
            if [[ -f "$merge_script" ]]; then
                bun run "$merge_script" "$STATE_FILE" "$remote_state" 2>/dev/null || true
            fi
        elif [[ -f "$remote_state" ]] && [[ -s "$remote_state" ]]; then
            cp "$remote_state" "$STATE_FILE"
        fi
    fi
}

# --- Step 2: Build and send MCP messages ---
process_staged_files() {
    local staged_files
    staged_files=$(git diff --cached --name-only --diff-filter=ACMR)
    [[ -z "$staged_files" ]] && return 0

    # Filter to weave-parseable file types
    local parseable_files=()
    while IFS= read -r file; do
        [[ -z "$file" ]] && continue
        case "$file" in
            *.ts|*.tsx|*.js|*.jsx|*.py|*.go|*.rs|*.java|*.c|*.h|*.cpp|*.cc|*.cxx|*.hpp|*.hh|*.hxx|*.rb|*.cs|*.php|*.f90|*.json|*.yaml|*.yml|*.toml|*.md)
                parseable_files+=("$file")
                ;;
        esac
    done <<< "$staged_files"

    [[ ${#parseable_files[@]} -eq 0 ]] && return 0

    mkdir -p "$WEAVE_DIR"

    # Build all MCP messages: init → register → extract entities for each file
    local msg_id=10
    local tmpdir="/tmp/weave-hook-$$"
    mkdir -p "$tmpdir"

    local input_file="${tmpdir}/input.jsonl"
    cat > "$input_file" <<INIT
{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"weave-hook","version":"0.1"}}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"weave_agent_register","arguments":{"agent_id":"${AGENT_ID}","branch":"${BRANCH}"}}}
INIT

    # Add extract_entities for each file
    local file_id_map="${tmpdir}/file_ids.txt"
    > "$file_id_map"
    for file in "${parseable_files[@]}"; do
        echo "{\"jsonrpc\":\"2.0\",\"id\":${msg_id},\"method\":\"tools/call\",\"params\":{\"name\":\"weave_extract_entities\",\"arguments\":{\"file_path\":\"${file}\"}}}" >> "$input_file"
        echo "${msg_id}:${file}" >> "$file_id_map"
        ((msg_id++))
    done

    # Send all messages to weave-mcp with delays between each line
    local response_file="${tmpdir}/response.jsonl"
    {
        while IFS= read -r line; do
            echo "$line"
            sleep 0.15
        done < "$input_file"
        sleep 0.8
    } | WEAVE_REPO="$REPO_ROOT" timeout 20 weave-mcp 2>/dev/null > "$response_file"

    [[ ! -s "$response_file" ]] && { rm -r "$tmpdir" 2>/dev/null; return 0; }

    # Parse entity extraction results, build claim messages
    local claim_input="${tmpdir}/claim_input.jsonl"
    local claim_id_map="${tmpdir}/claim_ids.txt"
    cat > "$claim_input" <<INIT2
{"jsonrpc":"2.0","id":0,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"weave-hook","version":"0.1"}}}
{"jsonrpc":"2.0","method":"notifications/initialized"}
INIT2
    > "$claim_id_map"

    local claim_id=100
    local has_claims=0

    while IFS=: read -r rid file; do
        # Extract entity names from the response for this request ID
        local entities
        entities=$(python3 -c "
import sys, json
for line in open('${response_file}'):
    line = line.strip()
    if not line: continue
    try:
        obj = json.loads(line)
        if obj.get('id') == ${rid} and 'result' in obj:
            for c in obj['result'].get('content', []):
                if c.get('type') == 'text':
                    for e in json.loads(c['text']):
                        print(e['name'])
    except: pass
" 2>/dev/null)

        [[ -z "$entities" ]] && continue

        while IFS= read -r ename; do
            [[ -z "$ename" ]] && continue
            echo "{\"jsonrpc\":\"2.0\",\"id\":${claim_id},\"method\":\"tools/call\",\"params\":{\"name\":\"weave_claim_entity\",\"arguments\":{\"agent_id\":\"${AGENT_ID}\",\"file_path\":\"${file}\",\"entity_name\":\"${ename}\"}}}" >> "$claim_input"
            echo "${claim_id}:${file}:${ename}" >> "$claim_id_map"
            ((claim_id++))
            has_claims=1
        done <<< "$entities"
    done < "$file_id_map"

    [[ "$has_claims" -eq 0 ]] && { rm -r "$tmpdir" 2>/dev/null; return 0; }

    # Send claim messages
    local claim_response="${tmpdir}/claim_response.jsonl"
    {
        while IFS= read -r line; do
            echo "$line"
            sleep 0.1
        done < "$claim_input"
        sleep 0.8
    } | WEAVE_REPO="$REPO_ROOT" timeout 20 weave-mcp 2>/dev/null > "$claim_response"

    [[ ! -s "$claim_response" ]] && { rm -r "$tmpdir" 2>/dev/null; return 0; }

    # Parse claim results
    local conflicts=0
    local claimed=0

    while IFS=: read -r cid cfile cname; do
        local result
        result=$(python3 -c "
import sys, json
for line in open('${claim_response}'):
    line = line.strip()
    if not line: continue
    try:
        obj = json.loads(line)
        if obj.get('id') == ${cid}:
            if 'error' in obj:
                print('SKIP')
            elif 'result' in obj:
                for c in obj['result'].get('content', []):
                    if c.get('type') == 'text':
                        data = json.loads(c['text'])
                        r = data.get('result', '')
                        if isinstance(r, dict) and 'AlreadyClaimed' in r:
                            print('CONFLICT:' + r['AlreadyClaimed']['by'])
                        else:
                            print('OK')
                        for w in data.get('dependency_warnings', []):
                            print('DEPWARN:' + w.get('entity_name','?') + ':' + w.get('claimed_by','?'))
    except: pass
" 2>/dev/null)

        while IFS= read -r line; do
            case "$line" in
                OK)
                    ((claimed++)) ;;
                CONFLICT:*)
                    local owner="${line#CONFLICT:}"
                    if [[ "$owner" != "$AGENT_ID" ]]; then
                        log_warn "CLAIMED by ${owner}: ${cfile}::${cname}"
                        ((conflicts++))
                    else
                        ((claimed++))
                    fi
                    ;;
                DEPWARN:*)
                    local detail="${line#DEPWARN:}"
                    log_warn "Dependency overlap: ${cfile}::${cname} → ${detail}"
                    ;;
                SKIP) ;;
            esac
        done <<< "$result"
    done < "$claim_id_map"

    # Clean up
    rm -r "$tmpdir" 2>/dev/null

    if [[ $claimed -gt 0 ]]; then
        log_ok "Claimed ${claimed} entities as ${AGENT_ID}"
    fi

    if [[ $conflicts -gt 0 ]]; then
        log_warn "${conflicts} entity conflict(s) — another dev is working in these areas"
        if [[ "$BLOCK_ON_CONFLICT" == "1" ]]; then
            log_err "Commit blocked (WEAVE_CLAIM_BLOCK=1). Coordinate or unset to proceed."
            return 1
        fi
    fi

    return 0
}

# --- Main ---
sync_remote_state
process_staged_files
exit 0
