#!/usr/bin/env bash
# dev-server-cleanup.sh — Automated dev server resource cleanup
# Usage: dev-server-cleanup.sh [--dry-run] [--aggressive] [--quiet]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CONF_FILE="${SCRIPT_DIR}/dev-server-cleanup.conf"

# ─── Defaults ────────────────────────────────────────────────────────────────
DRY_RUN=false
AGGRESSIVE=false
QUIET=false
TOTAL_RECLAIMED_MB=0
TOTAL_PROCESSES_KILLED=0

# ─── Load config ─────────────────────────────────────────────────────────────
if [[ -f "$CONF_FILE" ]]; then
    # shellcheck source=dev-server-cleanup.conf
    source "$CONF_FILE"
else
    echo "WARN: Config not found at $CONF_FILE, using defaults"
    CLAUDE_MAX_AGE_SECONDS=7200
    NODE_MAX_AGE_SECONDS=86400
    DOCKER_CACHE_MAX_AGE="168h"
    TMP_MAX_AGE_DAYS=1
    LOG_MAX_AGE_DAYS=7
    NPX_CACHE_MAX_AGE_DAYS=30
    DISK_USAGE_THRESHOLD=70
    LOG_DIR="$HOME/.local/log/dev-cleanup"
    LOCK_FILE="/tmp/dev-server-cleanup.lock"
    CLAUDE_MEM_DB="$HOME/.claude-mem/claude-mem.db"
    CLAUDE_MEM_LOGS="$HOME/.claude-mem/logs"
    NPM_CACHE="$HOME/.npm"
    NPX_CACHE="$HOME/.npm/_npx"
fi

# ─── Parse args ──────────────────────────────────────────────────────────────
for arg in "$@"; do
    case "$arg" in
        --dry-run)    DRY_RUN=true ;;
        --aggressive) AGGRESSIVE=true ;;
        --quiet)      QUIET=true ;;
        --help|-h)
            echo "Usage: $0 [--dry-run] [--aggressive] [--quiet]"
            echo "  --dry-run      Show what would be cleaned without doing it"
            echo "  --aggressive   Also clean npm cache, snap old revisions"
            echo "  --quiet        Only output errors (for cron/timer)"
            exit 0
            ;;
        *) echo "Unknown arg: $arg"; exit 1 ;;
    esac
done

# ─── Logging ─────────────────────────────────────────────────────────────────
mkdir -p "$LOG_DIR"
LOG_FILE="${LOG_DIR}/cleanup-$(date +%Y%m%d-%H%M%S).log"

log() {
    local msg="[$(date '+%Y-%m-%d %H:%M:%S')] $1"
    echo "$msg" >> "$LOG_FILE"
    if [[ "$QUIET" == false ]]; then
        echo "$msg"
    fi
}

log_error() {
    local msg="[$(date '+%Y-%m-%d %H:%M:%S')] ERROR: $1"
    echo "$msg" >> "$LOG_FILE"
    echo "$msg" >&2
}

# ─── Lock file ───────────────────────────────────────────────────────────────
acquire_lock() {
    if [[ -f "$LOCK_FILE" ]]; then
        local lock_pid
        lock_pid=$(cat "$LOCK_FILE" 2>/dev/null || echo "")
        if [[ -n "$lock_pid" ]] && kill -0 "$lock_pid" 2>/dev/null; then
            log_error "Another cleanup is running (PID $lock_pid). Exiting."
            exit 1
        fi
        log "Removing stale lock file (PID $lock_pid no longer running)"
        rm -f "$LOCK_FILE"
    fi
    echo $$ > "$LOCK_FILE"
    trap 'rm -f "$LOCK_FILE"' EXIT
}

# ─── Resource snapshot ───────────────────────────────────────────────────────
report_status() {
    local label="$1"
    log "=== $label ==="
    log "Memory: $(free -h | awk '/^Mem:/{print "Used: "$3"/"$2, "Free: "$4, "Available: "$7}')"
    log "Swap:   $(free -h | awk '/^Swap:/{print "Used: "$3"/"$2, "Free: "$4}')"
    log "Disk:   $(df -h / | awk 'NR==2{print "Used: "$3"/"$2, "Avail: "$4, "Use%: "$5}')"
}

# ─── Helpers ─────────────────────────────────────────────────────────────────

# Parse ps etime format [[DD-]HH:]MM:SS → total seconds
# Uses 10# prefix to force decimal (avoids octal error on 08, 09)
parse_etime() {
    local etime_raw="$1"
    local total=0
    if [[ "$etime_raw" =~ ^([0-9]+)-([0-9]+):([0-9]+):([0-9]+)$ ]]; then
        total=$(( 10#${BASH_REMATCH[1]}*86400 + 10#${BASH_REMATCH[2]}*3600 + 10#${BASH_REMATCH[3]}*60 + 10#${BASH_REMATCH[4]} ))
    elif [[ "$etime_raw" =~ ^([0-9]+):([0-9]+):([0-9]+)$ ]]; then
        total=$(( 10#${BASH_REMATCH[1]}*3600 + 10#${BASH_REMATCH[2]}*60 + 10#${BASH_REMATCH[3]} ))
    elif [[ "$etime_raw" =~ ^([0-9]+):([0-9]+)$ ]]; then
        total=$(( 10#${BASH_REMATCH[1]}*60 + 10#${BASH_REMATCH[2]} ))
    fi
    echo "$total"
}

# ─── Cleanup Functions ───────────────────────────────────────────────────────

cleanup_orphan_claude_agents() {
    log "--- Orphaned Claude subagents (>${CLAUDE_MAX_AGE_SECONDS}s old) ---"
    local count=0

    # Find claude stream-json processes
    while IFS= read -r line; do
        local pid ppid etime_raw
        pid=$(echo "$line" | awk '{print $1}')
        ppid=$(echo "$line" | awk '{print $2}')
        etime_raw=$(echo "$line" | awk '{print $3}')

        local total_seconds
        total_seconds=$(parse_etime "$etime_raw")

        # Skip if too young
        if (( total_seconds < CLAUDE_MAX_AGE_SECONDS )); then
            continue
        fi

        # Check if parent is init (ppid=1) or parent is dead
        local parent_alive=false
        if [[ "$ppid" != "1" ]] && kill -0 "$ppid" 2>/dev/null; then
            # Check if parent is an interactive claude session (has a tty)
            local parent_tty
            parent_tty=$(ps -o tty= -p "$ppid" 2>/dev/null || echo "?")
            if [[ "$parent_tty" != "?" && "$parent_tty" != "" ]]; then
                parent_alive=true
            fi
        fi

        if [[ "$parent_alive" == true ]]; then
            continue
        fi

        count=$((count + 1))
        if [[ "$DRY_RUN" == true ]]; then
            log "  [DRY-RUN] Would kill PID $pid (age: ${etime_raw}, ppid: $ppid)"
        else
            kill -TERM "$pid" 2>/dev/null && log "  Killed PID $pid (age: ${etime_raw})" || true
        fi
    done < <(ps -eo pid,ppid,etime,args 2>/dev/null | grep 'claude.*stream-json' | grep -v grep | awk '{print $1, $2, $3}')

    # Also catch orphaned claude node processes (common pattern)
    while IFS= read -r line; do
        local pid ppid etime_raw
        pid=$(echo "$line" | awk '{print $1}')
        ppid=$(echo "$line" | awk '{print $2}')
        etime_raw=$(echo "$line" | awk '{print $3}')

        local total_seconds
        total_seconds=$(parse_etime "$etime_raw")

        if (( total_seconds < CLAUDE_MAX_AGE_SECONDS )); then
            continue
        fi

        # Only kill if parent is dead
        if [[ "$ppid" != "1" ]] && kill -0 "$ppid" 2>/dev/null; then
            continue
        fi

        count=$((count + 1))
        if [[ "$DRY_RUN" == true ]]; then
            log "  [DRY-RUN] Would kill orphaned claude node PID $pid (age: ${etime_raw})"
        else
            kill -TERM "$pid" 2>/dev/null && log "  Killed orphaned claude node PID $pid (age: ${etime_raw})" || true
        fi
    done < <(ps -eo pid,ppid,etime,args 2>/dev/null | grep -E 'node.*claude' | grep -v grep | grep -v 'stream-json' | awk '{print $1, $2, $3}')

    TOTAL_PROCESSES_KILLED=$((TOTAL_PROCESSES_KILLED + count))
    log "  Claude agents cleaned: $count"
}

cleanup_orphan_node_processes() {
    log "--- Orphaned Node processes (>${NODE_MAX_AGE_SECONDS}s old) ---"
    local count=0

    while IFS= read -r line; do
        local pid ppid etime_raw
        pid=$(echo "$line" | awk '{print $1}')
        ppid=$(echo "$line" | awk '{print $2}')
        etime_raw=$(echo "$line" | awk '{print $3}')

        local total_seconds
        total_seconds=$(parse_etime "$etime_raw")

        if (( total_seconds < NODE_MAX_AGE_SECONDS )); then
            continue
        fi

        # Only kill truly orphaned (ppid=1) node processes
        if [[ "$ppid" != "1" ]]; then
            continue
        fi

        # Skip known long-running node services (vibe-kanban, claude-mem worker)
        local cmdline
        cmdline=$(ps -o args= -p "$pid" 2>/dev/null || echo "")
        if [[ "$cmdline" == *"vibe-kanban"* ]] || [[ "$cmdline" == *"claude-mem"* ]] || [[ "$cmdline" == *"headless"* ]]; then
            continue
        fi

        count=$((count + 1))
        if [[ "$DRY_RUN" == true ]]; then
            log "  [DRY-RUN] Would kill orphaned node PID $pid (age: ${etime_raw})"
        else
            kill -TERM "$pid" 2>/dev/null && log "  Killed orphaned node PID $pid (age: ${etime_raw})" || true
        fi
    done < <(ps -eo pid,ppid,etime,comm 2>/dev/null | grep -E '\bnode\b' | grep -v grep | awk '{print $1, $2, $3}')

    TOTAL_PROCESSES_KILLED=$((TOTAL_PROCESSES_KILLED + count))
    log "  Orphaned node processes cleaned: $count"
}

cleanup_docker_images() {
    log "--- Docker dangling images ---"
    if ! command -v docker &>/dev/null; then
        log "  Docker not found, skipping"
        return
    fi

    local dangling_count
    dangling_count=$(docker images -f "dangling=true" -q 2>/dev/null | wc -l)
    log "  Dangling images found: $dangling_count"

    if (( dangling_count > 0 )); then
        if [[ "$DRY_RUN" == true ]]; then
            log "  [DRY-RUN] Would remove $dangling_count dangling images"
            docker images -f "dangling=true" --format "  {{.Repository}}:{{.Tag}} {{.Size}} ({{.ID}})" 2>/dev/null >> "$LOG_FILE"
        else
            local output
            output=$(docker image prune -f 2>&1)
            log "  $output"
        fi
    fi
}

cleanup_docker_build_cache() {
    log "--- Docker build cache (older than ${DOCKER_CACHE_MAX_AGE}) ---"
    if ! command -v docker &>/dev/null; then
        log "  Docker not found, skipping"
        return
    fi

    if [[ "$DRY_RUN" == true ]]; then
        local cache_size
        cache_size=$(docker system df 2>/dev/null | awk '/Build Cache/{print $4}' || echo "unknown")
        log "  [DRY-RUN] Would prune build cache (reclaimable: ${cache_size})"
    else
        local output
        output=$(docker builder prune -f --filter "until=${DOCKER_CACHE_MAX_AGE}" 2>&1)
        log "  $output"
    fi
}

cleanup_docker_volumes() {
    log "--- Docker orphaned volumes ---"
    if ! command -v docker &>/dev/null; then
        log "  Docker not found, skipping"
        return
    fi

    # List volumes not attached to any container
    local orphaned
    orphaned=$(docker volume ls -f "dangling=true" -q 2>/dev/null || echo "")
    local count
    count=$(echo "$orphaned" | grep -c . 2>/dev/null || echo "0")

    if (( count > 0 )); then
        if [[ "$DRY_RUN" == true ]]; then
            log "  [DRY-RUN] Would remove $count orphaned volumes:"
            echo "$orphaned" | while read -r vol; do
                local size
                size=$(docker system df -v 2>/dev/null | grep "$vol" | awk '{print $NF}' || echo "unknown")
                log "    $vol ($size)"
            done
        else
            local output
            output=$(docker volume prune -f 2>&1)
            log "  $output"
        fi
    else
        log "  No orphaned volumes found"
    fi
}

cleanup_tmp_files() {
    log "--- Temp file cleanup (older than ${TMP_MAX_AGE_DAYS}d) ---"
    local count=0

    # Claude tmp artifacts
    while IFS= read -r f; do
        count=$((count + 1))
        if [[ "$DRY_RUN" == true ]]; then
            log "  [DRY-RUN] Would remove: $f"
        else
            rm -rf "$f" && log "  Removed: $f" || true
        fi
    done < <(find /tmp -maxdepth 1 -name "claude*" -mtime +"$TMP_MAX_AGE_DAYS" 2>/dev/null || true)

    while IFS= read -r f; do
        count=$((count + 1))
        if [[ "$DRY_RUN" == true ]]; then
            log "  [DRY-RUN] Would remove: $f"
        else
            rm -rf "$f" && log "  Removed: $f" || true
        fi
    done < <(find /tmp -maxdepth 1 -name "everything-claude*" -mtime +"$TMP_MAX_AGE_DAYS" 2>/dev/null || true)

    # Stale tmux sockets
    while IFS= read -r f; do
        count=$((count + 1))
        if [[ "$DRY_RUN" == true ]]; then
            log "  [DRY-RUN] Would remove: $f"
        else
            rm -rf "$f" && log "  Removed: $f" || true
        fi
    done < <(find /tmp -maxdepth 1 -name "tmux-*" -type d -mtime +"$TMP_MAX_AGE_DAYS" 2>/dev/null || true)

    log "  Temp items cleaned: $count"
}

cleanup_logs() {
    log "--- Log cleanup ---"
    local count=0

    # claude-mem logs
    if [[ -d "$CLAUDE_MEM_LOGS" ]]; then
        while IFS= read -r f; do
            count=$((count + 1))
            if [[ "$DRY_RUN" == true ]]; then
                log "  [DRY-RUN] Would remove: $f"
            else
                rm -f "$f" && log "  Removed: $f" || true
            fi
        done < <(find "$CLAUDE_MEM_LOGS" -name "*.log" -mtime +"$LOG_MAX_AGE_DAYS" 2>/dev/null || true)
    fi

    # claude-mem SQLite WAL checkpoint
    if [[ -f "$CLAUDE_MEM_DB" ]]; then
        if [[ "$DRY_RUN" == true ]]; then
            local wal_size
            wal_size=$(du -sh "${CLAUDE_MEM_DB}-wal" 2>/dev/null | awk '{print $1}' || echo "0")
            log "  [DRY-RUN] Would vacuum WAL (${wal_size})"
        else
            sqlite3 "$CLAUDE_MEM_DB" "PRAGMA wal_checkpoint(TRUNCATE);" 2>/dev/null && \
                log "  WAL checkpoint completed" || \
                log "  WAL checkpoint skipped (sqlite3 not available or DB locked)"
        fi
    fi

    # Rotate old cleanup logs (keep last 30 days)
    while IFS= read -r f; do
        count=$((count + 1))
        if [[ "$DRY_RUN" == false ]]; then
            rm -f "$f"
        fi
    done < <(find "$LOG_DIR" -name "cleanup-*.log" -mtime +30 2>/dev/null || true)

    log "  Log items cleaned: $count"
}

cleanup_npm_cache() {
    log "--- npm cache cleanup (aggressive) ---"
    if ! command -v npm &>/dev/null; then
        log "  npm not found, skipping"
        return
    fi

    local cache_size
    cache_size=$(du -sh "$NPM_CACHE" 2>/dev/null | awk '{print $1}' || echo "0")
    log "  npm cache size: $cache_size"

    if [[ "$DRY_RUN" == true ]]; then
        log "  [DRY-RUN] Would clean npm cache ($cache_size)"
    else
        npm cache clean --force 2>/dev/null && log "  npm cache cleaned" || log "  npm cache clean failed"
    fi

    # Clean stale npx caches
    if [[ -d "$NPX_CACHE" ]]; then
        local npx_count=0
        while IFS= read -r d; do
            npx_count=$((npx_count + 1))
            if [[ "$DRY_RUN" == false ]]; then
                rm -rf "$d"
            fi
        done < <(find "$NPX_CACHE" -maxdepth 1 -mtime +"$NPX_CACHE_MAX_AGE_DAYS" -type d 2>/dev/null || true)
        log "  Stale npx caches cleaned: $npx_count"
    fi
}

cleanup_snap_revisions() {
    log "--- Snap old revisions cleanup (aggressive) ---"
    if ! command -v snap &>/dev/null; then
        log "  snap not found, skipping"
        return
    fi

    local count=0
    while IFS= read -r line; do
        local pkg rev
        pkg=$(echo "$line" | awk '{print $1}')
        rev=$(echo "$line" | awk '{print $2}')
        if [[ -z "$pkg" || -z "$rev" ]]; then
            continue
        fi
        count=$((count + 1))
        if [[ "$DRY_RUN" == true ]]; then
            log "  [DRY-RUN] Would remove snap $pkg revision $rev"
        else
            sudo snap remove "$pkg" --revision="$rev" 2>/dev/null && \
                log "  Removed snap $pkg revision $rev" || \
                log "  Failed to remove snap $pkg revision $rev (needs sudo)"
        fi
    done < <(snap list --all 2>/dev/null | awk '/disabled/{print $1, $3}' || true)

    log "  Old snap revisions cleaned: $count"
}

# ─── Main ────────────────────────────────────────────────────────────────────
main() {
    acquire_lock

    log "=========================================="
    log "Dev Server Cleanup - $(date)"
    log "Mode: dry_run=$DRY_RUN aggressive=$AGGRESSIVE quiet=$QUIET"
    log "=========================================="

    report_status "BEFORE CLEANUP"

    # Check disk usage threshold for non-aggressive mode
    if [[ "$AGGRESSIVE" == false ]]; then
        local disk_pct
        disk_pct=$(df / | awk 'NR==2{gsub(/%/,"",$5); print $5}')
        if (( disk_pct < DISK_USAGE_THRESHOLD )); then
            log "Disk usage ${disk_pct}% < threshold ${DISK_USAGE_THRESHOLD}%, skipping disk cleanup"
            # Still clean processes even below threshold
            cleanup_orphan_claude_agents
            cleanup_orphan_node_processes
            report_status "AFTER CLEANUP"
            log "Done. Processes killed: $TOTAL_PROCESSES_KILLED"
            return 0
        fi
    fi

    # Always run these (safe, high-impact)
    cleanup_orphan_claude_agents
    cleanup_orphan_node_processes
    cleanup_docker_images
    cleanup_docker_build_cache
    cleanup_docker_volumes
    cleanup_tmp_files
    cleanup_logs

    # Aggressive-only
    if [[ "$AGGRESSIVE" == true ]]; then
        cleanup_npm_cache
        cleanup_snap_revisions
    fi

    report_status "AFTER CLEANUP"
    log "=========================================="
    log "Done. Processes killed: $TOTAL_PROCESSES_KILLED"
    log "=========================================="
}

main
