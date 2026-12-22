#!/usr/bin/env bash
# Verify the stable hoxay install (macOS).
#
# Checks: installed app in ~/Applications, bundle id, recorded release
# commit vs the release checkout, the actual launch target, Launch
# Services / Spotlight discovery, and with --live the running process.
#
# The bundle id is checked instead of the product name: the id is the
# upgrade identity and stays with the herdr-t3 value, while the product name
# changed with the hoxay rename.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=hoxay/state.sh
. "$HERE/state.sh"

migrate_legacy_state_dir
STATE_DIR="$(state_dir)"
APPS_DIR="$(apps_dir)"
CURRENT_FILE="$STATE_DIR/current"
APP_FILE="$STATE_DIR/current_app"
INSTALLED_FILE="$STATE_DIR/installed"
flavor="$(current_flavor "$STATE_DIR")"
LIVE=0; [[ "${1:-}" == "--live" ]] && LIVE=1

fail() { echo "[hoxay] FAIL: $*" >&2; exit 1; }

[[ -f "$CURRENT_FILE" ]] || fail "not installed ($CURRENT_FILE missing)"
name="$(cat "$CURRENT_FILE")"
release="$STATE_DIR/releases/$name"
[[ -d "$release/.git" ]] || fail "release dir missing: $release"

app=""
if [[ -f "$APP_FILE" ]]; then
  recorded="$(cat "$APP_FILE")"
  if [[ -d "$recorded" ]]; then
    app="$recorded"
  fi
fi
if [[ -z "$app" ]]; then
  built="$(built_app_of "$release" "$flavor")"
  if [[ -n "$built" ]]; then
    candidate="$APPS_DIR/$(staged_app_name "$built")"
    if [[ -d "$candidate" ]]; then
      app="$candidate"
    fi
  fi
fi
[[ -n "$app" ]] || fail "installed app missing for $name (no current_app pointer, no staged app)"
[[ -x "$(app_executable_path "$app")" ]] || fail "app executable missing: $app"
expected_bid="$(bundle_id_for_flavor "$flavor")"
bid="$(bundle_id_of "$app")"
[[ "$bid" == "$expected_bid" ]] || fail "bundle id mismatch: ${bid:-none} != $expected_bid (flavor=$flavor)"
version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$app/Contents/Info.plist" 2>/dev/null || echo unknown)"

commit="$(git -C "$release" rev-parse HEAD)"
if [[ -f "$INSTALLED_FILE" ]]; then
  recorded_commit="$(sed -n 2p "$INSTALLED_FILE")"
  [[ "$recorded_commit" == "$commit" ]] || fail "installed commit $recorded_commit != release HEAD $commit"
fi
echo "[hoxay] installed: $name @ ${commit:0:12} -> $app (v$version, $bid, $flavor)"

# The recorded flavor must match a build artifact in the release checkout;
# a mismatch means the release dir was built with the other backend.
if [[ -z "$(built_app_of "$release" "$flavor")" && -n "$(built_app_of "$release")" ]]; then
  echo "[hoxay] WARN: flavor=$flavor but release $name only has the other flavor's build output" >&2
fi

# Single launch-candidate contract (rebuildup/pc-setup#479): exactly one
# app carrying a managed bundle id may be reachable through Launch
# Services or the Spotlight index — the staged canonical app. Non-current
# bundles stay on disk as rollback artifacts but must sit outside every
# discovery surface: archived under the never-indexed state dir and
# unregistered from Launch Services.
[[ -e "$STATE_DIR/.metadata_never_index" ]] \
  || fail "state dir is not Spotlight-excluded ($STATE_DIR/.metadata_never_index missing); run install.sh or update.sh"

# A non-canonical managed app still staged in the apps dir is discoverable
# by Spotlight and Launchpad — lifecycle runs archive it, so its presence
# means the contract was not applied.
siblings=0
while IFS= read -r other; do
  if [[ -z "$other" || "$other" == "$app" ]]; then
    continue
  fi
  siblings=$((siblings + 1))
  echo "[hoxay] FAIL: non-canonical managed app still staged: $other" >&2
done <<EOF
$(apps_with_bundle_id "$APPS_DIR")
EOF
[[ "$siblings" == "0" ]] \
  || fail "$siblings non-canonical app(s) in $APPS_DIR; run install.sh, update.sh or rollback.sh to archive them"

# Launch Services: every registered record with a managed bundle id must
# resolve to the canonical app. Stale records for deleted paths count —
# they still surface as launch candidates until unregistered.
while IFS=$'\t' read -r cand _; do
  [[ -n "$cand" ]] || continue
  same_app_path "$cand" "$app" && continue
  fail "Launch Services registers non-canonical app: $cand"
done < <(lsregister_managed_apps)
echo "[hoxay] launch candidates: unique ($app)"

# Launch Services discovery (not just file existence).
# `lsregister -f` re-registers the app, then poll the LaunchServices
# database itself through NSWorkspace — the same lookup `open -b`,
# Launchpad and Spotlight app results are built on.
#
# Do NOT gate on `mdfind kMDItemCFBundleIdentifier`: that reads the
# Spotlight *index*, which lags registration and can stay read-only or
# disabled on machines whose data volume is mounted read-only or full —
# in that state mdfind can never return the bundle and verify would
# false-FAIL forever regardless of retries (rebuildup/pc-setup#245).
if [[ "$APPS_DIR" != "$HOME/Applications" ]]; then
  echo "[hoxay] launch services: skipped (apps dir $APPS_DIR is not the standard location)"
else
  if [[ -x "$LSREGISTER" ]]; then
    "$LSREGISTER" -f "$app" >/dev/null 2>&1 \
      || log "warn: lsregister failed for $app"
  fi
  # After an install the Launch Services database keeps resolving the shared
  # bundle id to the previously registered app for a while (both the pre- and
  # the post-rename build carry the same bundle id), so the lookup needs a
  # settling window before it is a verdict (observed on a real macOS host:
  # the same check failed right after the update and passed two minutes
  # later).
  ls_ok=0
  for _ in $(seq 1 60); do
    resolved="$(osascript -l JavaScript -e \
      'ObjC.import("AppKit"); var u = $.NSWorkspace.sharedWorkspace.URLForApplicationWithBundleIdentifier("'"$expected_bid"'"); u ? ObjC.unwrap(u.path) : ""' \
      2>/dev/null)" || resolved=""
    if [[ "$resolved" == "$app" ]]; then
      ls_ok=1
      break
    fi
    sleep 1
  done
  [[ "$ls_ok" == "1" ]] \
    || fail "Launch Services does not resolve $expected_bid to $app after 60s"
  echo "[hoxay] launch services: $app"

  # Spotlight uniqueness (rebuildup/pc-setup#479): the index must expose
  # exactly the canonical app. Index lag or a disabled index is
  # UNVERIFIED, never PASS — but a visible non-canonical entry still
  # FAILs. Entries under a .noindex/dot-directory ancestor or a
  # .metadata_never_index marker are stale index state, not launch
  # candidates.
  spot_canonical=0; spot_dups=0
  while IFS= read -r cand; do
    [[ -n "$cand" && -d "$cand" ]] || continue
    if same_app_path "$cand" "$app"; then
      spot_canonical=1
      continue
    fi
    if spotlight_excluded "$cand"; then
      echo "[hoxay] note: Spotlight index still lists excluded artifact: $cand" >&2
      continue
    fi
    echo "[hoxay] FAIL: Spotlight lists non-canonical app: $cand" >&2
    spot_dups=$((spot_dups + 1))
  done < <(spotlight_managed_apps)
  [[ "$spot_dups" == "0" ]] \
    || fail "Spotlight exposes $spot_dups non-canonical hoxay app(s)"
  if [[ "$spot_canonical" == "1" ]]; then
    echo "[hoxay] spotlight index: unique ($app)"
  else
    echo "[hoxay] spotlight uniqueness: UNVERIFIED (canonical app not in the index yet; lag or disabled index, #245)" >&2
  fi
fi

if [[ "$LIVE" == "1" ]]; then
  # Layer 1: the installed app process is actually running.
  exe_path="$(app_executable_path "$app")"
  pgrep -f "$exe_path" >/dev/null \
    || fail "app is not running (run launch.sh)"
  echo "[hoxay] live: app process running ($app)"
  # Layer 2: the herdr endpoint the app will use exists.
  sock="${HERDR_SOCKET:-$HOME/.config/herdr/herdr.sock}"
  [[ -S "$sock" ]] || fail "herdr socket not present: $sock (is herdr running?)"
  echo "[hoxay] live: herdr socket present: $sock"
  # Layer 3: the running app's Main process reports a live herdr snapshot
  # via bridge-status.json — proof the GUI bridge reached herdr, not just
  # that a process and a socket exist. The status directory is flavor
  # dependent: Electron derives userData from productName (hoxay.app ->
  # "hoxay"), while CPUI keeps the herdr-t3 wire-name profile dir
  # (ui-cpui startup::config_dir). A stale file under the wrong flavor's
  # directory must not shadow the live one — pick by flavor first.
  app_data_name="$(basename "$app" .app)"
  if [[ "$flavor" == "cpui" ]]; then
    status="$HOME/Library/Application Support/herdr-t3/bridge-status.json"
  else
    status="$HOME/Library/Application Support/$app_data_name/bridge-status.json"
    if [[ ! -f "$status" ]]; then
      status="$HOME/Library/Application Support/herdr-t3/bridge-status.json"
    fi
  fi
  [[ -f "$status" ]] || fail "no bridge-status.json at $status (app too old or never connected)"
  python3 - "$status" <<'PYEOF' || fail "bridge-status.json reports failure or is stale: $(cat "$status" 2>/dev/null)"
import json, sys, time, calendar
d = json.load(open(sys.argv[1]))
age = time.time() - calendar.timegm(time.strptime(d["at"][:19], "%Y-%m-%dT%H:%M:%S"))
assert d.get("ok") is True, d.get("detail")
assert age < 300, f"status is {int(age)}s old"
print(f"[hoxay] live: bridge reports '{d['detail']}' via {d['herdr']}")
PYEOF
fi
