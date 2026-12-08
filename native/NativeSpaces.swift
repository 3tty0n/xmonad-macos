#if os(macOS)
import Foundation
import ApplicationServices
import CoreGraphics
import Darwin

// Read-only native Mission Control Space integration (docs/SPACES.md Option A).
//
// Only four private, read-only entry points are used (three SkyLight plus one
// HIServices):
//   CGSMainConnectionID          the WindowServer connection
//   CGSCopyManagedDisplaySpaces  display -> ordered Spaces + current Space
//   CGSCopySpacesForWindows      a window's Space membership
//   _AXUIElementGetWindow        AXUIElement -> CGWindowID
// They are resolved with dlsym at runtime, never linked, and only when the
// engine's configure handshake asks for nativeSpaces. If any symbol is
// missing (a future macOS release), `available` stays false and the helper
// keeps the public-API virtual-workspace path. No setter or injectable API is
// used, and SIP stays enabled.
private typealias CGSMainConnectionIDFn = @convention(c) () -> UInt32
private typealias CGSCopyManagedDisplaySpacesFn = @convention(c) (UInt32) -> Unmanaged<CFArray>?
private typealias CGSCopySpacesForWindowsFn =
  @convention(c) (UInt32, UInt32, CFArray) -> Unmanaged<CFArray>?
private typealias AXUIElementGetWindowFn =
  @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError

// The mask yabai and other read-only Space tools use: all Space kinds.
private let allSpacesMask: UInt32 = 0x7

final class NativeSpaceReader {
  static let shared = NativeSpaceReader()
  private var handle: UnsafeMutableRawPointer?
  private var mainConnectionFn: CGSMainConnectionIDFn?
  private var copyDisplaySpacesFn: CGSCopyManagedDisplaySpacesFn?
  private var copySpacesForWindowsFn: CGSCopySpacesForWindowsFn?
  private var axGetWindowFn: AXUIElementGetWindowFn?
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

  private func symbol<T>(_ handle: UnsafeMutableRawPointer, _ name: String) -> T? {
    guard let raw = dlsym(handle, name) else { return nil }
    return unsafeBitCast(raw, to: T.self)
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
      if let candidate = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
        CFEqual(candidate, uuid)
      {
        return Int(id)
      }
    }
    return nil
  }
}
#endif
