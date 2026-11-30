#!/usr/bin/env bash
# CI hygiene for self-hosted GitHub Actions runner fleets on WSL2.
# Installed as a systemd user unit (ci-hygiene.service/.timer) by
# scripts/converge.sh on WSL hosts. Conservative by design:
#   - docker: only resources unused for >72h; running containers and their
#     images/networks are never touched
#   - _work: regenerable build dirs (target/, node_modules, .next,
#     DerivedData) untouched for >7 days, and only inside runner dirs with
#     no active Runner.Worker — a busy runner is skipped entirely
#   - journald: vacuum to a bounded size so runner/job logs cannot fill the
#     distribution filesystem
set -uo pipefail
log() { echo "[ci-hygiene $(date -Is)] $*"; }

# --- docker: prune anything unused for more than 72h ---
if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
  if docker system prune -af --filter "until=72h"; then
    log "docker system prune done"
  else
    log "WARN: docker system prune failed"
  fi
  # volume prune has no until= filter; only unreferenced volumes are removed.
  # GH Actions service containers are deleted post-job, so their anonymous
  # volumes are already orphaned by the time this runs.
  if docker volume prune -f; then
    log "docker volume prune done"
  else
    log "WARN: docker volume prune failed"
  fi
fi

# --- _work: delete regenerable build dirs untouched for >7 days ---
# Runners with an active job are excluded entirely.
busy_dirs=$(pgrep -af 'actions-runner-[a-z0-9-]+/bin/Runner\.Worker' \
  | grep -o 'actions-runner-[a-z0-9-]*' | sort -u || true)
log "busy runner dirs: ${busy_dirs:-none}"

for work in "$HOME"/actions-runner-*/_work; do
  [ -d "$work" ] || continue
  name=$(basename "$(dirname "$work")")
  if printf '%s\n' "$busy_dirs" | grep -qx "$name"; then
    log "skip $name (job active)"
    continue
  fi
  # target/ (cargo, gradle), node_modules, .next, DerivedData — all
  # regenerable. -mtime +7 on the dir itself; a dir being written to has a
  # fresh mtime on at least its top level in practice, and 7 days of no
  # writes means no job has touched it.
  find "$work" -xdev -type d \
    \( -name target -o -name node_modules -o -name .next -o -name DerivedData \) \
    -prune -mtime +7 -print0 2>/dev/null |
  while IFS= read -r -d '' d; do
    sz=$(du -sh "$d" 2>/dev/null | cut -f1)
    rm -rf "$d" && log "removed $d ($sz)"
  done
  # stale _temp files (>1 day) — runner cleans these per job anyway
  find "$work/_temp" -xdev -type f -mtime +1 -delete 2>/dev/null || true
done

# --- journald: keep runner/job logs bounded ---
if command -v journalctl >/dev/null 2>&1; then
  journalctl --user --vacuum-size=50M >/dev/null 2>&1 || true
  journalctl --vacuum-size=200M >/dev/null 2>&1 || true
fi

# --- fstrim: return freed blocks to the sparse VHDX ---
# Deletions above only free space inside the guest; the ext4.vhdx on the
# Windows host shrinks only when the blocks are discarded. sudo -n keeps
# this non-interactive and silently skips hosts without passwordless sudo.
if command -v fstrim >/dev/null 2>&1; then
  if sudo -n fstrim -av >/dev/null 2>&1; then
    log "fstrim done"
  else
    log "WARN: fstrim skipped or failed"
  fi
fi

log "done"
