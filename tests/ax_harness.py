#!/usr/bin/env python3
"""Desktop AX integration checks for the XMonadMac helper.

This drives the test-only AXFixture app and compares what the fixture's AppKit
windows actually are with the helper's diagnostic snapshot. It never edits
window titles or frames of other applications, but it does create and close
fixture windows, so it requires --allow-desktop. The multi-display check needs
at least two displays and reports itself skipped on a single-display machine.

With --native-spaces it additionally verifies the opt-in nativeSpaces mode:
the fullscreen-Space round trip is automatic, while the Space-switch and
cross-Space move checks switch the user's display and move the fixture window
between Spaces. Those chords are posted by the fixture only when it holds
Accessibility permission; otherwise the driver prints the keys for the user to
press. Run it from a normal (non-fullscreen) Space and stay off the mouse and
keyboard while a chord is outstanding.

Usage:
  python3 tests/ax_harness.py --allow-desktop [--fixture PATH]
  python3 tests/ax_harness.py --allow-desktop --native-spaces

Requires a running, configured XMonadMac and Accessibility permission for it.
"""
import argparse
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

SUPPORT = Path.home() / "Library" / "Application Support" / "XMonadMac"
SNAPSHOT = SUPPORT / "diagnostic-snapshot.json"
STATUS = SUPPORT / "status.json"


def fail(message, detail=None):
    if detail is not None:
        message += "\n" + json.dumps(detail, indent=2, ensure_ascii=False)
    raise AssertionError(message)


def check(condition, message, detail=None):
    if not condition:
        fail(message, detail)


def read_json(path):
    try:
        return json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        fail(f"cannot read {path}: {error}")


def run_xmonad(*args, timeout=10):
    xmonad = os.environ.get("XMONAD") or shutil.which("xmonad")
    if not xmonad:
        fail("xmonad is not on PATH")
    try:
        return subprocess.run(
            [xmonad, *args], text=True, capture_output=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        fail(f"xmonad {' '.join(args)} timed out")


def dump_snapshot(timeout=4.0):
    """Ask the helper for a fresh diagnostic snapshot and return it."""
    before = SNAPSHOT.stat().st_mtime_ns if SNAPSHOT.exists() else 0
    result = run_xmonad("dump")
    check(result.returncode == 0,
          "xmonad dump failed; is XMonadMac running?",
          {"stderr": result.stderr, "stdout": result.stdout})
    deadline = time.time() + timeout
    while time.time() < deadline:
        if SNAPSHOT.exists() and SNAPSHOT.stat().st_mtime_ns > before:
            snapshot = read_json(SNAPSHOT)
            check(snapshot.get("type") == "snapshot",
                  "diagnostic snapshot is malformed", snapshot)
            return snapshot
        time.sleep(0.05)
    fail("helper did not write a new diagnostic snapshot")


def wait_for(predicate, description, timeout=8.0):
    deadline = time.time() + timeout
    last = None
    while time.time() < deadline:
        last = dump_snapshot()
        if predicate(last):
            return last
        time.sleep(0.2)
    fail(f"timed out waiting for {description}", last)


def windows_of(snapshot, pid):
    return [w for w in snapshot.get("windows", []) if w.get("pid") == pid]


def title_of(window):
    return window.get("titleText", "")


def by_title(snapshot, pid, title):
    for window in windows_of(snapshot, pid):
        if title_of(window) == title:
            return window
    return None


def frame_close(actual, expected, tolerance=16):
    if not actual or not expected:
        return False
    return all(
        abs(actual.get(key, 0) - expected.get(key, 0)) <= tolerance
        for key in ("x", "y", "width", "height"))


def rect_overlap(rect, usable):
    width = min(rect["x"] + rect["width"], usable["x"] + usable["width"]) \
        - max(rect["x"], usable["x"])
    height = min(rect["y"] + rect["height"], usable["y"] + usable["height"]) \
        - max(rect["y"], usable["y"])
    return max(0.0, width) * max(0.0, height)


def rect_center(rect):
    return (rect["x"] + rect["width"] / 2, rect["y"] + rect["height"] / 2)


def best_display(rect, displays):
    """Mirror the helper's bestDisplay: largest usable overlap, then the
    closest center when the areas tie."""
    best, area, distance = displays[0], -1.0, float("inf")
    rx, ry = rect_center(rect)
    for d in displays:
        overlap = rect_overlap(rect, d["usable"])
        ux, uy = rect_center(d["usable"])
        dist = (rx - ux) ** 2 + (ry - uy) ** 2
        if overlap > area or (overlap == area and dist < distance):
            best, area, distance = d, overlap, dist
    return best


def fixture_screen_top_left(screen, primary_top):
    """A fixture screen's visible frame in the helper's top-left coordinates,
    using the same primary-maxY top edge the helper and AX use."""
    vf = screen["visibleFrame"]
    return {
        "x": vf["x"],
        "y": primary_top - (vf["y"] + vf["height"]),
        "width": vf["width"],
        "height": vf["height"],
    }


def match_screens(state, helper_screens, tolerance=2.0):
    """Pair each fixture screen with the helper DisplayInfo whose usable rect
    it converts to. Returns [(screen index, display, scale)]."""
    matched = []
    for screen in state.get("screens", []):
        usable = fixture_screen_top_left(screen, state["primaryTop"])
        for d in helper_screens:
            if all(abs(usable[k] - d["usable"][k]) <= tolerance for k in usable):
                matched.append((screen["index"], d, screen["scale"]))
                break
    return matched


def adjacent_pair(displays):
    """Return (a, b) whose usable rects share an edge with >100pt of overlap
    along that edge (b right of a, or b below a), else None."""
    for a in displays:
        for b in displays:
            if a["display"] == b["display"]:
                continue
            ra, rb = a["usable"], b["usable"]
            y_span = min(ra["y"] + ra["height"], rb["y"] + rb["height"]) \
                - max(ra["y"], rb["y"])
            if abs(ra["x"] + ra["width"] - rb["x"]) <= 2 and y_span > 100:
                return a, b
            x_span = min(ra["x"] + ra["width"], rb["x"] + rb["width"]) \
                - max(ra["x"], rb["x"])
            if abs(ra["y"] + ra["height"] - rb["y"]) <= 2 and x_span > 100:
                return a, b
    return None


class Fixture:
    def __init__(self, fixture, state, *args):
        self.state_path = Path(state)
        self.process = subprocess.Popen(
            [fixture, "--state", str(self.state_path), *args],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, text=True, bufsize=1)

    def state(self):
        return read_json(self.state_path)

    def send(self, command):
        if self.process.poll() is not None:
            stderr = self.process.stderr.read() if self.process.stderr else ""
            fail(f"fixture exited before '{command}'",
                 {"returncode": self.process.returncode, "stderr": stderr})
        self.process.stdin.write(command + "\n")
        self.process.stdin.flush()

    def wait_windows(self, count, timeout=8.0):
        deadline = time.time() + timeout
        last = None
        while time.time() < deadline:
            if self.state_path.exists():
                last = self.state()
                if len(last.get("windows", [])) == count:
                    return last
            time.sleep(0.05)
        fail(f"fixture did not report {count} windows", last)

    def quit(self):
        if self.process.poll() is None:
            try:
                self.send("quit")
                self.process.wait(timeout=5)
            except (BrokenPipeError, subprocess.TimeoutExpired):
                self.process.send_signal(signal.SIGKILL)
                self.process.wait(timeout=5)


def launch(fixture, state, *args):
    instance = Fixture(fixture, state, *args)
    try:
        instance.wait_windows(int(args[args.index("--windows") + 1])
                              if "--windows" in args else 3)
    except Exception:
        instance.quit()
        raise
    return instance


def test_regular(fixture, directory):
    prefix = "AXFixture-primary"
    state = directory / "primary.json"
    app = launch(fixture, state, "--windows", "3", "--title-prefix", prefix)
    try:
        pid = app.state()["pid"]
        snapshot = wait_for(
            lambda s: len(windows_of(s, pid)) == 3,
            "three regular fixture windows")
        titles = sorted(title_of(w) for w in windows_of(snapshot, pid))
        check(titles == [f"{prefix} 1", f"{prefix} 2", f"{prefix} 3"],
              "the helper lost or renamed a regular window", titles)

        app.send("focus 2")
        snapshot = wait_for(
            lambda s: (by_title(s, pid, f"{prefix} 2") or {}).get("wid")
            == s.get("focused"),
            "focus to follow the fixture's key window")
        check(not by_title(snapshot, pid, f"{prefix} 2").get("minimized", True),
              "the focused fixture window is minimized")

        app.send("close 3")
        snapshot = wait_for(
            lambda s: by_title(s, pid, f"{prefix} 3") is None,
            "a closed fixture window to leave the snapshot")
        check(len(windows_of(snapshot, pid)) == 2,
              "closing one fixture window removed another", snapshot)

        app.send("minimize 1")
        wait_for(
            lambda s: by_title(s, pid, f"{prefix} 1") is None,
            "a user-minimized fixture window to leave the snapshot")
        time.sleep(1.5)
        snapshot = dump_snapshot()
        check(by_title(snapshot, pid, f"{prefix} 1") is None,
              "the helper restored a user-minimized window", snapshot)
        app.send("unminimize 1")
        wait_for(
            lambda s: (by_title(s, pid, f"{prefix} 1") or {}).get("minimized") is False,
            "the fixture to unminimize its window")

        app.send("new")
        app.wait_windows(3)
        added = [w for w in app.state()["windows"] if w["id"] == 4][0]
        wait_for(
            lambda s: by_title(s, pid, added["title"]) is not None,
            "a window created after the initial scan")
        app.send("delay-minimize 4 500")
        wait_for(
            lambda s: by_title(s, pid, added["title"]) is None,
            "a delayed minimize to leave the snapshot")
        check([w for w in app.state()["windows"] if w["id"] == 4][0]["minimized"],
              "the fixture did not minimize its delayed window")
        app.send("unminimize 4")
        wait_for(
            lambda s: by_title(s, pid, added["title"]) is not None,
            "the delayed-minimized window to return")

        # A window that disappears from the snapshot only after a real close
        # is the ownership/identity case that silently moves windows.
        app.send("close 2")
        wait_for(
            lambda s: by_title(s, pid, f"{prefix} 2") is None,
            "the second closed fixture window to leave")
    finally:
        app.quit()


def test_duplicate_titles(fixture, directory):
    prefix = "AXFixture-duplicates"
    state = directory / "duplicates.json"
    app = launch(fixture, state, "--windows", "2", "--duplicate-titles",
                 "--title-prefix", prefix)
    try:
        pid = app.state()["pid"]
        snapshot = wait_for(
            lambda s: len(windows_of(s, pid)) == 2,
            "two duplicate-title fixture windows")
        windows = windows_of(snapshot, pid)
        check(len(windows) == 2 and all(title_of(w) == f"{prefix} duplicate"
                                        for w in windows),
              "duplicate titles collapsed into one window", windows)
    finally:
        app.quit()


def test_native_tabs(fixture, directory):
    prefix = "AXFixture-tabs"
    state = directory / "tabs.json"
    app = launch(fixture, state, "--windows", "1", "--title-prefix", prefix)
    try:
        pid = app.state()["pid"]
        wait_for(lambda s: len(windows_of(s, pid)) == 1,
                 "the initial tabbed fixture window")
        app.send("tab 1")
        app.wait_windows(2)
        # A native tab group exposes both windows to AX at the same frame.
        # Policy must manage the one container, not drop both as ambiguous.
        time.sleep(1.5)
        snapshot = dump_snapshot()
        windows = windows_of(snapshot, pid)
        check(len(windows) == 1,
              "native tab siblings must not be managed as separate windows",
              windows)
        check(windows[0].get("minimized") is False,
              "the active tab was left minimized", windows[0])
    finally:
        app.quit()


def test_hung_app_does_not_starve(fixture, directory):
    prefix = "AXFixture-hung"
    state = directory / "hung.json"
    app = launch(fixture, state, "--windows", "1", "--title-prefix", prefix)
    try:
        pid = app.state()["pid"]
        wait_for(lambda s: len(windows_of(s, pid)) == 1,
                 "the unresponsive fixture window")
        app.send("hang 3000")
        # The hung app must not stop another app from being admitted.
        primary = launch(fixture, directory / "primary-2.json",
                         "--windows", "1", "--title-prefix", "AXFixture-responsive")
        try:
            responsive_pid = primary.state()["pid"]
            wait_for(
                lambda s: len(windows_of(s, responsive_pid)) == 1,
                "a responsive app while another app is hung", timeout=5.0)
            # The hung app's own window is retained from its last observation;
            # it must not be mistaken for a closed window.
            wait_for(
                lambda s: len(windows_of(s, pid)) == 1,
                "the hung app's known window to remain in the snapshot", timeout=5.0)
        finally:
            primary.quit()
    finally:
        app.quit()


def test_accessory_fixed(fixture, directory):
    prefix = "AXFixture-accessory"
    state = directory / "accessory.json"
    app = launch(fixture, state, "--windows", "1", "--fixed", "--accessory",
                 "--title-prefix", prefix)
    try:
        pid = app.state()["pid"]
        snapshot = wait_for(
            lambda s: any(w.get("accessory") is True for w in windows_of(s, pid)),
            "a fixed-size accessory fixture window with the accessory flag")
        window = windows_of(snapshot, pid)[0]
        check(window.get("accessory") is True,
              "the accessory flag did not reach policy", window)
        check(window.get("minimized") is False,
              "the accessory window is minimized", window)
        expected = app.state()["windows"][0]["topLeftFrame"]
        check(frame_close(window.get("frame"), expected),
              "the floating accessory window was moved unexpectedly",
              {"observed": window.get("frame"), "expected": expected})
    finally:
        app.quit()


def test_mixed_displays(fixture, directory):
    """Placement and display association across several displays. Returns a
    note string, or a 'skipped (...)' note when the run cannot cover it."""
    prefix = "AXFixture-multiscreen"
    state = directory / "multiscreen.json"
    app = launch(fixture, state, "--windows", "1", "--title-prefix", prefix)
    try:
        pid = app.state()["pid"]
        title = f"{prefix} 1"
        snapshot = wait_for(lambda s: len(windows_of(s, pid)) == 1,
                            "the fixture window for the mixed-display check")
        helper_screens = snapshot.get("screens", [])
        if len(helper_screens) < 2:
            return "skipped (single display)"
        matched = match_screens(app.state(), helper_screens)
        if len(matched) < 2:
            return (f"skipped ({len(matched)} of {len(helper_screens)} "
                    "screens matched a helper display)")
        window_id = app.state()["windows"][0]["id"]
        scales = sorted({scale for _, _, scale in matched})
        # Each screen: place the window there, then the helper must associate
        # it with that display and report the same top-left frame AppKit has.
        for index, display, _ in matched:
            app.send(f"move-to-screen {window_id} {index}")
            placed = [w for w in app.state()["windows"] if w["id"] == window_id][0]
            check(placed["screen"] == index,
                  "the fixture window did not land on the chosen screen", placed)
            wait_for(
                lambda s: (by_title(s, pid, title) or {}).get("onDisplay")
                == display["display"],
                f"the helper to associate the window with display {display['display']}")
            snapshot = dump_snapshot()
            window = by_title(snapshot, pid, title)
            check(frame_close(window.get("frame"), placed["topLeftFrame"]),
                  "the snapshot frame disagrees with AppKit on another screen",
                  {"observed": window.get("frame"),
                   "expected": placed["topLeftFrame"]})
        # A window straddling two adjacent displays belongs to the one it
        # overlaps more, mirroring bestDisplay's overlap rule.
        note = f"covered {len(matched)} displays, scales {scales}"
        pair = adjacent_pair([d for _, d, _ in matched])
        if pair:
            a, b = pair
            ra, rb = a["usable"], b["usable"]
            width, height = 400, 300
            if abs(ra["x"] + ra["width"] - rb["x"]) <= 2:
                x = rb["x"] - width / 4
                y = (max(ra["y"], rb["y"])
                     + min(ra["y"] + ra["height"], rb["y"] + rb["height"])) / 2 \
                    - height / 2
            else:
                y = rb["y"] - height / 4
                x = (max(ra["x"], rb["x"])
                     + min(ra["x"] + ra["width"], rb["x"] + rb["width"])) / 2 \
                    - width / 2
            rect = {"x": x, "y": y, "width": width, "height": height}
            expected = best_display(rect, [d for _, d, _ in matched])
            appkit_y = app.state()["primaryTop"] - (rect["y"] + rect["height"])
            app.send(
                f"move {window_id} {rect['x']:.2f} {appkit_y:.2f} "
                f"{width} {height}")
            wait_for(
                lambda s: (by_title(s, pid, title) or {}).get("onDisplay")
                == expected["display"],
                f"a straddling window to associate with display "
                f"{expected['display']} (largest overlap)")
            note += ", straddle covered"
        return note
    finally:
        app.quit()


def read_status():
    return read_json(STATUS)


def wait_status(predicate, description, timeout=12.0):
    deadline = time.time() + timeout
    last = None
    while time.time() < deadline:
        last = read_status()
        if predicate(last):
            return last
        time.sleep(0.25)
    fail(f"timed out waiting for {description}", last)


def wait_epoch(after, description, timeout=12.0):
    deadline = time.time() + timeout
    last = None
    while time.time() < deadline:
        last = dump_snapshot()
        if last.get("epoch") != after:
            return last
        time.sleep(0.25)
    fail(f"timed out waiting for {description}", last)


def wait_status_epoch(after, description, timeout=12.0):
    """Wait for the helper's epoch.

    The helper sends no snapshot while a fullscreen Space is active, so the
    dump stays at the previous epoch; the status file keeps moving.
    """
    deadline = time.time() + timeout
    last = None
    while time.time() < deadline:
        last = read_status()
        if last.get("epoch") != after:
            return last["epoch"]
        time.sleep(0.1)
    fail(f"timed out waiting for {description}", last)


def current_tag():
    for entry in read_status().get("workspaces", []):
        if entry.get("current"):
            return entry.get("tag")
    return None


def test_native_spaces(fixture, directory, workspace_mod="command"):
    """nativeSpaces mode against the real desktop.

    The fullscreen round trip is fully automatic; the helper sends no snapshot
    while the fullscreen Space is active, so it is checked from the status
    file and the fixture's own frames. The Space-switch and the cross-Space
    move chords are posted by the fixture when it holds Accessibility
    permission; otherwise the driver prints the keys and waits for the user to
    press them. Do not touch the mouse or keyboard while a chord is
    outstanding: a shift applies to whatever window is focused.
    """
    prefix = "AXFixture-native"
    state = directory / "native.json"
    app = launch(fixture, state, "--windows", "1", "--title-prefix", prefix)
    try:
        pid = app.state()["pid"]
        snapshot = wait_for(
            lambda s: s.get("nativeSpaces") and len(windows_of(s, pid)) == 1,
            "nativeSpaces mode with the fixture window")
        window = windows_of(snapshot, pid)[0]
        title = title_of(window)
        wid = window["wid"]
        display = window["onDisplay"]
        worlds = [d for d in snapshot.get("spaces", []) if d["display"] == display]
        check(len(worlds) == 1,
              "no Space observation for the fixture display", worlds)
        world = worlds[0]
        user_spaces = [s["id"] for s in world["spaces"] if s.get("type") == 0]
        check(2 <= len(user_spaces) <= 9,
              "the switch checks need two to nine user Spaces", user_spaces)
        check(window.get("space") == world["current"],
              "the fixture window is not on the display's active Space", window)
        check(world["current"] in user_spaces,
              "start the check from a normal Space, not a fullscreen Space",
              world)
        trusted = app.state().get("trusted") is True

        def press(keys, description):
            if trusted:
                app.send("post-key " + " ".join(keys))
                print(f"  posted {'+'.join(keys)} ({description})", flush=True)
            else:
                print(f"  PRESS {'+'.join(keys)} now ({description})", flush=True)

        def wait_focused(description, timeout=12.0):
            # The fixture moves focus by activating a window that may be on
            # another Space, which switches the view. Require the scan to show
            # the window on the display's current Space, not a stale focusing
            # snapshot; otherwise the next shift chord acts on another window.
            # Activation can land before the Space animation ends, so retry.
            deadline = time.time() + timeout
            last = None
            next_activate = 0.0
            while time.time() < deadline:
                last = dump_snapshot()
                current = {d.get("display"): d.get("current")
                           for d in last.get("spaces", [])}
                w = by_title(last, pid, title)
                if (last.get("focused") == wid and w is not None
                        and current.get(w.get("onDisplay")) == w.get("space")):
                    return
                if time.time() >= next_activate:
                    app.send("focus 1")
                    next_activate = time.time() + 1.5
                time.sleep(0.25)
            fail(f"{description}: the fixture window never became focused, "
                 "so no shift chord is posted that would apply to another "
                 "window", last)

        def wait_window_space(space_id, description, timeout=10.0):
            deadline = time.time() + timeout
            last = None
            while time.time() < deadline:
                last = dump_snapshot()
                w = by_title(last, pid, title)
                if w is not None and w.get("space") == space_id:
                    return last, w
                time.sleep(0.25)
            fail(f"timed out waiting for {description}", last)

        def wait_tag(tag, description, timeout=12.0):
            wait_status(
                lambda s: any(entry.get("tag") == tag and entry.get("current")
                              for entry in s.get("workspaces", [])),
                description, timeout)

        # Mission Control order numbers the Spaces; the workspace tags follow
        # the same order, so Space i shows workspace str(i + 1).
        idx0 = user_spaces.index(world["current"])
        idx1 = (idx0 + 1) % len(user_spaces)
        tag0, tag1 = str(idx0 + 1), str(idx1 + 1)

        print("  nativeSpaces: fullscreen round trip", flush=True)
        epoch0 = snapshot["epoch"]

        def fixture_window(timeout=8.0):
            deadline = time.time() + timeout
            last = None
            while time.time() < deadline:
                last = app.state()
                for item in last.get("windows", []):
                    if item.get("id") == 1:
                        return item
                time.sleep(0.1)
            fail("the fixture lost its window", last)

        def fullscreen_frame(description, timeout=8.0):
            deadline = time.time() + timeout
            last = None
            while time.time() < deadline:
                last = app.state()
                item = next((w for w in last.get("windows", [])
                             if w.get("id") == 1), None)
                if item is None:
                    time.sleep(0.1)
                    continue
                screen = next((s for s in last.get("screens", [])
                               if s.get("index") == item.get("screen")), None)
                if screen is not None:
                    frame, host = item["topLeftFrame"], screen["frame"]
                    if (frame["width"] >= host["width"] - 40
                            and frame["height"] >= host["height"] - 40):
                        return item
                time.sleep(0.1)
            fail(f"timed out waiting for {description}", last)

        app.send("fullscreen 1")
        wait_status(lambda s: s.get("nativeFullScreen") is True,
                    "the helper to report the fullscreen Space")
        epoch_fs = wait_status_epoch(
            epoch0, "the epoch to bump on entering fullscreen")
        wait_status(
            lambda s: any(entry.get("display") == display
                          and entry.get("current") not in user_spaces
                          for entry in s.get("spaceWorld", [])),
            "the display to show the fullscreen Space")
        # Tiling stays suspended while the fullscreen Space is active: the
        # helper sends no snapshot, so the engine has no world to act on.
        fullscreen = fullscreen_frame("the fullscreen frame to settle")
        check(fullscreen.get("minimized") is False,
              "the fullscreen window was minimized", fullscreen)
        time.sleep(2.0)
        again = fixture_window()
        check(frame_close(again.get("topLeftFrame"),
                          fullscreen.get("topLeftFrame")),
              "the tiler moved the window inside the fullscreen Space",
              {"observed": again.get("topLeftFrame"),
               "expected": fullscreen.get("topLeftFrame")})
        app.send("fullscreen 1")
        wait_status(lambda s: s.get("nativeFullScreen") is False,
                    "the fullscreen Space to end")
        wait_status_epoch(epoch_fs, "the epoch to bump on leaving fullscreen")
        snap = wait_for(
            lambda s: s.get("epoch") != epoch0
            and (by_title(s, pid, title) or {}).get("space") == world["current"],
            "a snapshot of the window back on its user Space")
        w = by_title(snap, pid, title)
        check(w is not None and w["wid"] == wid,
              "the window did not keep its identity across the fullscreen "
              "Space", w)
        check(not frame_close(w.get("frame"), fullscreen.get("topLeftFrame")),
              "the window was not re-tiled after leaving fullscreen",
              {"observed": w.get("frame"),
               "was": fullscreen.get("topLeftFrame")})

        print(f"  nativeSpaces: cross-Space move ({workspace_mod}+shift+"
              f"{tag1}) and back", flush=True)
        app.send("focus 1")
        wait_focused("before the move chord")
        press([workspace_mod, "shift", tag1],
              "move the fixture window to the next Space")
        snap, w = wait_window_space(
            user_spaces[idx1], "the bridged move to land")
        check(w.get("minimized") is False and not w.get("ownedHidden"),
              "the moved window was hidden", w)
        time.sleep(1.0)
        print(f"  note: view after the cross-Space move: {current_tag()}",
              flush=True)
        app.send("focus 1")
        wait_focused("before the move-back chord")
        press([workspace_mod, "shift", tag0],
              "move the fixture window back to its own Space")
        snap, w = wait_window_space(
            user_spaces[idx0], "the window to move back")

        print(f"  nativeSpaces: view switch ({workspace_mod}+{tag1}) and back",
              flush=True)
        # Whatever the focus dance left the view on, return it first.
        if current_tag() != tag0:
            press([workspace_mod, tag0], "restore the view")
            wait_tag(tag0, "the view to return to the window's Space")
        epoch = dump_snapshot()["epoch"]
        press([workspace_mod, tag1], "switch to the next Space")
        wait_epoch(epoch, "the forwarded shortcut to switch the Space")
        wait_tag(tag1, "the engine to view the next Space's workspace")
        wait_status(
            lambda s: any(entry.get("display") == display
                          and entry.get("current") == user_spaces[idx1]
                          for entry in s.get("spaceWorld", [])),
            "the display to show the next Space")
        snap = dump_snapshot()
        w = by_title(snap, pid, title)
        # A scan only sees the Space on screen, so the window staying on the
        # old Space means it may be absent; if it is here, it must not have
        # followed the view.
        check(w is None or w.get("space") == user_spaces[idx0],
              "the window followed the view", w)
        check(w is None or (w.get("minimized") is False
                            and not w.get("ownedHidden")),
              "switching Spaces hid or minimized the window", w)
        check(fixture_window().get("minimized") is False,
              "switching Spaces minimized the fixture window")
        epoch = snap["epoch"]
        press([workspace_mod, tag0], "switch back")
        wait_epoch(epoch, "the switch back to land")
        wait_tag(tag0, "the view to return")
        snap, w = wait_window_space(
            user_spaces[idx0], "the session to settle", timeout=8.0)
        check(w.get("minimized") is False and not w.get("ownedHidden"),
              "the fixture window ended hidden", w)
    finally:
        app.quit()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--fixture", default=str(
        Path(__file__).resolve().parent.parent / "build/AXFixture.app/Contents/MacOS/AXFixture"))
    parser.add_argument("--allow-desktop", action="store_true",
                        help="allow creating and closing fixture windows on the desktop")
    parser.add_argument("--native-spaces", action="store_true",
                        help="also run the nativeSpaces desktop checks; these "
                             "switch Spaces and move fixture windows, and post "
                             "key chords when AXFixture holds Accessibility "
                             "permission")
    parser.add_argument("--workspace-mod", default="option",
                        help="modifier name for the workspace chords; must "
                             "match the running config's modMask (the project "
                             "configs use mod1Mask, which is Option)")
    args = parser.parse_args()
    if not args.allow_desktop:
        raise SystemExit(
            "Refusing to create desktop windows without --allow-desktop.")
    check(Path(args.fixture).is_file(), f"fixture not found: {args.fixture}")
    status = read_json(STATUS)
    check(status.get("running"), "XMonadMac is not running", status)
    check(status.get("configured"), "XMonadMac is not configured", status)
    # Stale fixtures from an interrupted run would inflate the member count.
    subprocess.run(["pkill", "-x", "AXFixture"], capture_output=True)
    time.sleep(0.3)
    directory = Path(tempfile.mkdtemp(prefix="xmonad-ax-"))
    try:
        test_regular(args.fixture, directory)
        test_duplicate_titles(args.fixture, directory)
        test_native_tabs(args.fixture, directory)
        test_hung_app_does_not_starve(args.fixture, directory)
        test_accessory_fixed(args.fixture, directory)
        mixed = test_mixed_displays(args.fixture, directory)
        native = ""
        if args.native_spaces:
            test_native_spaces(args.fixture, directory, args.workspace_mod)
            native = "/native Spaces"
        print("PASS: native AX fixture (membership/focus/close/minimize/"
              "duplicate titles/native tabs/hung app/accessory fixed-size float"
              f"/multi-display: {mixed}{native})")
    finally:
        subprocess.run(["pkill", "-x", "AXFixture"], capture_output=True)
        shutil.rmtree(directory, ignore_errors=True)


if __name__ == "__main__":
    try:
        main()
    except AssertionError as error:
        print(f"FAIL: {error}", file=sys.stderr)
        sys.exit(1)
