# Dev Server Cleanup Service

Automated cleanup service for development servers. Kills orphaned processes, prunes Docker waste, and cleans stale caches.

## What it Cleans

| Category | Action | Safety |
|----------|--------|--------|
| Orphaned Claude subagents | Kill `stream-json` processes >2h old with dead parents | Never kills interactive sessions |
| Orphaned Node processes | Kill orphaned node processes >24h old (ppid=1) | Skips vibe-kanban, claude-mem |
| Docker dangling images | `docker image prune -f` | Only removes `<none>` tagged images |
| Docker build cache | Prune cache >7 days old | Keeps recent builds |
| Docker volumes | Remove orphaned volumes | Only dangling (LINKS=0) |
| Temp files | Clean `/tmp/claude*` >1 day old | Only claude artifacts |
| Logs | Rotate claude-mem logs >7 days | Keeps recent logs |
| npm cache | `npm cache clean` | Aggressive mode only |
| Snap revisions | Remove disabled/old snaps | Aggressive mode only |

## Quick Start

```bash
# Dry-run (see what would be cleaned)
./dev-server-cleanup.sh --dry-run

# Run cleanup
./dev-server-cleanup.sh

# Aggressive mode (also npm cache + snap)
./dev-server-cleanup.sh --aggressive

# Quiet mode (for cron, errors only)
./dev-server-cleanup.sh --quiet
```

## Installation

### Cron (recommended for headless servers)

```bash
# Daily at 2:00 AM VNT (19:00 UTC)
0 19 * * * /path/to/dev-server-cleanup.sh --quiet >> ~/.local/log/dev-cleanup/cron.log 2>&1
```

### Systemd Timer (requires linger)

```bash
# Copy units
cp dev-cleanup.service dev-cleanup.timer ~/.config/systemd/user/

# Enable timer
loginctl enable-linger $USER
systemctl --user daemon-reload
systemctl --user enable --now dev-cleanup.timer
```

## Files

| File | Purpose |
|------|---------|
| `dev-server-cleanup.sh` | Main cleanup script |
| `dev-server-cleanup.conf` | Configuration (thresholds, paths, age limits) |
| `dev-cleanup.service` | Systemd service unit |
| `dev-cleanup.timer` | Systemd timer (daily at 19:00 UTC) |

## Configuration

Edit `dev-server-cleanup.conf` to adjust:
- `CLAUDE_MAX_AGE_SECONDS` — orphaned agent kill threshold (default: 2h)
- `NODE_MAX_AGE_SECONDS` — orphaned node kill threshold (default: 24h)
- `DOCKER_CACHE_MAX_AGE` — build cache prune age (default: 7d)
- `DISK_USAGE_THRESHOLD` — skip cleanup below this % (default: 70%)

## Safety

- Lock file prevents concurrent runs
- Never kills interactive claude sessions (only `stream-json` subagents)
- Never removes active Docker volumes
- Skips cleanup if disk <70% (non-aggressive mode)
- Logs everything to `~/.local/log/dev-cleanup/`
