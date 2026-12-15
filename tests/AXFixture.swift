// A controllable AppKit app for native AX integration tests.
//
// This is deliberately a test fixture, not part of the installed helper. It
// creates ordinary windows, fixed-size windows, duplicate titles, delayed
// minimize behavior and an intentionally unresponsive main thread. Commands
// arrive on stdin; the current window state is written to --state as JSON so a
// test driver can compare actual AppKit geometry with the helper's snapshot
// without needing its own Accessibility permission. The state also reports the
// screen arrangement (frames, scale factors, main display), and `move-to-screen`
// places a window on a chosen screen for the mixed-display checks.
//
// `fullscreen` toggles a window's native full-screen Space, and `post-key`
// synthesizes a key chord for the native-Spaces checks. Posting keyboard
// events needs the fixture to hold Accessibility permission; the state reports
// `trusted` so the driver can post the chords itself or ask the user to press
// them instead.
import AppKit
import ApplicationServices
import Foundation

struct FixtureRect: Codable {
  var x: Double
  var y: Double
  var width: Double
  var height: Double
}

struct FixtureWindowState: Codable {
  var id: Int
  var title: String
  var frame: FixtureRect
  // AppKit reports a bottom-left origin; the helper and AX report top-left.
  var topLeftFrame: FixtureRect
  var minimized: Bool
  var visible: Bool
  var key: Bool
  var fixed: Bool
  // Index into NSScreen.screens of the screen hosting the window, and that
  // screen's backing scale factor, so a driver can tell mixed scaling apart.
  var screen: Int
  var scale: Double
}

struct FixtureScreen: Codable {
  var index: Int
  var frame: FixtureRect
  var visibleFrame: FixtureRect
  var scale: Double
  var primary: Bool
}

// US layout virtual key codes for the keys `post-key` can chord, and the
// modifier keys with their CGEventFlags bits. The helper's tap maps the
// physical codes to keysyms the same way, so a posted chord reaches the
// engine exactly like a physical press.
let fixtureKeyCodes: [String: CGKeyCode] = [
  "1": 18, "2": 19, "3": 20, "4": 21, "5": 23,
  "6": 22, "7": 26, "8": 28, "9": 25, "0": 29,
  "q": 12, "w": 13, "e": 14, "r": 15, "t": 17, "y": 16, "u": 32,
  "i": 34, "o": 31, "p": 35, "a": 0, "s": 1, "d": 2, "f": 3, "g": 5,
  "h": 4, "j": 38, "k": 40, "l": 37, "z": 6, "x": 7, "c": 8, "v": 9,
  "b": 11, "n": 45, "m": 46,
  "escape": 53, "return": 36, "space": 49,
  "left": 123, "right": 124, "down": 125, "up": 126,
]
let fixtureModifierKeys: [String: (code: CGKeyCode, flag: CGEventFlags)] = [
  "shift": (56, .maskShift), "control": (59, .maskControl),
  "option": (58, .maskAlternate), "alt": (58, .maskAlternate),
  "command": (55, .maskCommand), "cmd": (55, .maskCommand),
]

struct FixtureState: Codable {
  var pid: Int32
  var accessory: Bool
  var hung: Bool
  // Whether the process holds Accessibility permission, which keyboard event
  // posting requires; the driver uses it to pick post-vs-press.
  var trusted: Bool
  var updated: Double
  // maxY of the main display in AppKit global coordinates; the helper and the
  // topLeftFrame conversion below use it as the top edge.
  var primaryTop: Double
  var screens: [FixtureScreen]
  var windows: [FixtureWindowState]
}

final class FixtureApp: NSObject, NSApplicationDelegate {
  private let statePath: String
  private let titlePrefix: String
  private let duplicateTitles: Bool
  private let accessory: Bool
  private let fixed: Bool
  private let initialWindows: Int
  private let minSize: NSSize?
  private let maxSize: NSSize?
  private var windows: [Int: NSWindow] = [:]
  private var nextID = 1
  private var hung = false
  private var stateTimer: Timer?
  private let controlQueue = DispatchQueue(label: "org.xmonad.AXFixture.control")
  private var controlBuffer = Data()

  init(statePath: String, titlePrefix: String, duplicateTitles: Bool,
       accessory: Bool, fixed: Bool, initialWindows: Int,
       minSize: NSSize?, maxSize: NSSize?) {
    self.statePath = statePath
    self.titlePrefix = titlePrefix
    self.duplicateTitles = duplicateTitles
    self.accessory = accessory
    self.fixed = fixed
    self.initialWindows = initialWindows
    self.minSize = minSize
    self.maxSize = maxSize
    super.init()
  }

  func applicationDidFinishLaunching(_ notification: Notification) {
    NSApp.setActivationPolicy(accessory ? .accessory : .regular)
    for _ in 0..<initialWindows { _ = makeWindow(fixed: fixed) }
    if let first = windows.keys.sorted().first { focusWindow(first) }
    NSApp.activate(ignoringOtherApps: true)
    stateTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) {
      [weak self] _ in self?.writeState()
    }
    startReadingCommands()
    writeState()
  }

  private func parseSize(_ value: String) -> NSSize? {
    let parts = value.lowercased().split(separator: "x")
    guard parts.count == 2, let w = Double(parts[0]), let h = Double(parts[1]),
      w >= 40, h >= 40
    else { return nil }
    return NSSize(width: w, height: h)
  }

  private func makeWindow(fixed: Bool) -> Int {
    let id = nextID
    nextID += 1
    let size = fixed ? NSSize(width: 420, height: 260) : NSSize(width: 640, height: 420)
    let offset = CGFloat((id - 1) % 6) * 36
    let frame = NSRect(
      x: 90 + offset, y: 90 + offset, width: size.width, height: size.height)
    let window = NSWindow(
      contentRect: frame,
      styleMask: [.titled, .closable, .miniaturizable, .resizable],
      backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.title = duplicateTitles ? "\(titlePrefix) duplicate" : "\(titlePrefix) \(id)"
    window.identifier = NSUserInterfaceItemIdentifier("fixture-\(id)")
    if fixed {
      window.minSize = size
      window.maxSize = size
    } else {
      if let minSize = minSize {
        window.minSize = minSize
        window.maxSize = NSSize(
          width: max(maxSize?.width ?? 100_000, minSize.width),
          height: max(maxSize?.height ?? 100_000, minSize.height))
      }
      if let maxSize = maxSize {
        window.maxSize = maxSize
      }
    }
    let label = NSTextField(labelWithString: "AXFixture \(id)")
    label.alignment = .center
    label.frame = NSRect(x: 0, y: 0, width: size.width, height: 24)
    label.autoresizingMask = [.width, .minYMargin]
    window.contentView?.addSubview(label)
    windows[id] = window
    window.makeKeyAndOrderFront(nil)
    writeState()
    return id
  }

  private func focusWindow(_ id: Int) {
    guard let window = windows[id] else { return }
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
  }

  private func addTab(to id: Int) {
    guard let parent = windows[id] else { return }
    let childID = makeWindow(fixed: false)
    guard let child = windows[childID] else { return }
    child.tabbingMode = .preferred
    parent.addTabbedWindow(child, ordered: .above)
    parent.makeKeyAndOrderFront(nil)
    writeState()
  }

  private func closeWindow(_ id: Int) {
    guard let window = windows.removeValue(forKey: id) else { return }
    window.orderOut(nil)
    window.close()
    writeState()
  }

  private func minimizeWindow(_ id: Int) {
    windows[id]?.miniaturize(nil)
    writeState()
  }

  private func unminimizeWindow(_ id: Int) {
    windows[id]?.deminiaturize(nil)
    writeState()
  }

  private func delayedMinimize(_ id: Int, after milliseconds: Int) {
    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(max(0, milliseconds))) {
      [weak self] in self?.minimizeWindow(id)
    }
  }

  private func moveWindow(_ id: Int, _ parts: [Substring]) {
    guard parts.count == 4, let x = Double(parts[0]), let y = Double(parts[1]),
      let w = Double(parts[2]), let h = Double(parts[3]), let window = windows[id]
    else { return }
    window.setFrame(NSRect(x: x, y: y, width: w, height: h), display: true)
    writeState()
  }

  // Center the window in a screen's visible frame, clamping its size so it
  // fits; used by the mixed-display checks to place a window on a chosen
  // screen without hard-coding arrangement coordinates.
  private func moveToScreen(_ id: Int, _ index: Int) {
    let screens = NSScreen.screens
    guard screens.indices.contains(index), let window = windows[id] else { return }
    let visible = screens[index].visibleFrame
    var size = window.frame.size
    size.width = min(size.width, visible.width)
    size.height = min(size.height, visible.height)
    let origin = NSPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2)
    window.setFrame(NSRect(origin: origin, size: size), display: true)
    writeState()
  }

  private func toggleFullScreen(_ id: Int) {
    guard let window = windows[id] else { return }
    window.toggleFullScreen(nil)
    writeState()
  }

  // Synthesize a key chord (e.g. "post-key command 2") the way the helper
  // forwards a Mission Control shortcut: a private event source, and anything
  // physically held released for the chord and pressed again afterwards, so
  // the system sees exactly the intended modifiers. Requires Accessibility
  // permission; without it the events are silently dropped.
  private func postKeyCombination(_ words: [Substring]) {
    guard let key = words.last?.lowercased(),
      let keyCode = fixtureKeyCodes[key] else { return }
    var chord = CGEventFlags()
    var pressed: [(CGKeyCode, CGEventFlags)] = []
    for word in words.dropLast() {
      guard let modifier = fixtureModifierKeys[String(word).lowercased()] else { return }
      chord.formUnion(modifier.flag)
      if !pressed.contains(where: { $0.0 == modifier.code }) {
        pressed.append((modifier.code, modifier.flag))
      }
    }
    let source = CGEventSource(stateID: .privateState)
    func post(_ code: CGKeyCode, _ down: Bool, _ flags: CGEventFlags, modifier: Bool) {
      guard let event = CGEvent(
        keyboardEventSource: source, virtualKey: code, keyDown: down)
      else { return }
      if modifier { event.type = .flagsChanged }
      event.flags = flags
      event.post(tap: .cghidEventTap)
    }
    let held = CGEventSource.flagsState(.hidSystemState).rawValue
    let physical: [(CGKeyCode, CGEventFlags)] = [
      (56, .maskShift), (59, .maskControl), (58, .maskAlternate), (55, .maskCommand),
    ]
    var remaining = held
    for (code, flag) in physical where held & flag.rawValue != 0 {
      remaining &= ~flag.rawValue
      post(code, true, CGEventFlags(rawValue: remaining), modifier: true)
    }
    for (code, flag) in pressed { post(code, true, flag, modifier: true) }
    post(keyCode, true, chord, modifier: false)
    post(keyCode, false, chord, modifier: false)
    for (code, flag) in pressed.reversed() { post(code, false, flag, modifier: true) }
    var restored = CGEventFlags()
    for (code, flag) in physical.reversed() where held & flag.rawValue != 0 {
      restored.formUnion(flag)
      post(code, true, restored, modifier: true)
    }
  }

  private func hang(_ milliseconds: Int) {
    hung = true
    writeState()
    Thread.sleep(forTimeInterval: Double(max(0, milliseconds)) / 1000)
    hung = false
    writeState()
  }

  // The main display is the one whose CG display id matches, the same way
  // the helper picks it; NSScreen.screens order is not a guarantee.
  private func screenList() -> [(index: Int, screen: NSScreen, primary: Bool)] {
    let primaryID = Int(CGMainDisplayID())
    return NSScreen.screens.enumerated().map { index, screen in
      let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?
        .intValue
      return (index, screen, id == primaryID)
    }
  }

  private func writeState() {
    let listed = screenList()
    guard !listed.isEmpty else { return }
    let primary = listed.first(where: { $0.primary })?.screen ?? listed[0].screen
    let primaryHeight = primary.frame.maxY
    func rect(_ r: NSRect) -> FixtureRect {
      FixtureRect(
        x: Double(r.origin.x), y: Double(r.origin.y),
        width: Double(r.width), height: Double(r.height))
    }
    let screens = listed.map { entry in
      FixtureScreen(
        index: entry.index, frame: rect(entry.screen.frame),
        visibleFrame: rect(entry.screen.visibleFrame),
        scale: Double(entry.screen.backingScaleFactor), primary: entry.primary)
    }
    let states = windows.keys.sorted().compactMap { id -> FixtureWindowState? in
      guard let window = windows[id] else { return nil }
      let f = window.frame
      let topLeft = FixtureRect(
        x: Double(f.origin.x),
        y: Double(primaryHeight - (f.origin.y + f.height)),
        width: Double(f.width), height: Double(f.height))
      let host = listed.first(where: { $0.screen === window.screen })
        ?? listed.first(where: { $0.screen.frame.contains(f) }) ?? listed[0]
      return FixtureWindowState(
        id: id,
        title: window.title,
        frame: FixtureRect(
          x: Double(f.origin.x), y: Double(f.origin.y),
          width: Double(f.width), height: Double(f.height)),
        topLeftFrame: topLeft,
        minimized: window.isMiniaturized,
        visible: window.isVisible,
        key: window.isKeyWindow,
        fixed: window.minSize == window.maxSize,
        screen: host.index,
        scale: Double(host.screen.backingScaleFactor))
    }
    let state = FixtureState(
      pid: ProcessInfo.processInfo.processIdentifier,
      accessory: accessory, hung: hung, trusted: AXIsProcessTrusted(),
      updated: Date().timeIntervalSince1970,
      primaryTop: Double(primaryHeight), screens: screens, windows: states)
    do {
      let data = try JSONEncoder().encode(state)
      let url = URL(fileURLWithPath: statePath)
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: url, options: .atomic)
      try? FileManager.default.setAttributes(
        [.posixPermissions: 0o600], ofItemAtPath: url.path)
    } catch {
      FileHandle.standardError.write(Data("AXFixture state: \(error)\n".utf8))
    }
  }

  private func startReadingCommands() {
    let handle = FileHandle.standardInput
    handle.readabilityHandler = { [weak self] handle in
      let data = handle.availableData
      guard let self = self, !data.isEmpty else { return }
      self.controlQueue.async {
        self.controlBuffer.append(data)
        while let nl = self.controlBuffer.firstIndex(of: 10) {
          let line = self.controlBuffer.prefix(upTo: nl)
          self.controlBuffer.removeSubrange(self.controlBuffer.startIndex...nl)
          guard let text = String(data: line, encoding: .utf8) else { continue }
          DispatchQueue.main.async { self.handleCommand(text) }
        }
      }
    }
  }

  private func handleCommand(_ line: String) {
    let parts = line.split(separator: " ", omittingEmptySubsequences: true)
    guard let command = parts.first else { return }
    switch command {
    case "new":
      _ = makeWindow(fixed: parts.dropFirst().first == "fixed")
    case "new-fixed":
      _ = makeWindow(fixed: true)
    case "tab":
      if let id = parts.dropFirst().first.flatMap({ Int($0) }) { addTab(to: id) }
    case "close":
      if let id = parts.dropFirst().first.flatMap({ Int($0) }) { closeWindow(id) }
    case "minimize":
      if let id = parts.dropFirst().first.flatMap({ Int($0) }) { minimizeWindow(id) }
    case "delay-minimize":
      let rest = Array(parts.dropFirst())
      if rest.count >= 2, let id = Int(rest[0]), let ms = Int(rest[1]) {
        delayedMinimize(id, after: ms)
      }
    case "unminimize":
      if let id = parts.dropFirst().first.flatMap({ Int($0) }) { unminimizeWindow(id) }
    case "focus":
      if let id = parts.dropFirst().first.flatMap({ Int($0) }) { focusWindow(id) }
    case "move":
      let rest = Array(parts.dropFirst())
      if let id = rest.first.flatMap({ Int($0) }) { moveWindow(id, Array(rest.dropFirst())) }
    case "move-to-screen":
      let rest = Array(parts.dropFirst())
      if rest.count == 2, let id = Int(rest[0]), let index = Int(rest[1]) {
        moveToScreen(id, index)
      }
    case "fullscreen":
      if let id = parts.dropFirst().first.flatMap({ Int($0) }) { toggleFullScreen(id) }
    case "post-key":
      postKeyCombination(Array(parts.dropFirst()))
    case "hang":
      let ms = parts.dropFirst().first.flatMap({ Int($0) }) ?? 2000
      hang(ms)
    case "state":
      writeState()
    case "quit":
      writeState()
      NSApp.terminate(nil)
    default:
      FileHandle.standardError.write(Data("AXFixture: unknown command \(line)\n".utf8))
    }
  }
}

// Command line: --state PATH [--windows N] [--title-prefix T] [--fixed]
// [--duplicate-titles] [--accessory] [--min-size WxH] [--max-size WxH]
func argument(_ name: String, _ fallback: String? = nil) -> String? {
  let args = CommandLine.arguments
  guard let i = args.firstIndex(of: name), i + 1 < args.count else { return fallback }
  return args[i + 1]
}

let statePath = argument("--state") ?? "/tmp/ax-fixture-state.json"
let titlePrefix = argument("--title-prefix") ?? "AXFixture"
let windowCount = Int(argument("--windows") ?? "3") ?? 3
let delegate = FixtureApp(
  statePath: statePath,
  titlePrefix: titlePrefix,
  duplicateTitles: CommandLine.arguments.contains("--duplicate-titles"),
  accessory: CommandLine.arguments.contains("--accessory"),
  fixed: CommandLine.arguments.contains("--fixed"),
  initialWindows: max(0, windowCount),
  minSize: argument("--min-size").flatMap { value -> NSSize? in
    let p = value.lowercased().split(separator: "x")
    guard p.count == 2, let w = Double(p[0]), let h = Double(p[1]) else { return nil }
    return NSSize(width: w, height: h)
  },
  maxSize: argument("--max-size").flatMap { value -> NSSize? in
    let p = value.lowercased().split(separator: "x")
    guard p.count == 2, let w = Double(p[0]), let h = Double(p[1]) else { return nil }
    return NSSize(width: w, height: h)
  })
let app = NSApplication.shared
app.delegate = delegate
app.run()
