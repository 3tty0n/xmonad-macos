#if os(macOS)
import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import Darwin
import IOKit

struct Paths {
  static let support = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/XMonadMac", isDirectory: true)
  static let engine = support.appendingPathComponent("xmonad-engine")
  static let recovery = support.appendingPathComponent("recovery.json")
  static let session = support.appendingPathComponent("session.json")
  static let status = support.appendingPathComponent("status.json")
  static let selfTest = support.appendingPathComponent("self-test.json")
  // ~/.xmonad/xmonad.hs wins when present, matching upstream xmonad layouts;
  // computed on each use so creating it does not need an app restart.
  static var config: URL {
    let home = FileManager.default.homeDirectoryForCurrentUser
    let legacy = home.appendingPathComponent(".xmonad/xmonad.hs")
    if FileManager.default.fileExists(atPath: legacy.path) { return legacy }
    return home.appendingPathComponent(".config/xmonad-mac/xmonad.hs")
  }
  static let log = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Logs/XMonadMac/bridge.log")
  static func prepare() throws {
    for dir in [support, log.deletingLastPathComponent()] {
      try FileManager.default.createDirectory(
        at: dir, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
    }
  }
}
let commandNotification = Notification.Name("org.xmonad.XMonadMac.command")
// Windows of regular apps, plus a non-Apple accessory app while it owns an
// on-screen window or still has a window policy knows about. An LSUIElement
// panel such as Box Drive's integration window is a real surface with no Dock
// icon; ignoring it leaves it unmanaged, unfocused and behind the tiles.
func descriptors(keeping known: Set<pid_t> = []) -> [AppDescriptor] {
  let running = NSWorkspace.shared.runningApplications
  let me = getpid()
  var cachedWindowPIDs: Set<pid_t>?
  func windowPIDs() -> Set<pid_t> {
    if let existing = cachedWindowPIDs { return existing }
    let computed = onScreenApplicationPIDs()
    cachedWindowPIDs = computed
    return computed
  }
  return running.compactMap { app in
    let pid = app.processIdentifier
    guard pid != me else { return nil }
    let bundle = app.bundleIdentifier ?? ""
    let accessory: Bool
    switch app.activationPolicy {
    case .regular:
      accessory = false
    case .accessory:
      // com.apple.* accessory agents are system UI (Spotlight, Control
      // Center, authorization prompts); they are not tiling clients. An
      // anonymous agent has no bundle to identify its window either.
      guard !bundle.isEmpty, !bundle.hasPrefix("com.apple.") else { return nil }
      guard
        !isInputMethodApp(
          bundlePath: app.bundleURL?.path,
          info: app.bundleURL.flatMap { Bundle(url: $0)?.infoDictionary })
      else { return nil }
      let isKnown = known.contains(pid)
      guard
        accessoryAppIsManaged(
          bundle: bundle,
          hasOnScreenWindow: isKnown ? true : windowPIDs().contains(pid),
          known: isKnown)
      else { return nil }
      accessory = true
    default:
      return nil
    }
    return AppDescriptor(
      pid: pid, name: app.localizedName ?? "",
      bundle: bundle,
      launch: app.launchDate?.timeIntervalSince1970 ?? processStartTime(app.processIdentifier),
      hidden: app.isHidden, accessory: accessory)
  }
}
// The lock screen (CGSSessionScreenIsLocked) replaces the session's window
// elements with degraded ones: a scan on it reports a world with no windows
// and drops every workspace. The scan holds on it instead, like the empty
// application list right after a wake.
func screenIsLocked() -> Bool {
  (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Int == 1
}
func inputMonitoringGranted() -> Bool {
  IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted
}
private let windowManagerDefaults = UserDefaults(suiteName: "com.apple.WindowManager")
func stageManagerEnabled() -> Bool {
  windowManagerDefaults?.bool(forKey: "GloballyEnabled") ?? false
}
func displayID(for screen: NSScreen) -> Int? {
  if let number = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?
    .intValue
  {
    return number
  }
  var ids: [CGDirectDisplayID] = []
  var count: UInt32 = 0
  guard CGGetActiveDisplayList(32, &ids, &count) == .success else { return nil }
  for id in ids.prefix(Int(count)) where CGDisplayBounds(id) == screen.frame {
    return Int(id)
  }
  return nil
}
func displayInfo() -> [DisplayInfo] {
  let screens = NSScreen.screens
  let primaryID = Int(CGMainDisplayID())
  let primary = screens.first { displayID(for: $0) == primaryID }
  let top = (primary ?? screens.first)?.frame.maxY ?? 0
  return orderedDisplays(
    screens.compactMap { s -> DisplayInfo? in
      guard let id = displayID(for: s) else { return nil }
      let r = s.visibleFrame
      guard let rect = Rect(CGRect(x: r.minX, y: top - r.maxY, width: r.width, height: r.height))
      else {
        return nil
      }
      return DisplayInfo(display: id, usable: rect)
    }, primaryID: primaryID)
}
let suppressDefaultsKey = "SuppressSystemShortcuts"
// The workspace style picked in the menu: "virtual" or "native", absent to
// follow xmonad.hs. The engine reads it from XMONAD_MAC_WORKSPACES.
let workspaceStyleDefaultsKey = "WorkspaceStyle"
let logKeysDefaultsKey = "LogKeyEvents"
let pruneLogsDefaultsKey = "DeleteOldLogs"
func acquireLock() throws -> Int32 {
  let url = Paths.support.appendingPathComponent("bridge.lock")
  let fd = open(url.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
  guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
    if fd >= 0 { close(fd) }
    throw WireError.invalid("Another XMonadMac instance is running")
  }
  return fd
}
// bridge.log is stderr. Once it outgrows the limit it is kept under a
// timestamped name and stderr moves to a fresh file; with DeleteOldLogs on,
// kept logs past the retention age are deleted.
enum LogFiles {
  static let limit = 5_000_000
  static let retention: TimeInterval = 7 * 24 * 3600
  static var directory: URL { Paths.log.deletingLastPathComponent() }
  static func redirect() {
    let fd = open(Paths.log.path, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW, 0o600)
    if fd >= 0 {
      dup2(fd, STDERR_FILENO)
      close(fd)
    }
  }
  static func rotateIfNeeded() {
    let fm = FileManager.default
    guard let size = (try? fm.attributesOfItem(atPath: Paths.log.path)[.size]) as? NSNumber,
      size.intValue > limit
    else { return }
    let stamp = DateFormatter()
    stamp.locale = Locale(identifier: "en_US_POSIX")
    stamp.dateFormat = "yyyyMMdd-HHmmss"
    let kept = directory.appendingPathComponent("bridge-\(stamp.string(from:Date())).log")
    guard (try? fm.moveItem(at: Paths.log, to: kept)) != nil else { return }
    redirect()
  }
  // bridge.log.previous is the single archive older builds kept.
  static func kept() -> [URL] {
    let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    return names.filter {
      ($0.hasPrefix("bridge-") && $0.hasSuffix(".log")) || $0 == "bridge.log.previous"
    }.map { directory.appendingPathComponent($0) }
  }
  static func prune(now: Date = Date()) {
    let fm = FileManager.default
    for url in kept() {
      guard
        let modified = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
        now.timeIntervalSince(modified) > retention
      else { continue }
      try? fm.removeItem(at: url)
    }
  }
}
// An ordinary login-like PATH, without interpreting shell startup files.
func engineEnvironment() -> [String: String] {
  var env = ProcessInfo.processInfo.environment
  env["PATH"] =
    "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
  return env
}
// One encoding for the self-test report, so the menu item and --self-test
// cannot leave different files behind.
func encodeSelfTest(_ report: AXSelfTestReport) throws -> Data {
  let encoder = JSONEncoder()
  encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
  return try encoder.encode(report)
}
private func readChunks(from handle: FileHandle, process: (Data) throws -> Void) rethrows {
  while try autoreleasepool(invoking: {
    let chunk = handle.availableData
    guard !chunk.isEmpty else { return false }
    try process(chunk)
    return true
  }) {}
}
// Children write through the helper, so their output follows bridge.log
// across a rotation instead of staying on the file it was renamed to.
func forwardToLog(_ pipe: Pipe) {
  let handle = pipe.fileHandleForReading
  Thread.detachNewThread {
    readChunks(from: handle) { chunk in
      FileHandle.standardError.write(chunk)
    }
    try? handle.close()
  }
}

// A mod-drag that has not moved yet: the window it would float and the
// press point, so the float fires only after real motion.
struct PendingFloat {
  var wid: UInt64
  var start: CGPoint
}

final class AppDelegate: NSObject, NSApplicationDelegate {
  private let axQueue = DispatchQueue(label: "org.xmonad.XMonadMac.ax", qos: .userInitiated)
  private let axYieldLock = NSLock()
  private var axPriorityCount = 0
  private let writeSlots = DispatchSemaphore(value: 32)
  private let writer = DispatchQueue(label: "org.xmonad.XMonadMac.engine-input")
  private let statusQueue = DispatchQueue(label: "org.xmonad.XMonadMac.status")
  private let statusLock = NSLock()
  private var statusPending: [String: Any]?
  private var statusWriterActive = false
  private let keyboard = KeyboardTap()
  private let pointer = PointerTap()
  private let border = BorderOverlay()
  private let prompt = PromptController()
  private var hoverWid: UInt64?
  private let relay = NotificationRelay()
  private var store: AXStore!
  private var statusItem: NSStatusItem!
  private var pauseItem: NSMenuItem!
  private var suppressItem: NSMenuItem!
  private var logKeysItem: NSMenuItem!
  private var pruneLogsItem: NSMenuItem!
  private var child: Process?
  private var compiler: Process?
  private var input: FileHandle?
  private var runToken = UUID()
  private var workspaces: [WorkspaceInfo] = []
  private var poll: Timer?
  private var signalSources: [DispatchSourceSignal] = []
  private var observers: [NSObjectProtocol] = []
  private var lockFD: Int32 = -1
  private var running = false, configured = false, tapReady = false, pointerReady = false,
    recoveryDone = false
  private var quitting = false, recovering = false, recompiling = false, fullScreen = false
  // Set when system sleep, not the user, paused a running session.
  private var sleepPaused = false
  private var scanInFlight = false, scanAgain = false
  private var scanWork: DispatchWorkItem?
  private var spaceSettleWork: DispatchWorkItem?
  private var sessionPersistWork: DispatchWorkItem?
  private var pendingSessionData: Data?
  private var lastPersistedSessionData: Data?
  private var pointerUpdateInFlight = false
  private var pointerPendingPoint: CGPoint?
  private var pointerPendingEnd: CGPoint?
  // A mod-drag floats its window only once the pointer has actually moved;
  // until then this holds who would be floated and where the press began.
  private var pendingFloat: PendingFloat?
  private var sequence = 0, currentEpoch = 0, latestSent = -1
  // Set only for an explicit focus request. Ordinary plans must not move the
  // overlay, or a later scan of the outgoing window puts it on the old one.
  private var borderPin: UInt64?
  // Border widths of the last accepted plan. The map is replaced whole, so a
  // window the plan stopped placing loses its entry; everything else is drawn
  // at the width the configure handshake gave.
  private var borderWidths: [UInt64: Int] = [:]
  private var borderDefaultWidth = 0
  private var lastResponse = Date()
  private var checkpoint: JSONValue?
  private var sendCheckpoint = false
  // Nothing is scanned before this instant. Waking a display leaves macOS
  // answering for a second or two with an incomplete world: missing
  // applications, unreadable frames, windows the window server has not
  // placed yet. Acting on that is what loses the workspace assignments.
  private var settledAt = Date.distantPast
  private var lastLockedDiagAt = Date.distantPast
  private var lastSnapshot: Snapshot?
  // Front-to-back on-screen order from the last scan, for clipping borders.
  private var lastStack: [StackEntry] = []
  // Windows the last scan reported that the window server does not show.
  private var unshown: Set<UInt64> = []
  private var dumpNext = false
  private var suppressShortcuts = UserDefaults.standard.bool(forKey: suppressDefaultsKey)
  private var workspaceStyleItems: [(style: String?, item: NSMenuItem)] = []
  private var logDiagnostics = UserDefaults.standard.bool(forKey: logKeysDefaultsKey)
  private var lastPlanLog: String?
  // Opt-in read-only native Mission Control Spaces (docs/SPACES.md Option A).
  private var nativeSpacesEnabled = false
  private var nativeSpacesActive = false
  private var tilingOnly = false
  private var parkOnly = false
  private let spacesControlQueue = DispatchQueue(
    label: "org.xmonad.XMonadMac.spaces-control", qos: .userInitiated)
  private let spaceProbeQueue = DispatchQueue(
    label: "org.xmonad.XMonadMac.space-probe", qos: .userInitiated)
  private var fullSpaces = false
  private var spacesControlReady = false
  private var spacesControlWaitLogged = false
  private var lastSpaceMoveRequests: [UInt64: (space: UInt64, at: Date)] = [:]
  private var lastSpaces: [NativeSpaceDisplay] = []
  // A synthetic Control-1..9 that is in flight or being verified. A request
  // for the same target is ignored while one is pending; a different target
  // retargets it, so rapid Option-1/Option-2 taps follow the latest intent.
  private struct PendingSwitch {
    var target: SpaceSwitch
    var token: UUID
    var requestedAt: Date
    var postedAt: Date?
    var posts = 0
  }
  private var pendingSwitch: PendingSwitch?
  // Key presses during a native Space change: the world is invalid until the
  // next scan, and acting on the stale one would fight the switch. They are
  // held here and replayed to the engine right after the fresh snapshot, so
  // rapid M-1/M-2 taps are honored instead of dropped.
  private var bufferingKeys = false
  private var keyBuffer: [(mask: Int, sym: Int, grabbed: Bool, at: Date)] = []
  private var keyBufferTimeout: DispatchWorkItem?
  private var spaceChangedAt: Date?
  // Only the scan after the settle window replays buffered keys: a scan that
  // an AX notification triggered mid-animation sees a moving world.
  private var flushOnNextWorld = false
  private var pruneLogs =
    UserDefaults.standard.object(forKey: pruneLogsDefaultsKey) as? Bool ?? true
  private var axBusySince: Date?
  private var lastScanMetrics = ScanMetrics()
  // A pause must not wait forever for a wedged AX queue. The recovery journal
  // is durable, so exiting is safer than a helper that looks alive but can
  // neither restore nor scan.
  private var restoreToken = UUID()
  private var restoreFinished = true
  private let dryRun = CommandLine.arguments.contains("--dry-run")

  func applicationDidFinishLaunching(_ notification: Notification) {
    do {
      try Paths.prepare()
      lockFD = try acquireLock()
      LogFiles.rotateIfNeeded()
      LogFiles.redirect()
      store = AXStore(journal: RecoveryJournal(Paths.recovery), relay: relay)
    } catch {
      fputs("XMonadMac: \(error)\n", stderr)
      NSApp.terminate(nil)
      return
    }
    makeMenu()
    relay.changed = { [weak self] in self?.scheduleScan() }
    keyboard.onKey = { [weak self] key in
      guard let self = self else { return }
      guard let key = key else {
        self.pause(reason: "Emergency pause; restoring owned windows")
        return
      }
      guard self.running, self.configured, !self.fullScreen else { return }
      if self.bufferingKeys {
        self.keyBuffer.append((key.0.mask, key.0.sym, key.1, Date()))
        if self.keyBuffer.count > 32 {
          self.keyBuffer.removeFirst(self.keyBuffer.count - 32)
        }
        return
      }
      self.sendKey(mask: key.0.mask, sym: key.0.sym, grabbed: key.1)
    }
    keyboard.onReady = { [weak self] in
      self?.tapReady = true
      self?.updateKeyState()
    }
    keyboard.onFailure = { [weak self] problem in
      guard let self = self else { return }
      self.tapReady = false
      self.pause(reason: problem)
    }
    keyboard.onDebug = { line in logMessage(line) }
    pointer.onPointer = { [weak self] mode, phase, point in
      self?.handlePointer(mode: mode, phase: phase, point: point)
    }
    pointer.onHover = { [weak self] point in self?.handleHover(point) }
    pointer.onClick = { [weak self] point in self?.handleClick(point) }
    pointer.onReady = { [weak self] in
      self?.pointerReady = true
      self?.updateKeyState()
    }
    pointer.onFailure = { [weak self] problem in
      guard let self = self else { return }
      self.pointerReady = false
      self.pause(reason: problem)
    }
    // The prompt answers the engine once, with its id and the typed text;
    // while it is open the keyboard tap passes everything through.
    prompt.onOpenChanged = { [weak self] open in self?.keyboard.setPromptMode(open) }
    prompt.onResult = { [weak self] id, text in
      guard let self = self else { return }
      var event: [String: Any] = ["type": "promptResult", "id": id]
      if let text = text { event["text"] = text }
      self.sendObject(event)
    }
    DistributedNotificationCenter.default().addObserver(
      self, selector: #selector(receivedCommand(_:)),
      name: commandNotification, object: String(getuid()))
    let center = NSWorkspace.shared.notificationCenter
    for name in [
      NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
      NSWorkspace.didActivateApplicationNotification, NSWorkspace.didHideApplicationNotification,
      NSWorkspace.didUnhideApplicationNotification,
    ] {
      observers.append(
        center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
          self?.scheduleScan()
        })
    }
    observers.append(
      center.addObserver(
        forName: NSWorkspace.activeSpaceDidChangeNotification,
        object: nil, queue: .main
      ) { [weak self] _ in self?.spaceChanged() })
    observers.append(
      center.addObserver(
        forName: NSWorkspace.willSleepNotification,
        object: nil, queue: .main
      ) { [weak self] _ in
        guard let self = self, self.running else { return }
        self.pause(reason: "Paused for sleep")
        self.sleepPaused = true
      })
    observers.append(
      center.addObserver(
        forName: NSWorkspace.didWakeNotification,
        object: nil, queue: .main
      ) { [weak self] _ in
        guard let self = self, self.sleepPaused else { return }
        self.sleepPaused = false
        logMessage("Resuming after wake")
        _ = self.resume()
      })
    // Display sleep, unlike system sleep, keeps everything running.
    for name in [
      NSWorkspace.screensDidSleepNotification,
      NSWorkspace.sessionDidResignActiveNotification,
    ] {
      observers.append(
        center.addObserver(forName: name, object: nil, queue: .main) {
          [weak self] _ in self?.holdScanning("displays asleep")
        })
    }
    for name in [
      NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification,
      NSWorkspace.sessionDidBecomeActiveNotification,
    ] {
      observers.append(
        center.addObserver(forName: name, object: nil, queue: .main) {
          [weak self] _ in self?.resumeScanning("displays awake")
        })
    }
    observers.append(
      NotificationCenter.default.addObserver(
        forName: NSApplication.didChangeScreenParametersNotification,
        object: nil, queue: .main
      ) { [weak self] _ in self?.scheduleScan() })
    for sig in [SIGTERM, SIGINT] {
      signal(sig, SIG_IGN)
      let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
      source.setEventHandler { NSApp.terminate(nil) }
      source.resume()
      signalSources.append(source)
    }
    poll = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
      guard let self = self, self.running else { return }
      if !AXIsProcessTrusted() {
        self.pause(reason: "Accessibility permission revoked")
        return
      }
      if stageManagerEnabled() {
        self.pause(reason: "Stage Manager is on; tiling suspended")
        return
      }
      if Date().timeIntervalSince(self.lastResponse) > 8 {
        self.pause(reason: "Haskell engine did not respond; restoring owned windows")
        return
      }
      if let t = self.axBusySince, Date().timeIntervalSince(t) > 8 {
        self.pause(reason: "Accessibility queue did not finish; restoring owned windows")
        return
      }
      self.sendObject(["type": "ping"])
      self.scheduleScan()
    }
    maintainLogs()
    // Retained by the run loop, and re-armed for as long as the app lives.
    _ = Timer.scheduledTimer(withTimeInterval: 600, repeats: true) { [weak self] _ in
      self?.maintainLogs()
    }
    startSession()
  }
  private func maintainLogs() {
    LogFiles.rotateIfNeeded()
    if pruneLogs { LogFiles.prune() }
  }
  private func startSession() {
    let install = BundledInstall.app
    install.recordAppPath()
    var outcome = BundledInstall.Outcome.current
    do {
      outcome = try install.run()
      if outcome != .current { logMessage("Installed bundled XMonadMac \(install.stamp)") }
    } catch { logMessage("Installing the bundled engine failed: \(error)") }
    guard outcome == .upgraded,
      FileManager.default.fileExists(atPath: Paths.config.path)
    else {
      resume()
      return
    }
    // The installed engine was built against the previous kit and may not
    // speak this helper's protocol, so it is rebuilt before it runs.
    compileConfig { [weak self] ok in
      if !ok { logMessage("Recompile after the upgrade failed; keeping the previous engine") }
      self?.resume()
    }
  }
  private func makeMenu() {
    statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    if let url = Bundle.main.url(forResource: "MenuBarIcon", withExtension: "pdf"),
      let icon = NSImage(contentsOf: url)
    {
      icon.size = NSSize(width: 26, height: 16)
      icon.isTemplate = true  // Follows the menu bar's light and dark styling.
      statusItem.button?.image = icon
      statusItem.button?.imagePosition = .imageOnly
    }
    statusItem.button?.setAccessibilityLabel("XMonadMac")
    func item(_ title: String, _ selector: Selector) -> NSMenuItem {
      let i = NSMenuItem(title: title, action: selector, keyEquivalent: "")
      i.target = self
      return i
    }
    func submenu(_ title: String, _ items: [NSMenuItem]) -> NSMenuItem {
      let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
      let sub = NSMenu()
      for item in items { sub.addItem(item) }
      parent.submenu = sub
      return parent
    }
    // Everyday actions at the top; the rest is grouped so the menu stays
    // short. "Pause" already restores hidden windows, so it is one item.
    let menu = NSMenu()
    pauseItem = item("Resume", #selector(togglePause))
    menu.addItem(pauseItem)
    menu.addItem(item("Recompile xmonad.hs", #selector(recompileConfig)))
    menu.addItem(item("Open xmonad.hs", #selector(openConfig)))
    workspaceStyleItems = [
      (nil, item("As in xmonad.hs", #selector(pickWorkspaceStyle(_:)))),
      ("virtual", item("Virtual workspaces (XMonadMac)", #selector(pickWorkspaceStyle(_:)))),
      ("native", item("macOS Spaces", #selector(pickWorkspaceStyle(_:)))),
    ]
    markWorkspaceStyle()
    menu.addItem(submenu("Workspaces", workspaceStyleItems.map(\.item)))
    menu.addItem(NSMenuItem.separator())
    suppressItem = item("Disable macOS window shortcuts", #selector(toggleSuppressShortcuts))
    suppressItem.state = suppressShortcuts ? .on : .off
    logKeysItem = item("Log key and layout diagnostics", #selector(toggleLogKeys))
    logKeysItem.state = logDiagnostics ? .on : .off
    pruneLogsItem = item("Delete logs older than 7 days", #selector(togglePruneLogs))
    pruneLogsItem.state = pruneLogs ? .on : .off
    menu.addItem(
      submenu(
        "Settings",
        [
          suppressItem, logKeysItem, pruneLogsItem,
          item("Open Accessibility Settings", #selector(openAccessibilitySettings)),
          item("Open Input Monitoring Settings", #selector(openInputMonitoringSettings)),
        ]))
    menu.addItem(
      submenu(
        "Diagnostics",
        [
          item("Reload compiled xmonad.hs", #selector(reloadEngine)),
          item("Open log", #selector(openLog)),
          item("Write diagnostic snapshot", #selector(dumpSnapshot)),
          item("Run AX self-test", #selector(runSelfTest)),
        ]))
    menu.addItem(NSMenuItem.separator())
    menu.addItem(item("Restart XMonadMac", #selector(restartApp)))
    menu.addItem(item("Quit XMonadMac", #selector(quitApp)))
    statusItem.menu = menu
    setStatus("Paused")
  }
  private func setStatus(_ text: String) {
    statusItem?.button?.toolTip = text
    pauseItem?.title = running ? "Pause" : "Resume"
    let state: [String: Any] = [
      "pid": Int(getpid()), "running": running, "configured": configured,
      "accessibility": AXIsProcessTrusted(),
      "inputMonitoring": inputMonitoringGranted(),
      "stageManager": stageManagerEnabled(),
      "keyboardReady": tapReady, "pointerReady": pointerReady, "nativeFullScreen": fullScreen,
      "dryRun": dryRun, "recompiling": recompiling,
      "status": text, "epoch": currentEpoch, "generation": latestSent,
      "scanMs": lastScanMetrics.durationMs,
      "scanApps": lastScanMetrics.appsScanned,
      "scanDeferred": lastScanMetrics.appsDeferred,
      "scanCooling": lastScanMetrics.appsCoolingDown,
      "scanTimeouts": lastScanMetrics.appsTimedOut,
      "nativeSpaces": nativeSpacesActive,
      "fullSpaces": fullSpaces,
      "spacesControlReady": spacesControlReady,
      "tilingOnly": tilingOnly,
      "parkOnly": parkOnly,
      "spaceWorld": lastSpaces.map {
        ["display": $0.display, "current": $0.current,
         "spaces": $0.spaces.filter { $0.type == 0 }.map(\.id)]
      },
      // Published for external bars: sketchybar, Übersicht, a shell loop.
      "workspaces": workspaces.map {
        [
          "tag": $0.tag, "windows": $0.windows,
          "current": $0.current, "visible": $0.visible,
        ]
      },
      "updated": Date().timeIntervalSince1970,
    ]
    statusLock.lock()
    statusPending = state
    if statusWriterActive {
      statusLock.unlock()
      return
    }
    statusWriterActive = true
    statusLock.unlock()
    statusQueue.async { [weak self] in
      guard let self = self else { return }
      while true {
        self.statusLock.lock()
        guard let pending = self.statusPending else {
          self.statusWriterActive = false
          self.statusLock.unlock()
          return
        }
        self.statusPending = nil
        self.statusLock.unlock()
        if let data = try? JSONSerialization.data(
          withJSONObject: pending, options: [.prettyPrinted, .sortedKeys])
        {
          try? data.write(to: Paths.status, options: .atomic)
        }
      }
    }
  }
  private func updateKeyState() {
    let waitingForBackend = fullSpaces && !spacesControlReady
    let enabled = !dryRun && running && configured && latestSent >= 0
      && !fullScreen && !waitingForBackend
    keyboard.setEnabled(enabled && tapReady)
    keyboard.setSuppressSystemShortcuts(suppressShortcuts)
    keyboard.setLogKeys(logDiagnostics)
    pointer.setEnabled(enabled && pointerReady)
  }
  private func sendKey(mask: Int, sym: Int, grabbed: Bool) {
    var obj: [String: Any] = ["type": "key", "mask": mask, "sym": sym]
    if grabbed { obj["grabbed"] = true }
    sendObject(obj)
  }
  // Capture bound keys while the world is invalid without dropping them. The
  // emergency pause key never waits: the tap reports it directly. A second
  // Space change before the first flush keeps accumulating, so a rapid
  // M-1/M-2/M-3 burst replays in order after the final snapshot.
  private func startKeyBuffering() {
    guard !bufferingKeys else { return }
    bufferingKeys = true
    let timeout = DispatchWorkItem { [weak self] in self?.flushKeyBuffer(reason: "timeout") }
    keyBufferTimeout = timeout
    DispatchQueue.main.asyncAfter(deadline: .now() + 2.0, execute: timeout)
  }
  private func flushKeyBuffer(reason: String) {
    keyBufferTimeout?.cancel()
    keyBufferTimeout = nil
    bufferingKeys = false
    guard !keyBuffer.isEmpty else { return }
    let cutoff = Date().addingTimeInterval(-2)
    let live = keyBuffer.filter { $0.at >= cutoff }
    keyBuffer = []
    guard running, configured, !live.isEmpty else { return }
    for key in live { sendKey(mask: key.mask, sym: key.sym, grabbed: key.grabbed) }
    logMessage(
      "Replayed \(live.count) key(s) buffered during the Space change (\(reason))")
  }
  // False when the helper stays paused; every reason is logged so a helper
  // that relaunches into a paused state can be diagnosed from bridge.log.
  @discardableResult
  private func resume() -> Bool {
    guard !running, !recovering, !quitting else { return false }
    if stageManagerEnabled() {
      setStatus("Stage Manager is on; turn it off to tile")
      logMessage("Resume stopped: Stage Manager is on")
      return false
    }
    guard
      AXIsProcessTrustedWithOptions(
        [
          kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true
        ] as CFDictionary)
    else {
      setStatus("Grant Accessibility access to XMonadMac, then quit and relaunch")
      logMessage("Resume stopped: Accessibility permission not granted")
      return false
    }
    if !inputMonitoringGranted() {
      logMessage(
        "Input Monitoring not granted; event taps may fail until it is granted, then Resume")
    }
    if dryRun && !recoveryDone {
      guard store.journal.entries.isEmpty else {
        setStatus("Pending recovery journal; run --recover before dry-run")
        logMessage("Resume stopped: dry-run journal has \(store.journal.entries.count) entries")
        return false
      }
      recoveryDone = true
    }
    if let journal = store.journal.loadError {
      // Starting mutations with an unreadable journal could hide a window
      // without a durable way to restore it. Stay paused and report.
      setStatus("Recovery journal needs attention: \(journal); run xmonad recover --report")
      logMessage("Resume stopped: unreadable recovery journal")
      return false
    }
    if !recoveryDone {
      recovering = true
      setStatus("Checking recovery journal")
      let apps = descriptors()
      axQueue.async { [weak self] in
        guard let self = self else { return }
        let outcome = self.store.recover(apps: apps, displays: displayInfo())
        let remaining = self.store.journal.entries.count
        DispatchQueue.main.async {
          self.recovering = false
          logMessage(
            "Recovery: restored \(outcome.restored), ended \(outcome.destroyed), kept "
              + "\(outcome.ambiguous) ambiguous and \(outcome.unavailable) unreadable")
          if remaining > 0 {
            self.setStatus("\(remaining) unresolved recovery entries; see log and recovery.json")
            logMessage("Resume stopped: \(remaining) unresolved recovery entries")
            return
          }
          self.recoveryDone = true
          _ = self.resume()
        }
      }
      return false
    }
    logMessage("Resuming; launching the engine")
    running = true
    fullScreen = false
    configured = false
    latestSent = -1
    if !dryRun {
      keyboard.start()
      pointer.start()
    }
    launchEngine()
    updateKeyState()
    return true
  }
  private func launchEngine() {
    guard running else { return }
    guard FileManager.default.isExecutableFile(atPath: Paths.engine.path) else {
      pause(reason: "Missing compiled engine: run scripts/install.sh")
      return
    }
    runToken = UUID()
    let token = runToken
    let p = Process()
    let toEngine = Pipe()
    let fromEngine = Pipe()
    p.executableURL = Paths.engine
    if dryRun { p.arguments = ["--no-startup"] }
    let engineLog = Pipe()
    p.standardInput = toEngine
    p.standardOutput = fromEngine
    p.standardError = engineLog
    var env = engineEnvironment()
    if let style = UserDefaults.standard.string(forKey: workspaceStyleDefaultsKey) {
      env["XMONAD_MAC_WORKSPACES"] = style
    }
    p.environment = env
    p.terminationHandler = { [weak self] proc in
      DispatchQueue.main.async {
        guard let self = self, self.runToken == token, self.running, !self.quitting else { return }
        self.pause(
          reason: "Haskell engine exited (\(proc.terminationStatus)); restoring owned windows")
      }
    }
    do { try p.run() } catch {
      pause(reason: "Cannot launch Haskell engine: \(error)")
      return
    }
    forwardToLog(engineLog)
    child = p
    input = toEngine.fileHandleForWriting
    configured = false
    lastResponse = Date()
    sendCheckpoint = true
    setStatus("Starting")
    let handle = fromEngine.fileHandleForReading
    Thread.detachNewThread { [weak self] in
      var buffer = Data()
      do {
        // availableData, not read(upToCount:), which blocks until the
        // full count arrives and would stall on every short line.
        try readChunks(from: handle) { chunk in
          buffer.append(chunk)
          guard buffer.count <= 2_097_152 else {
            throw WireError.invalid("Engine output buffer too large")
          }
          while let nl = buffer.firstIndex(of: 10) {
            let line = Data(buffer.prefix(upTo: nl))
            buffer.removeSubrange(buffer.startIndex...nl)
            if line.isEmpty { continue }
            let message = try JSONDecoder().decode(EngineMessage.self, from: line)
            DispatchQueue.main.sync { [weak self] in
              guard let self = self, self.runToken == token else { return }
              self.receive(message)
            }
          }
        }
      } catch {
        DispatchQueue.main.async { [weak self] in
          guard let self = self, self.runToken == token else { return }
          self.pause(reason: "Invalid engine output: \(error)")
        }
      }
      try? handle.close()
    }
  }
  private func stopEngine() {
    runToken = UUID()  // Invalidate old output and the old termination callback first.
    configured = false
    keyboard.setEnabled(false)
    pointer.setEnabled(false)
    prompt.close()
    let old = child
    child = nil
    if let h = input { try? h.close() }
    input = nil
    if let old = old, old.isRunning {
      old.terminate()
      DispatchQueue.global().asyncAfter(deadline: .now() + 2) {
        if old.isRunning { Darwin.kill(old.processIdentifier, SIGKILL) }
      }
    }
  }
  private func send<T: Encodable>(_ event: T) {
    do { try sendData(JSONEncoder().encode(event)) } catch {
      pause(reason: "Cannot encode protocol: \(error)")
    }
  }
  private func sendObject(_ object: [String: Any]) {
    do { try sendData(JSONSerialization.data(withJSONObject: object)) } catch {
      pause(reason: "Cannot encode protocol: \(error)")
    }
  }
  private func sendData(_ bytes: Data) throws {
    guard running, let handle = input else { return }
    guard bytes.count <= 1_048_576 else {
      throw WireError.invalid("Engine input exceeds the protocol limit")
    }
    guard writeSlots.wait(timeout: .now()) == .success else {
      throw WireError.invalid("Engine input queue is full")
    }
    var line = bytes
    line.append(10)
    let token = runToken
    writer.async { [weak self, writeSlots] in
      defer { writeSlots.signal() }
      do { try handle.write(contentsOf: line) } catch {
        DispatchQueue.main.async {
          guard let self = self, self.runToken == token else { return }
          self.pause(reason: "Engine pipe closed; restoring owned windows")
        }
      }
    }
  }
  private func axPriorityPending() -> Bool {
    axYieldLock.lock()
    defer { axYieldLock.unlock() }
    return axPriorityCount > 0
  }
  private func submitAxPriority(_ work: @escaping (AppDelegate) -> Void) {
    axYieldLock.lock()
    axPriorityCount += 1
    axYieldLock.unlock()
    axQueue.async { [weak self] in
      guard let self = self else { return }
      defer {
        self.axYieldLock.lock()
        self.axPriorityCount -= 1
        let idle = self.axPriorityCount == 0
        self.axYieldLock.unlock()
        if idle {
          DispatchQueue.main.async { [weak self] in
            guard let self = self, !self.scanInFlight, !self.axPriorityPending(),
              self.axBusySince != nil
            else { return }
            self.axBusySince = nil
          }
        }
      }
      work(self)
    }
  }
  private func receive(_ message: EngineMessage) {
    guard running else { return }
    lastResponse = Date()
    switch message {
    case .configure(let version, let keys, let mouse, let look):
      guard version == 1 else {
        pause(reason: "Protocol version mismatch")
        return
      }
      do {
        try keyboard.configure(keys)
        try pointer.configure(bindings: mouse)
      } catch {
        pause(reason: "Invalid input configuration: \(error)")
        return
      }
      border.configure(
        width: look.borderWidth, color: look.borderColor, normal: look.normalBorderColor)
      borderDefaultWidth = border.width
      nativeSpacesEnabled = look.nativeSpaces
      fullSpaces = look.fullSpaces
      tilingOnly = look.tilingOnly
      parkOnly = look.parkOnly
      if tilingOnly {
        // A reload from virtual-workspace mode may have left owned hides;
        // tiling-only keeps every window its Space shows.
        submitAxPriority { $0.store.restoreAll() }
      }
      if parkOnly {
        logMessage(
          "parkOnlyHides is on: hidden windows stay parked off-screen; "
            + "Mission Control may still show a corner sliver")
      }
      if !(nativeSpacesEnabled || fullSpaces) {
        nativeSpacesActive = false
        lastSpaces = []
        spacesControlReady = false
        spacesControlWaitLogged = false
      } else if !NativeSpaceReader.shared.available {
        logMessage(
          "nativeSpaces is enabled, but read-only SkyLight Spaces are unavailable: "
            + (NativeSpaceReader.shared.unavailableReason ?? "unknown reason")
            + "; virtual workspaces stay in use")
      }
      if nativeSpacesEnabled && !fullSpaces
        && NativeSpaceReader.shared.available && !NativeSpaceWriter.shared.available {
        logMessage(
          "nativeSpaces is enabled, but cross-Space window moves are unavailable: "
            + (NativeSpaceWriter.shared.unavailableReason ?? "unknown reason")
            + "; moves fall back after the move deadline")
      }
      if fullSpaces {
        if !NativeSpaceReader.shared.available {
          pause(
            reason: "Full Spaces requires read-only Space support: "
              + (NativeSpaceReader.shared.unavailableReason ?? "unknown reason"))
          return
        }
        spacesControlReady = false
        spacesControlWaitLogged = false
        setStatus("Waiting for the Full Spaces backend")
        let path = SpacesControlClient.shared.socketPath
        spacesControlQueue.async { [weak self] in
          var ready = false
          for _ in 0..<10 {
            if SpacesControlClient.shared.probe() {
              ready = true
              break
            }
            Thread.sleep(forTimeInterval: 0.2)
          }
          DispatchQueue.main.async {
            guard let self = self, self.running, self.fullSpaces else { return }
            self.spacesControlReady = ready
            self.spacesControlWaitLogged = false
            if ready {
              logMessage("Full Spaces backend ready at \(path)")
              self.updateKeyState()
              self.scheduleScan()
            } else {
              self.pause(
                reason: "Full Spaces backend unavailable at \(path); "
                  + "install and start the external backend")
            }
          }
        }
      }
      pointer.setHover(look.focusFollowsMouse)
      configured = true
      updateKeyState()
      scheduleScan()
    case .plan(let plan):
      if logDiagnostics {
        // P<gen>/<sent>:<epoch>/<current>:<ws>:<frames>:<hide>; repeats skipped.
        let ids = { (w: [UInt64]) in w.map(String.init).joined(separator: ",") }
        let body = "\(plan.epoch)/\(currentEpoch):\(plan.workspace):\(ids(plan.frames.map(\.wid))):\(ids(plan.hide))"
        if body != lastPlanLog {
          lastPlanLog = body
          logMessage("P\(plan.generation)/\(latestSent):\(body)")
        }
      }
      guard configured, !fullScreen, plan.epoch == currentEpoch, plan.generation == latestSent
      else {
        logMessage(
          "plan rejected reason=\(configured ? (fullScreen ? "fullscreen" : "stale") : "unconfigured")"
          + " epoch=\(plan.epoch)/\(currentEpoch) generation=\(plan.generation)/\(latestSent)")
        return
      }
      // The engine can already produce a plan while the backend probe is
      // running. Applying it would tile and move focus, then the failed probe
      // would pause the session and leave the user somewhere else. Hold every
      // plan until the backend actually answers.
      if !plansAllowed(
        fullSpaces: fullSpaces, backendReady: spacesControlReady, dryRun: dryRun)
      {
        if !spacesControlWaitLogged {
          spacesControlWaitLogged = true
          logMessage(
            "plan rejected reason=spaces-control-unavailable epoch=\(plan.epoch)/\(currentEpoch) generation=\(plan.generation)/\(latestSent)")
        }
        return
      }
      if dryRun {
        if let target = plan.activateSpace {
          logMessage("DRY-RUN ignored native Space switch display=\(target.display) space=\(target.space)")
        }
        if let moves = plan.moveWindows, !moves.isEmpty {
          logMessage("DRY-RUN ignored \(moves.count) cross-Space window move(s)")
        }
        do {
          try PlanSafety.validate(plan, active: Set(lastSnapshot?.windows.map(\.wid) ?? []))
        } catch {
          pause(reason: "Invalid dry-run plan: \(error)")
          return
        }
        workspaces = plan.workspaces ?? []
        logMessage(
          "DRY-RUN workspace=\(plan.workspace) layout=\(plan.layout) frames=\(plan.frames.map { "\($0.wid):\($0.frame)" }) hide=\(plan.hide)"
        )
        setStatus("DRY-RUN \(plan.workspace) · \(plan.layout)")
        return
      }
      checkpoint = plan.checkpoint
      workspaces = plan.workspaces ?? []
      rememberBorders(plan)
      let planTilingOnly = tilingOnly
      let planParkOnly = parkOnly
      if let target = plan.activateSpace { requestSpaceSwitch(target) }
      if let moves = plan.moveWindows, !moves.isEmpty { requestWindowMoves(moves) }
      axBusySince = axBusySince ?? Date()
      submitAxPriority { app in
        do {
          let applied = try app.store.apply(
            plan, tilingOnly: planTilingOnly, parkOnly: planParkOnly)
          let ack = applied ? app.store.takeAck() : nil
          let prints = app.store.fingerprints()
          DispatchQueue.main.async {
            if app.axBusySince != nil, !app.scanInFlight, !app.axPriorityPending() {
              app.axBusySince = nil
            }
            guard applied, app.running, app.configured else { return }
            app.tracePlan(plan)
            if let ack = ack {
              var obj: [String: Any] = [
                "type": "ack", "action": ack.action, "expired": ack.expired,
              ]
              if let focused = ack.focused { obj["focused"] = focused }
              app.sendObject(obj)
            }
            app.persistSession(plan.checkpoint, prints: prints)
          }
        } catch {
          DispatchQueue.main.async { app.pause(reason: "Unsafe plan rejected: \(error)") }
        }
      }
      let row = workspaces.isEmpty ? plan.workspace : workspaceRow(workspaces)
      setStatus(plan.status ?? "\(row) · \(plan.layout)")
    case .command("grab", _, _):
      keyboard.grabNext(for: 5)
    case .command(let name, let wid, let space):
      if dryRun {
        logMessage("DRY-RUN ignored command: \(name)")
        return
      }
      switch name {
      case "close": if let wid = wid { submitAxPriority { $0.store.close(wid) } }
      case "createSpace": requestCreateSpace()
      case "destroySpace":
        if let space = space { requestDestroySpace(space) }
        else { logMessage("destroySpace command is missing its Space ID") }
      case "recompile": recompileConfig()
      case "reload": reloadEngine()
      case "quit": NSApp.terminate(nil)
      case "pause": pause(reason: "Paused by xmonad.hs")
      default: pause(reason: "Unknown engine command: \(name)")
      }
    case .prompt(let request):
      handlePrompt(request)
    case .movePointer(let bounds, let focus):
      if dryRun {
        logMessage("DRY-RUN ignored movePointer")
      } else {
        warpPointer(into: bounds, unlessInside: focus)
      }
    case .pong: break
    case .unknown(let type):
      logMessage("Ignoring unknown engine message: \(type)")
    }
  }
  private func handlePrompt(_ request: PromptRequest) {
    if dryRun {
      logMessage("DRY-RUN ignored prompt: \(request.text)")
      return
    }
    // A prompt before the configure handshake, or after the engine is gone,
    // has nobody to answer it; the engine drops unmatched ids anyway.
    guard running, configured else { return }
    prompt.show(request)
  }
  private func resetPointerCoalescer() {
    pointerPendingPoint = nil
    pointerPendingEnd = nil
    pendingFloat = nil
  }
  private func drainPointerUpdate() {
    guard !pointerUpdateInFlight, let point = pointerPendingPoint else {
      if !pointerUpdateInFlight, let end = pointerPendingEnd { finishPointerDrag(end) }
      return
    }
    pointerPendingPoint = nil
    pointerUpdateInFlight = true
    submitAxPriority { app in
      let moved = app.store.updatePointerDrag(to: point)
      DispatchQueue.main.async {
        app.pointerUpdateInFlight = false
        guard app.running else {
          app.resetPointerCoalescer()
          return
        }
        if let moved = moved { app.repaintDragged(moved.0, moved.1) }
        if let end = app.pointerPendingEnd {
          app.finishPointerDrag(end)
        } else {
          app.drainPointerUpdate()
        }
      }
    }
  }
  private func finishPointerDrag(_ point: CGPoint) {
    guard !pointerUpdateInFlight else {
      pointerPendingEnd = point
      return
    }
    pointerPendingPoint = nil
    pointerPendingEnd = nil
    pointerUpdateInFlight = true
    submitAxPriority { app in
      let moved = app.store.endPointerDrag(at: point)
      DispatchQueue.main.async {
        app.pointerUpdateInFlight = false
        guard app.running else {
          app.resetPointerCoalescer()
          return
        }
        if let moved = moved { app.repaintDragged(moved.0, moved.1) }
        app.scheduleScan()
        app.drainPointerUpdate()
      }
    }
  }
  // A mod-drag moves the window with AX directly, so no scan repaints the
  // overlay until the next one. Follow the dragged frame here, or the focused
  // border and the unfocused holes stay where the window used to be.
  private func repaintDragged(_ wid: UInt64, _ frame: Rect) {
    guard running, configured, !fullScreen, let snap = lastSnapshot else { return }
    let windows = patchingFrame(snap.windows, wid: wid, frame: frame)
    traceFocus(
      ScanResult(
        windows: windows, focused: snap.focused, nativeFullScreen: false, stack: lastStack),
      displays: displayInfo())
  }
  // A plan states every border it wants, so the widths of the previous plan
  // are dropped rather than merged: an entry nothing places is stale.
  private func rememberBorders(_ plan: Plan) {
    var widths: [UInt64: Int] = [:]
    for entry in plan.borders ?? [] { widths[entry.wid] = entry.width }
    borderWidths = widths
  }
  private func borderWidth(for wid: UInt64) -> Int {
    borderWidths[wid] ?? borderDefaultWidth
  }
  // Draw borders where this observation says they belong. An empty rest
  // clears unfocused overlays; it must not reuse the previous workspace.
  private func paintBorders(focused: (UInt64, Rect)?, rest: [(UInt64, Rect)]) {
    func spec(_ wid: UInt64, _ rect: Rect) -> BorderSpec {
      BorderSpec(wid: wid, rect: rect, width: borderWidth(for: wid))
    }
    border.paint(
      focused: focused.map { spec($0.0, $0.1) },
      rest: rest.map { spec($0.0, $0.1) }, stack: lastStack)
  }
  private func traceFocus(_ result: ScanResult, displays: [DisplayInfo]) {
    guard running, configured, !fullScreen else {
      borderPin = nil
      border.hide()
      return
    }
    let windows = shownByWindowServer(result.windows, stack: result.stack)
    unshown = Set(result.windows.map(\.wid)).subtracting(windows.map(\.wid))
    let visible = windows.filter { tracesFocusBorder($0, displays: displays) }
    let rest = visible.map { ($0.wid, $0.frame) }
    if let pin = borderPin {
      if let window = windows.first(where: { $0.wid == pin }),
        tracesFocusBorder(window, displays: displays, pinned: true)
      {
        paintBorders(focused: (pin, window.frame), rest: rest)
        hoverWid = pin
        if !window.ownedHidden, result.focused == pin { borderPin = nil }
        return
      }
      borderPin = nil
    }
    if let wid = result.focused,
      let window = windows.first(where: { $0.wid == wid }),
      tracesFocusBorder(window, displays: displays)
    {
      paintBorders(focused: (wid, window.frame), rest: rest)
      hoverWid = wid
      return
    }
    hoverWid = result.focused
    paintBorders(focused: nil, rest: rest)
  }
  private func tracePlan(_ plan: Plan) {
    guard running, configured, !fullScreen else {
      borderPin = nil
      border.hide()
      return
    }
    let frames = plan.frames.filter { !unshown.contains($0.wid) }
    let rest = frames.map { ($0.wid, $0.frame) }
    if let id = plan.focus, let chosen = frames.first(where: { $0.wid == id }) {
      borderPin = id
      paintBorders(focused: (id, chosen.frame), rest: rest)
      hoverWid = id
      return
    }
    if let id = borderPin ?? hoverWid, plan.hide.contains(id) {
      borderPin = nil
      hoverWid = nil
    }
    let focus = (borderPin ?? hoverWid).flatMap { id in rest.first { $0.0 == id } }
    paintBorders(focused: focus, rest: rest)
  }
  // Focus follows the mouse: the helper only reports it when the config asked
  // for it, and policy decides whether the window may take focus.
  private func sendPointerFocus(_ wid: UInt64) {
    sendObject(["type": "pointerFocus", "wid": wid])
  }
  // Policy decides where the pointer should end up; the helper only clips it
  // into that box, and never moves it while the user is mod-dragging a window
  // or when it is already on the focused window.
  private func warpPointer(into bounds: Rect, unlessInside focus: Rect) {
    guard !pointer.isDragging, let here = CGEvent(source: nil)?.location else { return }
    let focused = CGRect(
      x: CGFloat(focus.x), y: CGFloat(focus.y),
      width: CGFloat(focus.width), height: CGFloat(focus.height))
    guard !focused.contains(here) else { return }
    let x = min(max(here.x, CGFloat(bounds.x)), CGFloat(bounds.x + bounds.width))
    let y = min(max(here.y, CGFloat(bounds.y)), CGFloat(bounds.y + bounds.height))
    CGWarpMouseCursorPosition(CGPoint(x: x, y: y))
  }
  private func handleHover(_ point: CGPoint) {
    guard running, configured, !dryRun, !fullScreen else { return }
    let focusAtMove = lastSnapshot?.focused
    submitAxPriority { app in
      let wid = app.store.window(at: point)
      DispatchQueue.main.async {
        guard app.running else { return }
        // Opening a floating window can change focus while this hit-test is
        // queued. An older hover over the background must not raise it again.
        guard app.lastSnapshot?.focused == focusAtMove else { return }
        guard let wid = wid else {
          app.hoverWid = nil
          return
        }
        guard wid != app.hoverWid else { return }
        app.hoverWid = wid
        app.sendPointerFocus(wid)
      }
    }
  }
  // A click on no window is xmonad's click on the root window: it focuses the
  // screen under the pointer, which an empty workspace has no other way to do.
  private func handleClick(_ point: CGPoint) {
    guard running, configured, !dryRun, !fullScreen else { return }
    submitAxPriority { app in
      guard app.store.window(at: point) == nil else { return }
      var id: CGDirectDisplayID = 0
      var count: UInt32 = 0
      guard CGGetDisplaysWithPoint(point, 1, &id, &count) == .success, count == 1 else { return }
      DispatchQueue.main.async {
        guard app.running else { return }
        app.sendObject(["type": "screenFocus", "display": Int(id)])
      }
    }
  }
  private func handlePointer(mode: PointerMode, phase: PointerPhase, point: CGPoint) {
    guard running, configured, !dryRun, !fullScreen else { return }
    switch phase {
    case .begin:
      if mode == .raise {
        submitAxPriority { app in
          let wid = app.store.window(at: point)
          DispatchQueue.main.async {
            guard app.running, let wid = wid else { return }
            app.sendPointerFocus(wid)
          }
        }
        return
      }
      resetPointerCoalescer()
      submitAxPriority { app in
        let wid = app.store.beginPointerDrag(at: point, mode: mode)
        DispatchQueue.main.async {
          guard app.running else { return }
          guard let wid = wid else {
            app.pointer.cancelGesture()
            app.resetPointerCoalescer()
            return
          }
          // xmonad floats a window when the drag actually moves it, not on
          // the press. A mod-click that never moves only focuses the window;
          // floating it at once would leave a full-screen float behind on a
          // window that filled the screen, and that float survives restarts
          // in the checkpoint, so the tiling looks stuck after a restart.
          app.pendingFloat = PendingFloat(wid: wid, start: point)
          app.scheduleScan()
        }
      }
    case .drag:
      guard pointerPendingEnd == nil else { return }
      if let pending = pendingFloat,
        abs(point.x - pending.start.x) > 4 || abs(point.y - pending.start.y) > 4
      {
        pendingFloat = nil
        sendObject(["type": "mouseFloat", "wid": pending.wid])
      }
      pointerPendingPoint = point
      drainPointerUpdate()
    case .end:
      pointerPendingPoint = nil
      pointerPendingEnd = point
      pendingFloat = nil  // A press without motion leaves the tiling alone.
      if !pointerUpdateInFlight { finishPointerDrag(point) }
    }
  }
  private func scheduleScan(debounce: TimeInterval = 0.08) {
    guard running, configured, !quitting else { return }
    if scanInFlight {
      scanAgain = true
      return
    }
    if scanWork != nil { return }  // Bound debounce latency instead of resetting forever.
    let work = DispatchWorkItem { [weak self] in
      self?.scanWork = nil
      self?.performScan()
    }
    scanWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + debounce, execute: work)
  }
  private func performScan() {
    guard running, configured, !scanInFlight else { return }
    guard Date() >= settledAt else { return }
    let displays = displayInfo()
    guard !displays.isEmpty else { return }
    // The lock screen degrades the session's window elements; scanning on it
    // would report a world with no windows and drop every workspace. Hold and
    // let the next poll retry until the screen unlocks.
    guard !screenIsLocked() else {
      if Date().timeIntervalSince(lastLockedDiagAt) > 30 {
        lastLockedDiagAt = Date()
        logMessage("Screen locked; holding scans until unlock")
      }
      return
    }
    // An empty application list means the system is not answering yet,
    // as after a display wake. Scanning on it would report a world with no
    // windows in it.
    // An accessory app is only in the list while it owns a window (known
    // PIDs are kept) so an idle menu-bar helper costs no AX timeout.
    let knownPIDs = Set(lastSnapshot?.windows.map { $0.pid } ?? [])
    let apps = descriptors(keeping: knownPIDs)
    guard !apps.isEmpty else {
      scheduleScan()
      return
    }
    scanInFlight = true
    scanAgain = false
    sequence += 1
    axBusySince = axBusySince ?? Date()
    let seq = sequence
    let ep = currentEpoch
    let token = runToken
    let scanNativeSpaces = nativeSpacesEnabled || fullSpaces
    let scanTilingOnly = tilingOnly
    let scanParkOnly = parkOnly
    axQueue.async { [weak self] in
      guard let self = self else { return }
      let result = self.store.scan(
        apps: apps, displays: displays, generation: seq, epoch: ep,
        nativeSpaces: scanNativeSpaces,
        tilingOnly: scanTilingOnly,
        parkOnly: scanParkOnly,
        shouldYield: { [weak self] in self?.axPriorityPending() ?? false })
      guard let result = result else {
        DispatchQueue.main.async {
          self.scanInFlight = false
          if self.axBusySince != nil, !self.axPriorityPending() { self.axBusySince = nil }
          guard self.running, self.configured, self.runToken == token,
            self.currentEpoch == ep
          else {
            if self.running { self.scheduleScan() }
            return
          }
          self.scheduleScan(debounce: 0.03)
        }
        return
      }
      let prints = self.store.fingerprints()
      DispatchQueue.main.async {
        self.scanInFlight = false
        if self.axBusySince != nil, !self.axPriorityPending() { self.axBusySince = nil }
        guard self.running, self.configured, self.runToken == token, self.currentEpoch == ep else {
          if self.running { self.scheduleScan() }
          return
        }
        self.fullScreen = result.nativeFullScreen
        self.updateKeyState()
        self.lastStack = result.stack
        self.lastScanMetrics = result.metrics
        self.nativeSpacesActive = result.nativeSpaces
        if self.fullSpaces && !result.nativeSpaces {
          self.pause(
            reason: "Full Spaces: native Space read unavailable; "
              + "stopping instead of falling back to virtual workspaces")
          return
        }
        if result.nativeSpaces {
          if let spaces = result.spaces { self.lastSpaces = spaces }
        } else {
          self.lastSpaces = []
        }
        self.traceFocus(result, displays: displays)
        if self.fullScreen {
          self.setStatus("Native full-screen; tiling suspended")
        } else {
          var restore = self.sendCheckpoint ? self.checkpoint : nil
          if self.sendCheckpoint, restore == nil {
            restore = self.loadSession(prints: prints, epoch: ep)
          }
          let snapshot = Snapshot(
            generation: seq, epoch: ep, screens: displays,
            windows: result.windows, focused: result.focused, restore: restore,
            nativeSpaces: result.nativeSpaces, spaces: result.spaces)
          self.sendCheckpoint = false
          self.latestSent = seq
          self.lastSnapshot = snapshot
          self.send(snapshot)
          self.updateKeyState()
          if self.flushOnNextWorld {
            self.flushOnNextWorld = false
            if self.logDiagnostics, let changed = self.spaceChangedAt {
              logMessage(
                "Space world +"
                  + String(Int(Date().timeIntervalSince(changed) * 1000)) + "ms")
            }
            self.spaceChangedAt = nil
            self.flushKeyBuffer(reason: "world ready")
          }
          if self.dumpNext {
            self.dumpNext = false
            self.writeSnapshot(snapshot)
          }
        }
        if self.scanAgain { self.scheduleScan() }
      }
    }
  }
  // Stop observing until the world is trustworthy again. Plans already in
  // flight are dropped by the generation check, and nothing is moved or
  // hidden while this holds.
  private func holdScanning(_ reason: String) {
    settledAt = .distantFuture
    logMessage("Scanning held: \(reason)")
  }
  private func resumeScanning(_ reason: String) {
    settledAt = Date().addingTimeInterval(2)
    axQueue.async { [weak self] in self?.store?.displaysWoke() }
    logMessage("Scanning resumes in 2s: \(reason)")
    DispatchQueue.main.asyncAfter(deadline: .now() + 2.1) { [weak self] in self?.scheduleScan() }
  }
  private func spaceChanged() {
    // Waking from sleep re-announces the active Space. Bumping the epoch
    // then makes the engine rebuild the world from nothing and unparks every
    // WM-owned window, so a workspace layout the user chose is reset. The
    // notification is only meaningful once macOS has settled.
    guard running, Date() >= settledAt else {
      logMessage("Ignoring a native Space change before the world settles")
      return
    }
    spaceChangedAt = Date()
    currentEpoch += 1
    checkpoint = nil
    latestSent = -1
    fullScreen = false
    borderPin = nil
    scanWork?.cancel()
    scanWork = nil
    spaceSettleWork?.cancel()
    let ep = currentEpoch
    // Keys stay captured during the settle window but are held, not dropped:
    // a rapid M-1/M-2 tap lands right after the fresh snapshot replays them.
    startKeyBuffering()
    pointer.setEnabled(false)
    // Keep WM-owned hides intact across native Space switches: the engine's
    // carryWorlds preserves workspace membership across epochs, whereas
    // restoreAll() would unminimize hidden workspaces onto the old Space and
    // drop their ownership before the user returns.
    submitAxPriority { app in
      app.store.invalidate(epoch: ep)
      DispatchQueue.main.async {
        guard app.running, app.currentEpoch == ep else { return }
        let settle = DispatchWorkItem { [weak app = app] in
          guard let app = app, app.running, app.currentEpoch == ep else { return }
          app.spaceSettleWork = nil
          app.scheduleScan(debounce: 0.03)
        }
        app.spaceSettleWork = settle
        // With exact Space IDs, wait only until the WindowServer reports the
        // destination Space; membership, not the on-screen window list,
        // decides what may be touched. Virtual workspaces still wait for
        // CGWindowList to settle after the animation, as before.
        if app.nativeSpacesActive {
          app.waitForNativeSpaceChange(
            epoch: ep, previous: app.lastSpaces, attempt: 0)
        } else {
          app.flushOnNextWorld = true
          DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: settle)
        }
      }
    }
  }
  // Poll the WindowServer for the destination Space instead of sleeping for
  // the animation's duration. Bounded to ~0.3s, then scan anyway.
  private func waitForNativeSpaceChange(
    epoch: Int, previous: [NativeSpaceDisplay], attempt: Int
  ) {
    guard running, currentEpoch == epoch else { return }
    spaceProbeQueue.asyncAfter(deadline: .now() + 0.02) { [weak self] in
      guard let self = self else { return }
      let now = NativeSpaceReader.shared.displaySpaces() ?? []
      let changed = now.isEmpty
        || activeNativeSpaceIDs(now) != activeNativeSpaceIDs(previous)
      DispatchQueue.main.async {
        guard self.running, self.currentEpoch == epoch else { return }
        if changed || attempt >= 14 {
          self.spaceSettleWork = nil
          self.flushOnNextWorld = true
          self.scheduleScan(debounce: 0.03)
        } else {
          self.waitForNativeSpaceChange(
            epoch: epoch, previous: previous, attempt: attempt + 1)
        }
      }
    }
  }
  // Read-only CGS cannot select a Space, so forward the request as the
  // user's own Mission Control shortcut (see driveSwitch).
  private func requestSpaceSwitch(_ target: SpaceSwitch) {
    guard !dryRun, nativeSpacesActive else { return }
    if fullSpaces {
      guard spacesControlReady else {
        logMessage("Full Spaces backend is not ready; switch request dropped")
        return
      }
      logMessage("Full Spaces switch: display \(target.display) Space \(target.space)")
      spacesControlQueue.async {
        let reply = SpacesControlClient.shared.send(
          .switchSpace(display: target.display, space: target.space))
        if reply?.ok != true {
          DispatchQueue.main.async {
            logMessage(
              "Full Spaces switch failed: \(reply?.error ?? "no backend reply")")
          }
        }
      }
      return
    }
    if NativeSpaceReader.shared.currentSpace(display: target.display) == target.space {
      return
    }
    if var pending = pendingSwitch {
      if pending.target.space == target.space { return }
      // The latest binding wins; the loop already running posts it.
      pending.target = target
      pending.requestedAt = Date()
      pending.postedAt = nil
      pending.posts = 0
      pendingSwitch = pending
      return
    }
    let token = UUID()
    pendingSwitch = PendingSwitch(target: target, token: token, requestedAt: Date())
    driveSwitch(token: token)
  }
  // The WindowServer drops a Mission Control shortcut posted while a display
  // is still animating between Spaces, which is what made a quick Option-N
  // after another switch wait for the engine's next request. So: wait out the
  // animation, post, and re-post when the Space did not change. Control-N
  // names an absolute Desktop, so a repeated post cannot overshoot. The chord
  // is posted from a private source with explicit flags, so a held Option
  // does not contaminate it.
  private func driveSwitch(token: UUID) {
    let budget: TimeInterval = 3
    let repostAfter: TimeInterval = 0.4
    let maxPosts = 4
    guard running, !dryRun, let pending = pendingSwitch, pending.token == token else { return }
    let target = pending.target
    let now = Date()
    let due = pending.postedAt.map { now.timeIntervalSince($0) >= repostAfter } ?? true
    spaceProbeQueue.async { [weak self] in
      let reader = NativeSpaceReader.shared
      let spaces = reader.displaySpaces()
      let current = spaces?.first(where: { $0.display == target.display })?.current
      let animating = due ? reader.isAnimating(display: target.display) : false
      DispatchQueue.main.async {
        guard let self = self, self.running, !self.dryRun,
          let pending = self.pendingSwitch, pending.token == token
        else { return }
        if pending.target != target {
          self.driveSwitch(token: token)
          return
        }
        let now = Date()
        if current == target.space {
          self.finishSwitch(token: token, reached: true)
          return
        }
        if now.timeIntervalSince(pending.requestedAt) > budget || pending.posts >= maxPosts,
          pending.postedAt.map({ now.timeIntervalSince($0) > repostAfter }) ?? true
        {
          self.finishSwitch(token: token, reached: false)
          return
        }
        let dueNow = pending.postedAt.map { now.timeIntervalSince($0) >= repostAfter } ?? true
        if dueNow, !animating {
          let displays = self.lastSpaces.isEmpty
            ? orderNativeSpaces(spaces ?? [], displays: displayInfo())
            : self.lastSpaces
          guard displays.contains(where: { $0.display == target.display }) else {
            logMessage("Native Space switch: display \(target.display) is no longer known")
            self.pendingSwitch = nil
            return
          }
          guard let index = nativeSpaceSwitchIndex(target: target.space, displays: displays) else {
            logMessage("Native Space switch: no Mission Control shortcut for Space \(target.space)")
            self.pendingSwitch = nil
            return
          }
          let held = self.postControlNumber(index)
          var posted = pending
          posted.postedAt = now
          posted.posts += 1
          self.pendingSwitch = posted
          if self.logDiagnostics || posted.posts == 1 {
            logMessage(
              "Native Space switch: display \(target.display) Space \(target.space) via Control-\(index)"
                + (posted.posts > 1
                  ? " (post \(posted.posts), +"
                    + String(Int(now.timeIntervalSince(pending.requestedAt) * 1000)) + "ms)"
                  : "")
                + (self.logDiagnostics
                  ? " held=" + String(held.rawValue & strayModifierMask, radix: 16)
                  : ""))
          }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { [weak self] in
          self?.driveSwitch(token: token)
        }
      }
    }
  }
  private func finishSwitch(token: UUID, reached: Bool) {
    guard let pending = pendingSwitch, pending.token == token else { return }
    pendingSwitch = nil
    if reached {
      if logDiagnostics, let posted = pending.postedAt {
        logMessage(
          "Native Space switch confirmed: posted +"
            + String(Int(posted.timeIntervalSince(pending.requestedAt) * 1000))
            + "ms change +"
            + String(Int(Date().timeIntervalSince(posted) * 1000)) + "ms"
            + (pending.posts > 1 ? " after \(pending.posts) posts" : ""))
      }
      return
    }
    logMessage(
      "Native Space switch did not happen; enable Mission Control shortcuts "
        + "or switch Spaces natively")
  }
  // Cross-Space window moves. Uses the external backend when fullSpaces is
  // enabled, otherwise the SkyLight WindowManagement bridge for nativeSpaces
  // mode. The engine excludes these windows from the normal plan, so this is
  // the only write path for them.
  private func requestWindowMoves(_ moves: [WindowMove]) {
    guard fullSpaces || nativeSpacesEnabled else { return }
    if fullSpaces {
      guard spacesControlReady else {
        logMessage("Full Spaces backend is not ready; window move request dropped")
        return
      }
    }
    let now = Date()
    lastSpaceMoveRequests = lastSpaceMoveRequests.filter {
      now.timeIntervalSince($0.value.at) < 10
    }
    var requests: [(CGWindowID, UInt64)] = []
    for move in moves {
      guard let windowID = lastSnapshot?.windows
        .first(where: { $0.wid == move.wid })?.cgWindowID
      else {
        logMessage("Native Spaces: no CGWindowID for window \(move.wid); move skipped")
        continue
      }
      if let last = lastSpaceMoveRequests[move.wid], last.space == move.space,
        now.timeIntervalSince(last.at) < 1.0
      { continue }
      lastSpaceMoveRequests[move.wid] = (move.space, now)
      requests.append((windowID, move.space))
    }
    guard !requests.isEmpty else { return }
    
    if fullSpaces {
      // Option C: use external backend
      spacesControlQueue.async {
        for (windowID, space) in requests {
          let reply = SpacesControlClient.shared.send(
            .moveWindow(window: windowID, space: space))
          if reply?.ok != true {
            DispatchQueue.main.async {
              logMessage(
                "Full Spaces move failed for CGWindow \(windowID) to Space \(space): "
                  + (reply?.error ?? "no backend reply"))
            }
          }
        }
      }
    } else {
      // Option A: one bridged operation per target Space
      spacesControlQueue.async {
        let writer = NativeSpaceWriter.shared
        let grouped = Dictionary(grouping: requests, by: { $0.1 })
        for (space, moves) in grouped {
          let windowIDs = moves.map { $0.0 }
          if !writer.moveWindows(windowIDs: windowIDs, toSpace: space) {
            let reason = writer.lastError
              ?? writer.unavailableReason ?? "unknown SkyLight failure"
            DispatchQueue.main.async {
              logMessage(
                "Native Spaces move failed for CGWindows \(windowIDs) to Space \(space): "
                  + reason)
            }
          }
        }
      }
    }
  }
  private func requestCreateSpace() {
    guard fullSpaces else {
      logMessage("createSpace: fullSpaces is not enabled")
      return
    }
    guard spacesControlReady else {
      logMessage("createSpace: Full Spaces backend is not ready")
      return
    }
    let focused = lastSnapshot?.focused
    let display = focused.flatMap { wid in
      lastSnapshot?.windows.first(where: { $0.wid == wid })?.onDisplay
    } ?? lastSpaces.first?.display ?? Int(CGMainDisplayID())
    spacesControlQueue.async {
      let reply = SpacesControlClient.shared.send(.createSpace(display: display))
      DispatchQueue.main.async {
        if reply?.ok == true {
          let created = reply?.space.map { " Space \($0)" } ?? ""
          logMessage("Full Spaces created\(created) on display \(display)")
        } else {
          logMessage("Full Spaces create failed: \(reply?.error ?? "no backend reply")")
        }
      }
    }
  }
  private func requestDestroySpace(_ space: UInt64) {
    guard fullSpaces else {
      logMessage("destroySpace: fullSpaces is not enabled")
      return
    }
    guard spacesControlReady else {
      logMessage("destroySpace: Full Spaces backend is not ready")
      return
    }
    spacesControlQueue.async {
      let reply = SpacesControlClient.shared.send(.destroySpace(space: space))
      DispatchQueue.main.async {
        if reply?.ok != true {
          logMessage("Full Spaces destroy failed: \(reply?.error ?? "no backend reply")")
        }
      }
    }
  }
  // Returns the physical modifiers that were held when the chord was posted.
  @discardableResult
  private func postControlNumber(_ number: Int) -> CGEventFlags {
    guard (1...9).contains(number),
      let ascii = Character(String(number)).asciiValue,
      let code = keyCodeForSym[Int(ascii)]
    else { return [] }
    // The WindowServer matches a Mission Control shortcut against the
    // system-wide modifier state, not the posted event's flags: with Option
    // still held from Option-N it sees Control-Option-N and ignores the
    // chord until Option is released. Stray modifiers are released for the
    // chord and pressed again right after, so the physical keys still read
    // as held for the user's next tap.
    let held = CGEventSource.flagsState(.hidSystemState)
    let stray = strayModifierKeys(held.rawValue)
    let source = CGEventSource(stateID: .privateState)
    func post(_ virtualKey: CGKeyCode, down: Bool, flags: CGEventFlags) {
      guard let event = CGEvent(
        keyboardEventSource: source, virtualKey: virtualKey, keyDown: down)
      else { return }
      event.flags = flags
      event.post(tap: .cghidEventTap)
    }
    func modifier(_ virtualKey: CGKeyCode, flags: CGEventFlags) {
      guard let event = CGEvent(
        keyboardEventSource: source, virtualKey: virtualKey, keyDown: true)
      else { return }
      event.type = .flagsChanged
      event.flags = flags
      event.post(tap: .cghidEventTap)
    }
    var remaining = held.rawValue & strayModifierMask
    for key in stray {
      remaining &= ~key.flag
      modifier(CGKeyCode(key.code), flags: CGEventFlags(rawValue: remaining))
    }
    post(59, down: true, flags: .maskControl)  // left Control
    post(code, down: true, flags: .maskControl)
    post(code, down: false, flags: .maskControl)
    post(59, down: false, flags: [])
    var restored: UInt64 = 0
    for key in stray.reversed() {
      restored |= key.flag
      modifier(CGKeyCode(key.code), flags: CGEventFlags(rawValue: restored))
    }
    return held
  }
  private func pause(reason: String) {
    sleepPaused = false
    running = false
    scanWork?.cancel()
    scanWork = nil
    spaceSettleWork?.cancel()
    spaceSettleWork = nil
    scanAgain = false
    resetPointerCoalescer()
    borderPin = nil
    border.hide()
    // A prompt cannot outlive its session: the engine will not read the
    // answer, and a new engine starts with no pending prompt.
    prompt.close()
    stopEngine()
    setStatus(reason)
    logMessage(reason)
    let token = UUID()
    restoreToken = token
    restoreFinished = store == nil
    if store != nil {
      submitAxPriority { app in
        app.store.cancelPointerDrag()
        app.store.restoreAll()
        DispatchQueue.main.async {
          guard app.restoreToken == token else { return }
          app.restoreFinished = true
        }
      }
      // A single AX call can wedge past its messaging timeout (a hung app,
      // a WindowServer transition). Never leave a paused helper that cannot
      // restore: exit with the journal intact so the next launch recovers.
      DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
        guard let self = self, self.restoreToken == token, !self.restoreFinished,
          !self.quitting
        else { return }
        let message = "AX queue did not restore within 8s; exiting with the recovery journal intact"
        self.setStatus(message)
        logMessage(message)
        exit(1)
      }
    }
  }
  @objc private func toggleLogKeys() {
    logDiagnostics = !logDiagnostics
    lastPlanLog = nil
    UserDefaults.standard.set(logDiagnostics, forKey: logKeysDefaultsKey)
    logKeysItem?.state = logDiagnostics ? .on : .off
    updateKeyState()
  }
  private func markWorkspaceStyle() {
    let current = UserDefaults.standard.string(forKey: workspaceStyleDefaultsKey)
    for (style, item) in workspaceStyleItems { item.state = style == current ? .on : .off }
  }
  // A different style hides windows differently, so the session is paused
  // (which restores every window XMonadMac hid) and resumed on a new engine.
  @objc private func pickWorkspaceStyle(_ sender: NSMenuItem) {
    guard let picked = workspaceStyleItems.first(where: { $0.item === sender }) else { return }
    let defaults = UserDefaults.standard
    guard picked.style != defaults.string(forKey: workspaceStyleDefaultsKey) else { return }
    if let style = picked.style {
      defaults.set(style, forKey: workspaceStyleDefaultsKey)
    } else {
      defaults.removeObject(forKey: workspaceStyleDefaultsKey)
    }
    markWorkspaceStyle()
    logMessage("Workspace style: \(picked.style ?? "as in xmonad.hs")")
    guard running else { return }
    pause(reason: "Switching workspace style; restoring owned windows")
    resume()
  }
  @objc private func toggleSuppressShortcuts() {
    suppressShortcuts = !suppressShortcuts
    UserDefaults.standard.set(suppressShortcuts, forKey: suppressDefaultsKey)
    suppressItem?.state = suppressShortcuts ? .on : .off
    updateKeyState()
  }
  @objc private func togglePruneLogs() {
    pruneLogs = !pruneLogs
    UserDefaults.standard.set(pruneLogs, forKey: pruneLogsDefaultsKey)
    pruneLogsItem?.state = pruneLogs ? .on : .off
    if pruneLogs { LogFiles.prune() }
  }
  @objc private func togglePause() {
    if running { pause(reason: "Paused; restoring owned windows") } else { resume() }
  }
  @objc private func reloadEngine() {
    guard !recompiling else { return }
    guard running else {
      resume()
      return
    }
    stopEngine()
    latestSent = -1
    launchEngine()
    scheduleScan()
  }
  @objc private func recompileConfig() { compileConfig(then: nil) }
  // With a completion the caller decides what happens next; otherwise a
  // running session reloads into the new engine.
  private func compileConfig(then done: ((Bool) -> Void)?) {
    guard !recompiling, !quitting else {
      done?(false)
      return
    }
    // A release bundle's engine carries the newest CLI, so it drives the
    // build even when the installed engine predates it.
    let install = BundledInstall.app
    let driver = install.hasPayload ? install.bundledEngine : Paths.engine
    guard FileManager.default.isExecutableFile(atPath: driver.path) else {
      setStatus("Installed engine missing; rerun make install")
      done?(false)
      return
    }
    guard FileManager.default.fileExists(atPath: Paths.config.path) else {
      setStatus("Config missing: \(Paths.config.path)")
      done?(false)
      return
    }
    recompiling = true
    let wasRunning = running
    setStatus("Compiling xmonad.hs")
    let p = Process()
    let output = Pipe()
    p.executableURL = driver
    p.arguments = ["--recompile", Paths.config.path]
    p.standardOutput = output
    p.standardError = output
    p.environment = engineEnvironment()
    p.terminationHandler = { [weak self] proc in
      DispatchQueue.main.async {
        guard let self = self, self.compiler === proc else { return }
        self.compiler = nil
        self.recompiling = false
        let ok = proc.terminationStatus == 0
        if !ok { self.setStatus("Compile failed; current engine unchanged (see log)") }
        if let done = done {
          done(ok)
          return
        }
        if ok {
          if wasRunning && self.running {
            self.reloadEngine()
          } else if !wasRunning && !self.running && !self.dryRun && self.resume() {
            // Upstream's recompile implies a restart: a recompile clicked
            // while the helper is paused (after an update, for instance)
            // brings the session back instead of waiting for another click.
          } else {
            self.setStatus("Compiled xmonad.hs; Resume to use it")
          }
        }
      }
    }
    do {
      try p.run()
      compiler = p
      forwardToLog(output)
    } catch {
      recompiling = false
      compiler = nil
      setStatus("Cannot start config compiler: \(error)")
      done?(false)
    }
  }
  @objc private func openAccessibilitySettings() {
    openPrivacySettings("Privacy_Accessibility")
  }
  @objc private func openInputMonitoringSettings() {
    openPrivacySettings("Privacy_InputMonitoring")
  }
  private func openPrivacySettings(_ pane: String) {
    guard
      let url = URL(
        string:
          "x-apple.systempreferences:com.apple.preference.security?\(pane)")
    else { return }
    NSWorkspace.shared.open(url)
  }
  @objc private func openConfig() {
    if FileManager.default.fileExists(atPath: Paths.config.path) {
      NSWorkspace.shared.open(Paths.config)
    } else {
      setStatus("Config missing: \(Paths.config.path)")
    }
  }
  @objc private func dumpSnapshot() {
    if let s = lastSnapshot {
      writeSnapshot(s)
    } else {
      dumpNext = true
      scheduleScan()
    }
  }
  private func writeSnapshot(_ s: Snapshot) {
    let path = Paths.support.appendingPathComponent("diagnostic-snapshot.json")
    do {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
      try encoder.encode(s).write(to: path, options: .atomic)
      logMessage("Diagnostic snapshot written to \(path.path) (contains window titles)")
    } catch { logMessage("Snapshot write failed: \(error)") }
  }
  @objc private func runSelfTest() {
    setStatus("Running AX self-test")
    axQueue.async { [weak self] in
      guard let self = self else { return }
      let report = runAXSelfTest()
      do { try encodeSelfTest(report).write(to: Paths.selfTest, options: .atomic) } catch {
        logMessage("Self-test report write failed: \(error)")
      }
      DispatchQueue.main.async {
        self.setStatus(
          report.passed ? "AX self-test passed" : "AX self-test failed; see self-test.json")
      }
    }
  }
  @objc private func openLog() { NSWorkspace.shared.open(Paths.log) }
  @objc private func quitApp() { NSApp.terminate(nil) }
  // A detached shell waits for this process to exit, which releases the
  // lock and restores owned windows, then opens the bundle in the same mode.
  @objc private func restartApp() {
    var open = ["-g", Bundle.main.bundlePath]
    if dryRun { open += ["--args", "--dry-run"] }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments =
      [
        "-c",
        """
        pid=$1; shift
        while /bin/kill -0 "$pid" 2>/dev/null; do /bin/sleep 0.1; done
        exec /usr/bin/open "$@"
        """, "xmonad-restart", String(getpid()),
      ] + open
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch {
      setStatus("Cannot restart: \(error)")
      return
    }
    logMessage("Restarting XMonadMac")
    NSApp.terminate(nil)
  }
  @objc private func receivedCommand(_ notification: Notification) {
    guard let command = notification.userInfo?["command"] as? String else { return }
    switch command {
    case "pause": pause(reason: "Paused from command line")
    case "resume": resume()
    case "reload": reloadEngine()
    case "recompile": recompileConfig()
    case "recover": pause(reason: "Paused; restoring hidden windows")
    case "dump": dumpSnapshot()
    case "quit": NSApp.terminate(nil)
    case "relaunch": restartApp()
    default: break
    }
  }
  func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    guard !quitting else { return .terminateNow }
    quitting = true
    running = false
    poll?.invalidate()
    scanWork?.cancel()
    spaceSettleWork?.cancel()
    flushPendingSession()
    if let compiler = compiler, compiler.isRunning { compiler.terminate() }
    self.compiler = nil
    recompiling = false
    stopEngine()
    keyboard.stop()
    pointer.stop()
    guard store != nil else { return .terminateNow }
    // terminateLater needs its reply from the main queue, and the nested
    // event loop AppKit runs while waiting does not drain main-queue work,
    // so both the reply and its timeout were stranded and Quit hung for
    // good. AX is externally controlled, so bound the wait here instead.
    let restored = DispatchSemaphore(value: 0)
    submitAxPriority { app in
      app.store.restoreAll()
      restored.signal()
    }
    _ = restored.wait(timeout: .now() + 4)
    return .terminateNow
  }
  private func persistSession(_ checkpoint: JSONValue, prints: [WindowPrint]) {
    let file = SessionEnvelope(
      version: currentSessionVersion, checkpoint: checkpoint, prints: prints)
    guard let data = try? JSONEncoder().encode(file) else { return }
    if data == lastPersistedSessionData || data == pendingSessionData { return }
    pendingSessionData = data
    if sessionPersistWork != nil { return }
    let work = DispatchWorkItem { [weak self] in
      self?.flushPendingSession()
    }
    sessionPersistWork = work
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
  }
  private func flushPendingSession() {
    sessionPersistWork?.cancel()
    sessionPersistWork = nil
    guard let data = pendingSessionData else { return }
    pendingSessionData = nil
    guard data != lastPersistedSessionData else { return }
    do {
      try writePrivate(data, to: Paths.session)
      lastPersistedSessionData = data
    } catch {
      logMessage("Session write failed: \(error)")
    }
  }
  private func loadSession(prints: [WindowPrint], epoch: Int) -> JSONValue? {
    guard let data = try? Data(contentsOf: Paths.session), let file = decodeSession(data)
    else { return nil }
    let map = matchWindowPrints(old: file.prints, new: prints)
    guard !map.isEmpty else { return nil }
    return remapCheckpoint(file.checkpoint, map: map, epoch: epoch)
  }
  func applicationWillTerminate(_ notification: Notification) {
    statusLock.lock()
    statusPending = nil
    statusLock.unlock()
    statusQueue.sync {}
    if lockFD >= 0 {
      try? FileManager.default.removeItem(at: Paths.status)
      close(lockFD)
    }
  }
}

@main
struct XMonadMacMain {
  static func main() {
    umask(0o077)
    signal(SIGPIPE, SIG_IGN)
    let args = CommandLine.arguments
    // Validation reads only the JSON on the command line. It must work in a
    // build sandbox or on a read-only account where the helper's support
    // directory cannot be created; every other mode prepares it below.
    if let i = args.firstIndex(of: "--validate-config"), i + 1 < args.count {
      do {
        let data = try Data(contentsOf: URL(fileURLWithPath: args[i + 1]))
        guard
          case .configure(let version, let keys, let mouse, _) = try JSONDecoder().decode(
            EngineMessage.self, from: data), version == 1
        else {
          throw WireError.invalid("Expected protocol-1 configure object")
        }
        for key in keys { try validateBinding(key) }
        try validateMouseBindings(mouse)
        guard Set(keys).count == keys.count else {
          throw WireError.invalid("Duplicate key bindings")
        }
        print("Validated \(keys.count) native key bindings")
        return
      } catch {
        fputs("Configuration: \(error)\n", stderr)
        exit(1)
      }
    }
    // Diagnostics and recovery reports are read-only and should still work
    // on a read-only account or in a build sandbox. A writable mode prepares
    // again in applicationDidFinishLaunching, where failure is fatal.
    do { try Paths.prepare() } catch {
      fputs("Warning: \(error)\n", stderr)
    }
    if args.contains("--self-test") {
      let report = runAXSelfTest()
      do {
        let data = try encodeSelfTest(report)
        try data.write(to: Paths.selfTest, options: .atomic)
        FileHandle.standardOutput.write(data)
        print("")
        exit(report.passed ? 0 : 2)
      } catch {
        fputs("Self-test: \(error)\n", stderr)
        exit(1)
      }
    }
    if args.contains("--diagnose") {
      let journal = RecoveryJournal(Paths.recovery, quarantine: false)
      let report = journal.report()
      let info: [String: Any] = [
        "macOS": ProcessInfo.processInfo.operatingSystemVersionString,
        "accessibility": AXIsProcessTrusted(),
        "inputMonitoring": inputMonitoringGranted(),
        "stageManager": stageManagerEnabled(), "engine": Paths.engine.path,
        "engineExecutable": FileManager.default.isExecutableFile(atPath: Paths.engine.path),
        "journalExists": FileManager.default.fileExists(atPath: Paths.recovery.path),
        "journalVersion": report.version as Any? ?? NSNull(),
        "journalEntries": report.entries,
        "journalWarning": report.warning as Any? ?? NSNull(),
        "journalError": report.error as Any? ?? NSNull(),
        "journalQuarantine": report.quarantine as Any? ?? NSNull(),
        "config": Paths.config.path,
        "log": Paths.log.path, "status": Paths.status.path,
        "nativeSpaces": [
          "available": NativeSpaceReader.shared.available,
          "reason": NativeSpaceReader.shared.unavailableReason as Any? ?? NSNull(),
          "movesAvailable": NativeSpaceWriter.shared.available,
          "movesReason": NativeSpaceWriter.shared.unavailableReason as Any? ?? NSNull(),
          "displays": (NativeSpaceReader.shared.displaySpaces() ?? []).map { d in
            ["display": d.display, "current": d.current,
             "spaces": d.spaces.filter { $0.type == 0 }.map(\.id)] as [String: Any]
          },
        ],
      ]
      guard let data = try? JSONSerialization.data(
        withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) else {
        FileHandle.standardError.write(Data("doctor: failed to encode report\n".utf8))
        exit(1)
      }
      FileHandle.standardOutput.write(data)
      print("")
      return
    }
    if args.contains("--recover-report") {
      let journal = RecoveryJournal(Paths.recovery, quarantine: false)
      let report = journal.report()
      guard let data = try? JSONEncoder().encode(report) else {
        FileHandle.standardError.write(Data("recover-report: failed to encode report\n".utf8))
        exit(1)
      }
      FileHandle.standardOutput.write(data)
      print("")
      exit(journal.needsAttention ? 2 : 0)
    }
    let commands = [
      "pause", "resume", "reload", "recompile", "recover", "dump", "quit", "relaunch",
    ]
    if let command = commands.first(where: { args.contains("--" + $0) }) {
      if command == "recover", let probe = try? acquireLock() {
        close(probe)
        // Recover the previous session without starting the Haskell engine.
        standaloneRecovery()
        return
      }
      DistributedNotificationCenter.default().postNotificationName(
        commandNotification,
        object: String(getuid()), userInfo: ["command": command], deliverImmediately: true)
      return
    }
    if args.contains("--recover-only") {
      standaloneRecovery()
      return
    }
    let application = NSApplication.shared
    application.setActivationPolicy(.accessory)
    let delegate = AppDelegate()
    application.delegate = delegate
    withExtendedLifetime(delegate) { application.run() }
  }
  private static func standaloneRecovery() {
    guard AXIsProcessTrusted() else {
      fputs("Grant Accessibility access to the installed XMonadMac app first.\n", stderr)
      exit(1)
    }
    do {
      let fd = try acquireLock()
      defer { close(fd) }
      let journal = RecoveryJournal(Paths.recovery)
      if let error = journal.loadError {
        fputs("Recovery journal needs attention: \(error)\n", stderr)
        if let quarantine = journal.quarantineURL {
          fputs("Preserved copy: \(quarantine.path)\n", stderr)
        }
        fputs("Run xmonad recover --report for details.\n", stderr)
        exit(2)
      }
      let store = AXStore(journal: journal, relay: NotificationRelay())
      let outcome = store.recover(apps: descriptors(), displays: displayInfo())
      // Redacted by design: counts only, no titles or frames on stdout.
      print(
        "Recovery: restored \(outcome.restored), removed \(outcome.destroyed) ended, kept "
          + "\(outcome.kept) unresolved (details in the private log)")
      if !journal.entries.isEmpty { exit(2) }
    } catch {
      fputs("Recovery: \(error)\n", stderr)
      exit(1)
    }
  }
}
#endif
