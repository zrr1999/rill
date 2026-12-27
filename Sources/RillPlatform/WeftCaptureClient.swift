import CoreGraphics
import Darwin
import Foundation
import ImageIO
import RillCore
import Security
import Synchronization
import UniformTypeIdentifiers

/// A single, explicit handoff. Weft must acknowledge the focused window before
/// Rill takes down its panel. Closing the connection also cancels the picker.
@MainActor
package final class WeftCaptureClient {
  private static var socketURL: URL {
    URL.applicationSupportDirectory.appending(path: "Weft/capture.sock")
  }

  /// A hint only. A live connection must pass the identity checks below.
  package static var isAvailable: Bool {
    isAvailable(bundleID: Bundle.main.bundleIdentifier, socketURL: socketURL)
  }

  static func isAvailable(bundleID: String?, socketURL: URL) -> Bool {
    bundleID == "dev.zrr.Rill" && isSocket(socketURL)
  }

  private static func isSocket(_ url: URL) -> Bool {
    var info = stat()
    return lstat(url.path, &info) == 0 && info.st_mode & S_IFMT == S_IFSOCK && info.st_uid == geteuid() && info.st_mode & 0o077 == 0
  }

  private let socketURL: URL
  private let timeout: Duration
  private let resultTimeout: Duration
  private let authenticate: @Sendable (Data) -> Bool
  private let id = UUID()
  private var connection: WeftCaptureSocket?
  private var prepared: Data?
  private var finished = false

  package convenience init() {
    self.init(socketURL: Self.socketURL)
  }

  init(
    socketURL: URL, timeout: Duration = .seconds(3), resultTimeout: Duration = .seconds(120),
    authenticate: @escaping @Sendable (Data) -> Bool = { WeftCapturePeer.validate($0, identifier: "com.zrr1999.weft") }
  ) {
    self.socketURL = socketURL
    self.timeout = timeout
    self.resultTimeout = resultTimeout
    self.authenticate = authenticate
  }

  package func prepare(windowID: UInt32, expectedPID: Int32) async throws {
    guard !finished, connection == nil, windowID > 0, expectedPID > 0, Self.isSocket(socketURL) else { throw POSIXError(.ENOTCONN) }
    let socket = try WeftCaptureSocket()
    connection = socket
    do {
      let token = try await socket.run(timeout: timeout) { [id, socketURL, authenticate] in
        let token = try socket.connect(socketURL, expectedPID: expectedPID)
        guard authenticate(token), WeftCapturePeer.token(socket.fd) == token else { throw POSIXError(.EACCES) }
        try socket.send(WeftCaptureHeader(.prepare, id: id, windowID: windowID))
        guard try socket.receive() == WeftCaptureHeader(.ready, id: id) else { throw POSIXError(.EPROTO) }
        return token
      }
      try Task.checkCancellation()
      guard connection === socket else { throw CancellationError() }
      prepared = token
    } catch {
      cancel()
      throw error
    }
  }

  package func begin() async throws -> CGImage {
    guard let socket = connection, let token = prepared else { throw POSIXError(.ENOTCONN) }
    prepared = nil
    defer { cancel() }
    let image = try await socket.run(timeout: resultTimeout) { [id] in
      guard WeftCapturePeer.token(socket.fd) == token else { throw POSIXError(.EACCES) }
      try socket.send(WeftCaptureHeader(.begin, id: id))
      let reply = try socket.receive()
      if reply == WeftCaptureHeader(.cancel, id: id) { throw CancellationError() }
      guard let length = reply.byteCount, (1...WeftCaptureHeader.pngLimit).contains(length),
        reply == WeftCaptureHeader(.result, id: id, byteCount: length)
      else { throw POSIXError(.EPROTO) }
      let bytes = try socket.read(length)
      guard let decoded = Self.decodePNG(bytes) else { throw POSIXError(.EBADMSG) }
      return decoded
    }
    try Task.checkCancellation()
    guard connection === socket else { throw CancellationError() }
    return image
  }

  package func cancel() {
    finished = true
    prepared = nil
    connection?.cancel()
    connection = nil
  }

  /// Limit dimensions and bit depth *before* asking ImageIO for decoded pixels.
  nonisolated static func decodePNG(_ data: Data) -> CGImage? {
    guard data.count <= WeftCaptureHeader.pngLimit,
      data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]),
      let source = CGImageSourceCreateWithData(data as CFData, nil),
      CGImageSourceGetType(source) as String? == UTType.png.identifier,
      CGImageSourceGetCount(source) == 1, CGImageSourceGetStatus(source) == .statusComplete,
      let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = props[kCGImagePropertyPixelWidth] as? Int, (1...16_384).contains(width),
      let height = props[kCGImagePropertyPixelHeight] as? Int, (1...16_384).contains(height),
      let depth = props[kCGImagePropertyDepth] as? Int, (1...8).contains(depth),
      width * height <= 33_554_432,
      let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
      image.width == width, image.height == height, image.bytesPerRow <= 128 * 1024 * 1024 / height,
      CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
    else { return nil }
    return image
  }
}

/// A four-byte big-endian JSON length, then the v1 header. Only a result
/// carries a body. The peer never supplies a file path, URL, script, or text.
struct WeftCaptureHeader: Codable, Equatable, Sendable {
  enum Kind: String, Codable, Sendable { case prepare, ready, begin, cancel, result }
  static let pngLimit = 32 * 1024 * 1024
  let version: Int
  let capability: String
  let kind: Kind
  let id: UUID
  let windowID: UInt32?
  let byteCount: Int?

  init(_ kind: Kind, id: UUID, windowID: UInt32? = nil, byteCount: Int? = nil) {
    version = 1
    capability = "pickVisible"
    self.kind = kind
    self.id = id
    self.windowID = windowID
    self.byteCount = byteCount
  }
}

/// Keep blocking socket reads and signature checks off the cooperative pool.
/// Shutdown wakes a reader immediately. The worker holds the descriptor alive
/// until after its last syscall, including when the deadline wins the race.
private final class WeftCaptureSocket: Sendable {
  let fd: Int32
  private let cancelled = Mutex(false)

  init() throws {
    let socket = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
    var one: Int32 = 1
    guard socket >= 0 else { throw POSIXError(.ENFILE) }
    guard fcntl(socket, F_SETFD, FD_CLOEXEC) == 0,
      setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0
    else {
      close(socket)
      throw POSIXError(.EIO)
    }
    fd = socket
  }

  deinit { close(fd) }

  func cancel() {
    cancelled.withLock { $0 = true }
    shutdown(fd, SHUT_RDWR)
  }

  func run<T: Sendable>(timeout: Duration, _ body: @escaping @Sendable () throws -> T) async throws -> T {
    try await BoundedOperation().run(timeout: timeout) {
      try await withCheckedThrowingContinuation { continuation in
        DispatchQueue.global(qos: .userInitiated).async {
          continuation.resume(with: Result { try body() })
        }
      }
    }
  }

  func connect(_ url: URL, expectedPID: pid_t) throws -> Data {
    var address = sockaddr_un()
    let path = url.path.utf8CString
    guard path.count <= MemoryLayout.size(ofValue: address.sun_path) else { throw POSIXError(.ENAMETOOLONG) }
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { destination in
      path.withUnsafeBytes { destination.copyMemory(from: $0) }
    }
    guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw POSIXError(.EIO) }
    let result = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    var pid: pid_t = 0
    var length = socklen_t(MemoryLayout.size(ofValue: pid))
    var uid: uid_t = 0
    var gid: gid_t = 0
    guard result == 0, fcntl(fd, F_SETFL, 0) == 0, !cancelled.withLock({ $0 }),
      getpeereid(fd, &uid, &gid) == 0, uid == geteuid(),
      getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &length) == 0, pid == expectedPID,
      let token = WeftCapturePeer.token(fd)
    else { throw POSIXError(.EACCES) }
    return token
  }

  func send(_ message: WeftCaptureHeader) throws {
    let header = try JSONEncoder().encode(message)
    var length = UInt32(header.count).bigEndian
    let frame = withUnsafeBytes(of: &length) { Data($0) } + header
    guard !cancelled.withLock({ $0 }),
      frame.withUnsafeBytes({ Darwin.send(fd, $0.baseAddress, $0.count, MSG_DONTWAIT) }) == frame.count
    else { throw POSIXError(.EIO) }
  }

  func receive() throws -> WeftCaptureHeader {
    let length = try read(4).reduce(0) { ($0 << 8) | Int($1) }
    guard (1...1024).contains(length) else { throw POSIXError(.EPROTO) }
    return try JSONDecoder().decode(WeftCaptureHeader.self, from: read(length))
  }

  func read(_ count: Int) throws -> Data {
    var data = Data(count: count)
    try data.withUnsafeMutableBytes { buffer in
      var offset = 0
      while offset < count {
        let n = recv(fd, buffer.baseAddress?.advanced(by: offset), count - offset, 0)
        if n < 0 && errno == EINTR { continue }
        guard n > 0 else { throw POSIXError(.ECONNRESET) }
        offset += n
      }
    }
    return data
  }
}

enum WeftCapturePeer {
  static func token(_ fd: Int32) -> Data? {
    var token = audit_token_t()
    var length = socklen_t(MemoryLayout.size(ofValue: token))
    guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &length) == 0, length == MemoryLayout.size(ofValue: token) else { return nil }
    return withUnsafeBytes(of: token) { Data($0) }
  }

  /// Resolve the connected process by its kernel audit token, never a claimed PID or path.
  static func validate(_ token: Data, identifier: String) -> Bool {
    let flags = SecCSFlags(rawValue: 0)
    var own: SecCode?, peer: SecCode?, binary: SecStaticCode?, info: CFDictionary?
    var requirement: SecRequirement?
    guard SecCodeCopySelf(flags, &own) == errSecSuccess, let own,
      SecCodeCopyStaticCode(own, flags, &binary) == errSecSuccess, let binary,
      SecCodeCopySigningInformation(binary, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
      let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
      team.utf8.count == 10, team.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) }),
      SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributeAudit as String: token] as CFDictionary, flags, &peer) == errSecSuccess,
      let peer
    else { return false }
    let rule = "anchor apple generic and identifier \"\(identifier)\" and certificate leaf[subject.OU] = \"\(team)\""
    guard SecRequirementCreateWithString(rule as CFString, flags, &requirement) == errSecSuccess, let requirement else { return false }
    return SecCodeCheckValidity(peer, flags, requirement) == errSecSuccess
  }
}
