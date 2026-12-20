#!/bin/bash
# Real-machine (desktop) test, end to end.
#
# Builds the app and engine from example/xmonad.hs, installs them, waits for
# a configured, non-dry-run session, then runs the AX fixture harness against
# the running helper. On exit -- success or failure -- the helper is left
# running your own config again (or stopped, if it was not running), and any
# fixture windows are killed.
#
# This moves real windows and takes over the desktop, so it refuses to run
# while another window manager owns the session or Stage Manager is on, and
# needs a logged-in, unlocked desktop with Accessibility granted. A test
# result is written to build/device-test.log.
#
# Usage:
#   scripts/test-device.sh [--native-spaces] [--workspace-mod NAME]
#                          [--skip-install] [--keep-running-config]
#
# --native-spaces  Build the example config with nativeSpaces = True and run
#                  the nativeSpaces checks (needs 2-9 user Spaces and a
#                  normal, non-fullscreen Space to start from).
# --workspace-mod  Modifier name for the nativeSpaces chords (default option;
#                  must match the test config's modMask).
# --skip-install   Skip build+install; assume the example config is already
#                  installed and running, and only run the harness.
# --keep-running-config
#                  Leave the test build installed and running instead of
#                  restoring your config. For debugging a failure.
source "$(dirname "$0")/common.sh"
mac_only; need python3; need xcrun; need ghc; need cabal

NATIVE_SPACES=0
WORKSPACE_MOD=option
SKIP_INSTALL=0
KEEP=0
while [ $# -gt 0 ]; do
  case "$1" in
    --native-spaces) NATIVE_SPACES=1; shift ;;
    --workspace-mod) WORKSPACE_MOD="${2:?--workspace-mod needs a name}"; shift 2 ;;
    --skip-install) SKIP_INSTALL=1; shift ;;
    --keep-running-config) KEEP=1; shift ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

XMONAD_BIN="$HOME/.local/bin/xmonad"
[ -x "$XMONAD_BIN" ] || XMONAD_BIN="$(command -v xmonad || true)"
LOG="$ROOT/build/device-test.log"
mkdir -p "$ROOT/build"

# A status.json field as text, via python3 (no jq dependency).
status_get() { python3 -c "
import json, sys
try:
    with open('$SUPPORT/status.json') as handle:
        print(json.load(handle).get(sys.argv[1], ''))
except Exception:
    print('')
" "$1"; }

refuse() { echo "device-test: $*" >&2; exit 1; }

# --- Preflight: never touch the desktop when the run cannot be meaningful. ---
pgrep -q -x WindowServer && pgrep -q -x loginwindow \
  || refuse "no logged-in desktop session (WindowServer/loginwindow not running)"
if pgrep -x yabai >/dev/null 2>&1; then refuse "yabai is running; stop it first"; fi
if pgrep -x skhd >/dev/null 2>&1; then refuse "skhd is running; stop it first"; fi
if [ "$(defaults read com.apple.WindowManager GloballyEnabled 2>/dev/null || echo 0)" = "1" ]; then
  refuse "Stage Manager is on; the helper suspends tiling while it is on"
fi
if [ -n "$(command -v "$ROOT/scripts/signing-identity.sh" 2>/dev/null)" ] \
   && [ -z "$("$ROOT/scripts/signing-identity.sh" --if-ready 2>/dev/null)" ]; then
  echo "device-test: warning: no signing identity ready; an ad-hoc rebuild" >&2
  echo "device-test: warning: can reset the Accessibility grant" >&2
fi

# Remember how the helper was left, so restore() can put it back.
WAS_RUNNING=0; WAS_DRY_RUN=0
if pgrep -x XMonadMac >/dev/null 2>&1; then
  WAS_RUNNING=1
  [ "$(status_get dryRun)" = "True" ] && WAS_DRY_RUN=1
fi
USER_CONFIG=""
for c in "$HOME/.xmonad/xmonad.hs" "$HOME/.config/xmonad-mac/xmonad.hs"; do
  if [ -f "$c" ]; then USER_CONFIG="$c"; break; fi
done
echo "device-test: previous state: running=$WAS_RUNNING dry-run=$WAS_DRY_RUN config=${USER_CONFIG:-none}"

# Wait for a status.json field to become true (or false, with !field).
wait_status() { # wait_status <python-truthy-expression> <description> [timeout]
  local expr="$1" desc="$2" timeout="${3:-60}"
  local deadline=$((SECONDS + timeout))
  while [ $SECONDS -lt $deadline ]; do
    if python3 -c "
import json, sys
try:
    with open('$SUPPORT/status.json') as handle:
        d = json.load(handle)
except Exception:
    sys.exit(1)
sys.exit(0 if ($expr) else 1)
" 2>/dev/null; then return 0; fi
    sleep 1
  done
  if tail -20 "$HOME/Library/Logs/XMonadMac/bridge.log" 2>/dev/null | grep -q "Screen locked"; then
    refuse "timed out waiting for $desc: the screen appears locked; unlock it and re-run"
  fi
  refuse "timed out waiting for $desc (see $LOG and xmonad doctor)"
}

wait_stopped() {
  local deadline=$((SECONDS + 15))
  while [ $SECONDS -lt $deadline ]; do
    pgrep -x XMonadMac >/dev/null 2>&1 || return 0
    sleep 1
  done
  return 1
}

# Quit, retrying: `open` returns before the relaunched helper registers its
# command observer, so a quit posted too early is lost.
quit_helper() {
  local attempt deadline
  for attempt in 1 2 3; do
    "$XMONAD_BIN" quit >/dev/null 2>&1 || true
    deadline=$((SECONDS + 8))
    while [ $SECONDS -lt $deadline ]; do
      pgrep -x XMonadMac >/dev/null 2>&1 || return 0
      sleep 1
    done
  done
  return 1
}

# Restore the user's session. Best effort, but never silent about failure;
# a failed restore turns an otherwise passing run into a failure.
restore() {
  local rc=$1 failed=0
  trap - EXIT INT TERM
  pkill -x AXFixture 2>/dev/null || true
  if [ "$KEEP" = 1 ]; then
    echo "device-test: --keep-running-config: leaving the test build running" | tee -a "$LOG"
    exit "$rc"
  fi
  if [ "$WAS_RUNNING" = 0 ]; then
    quit_helper || { echo "device-test: warning: helper still running after restore" >&2; failed=1; }
    [ "$failed" = 1 ] && exit 1
    exit "$rc"
  fi
  if [ "$WAS_DRY_RUN" = 1 ]; then
    # A dry-run session runs no engine of your config; just restart it that way.
    quit_helper || true
    "$XMONAD_BIN" start --dry-run >>"$LOG" 2>&1 \
      || { echo "device-test: warning: dry-run restart failed" >&2; failed=1; }
    [ "$failed" = 1 ] && exit 1
    exit "$rc"
  fi
  # Rebuild your config's engine in the source tree (the installed build kit
  # may not rebuild cleanly) and swap it in place, as install.sh does; the
  # test engine is discarded, not kept.
  quit_helper || true
  if [ -n "$USER_CONFIG" ]; then
    echo "== restore: build engine from $USER_CONFIG ==" | tee -a "$LOG"
    if "$ROOT/scripts/build-engine.sh" "$USER_CONFIG" >>"$LOG" 2>&1 \
       && cp "$ROOT/build/xmonad-engine" "$SUPPORT/xmonad-engine.new" \
       && chmod 755 "$SUPPORT/xmonad-engine.new" \
       && mv -f "$SUPPORT/xmonad-engine.new" "$SUPPORT/xmonad-engine"; then
      :
    else
      echo "device-test: WARNING: restoring your config failed; the test engine is still installed" >&2
      echo "device-test: WARNING: run 'make build CONFIG=$USER_CONFIG && make install' to put it back" >&2
      failed=1
    fi
  fi
  if pgrep -x XMonadMac >/dev/null 2>&1; then
    "$XMONAD_BIN" reload >>"$LOG" 2>&1 || failed=1
  else
    "$XMONAD_BIN" start >>"$LOG" 2>&1 || failed=1
  fi
  [ "$failed" = 1 ] && exit 1
  exit "$rc"
}
trap 'restore $?' EXIT INT TERM

# --- Build and install the test configuration. ---
if [ "$SKIP_INSTALL" = 1 ]; then
  echo "device-test: --skip-install: using the already-installed helper" | tee -a "$LOG"
else
  TEST_CONFIG="$ROOT/example/xmonad.hs"
  if [ "$NATIVE_SPACES" = 1 ]; then
    TEST_CONFIG="$ROOT/build/device-test-native-spaces.hs"
    sed 's/^\( *\)-- , nativeSpaces = True$/\1, nativeSpaces = True/' \
      "$ROOT/example/xmonad.hs" > "$TEST_CONFIG"
    grep -q '^ *nativeSpaces = True' "$TEST_CONFIG" \
      || refuse "could not enable nativeSpaces in the generated test config"
  fi
  {
    echo "== build ($TEST_CONFIG) =="
    "$ROOT/scripts/build.sh" "$TEST_CONFIG" || { echo "device-test: build failed" >&2; exit 1; }
    echo "== install =="
    "$ROOT/scripts/install.sh" || { echo "device-test: install failed" >&2; exit 1; }
  } >>"$LOG" 2>&1 || exit 1
fi
# install.sh links the control command here; re-resolve in case it was
# missing before the install.
[ -x "$HOME/.local/bin/xmonad" ] && XMONAD_BIN="$HOME/.local/bin/xmonad"
[ -x "$XMONAD_BIN" ] || refuse "xmonad control command not found"

# The install relaunches the helper in its previous mode; tests need a real
# session, so quit whatever is running and start one explicitly.
quit_helper || refuse "helper did not quit; quit it from its menu and retry"
"$XMONAD_BIN" start >>"$LOG" 2>&1 || refuse "xmonad start failed"

# status.json is written on every status change, so a fresh `updated` plus
# the right flags means the new engine is actually serving scans.
wait_status "d.get('running') and d.get('configured') and d.get('accessibility') and not d.get('dryRun') and not d.get('stageManager')" \
  "a configured, non-dry-run session with Accessibility" 90
if [ "$(status_get keyboardReady)" != "True" ]; then
  echo "device-test: warning: keyboardReady is false; key chords may not be captured" | tee -a "$LOG"
fi

# --- Run the fixture harness against the live helper. ---
HARNESS_ARGS=(--allow-desktop)
[ "$NATIVE_SPACES" = 1 ] && HARNESS_ARGS+=(--native-spaces --workspace-mod "$WORKSPACE_MOD")
echo "== ax-test: python3 tests/ax_harness.py ${HARNESS_ARGS[*]} ==" | tee -a "$LOG"
if "$ROOT/scripts/test-ax.sh" "${HARNESS_ARGS[@]}" 2>&1 | tee -a "$LOG"; then
  echo "device-test: PASS (log: $LOG)"
  exit 0
fi
echo "device-test: FAIL (log: $LOG; xmonad doctor output follows)" >&2
"$XMONAD_BIN" doctor >>"$LOG" 2>&1 || true
exit 1
