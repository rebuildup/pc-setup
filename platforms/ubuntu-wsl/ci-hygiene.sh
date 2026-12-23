#!/usr/bin/env bash
# CI hygiene for self-hosted GitHub Actions runner fleets on WSL2.
# Installed as a systemd user unit (ci-hygiene.service/.timer) by
# scripts/converge.sh on WSL hosts. Conservative by design:
#   - docker: only resources unused for >72h; running containers and their
#     images/networks are never touched
#   - _work: regenerable build dirs (target/, node_modules, .next,
#     DerivedData) — repo checkouts with no writes in 24h are cleaned
#     entirely; fresh checkouts still drop regenerable dirs untouched
#     for >7 days
#   - journald: vacuum to a bounded size so runner/job logs cannot fill the
#     distribution filesystem
#   - fstrim: discard freed blocks so the sparse VHDX returns space to the
#     Windows host
#   - sibling distros: other Running WSL distros on the same host get the
#     same docker prune + fstrim via wsl.exe interop (e.g. tastile-perm,
#     whose dockerd build cache otherwise grows without bound, #368).
#     Stopped distros are never started just to clean them.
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

# --- _work: delete regenerable build dirs in stale repo checkouts ---
# Granularity is per repo checkout (_work/<repo>/), not per runner: a
# runner busy on repo A says nothing about repo B's stale target/. A
# checkout is "fresh" when any entry inside was modified in the last 24h
# — find exits at the first hit, and timeout bounds the scan on huge
# stale trees (timeout => treated as fresh => skipped, conservative).
fresh_file=$(mktemp "${TMPDIR:-/tmp}/ci-hygiene-fresh.XXXXXX")
for work in "$HOME"/actions-runner-*/_work; do
  [ -d "$work" ] || continue
  for repo in "$work"/*/; do
    [ -d "$repo" ] || continue
    rname=$(basename "$repo")
    # runner bookkeeping dirs are not repo checkouts
    case "$rname" in _*) continue ;; esac
    # Stale only when find completes successfully AND finds no entry
    # modified in the last 24h. Timeout (124) or any find error is
    # treated as unverifiable => skip, never clean on uncertainty.
    : >"$fresh_file"
    if ! timeout 60 find "$repo" -xdev -mmin -1440 -print -quit \
      >"$fresh_file" 2>/dev/null; then
      log "skip $rname (scan unverifiable)"
      continue
    fi
    if [ ! -s "$fresh_file" ]; then
      # Nothing written in 24h: regenerable build dirs are safe to drop.
      # target/ (cargo, gradle), node_modules, .next, DerivedData.
      if find "$repo" -xdev -type d \
        \( -name target -o -name node_modules -o -name .next -o -name DerivedData \) \
        -prune -exec rm -rf {} + 2>/dev/null; then
        log "cleaned stale build dirs in $rname"
      fi
    else
      # Fresh checkout: still drop regenerable dirs with no writes in
      # >7 days (checked out daily but not rebuilt by recent jobs).
      # The dir scan is depth-bounded and timed; timeout/error => skip.
      while IFS= read -r -d '' d; do
        : >"$fresh_file"
        if timeout 30 find "$d" -xdev -maxdepth 4 -mmin -10080 \
          -print -quit >"$fresh_file" 2>/dev/null && [ ! -s "$fresh_file" ]; then
          rm -rf "$d" && log "removed stale $d"
        fi
      done < <(timeout 120 find "$repo" -xdev -type d \
        \( -name target -o -name node_modules -o -name .next -o -name DerivedData \) \
        -prune -print0 2>/dev/null)
      log "skip $rname build dirs (fresh <24h)"
    fi
  done
  # stale _temp files (>1 day) — runner cleans these per job anyway
  find "$work/_temp" -xdev -type f -mtime +1 -delete 2>/dev/null \
    || printf 'warn: temp file cleanup under %s failed\n' "$work/_temp" >&2
done
rm -f "$fresh_file"

# --- journald: keep runner/job logs bounded ---
if command -v journalctl >/dev/null 2>&1; then
  journalctl --user --vacuum-size=50M >/dev/null 2>&1 \
    || printf 'warn: user journal vacuum failed\n' >&2
  journalctl --vacuum-size=200M >/dev/null 2>&1 \
    || printf 'warn: system journal vacuum failed\n' >&2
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

# --- sibling WSL distros: same docker prune + fstrim via interop ---
# Only distros already Running are touched: `wsl.exe -d` on a stopped
# distro would boot it. The prune is idempotent, so the current distro
# appearing in the list again is harmless (WSL_DISTRO_NAME is not
# reliably set in every session type, so self is not excluded).
wsl_exe=/mnt/c/Windows/System32/wsl.exe
if [ -x "$wsl_exe" ]; then
  while IFS= read -r dname; do
    [ -n "$dname" ] || continue
    if "$wsl_exe" -d "$dname" -e bash -lc '
        if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then
          docker system prune -af --filter "until=72h" &&
          docker volume prune -f
        fi
        sudo -n fstrim -av >/dev/null 2>&1 \
          || printf "warn: fstrim failed\n" >&2
      ' >/dev/null 2>&1 </dev/null; then
      log "sibling distro $dname pruned"
    else
      log "WARN: sibling distro $dname prune skipped or failed"
    fi
  done < <("$wsl_exe" -l -v 2>/dev/null | tr -d '\0' \
    | awk '/Running/ { n=$1; if (n=="*") n=$2; print n }')
fi

log "done"
