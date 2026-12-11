#if os(macOS)
import Foundation
import ApplicationServices
import CoreGraphics
import Darwin
import ObjectiveC

// Native Mission Control Space integration (docs/SPACES.md Option A).
//
// Only four private, read-only entry points are used (three SkyLight plus one
// HIServices):
//   CGSMainConnectionID          the WindowServer connection
//   CGSCopyManagedDisplaySpaces  display -> ordered Spaces + current Space
//   CGSCopySpacesForWindows      a window's Space membership
//   _AXUIElementGetWindow        AXUIElement -> CGWindowID
// Cross-Space window moves use the bridged WindowManagement transaction
// (NativeSpaceWriter below), the same path the Dock itself uses.
// Everything is resolved with dlsym/objc_getClass at runtime, never linked,
// and only when the engine's configure handshake asks for nativeSpaces. If
// any symbol or class is missing (a future macOS release), `available` stays
// false and the helper keeps the public-API virtual-workspace path. SIP
// stays enabled; no Dock injection or scripting addition is used.
private typealias CGSMainConnectionIDFn = @convention(c) () -> UInt32
private typealias CGSCopyManagedDisplaySpacesFn = @convention(c) (UInt32) -> Unmanaged<CFArray>?
private typealias CGSCopySpacesForWindowsFn =
  @convention(c) (UInt32, UInt32, CFArray) -> Unmanaged<CFArray>?
private typealias SLSManagedDisplayIsAnimatingFn = @convention(c) (UInt32, CFString) -> Bool
private typealias AXUIElementGetWindowFn =
  @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

// The mask yabai and other read-only Space tools use: all Space kinds.
private let allSpacesMask: UInt32 = 0x7

// Helper to resolve a symbol from a loaded framework.
private func symbol<T>(_ handle: UnsafeMutableRawPointer, _ name: String) -> T? {
  guard let raw = dlsym(handle, name) else { return nil }
  return unsafeBitCast(raw, to: T.self)
}

final class NativeSpaceReader {
  static let shared = NativeSpaceReader()
  private var handle: UnsafeMutableRawPointer?
  private var mainConnectionFn: CGSMainConnectionIDFn?
  private var copyDisplaySpacesFn: CGSCopyManagedDisplaySpacesFn?
  private var copySpacesForWindowsFn: CGSCopySpacesForWindowsFn?
  private var axGetWindowFn: AXUIElementGetWindowFn?
  private var displayIsAnimatingFn: SLSManagedDisplayIsAnimatingFn?
  private var connectionID: UInt32 = 0
  private(set) var unavailableReason: String?

  var available: Bool {
    mainConnectionFn != nil && copyDisplaySpacesFn != nil
      && copySpacesForWindowsFn != nil && axGetWindowFn != nil && connectionID != 0
  }

  private init() {
    let paths = [
      "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
      "/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight",
    ]
    for path in paths {
      if let opened = dlopen(path, RTLD_LAZY) {
        handle = opened
        break
      }
    }
    guard let handle = handle else {
      unavailableReason = "SkyLight.framework is not loadable"
      return
    }
    mainConnectionFn = symbol(handle, "CGSMainConnectionID")
    copyDisplaySpacesFn = symbol(handle, "CGSCopyManagedDisplaySpaces")
    copySpacesForWindowsFn = symbol(handle, "CGSCopySpacesForWindows")
    displayIsAnimatingFn = symbol(handle, "SLSManagedDisplayIsAnimating")
    // _AXUIElementGetWindow lives in HIServices, already loaded because
    // ApplicationServices is linked. dlsym(RTLD_DEFAULT, ...) finds it.
    if let raw = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "_AXUIElementGetWindow") {
      axGetWindowFn = unsafeBitCast(raw, to: AXUIElementGetWindowFn.self)
    }
    guard let mainConnectionFn = mainConnectionFn,
      copyDisplaySpacesFn != nil, copySpacesForWindowsFn != nil
    else {
      unavailableReason = "SkyLight read-only symbols are missing"
      return
    }
    connectionID = mainConnectionFn()
    if connectionID == 0 { unavailableReason = "CGSMainConnectionID returned 0" }
    if axGetWindowFn == nil { unavailableReason = "_AXUIElementGetWindow is missing" }
  }

  // One entry per display, in WindowServer order. Policy reorders these to
  // match displayInfo() so the primary display's Spaces bind first.
  func displaySpaces() -> [NativeSpaceDisplay]? {
    guard available, let copy = copyDisplaySpacesFn,
      let raw = copy(connectionID)?.takeRetainedValue()
    else { return nil }
    var result: [NativeSpaceDisplay] = []
    var seenDisplays = Set<Int>()
    for case let entry as NSDictionary in raw as NSArray {
      guard let uuid = entry["Display Identifier"] as? String,
        let display = displayID(forUUID: uuid),
        seenDisplays.insert(display).inserted
      else { continue }
      guard let current = spaceID(entry["Current Space"]) else { continue }
      let spaces = (entry["Spaces"] as? [Any] ?? []).compactMap { item -> NativeSpaceInfo? in
        guard let info = item as? NSDictionary, let id = spaceID(info) else { return nil }
        let type = (info["type"] as? NSNumber)?.intValue ?? 0
        return NativeSpaceInfo(id: id, type: type)
      }
      result.append(NativeSpaceDisplay(display: display, current: current, spaces: spaces))
    }
    return result.isEmpty ? nil : result
  }

  // Space membership for each window, in the same order as the input. A
  // window can belong to more than one Space (the menu bar does), so each
  // entry is the full set. nil means this generation's read failed.
  func spaces(forWindows windowIDs: [CGWindowID]) -> [[UInt64]]? {
    guard available, let copy = copySpacesForWindowsFn else { return nil }
    var result: [[UInt64]] = []
    result.reserveCapacity(windowIDs.count)
    for id in windowIDs {
      let query = [NSNumber(value: id)] as CFArray
      guard let raw = copy(connectionID, allSpacesMask, query)?.takeRetainedValue() else {
        return nil
      }
      let ids = (raw as NSArray).compactMap { ($0 as? NSNumber)?.uint64Value }
      result.append(ids)
    }
    return result
  }

  func windowID(for element: AXUIElement) -> CGWindowID? {
    guard let axGetWindowFn = axGetWindowFn else { return nil }
    var id: CGWindowID = 0
    guard axGetWindowFn(element, &id) == .success, id != 0 else { return nil }
    return id
  }

  func currentSpace(display: Int) -> UInt64? {
    displaySpaces()?.first(where: { $0.display == display })?.current
  }

  // True while the display is moving between Spaces. The WindowServer drops
  // a Mission Control shortcut posted during that animation. False when the
  // symbol is missing, so callers fall back to posting and verifying.
  // Measured 2026-12-11 on macOS 26.6.2: the symbol resolves but stays false
  // through two observed switches (polled every ~65 ms across the flip), so
  // the gate is inert there; the post/verify/re-post loop carries the retry.
  func isAnimating(display: Int) -> Bool {
    guard let fn = displayIsAnimatingFn, connectionID != 0,
      let uuid = CGDisplayCreateUUIDFromDisplayID(CGDirectDisplayID(display))?
        .takeRetainedValue(),
      let string = CFUUIDCreateString(kCFAllocatorDefault, uuid)
    else { return false }
    return fn(connectionID, string)
  }

  private func spaceID(_ value: Any?) -> UInt64? {
    if let number = value as? NSNumber { return number.uint64Value }
    guard let dictionary = value as? NSDictionary else { return nil }
    for key in ["id64", "ManagedSpaceID"] {
      if let number = dictionary[key] as? NSNumber { return number.uint64Value }
    }
    return nil
  }

  private func displayID(forUUID string: String) -> Int? {
    guard let uuid = CFUUIDCreateFromString(kCFAllocatorDefault, string as CFString)
    else { return nil }
    let direct = CGDisplayGetDisplayIDFromUUID(uuid)
    if direct != 0 { return Int(direct) }
    // Older answers and unusual display arrangements: compare the public
    // UUIDs of the active displays instead of trusting the direct lookup.
    var ids = [CGDirectDisplayID](repeating: 0, count: 32)
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(32, &ids, &count) == .success else { return nil }
    for id in ids.prefix(Int(count)) {
      let candidate = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue()
      if let candidate = candidate, CFEqual(candidate, uuid) {
        return Int(id)
      }
    }
    return nil
  }
}

// Write-side native Space integration for cross-Space window moves.
//
// The direct SkyLight move calls do not work from ordinary processes with
// SIP enabled on recent macOS: `SLSMoveWindow` is an Objective-C thunk
// whose C signature is not callable, and `SLSMoveWindowsToManagedSpace` as
// well as the Sonoma 14.5 `SLSSpaceSetCompatID` +
// `SLSSetWindowListWorkspace` pair are silently rejected (error 1006, no
// movement) on macOS 15 and later. The path that still works is the bridged
// WindowManagement transaction, the same one the Dock uses (yabai issue
// #2788, commit ce798b7, validated on macOS 26 with SIP enabled; verified
// locally on this build against an AXFixture window, both directions):
//
//   1. `WindowManagement.framework` must be loaded: it provides the
//      `WMClientWindowManager` XPC client. SkyLight resolves that class
//      with `NSClassFromString`, so without an explicit dlopen the
//      fallback bridge silently forwards every operation to a nil client.
//   2. `[[SLSWindowManagementFallbackBridge alloc] init]` wraps the client.
//   3. `[[SLSBridgedMoveWindowsToManagedSpaceOperation alloc]
//      initWithWindows:spaceID:]` describes the move; the window list is a
//      CFArray of 32-bit CFNumbers.
//   4. `-performAsynchronousBridgedWindowManagementOperation:` on the
//      bridge submits the operation over XPC and returns immediately.
//
// The operation reports no status. Success is observed the way the engine
// observes everything else: the next scan reads the window's Space
// membership, and the engine's pending-move deadline returns the window to
// its Space's workspace if a move never lands.
//
// Every Objective-C value here stays an untyped raw pointer: the classes
// come from a dlsym'd objc_getClass (returning a class pointer, not the
// Swift-imported metatype), because unsafeBitCast of a metatype compiles
// to a runtime trap (brk #1) on this toolchain and crash-looped the app.
private typealias SLSSpaceGetTypeFn = @convention(c) (UInt32, UInt64) -> Int32
// objc_getClass is dlsym'd as a raw C function on purpose: the Swift-imported
// objc_getClass returns a metatype, and unsafeBitCast of a metatype compiles
// to a runtime trap (brk #1) on this toolchain, which crash-looped the app.
private typealias ObjCGetClassFn =
  @convention(c) (UnsafePointer<CChar>) -> UnsafeMutableRawPointer?
private typealias ObjCAllocFn =
  @convention(c) (UnsafeRawPointer, Selector) -> UnsafeMutableRawPointer?
private typealias ObjCInitWindowsFn =
  @convention(c) (UnsafeRawPointer, Selector, CFArray, UInt64)
    -> UnsafeMutableRawPointer?
private typealias ObjCPerformOperationFn =
  @convention(c) (UnsafeRawPointer, Selector, UnsafeMutableRawPointer) -> Void
private typealias ObjCReleaseFn =
  @convention(c) (UnsafeRawPointer, Selector) -> Void

final class NativeSpaceWriter {
  static let shared = NativeSpaceWriter()
  private var handle: UnsafeMutableRawPointer?
  private var mainConnectionFn: CGSMainConnectionIDFn?
  private var spaceGetTypeFn: SLSSpaceGetTypeFn?
  private var msgSendFn: UnsafeMutableRawPointer?
  private var getClassFn: ObjCGetClassFn?
  private var connectionID: UInt32 = 0
  private(set) var unavailableReason: String?
  private(set) var lastError: String?

  var available: Bool {
    spaceGetTypeFn != nil && msgSendFn != nil && getClassFn != nil
      && connectionID != 0
  }

  private init() {
    let paths = [
      "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
      "/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight",
    ]
    for path in paths {
      if let opened = dlopen(path, RTLD_LAZY) {
        handle = opened
        break
      }
    }
    guard let handle = handle else {
      unavailableReason = "SkyLight.framework is not loadable"
      return
    }
    mainConnectionFn = symbol(handle, "CGSMainConnectionID")
    spaceGetTypeFn = symbol(handle, "SLSSpaceGetType")
    guard let mainConnectionFn = mainConnectionFn, spaceGetTypeFn != nil else {
      unavailableReason = "SkyLight Space symbols are missing"
      return
    }
    connectionID = mainConnectionFn()
    if connectionID == 0 { unavailableReason = "CGSMainConnectionID returned 0" }

    guard let send = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "objc_msgSend"),
      let getClassRaw = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "objc_getClass")
    else {
      unavailableReason = "the Objective-C runtime entry points are missing"
      return
    }
    msgSendFn = send
    let getClass = unsafeBitCast(getClassRaw, to: ObjCGetClassFn.self)
    getClassFn = getClass

    // The XPC client lives in WindowManagement.framework; SkyLight only
    // looks the class up by name, so it must be loaded here first or the
    // fallback bridge silently forwards every operation to a nil client.
    let wmPaths = [
      "/System/Library/PrivateFrameworks/WindowManagement.framework/"
        + "WindowManagement",
      "/System/Library/PrivateFrameworks/WindowManager.framework/WindowManager",
    ]
    var wmLoaded = false
    for path in wmPaths {
      guard dlopen(path, RTLD_LAZY) != nil,
        getClass("WMClientWindowManager") != nil
      else { continue }
      wmLoaded = true
      break
    }
    guard wmLoaded else {
      unavailableReason = "WindowManagement.framework is not loadable"
      return
    }
    guard getClass("SLSWindowManagementFallbackBridge") != nil,
      getClass("SLSBridgedMoveWindowsToManagedSpaceOperation") != nil
    else {
      unavailableReason = "SkyLight bridged operation classes are missing"
      return
    }
  }

  /// Move a group of windows to one user Space through the WindowManagement
  /// bridge. The call submits an XPC transaction and returns immediately;
  /// success is confirmed by the next scan's membership read, not here.
  func moveWindows(windowIDs: [CGWindowID], toSpace spaceID: UInt64) -> Bool {
    guard available, let spaceGetType = spaceGetTypeFn, let send = msgSendFn,
      let getClass = getClassFn, !windowIDs.isEmpty
    else {
      lastError = unavailableReason ?? "the writer is unavailable"
      return false
    }
    if spaceGetType(connectionID, spaceID) != 0 {
      lastError = "target Space \(spaceID) is not a user Space"
      return false
    }
    guard let bridgeClass = getClass("SLSWindowManagementFallbackBridge"),
      let operationClass = getClass("SLSBridgedMoveWindowsToManagedSpaceOperation")
    else {
      lastError = "bridged operation classes disappeared"
      return false
    }

    let windowList = NSMutableArray()
    for id in windowIDs {
      var value = id
      guard let number = CFNumberCreate(
        kCFAllocatorDefault, .sInt32Type, &value)
      else {
        lastError = "CFNumberCreate failed"
        return false
      }
      windowList.add(number)
    }

    let idFn = unsafeBitCast(send, to: ObjCAllocFn.self)
    let initFn = unsafeBitCast(send, to: ObjCInitWindowsFn.self)
    let performFn = unsafeBitCast(send, to: ObjCPerformOperationFn.self)
    let releaseFn = unsafeBitCast(send, to: ObjCReleaseFn.self)

    guard let bridgeAllocated = idFn(bridgeClass, sel_registerName("alloc")),
      let bridge = idFn(bridgeAllocated, sel_registerName("init"))
    else {
      lastError = "the WM bridge could not be created"
      return false
    }
    guard let operationAllocated = idFn(
      operationClass, sel_registerName("alloc")),
      let operation = initFn(
        operationAllocated, sel_registerName("initWithWindows:spaceID:"),
        windowList as CFArray, spaceID)
    else {
      lastError = "the move operation could not be created"
      releaseFn(bridge, sel_registerName("release"))
      return false
    }

    performFn(
      bridge, sel_registerName("performAsynchronousBridgedWindowManagementOperation:"),
      operation)
    releaseFn(operation, sel_registerName("release"))
    releaseFn(bridge, sel_registerName("release"))
    lastError = nil
    return true
  }
}
#endif