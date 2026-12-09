#if os(macOS)
import Foundation
import Darwin

// Option C control plane client. This app never disables SIP and never
// injects into Dock.app. It speaks a small NDJSON protocol over a user-owned
// Unix socket to an external privileged backend, which is installed and
// managed separately. Without that backend the mode fails clearly instead of
// pretending to control Spaces.
//
// Requests (one JSON object per line):
//   {"op":"ping"}
//   {"op":"switch","display":2,"space":901}
//   {"op":"create","display":2}
//   {"op":"destroy","space":901}
//   {"op":"moveWindow","window":41749,"space":901}
// Replies: {"ok":true} or {"ok":true,"space":902} / {"ok":false,"error":"..."}.
final class SpacesControlClient {
  static let shared = SpacesControlClient(
    socketPath: FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/Application Support/XMonadMac")
      .appendingPathComponent(socketName).path)
  static let socketName = "spaces-control.sock"
  let socketPath: String
  private let maxLine = 256 * 1024

  init(socketPath: String) {
    self.socketPath = socketPath
  }

  func probe(timeout: TimeInterval = 0.4) -> Bool {
    send(SpacesControlRequest.ping, timeout: timeout)?.ok == true
  }

  func send(_ request: SpacesControlRequest, timeout: TimeInterval = 0.8)
    -> SpacesControlReply?
  {
    guard let payload = try? JSONEncoder().encode(request) else { return nil }
    guard let line = exchange(payload + Data([0x0a]), timeout: timeout),
      let reply = try? JSONDecoder().decode(SpacesControlReply.self, from: line)
    else { return nil }
    return reply
  }

  private func exchange(_ payload: Data, timeout: TimeInterval) -> Data? {
    let deadline = Date().addingTimeInterval(timeout)
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    defer { close(fd) }
    let flags = fcntl(fd, F_GETFL, 0)
    guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) >= 0 else { return nil }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    let path = socketPath
    let pathBytes = Array(path.utf8)
    guard pathBytes.count < MemoryLayout.size(ofValue: address.sun_path) else { return nil }
    withUnsafeMutableBytes(of: &address.sun_path) { raw in
      raw.copyBytes(from: pathBytes)
      raw[pathBytes.count] = 0
    }
    let size = socklen_t(MemoryLayout<sockaddr_un>.size)
    let connected = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, size) }
    }
    if connected != 0 {
      guard errno == EINPROGRESS, wait(fd, POLLOUT, deadline) else { return nil }
      var error: Int32 = 0
      var length = socklen_t(MemoryLayout<Int32>.size)
      guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0, error == 0
      else { return nil }
    }
    guard writeAll(fd, payload, deadline: deadline) else { return nil }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while data.count < maxLine {
      guard wait(fd, POLLIN, deadline) else { return nil }
      let count = read(fd, &buffer, buffer.count)
      if count > 0 {
        data.append(buffer, count: count)
        if let newline = data.firstIndex(of: 0x0a) {
          return Data(data[..<newline])
        }
      } else if count == 0 {
        break
      } else if errno != EAGAIN && errno != EWOULDBLOCK {
        return nil
      }
    }
    return data.isEmpty ? nil : data
  }

  private func writeAll(_ fd: Int32, _ data: Data, deadline: Date) -> Bool {
    var written = 0
    return data.withUnsafeBytes { raw -> Bool in
      guard let base = raw.baseAddress else { return false }
      while written < raw.count {
        let count = write(fd, base.advanced(by: written), raw.count - written)
        if count > 0 {
          written += count
        } else if count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) {
          if !wait(fd, POLLOUT, deadline) { return false }
        } else {
          return false
        }
      }
      return true
    }
  }

  // Poll until the descriptor is ready or the shared deadline passes.
  private func wait(_ fd: Int32, _ events: Int32, _ deadline: Date) -> Bool {
    while true {
      let remaining = deadline.timeIntervalSinceNow
      if remaining <= 0 { return false }
      var descriptor = pollfd(fd: fd, events: Int16(events), revents: 0)
      let milliseconds = max(1, Int(remaining * 1000))
      let ready = poll(&descriptor, 1, Int32(milliseconds))
      if ready > 0 { return true }
      if ready == 0 { return false }
      if errno == EINTR { continue }
      return false
    }
  }
}
#endif
