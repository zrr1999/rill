import Darwin
import Foundation
import ImageIO
import RillCore
import Testing
import UniformTypeIdentifiers
@testable import RillPlatform

@MainActor
struct WeftCaptureClientTests {
  enum Scenario: CaseIterable, Sendable {
    case image, wrongProcess, unsigned, staleReady, staleResult, cancel, stop, stalled, hugeHeader, hugeBody, truncated, invalidImage
  }

  @Test func onlyDailyRillOffersThePickerForAPrivateSocket() throws {
    let server = try CaptureTestListener()
    for bundleID in [nil, "dev.zrr.Rill.Dev", "dev.zrr.Rill.Tests"] {
      #expect(!WeftCaptureClient.isAvailable(bundleID: bundleID, socketURL: server.url))
    }
    #expect(WeftCaptureClient.isAvailable(bundleID: "dev.zrr.Rill", socketURL: server.url))
    try #require(chmod(server.url.path, 0o660) == 0)
    #expect(!WeftCaptureClient.isAvailable(bundleID: "dev.zrr.Rill", socketURL: server.url))
  }

  @Test(arguments: Scenario.allCases)
  func oneShotHandoff(_ scenario: Scenario) async throws {
    let server = try CaptureTestListener()
    let bytes = try Self.png(width: 40)
    let client =
      scenario == .unsigned
      ? WeftCaptureClient(socketURL: server.url)
      : WeftCaptureClient(socketURL: server.url, resultTimeout: scenario == .stalled ? .milliseconds(100) : .seconds(5)) { !$0.isEmpty }
    async let accepted: Void = server.serve(scenario, png: bytes) {
      Task { @MainActor in client.cancel() }
    }
    do {
      try await client.prepare(windowID: 42, expectedPID: scenario == .wrongProcess ? getpid() + 1 : getpid())
      let result = try await client.begin()
      #expect(scenario == .image)
      #expect(result.width == 40)
      #expect(result.height == 3)
    } catch {
      switch scenario {
      case .image: throw error
      case .unsigned, .wrongProcess: #expect((error as? POSIXError)?.code == .EACCES)
      case .stalled: #expect((error as? OperationDeadlineError) == .timedOut)
      case .cancel: #expect(error is CancellationError)
      case .stop, .truncated: #expect((error as? POSIXError)?.code == .ECONNRESET)
      case .invalidImage: #expect((error as? POSIXError)?.code == .EBADMSG)
      case .hugeHeader, .hugeBody, .staleReady, .staleResult: #expect((error as? POSIXError)?.code == .EPROTO)
      }
    }
    try await accepted
    await #expect(throws: POSIXError.self) { try await client.begin() }
  }

  @Test func rejectsOversizeDimensionsBeforeDecoding() throws {
    let tooWide = try Self.png(width: 16_385)
    #expect(WeftCaptureClient.decodePNG(tooWide) == nil)
  }

  private static func png(width: Int) throws -> Data {
    let context = try #require(
      CGContext(
        data: nil, width: width, height: 3, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let image = try #require(context.makeImage())
    let data = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    try #require(CGImageDestinationFinalize(destination))
    return data as Data
  }
}

/// A real private Unix socket, with no browser or access to a user's profile.
private final class CaptureTestListener: Sendable {
  let url = URL(fileURLWithPath: "/tmp/rill-capture-\(UUID().uuidString).sock")
  let listener: Int32

  init() throws {
    listener = socket(AF_UNIX, SOCK_STREAM, 0)
    try #require(listener >= 0)
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: Array(url.path.utf8) + [0]) }
    let result = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    try #require(result == 0 && chmod(url.path, 0o600) == 0 && listen(listener, 1) == 0)
  }

  deinit {
    close(listener)
    unlink(url.path)
  }

  func serve(_ scenario: WeftCaptureClientTests.Scenario, png: Data, stop: @escaping @Sendable () -> Void) async throws {
    try await withCheckedThrowingContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        continuation.resume(with: Result { try self.respond(scenario, png: png, stop: stop) })
      }
    }
  }

  private func respond(_ scenario: WeftCaptureClientTests.Scenario, png: Data, stop: @Sendable () -> Void) throws {
    var poller = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
    try #require(poll(&poller, 1, 5_000) == 1)
    let fd = accept(listener, nil, nil)
    try #require(fd >= 0)
    defer { close(fd) }
    var timeout = timeval(tv_sec: 5, tv_usec: 0)
    var one: Int32 = 1
    try #require(setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout))) == 0)
    try #require(setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout.size(ofValue: one))) == 0)
    if scenario != .wrongProcess && scenario != .unsigned {
      let first = try readHeader(fd)
      try #require(first == WeftCaptureHeader(.prepare, id: first.id, windowID: 42))
      if scenario == .hugeHeader {
        try write(Data([0, 0, 4, 1]), fd)
      } else {
        try send("ready", to: fd, id: scenario == .staleReady ? UUID() : first.id)
        if scenario != .staleReady {
          let second = try readHeader(fd)
          try #require(second == WeftCaptureHeader(.begin, id: first.id))
          switch scenario {
          case .stalled: break
          case .stop: stop()
          case .cancel: try send("cancel", to: fd, id: first.id)
          case .hugeBody: try send("result", to: fd, id: first.id, byteCount: 32 * 1024 * 1024 + 1)
          case .staleResult: try send("result", to: fd, id: UUID(), byteCount: png.count)
          case .truncated:
            try send("result", to: fd, id: first.id, byteCount: png.count)
            return
          default:
            let image = scenario == .invalidImage ? Data([0, 1, 2]) : png
            try send("result", to: fd, id: first.id, byteCount: image.count)
            try write(image, fd)
          }
        }
      }
    }
    // Clients must release a blocked response reader on timeout and cancel.
    // An untrusted listener must never receive even a prepare header.
    var byte: UInt8 = 0
    try #require(recv(fd, &byte, 1, 0) == 0)
  }

  private func write(_ data: Data, _ fd: Int32) throws {
    let n = data.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, 0) }
    try #require(n == data.count)
  }

  // Send weft v1 replies independently of Rill's encoder.
  private func send(_ kind: String, to fd: Int32, id: UUID, byteCount: Int? = nil) throws {
    var fields: [String: Any] = ["version": 1, "capability": "pickVisible", "id": id.uuidString, "kind": kind]
    if let byteCount { fields["byteCount"] = byteCount }
    let bytes = try JSONSerialization.data(withJSONObject: fields)
    var count = UInt32(bytes.count).bigEndian
    try write(withUnsafeBytes(of: &count) { Data($0) }, fd)
    try write(bytes, fd)
  }

  private func readHeader(_ fd: Int32) throws -> WeftCaptureHeader {
    var count: UInt32 = 0
    try #require(recv(fd, &count, 4, MSG_WAITALL) == 4)
    let length = Int(UInt32(bigEndian: count))
    try #require((1...1024).contains(length))
    var data = Data(count: length)
    let read = data.withUnsafeMutableBytes { recv(fd, $0.baseAddress, length, MSG_WAITALL) }
    try #require(read == length)
    return try JSONDecoder().decode(WeftCaptureHeader.self, from: data)
  }
}
