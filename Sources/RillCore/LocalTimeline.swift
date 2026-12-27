import Foundation

#if canImport(Darwin)
  import Darwin
#endif

/// Local timeline v1.
///
/// Another process reads `~/Library/Application Support/LocalTimeline/events.jsonl`
/// and sorts records by `t`. One UTF-8 JSON object per line:
///
/// `{"v":1,"t":<unix ms>,"src":"rill"|"weft","kind":"<token>","id":"<token>","name":"<token>","ok":true|false}`
///
/// `v`, `t`, `src`, and `kind` are required. `id`, `name`, and `ok` are omitted when absent.
/// Tokens are 1–64 bytes of ASCII letters, digits, ".", "_", or "-", and must start with a
/// letter or digit. A line is at most 511 bytes. The directory is 0700 and the file is 0600.
/// Appends use one `O_APPEND` write under an exclusive lock and never open a network
/// connection. The file keeps at most 1 MiB by dropping the oldest lines. Lines do not carry
/// transcripts, URLs, page bodies, or tool arguments. A line that does not parse is skipped.
public struct LocalTimeline: Sendable {
  public static let source = "rill"

  private let file: URL
  private let queue = DispatchQueue(label: "local-timeline.rill", qos: .utility)

  public static func fileURL(home: URL) -> URL {
    home.appendingPathComponent("Library/Application Support/LocalTimeline/events.jsonl")
  }

  public init(home: URL) {
    file = Self.fileURL(home: home)
  }

  /// Wait for this writer's queued events before taking a snapshot.
  public func read() throws -> [LocalTimelineEvent] {
    try queue.sync { try Self.read(from: file) }
  }

  /// Queue one record without blocking the caller on disk I/O.
  public func note(kind: String, id: String? = nil, name: String? = nil, ok: Bool? = nil) {
    let milliseconds = Int64((Date().timeIntervalSince1970 * 1000).rounded())
    guard
      let line = Self.recordLine(
        timeMilliseconds: milliseconds,
        source: Self.source,
        kind: kind,
        id: id,
        name: name,
        ok: ok
      )
    else { return }
    queue.async {
      try? Self.append(line, to: file)
    }
  }

  public static func recordLine(
    timeMilliseconds: Int64,
    source: String,
    kind: String,
    id: String? = nil,
    name: String? = nil,
    ok: Bool? = nil
  ) -> String? {
    guard token(source), token(kind) else { return nil }
    let keptID = id.flatMap { token($0) ? $0 : nil }
    let keptName = name.flatMap { token($0) ? $0 : nil }
    var fields = [
      "\"v\":1",
      "\"t\":\(timeMilliseconds)",
      "\"src\":\"\(source)\"",
      "\"kind\":\"\(kind)\"",
    ]
    if let keptID { fields.append("\"id\":\"\(keptID)\"") }
    if let keptName { fields.append("\"name\":\"\(keptName)\"") }
    if let ok { fields.append("\"ok\":\(ok ? "true" : "false")") }
    let line = "{" + fields.joined(separator: ",") + "}"
    guard line.utf8.count <= maximumLineBytes else { return nil }
    return line
  }

  public static func event(from line: String) -> LocalTimelineEvent? {
    guard line.utf8.count <= maximumLineBytes else { return nil }
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let data = trimmed.data(using: .utf8),
      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      integer(object["v"]) == 1,
      let timeMilliseconds = integer(object["t"]),
      let source = object["src"] as? String, token(source),
      let kind = object["kind"] as? String, token(kind)
    else { return nil }
    if object["id"] != nil, (object["id"] as? String).map(token) != true { return nil }
    if object["name"] != nil, (object["name"] as? String).map(token) != true { return nil }
    let ok: Bool?
    if object.keys.contains("ok") {
      guard let flag = object["ok"] as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return nil }
      ok = flag.boolValue
    } else {
      ok = nil
    }
    return LocalTimelineEvent(
      timeMilliseconds: timeMilliseconds,
      source: source,
      kind: kind,
      id: object["id"] as? String,
      name: object["name"] as? String,
      ok: ok
    )
  }

  /// Appends one line. The file stays at most `limit` bytes by dropping the oldest
  /// complete lines while this write holds an exclusive lock.
  public static func append(_ line: String, to url: URL, limit: Int = maximumFileBytes) throws {
    let text = line.hasSuffix("\n") ? line : line + "\n"
    var payload = Data(text.utf8)
    guard payload.count <= maximumLineBytes + 1 else { throw LocalTimelineError.lineTooLong }
    #if canImport(Darwin)
      guard let file = try lockedFile(at: url, writing: true) else { throw LocalTimelineError.unwritable }
      defer { try? file.close() }
      let descriptor = file.fileDescriptor
      let end = lseek(descriptor, 0, SEEK_END)
      guard end >= 0 else { throw LocalTimelineError.unwritable }
      if end > 0 {
        // Keep an interrupted last line separate without splitting the append into two writes.
        var last: UInt8 = 0
        guard pread(descriptor, &last, 1, end - 1) == 1 else { throw LocalTimelineError.unwritable }
        if last != 0x0A { payload.insert(0x0A, at: payload.startIndex) }
      }
      let written = payload.withUnsafeBytes { buffer -> Int in
        guard let base = buffer.baseAddress else { return -1 }
        return Darwin.write(descriptor, base, buffer.count)
      }
      guard written == payload.count else { throw LocalTimelineError.unwritable }
      let size = Int(end) + written
      if size > limit {
        // Leave space for a batch of appends instead of rewriting 1 MiB per event.
        let retained = limit == maximumFileBytes ? limit - rotationHeadroom : limit
        try trimOldest(descriptor, size: size, limit: retained)
      }
    #else
      throw LocalTimelineError.unwritable
    #endif
  }

  public static let maximumFileBytes = 1 << 20
  private static let rotationHeadroom = 16 * 1024
  private static let maximumLineBytes = 511  // Excludes the terminating newline.

  #if canImport(Darwin)
    // Rotation truncates its target. Pin the directory and reject links before changing permissions or data.
    private static func lockedFile(at url: URL, writing: Bool) throws -> FileHandle? {
      let directory = url.deletingLastPathComponent()
      let flags = O_DIRECTORY | O_RDONLY | O_NOFOLLOW | O_CLOEXEC
      var folder = Darwin.open(directory.path, flags)
      if folder < 0 && errno == ENOENT {
        guard writing else { return nil }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        folder = Darwin.open(directory.path, flags)
      }
      guard folder >= 0 else { throw LocalTimelineError.unwritable }
      defer { _ = Darwin.close(folder) }
      var info = stat()
      guard fstat(folder, &info) == 0, info.st_uid == geteuid() else { throw LocalTimelineError.unwritable }
      if writing && info.st_mode & 0o7777 != 0o700 {
        guard fchmod(folder, 0o700) == 0 else { throw LocalTimelineError.unwritable }
      }

      let access = writing ? O_RDWR | O_CREAT | O_APPEND : O_RDONLY
      let fd = Darwin.openat(folder, url.lastPathComponent, access | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK, 0o600)
      if fd < 0 && !writing && errno == ENOENT { return nil }
      guard fd >= 0 else { throw LocalTimelineError.unwritable }
      let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
      guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
        flock(fd, writing ? LOCK_EX : LOCK_SH) == 0
      else { throw LocalTimelineError.unwritable }
      if writing && info.st_mode & 0o7777 != 0o600 {
        guard fchmod(fd, 0o600) == 0 else { throw LocalTimelineError.unwritable }
      }
      return file
    }

    private static func trimOldest(_ descriptor: Int32, size: Int, limit: Int) throws {
      // Include the preceding byte so a line that fits exactly is retained.
      let count = max(0, limit) + 1
      var tail = Data(count: count)
      let readCount = tail.withUnsafeMutableBytes { buffer -> Int in
        guard let base = buffer.baseAddress else { return -1 }
        return pread(descriptor, base, count, off_t(size - count))
      }
      guard readCount == count, let newline = tail.firstIndex(of: 0x0A) else {
        throw LocalTimelineError.unwritable
      }
      let rest = tail[tail.index(after: newline)...]
      guard ftruncate(descriptor, 0) == 0 else { throw LocalTimelineError.unwritable }
      guard !rest.isEmpty else { return }
      let written = rest.withUnsafeBytes { buffer -> Int in
        guard let base = buffer.baseAddress else { return -1 }
        return Darwin.write(descriptor, base, buffer.count)
      }
      guard written == rest.count else { throw LocalTimelineError.unwritable }
    }
  #endif

  /// Read under the same lock as append so rotation never exposes the truncate/rewrite gap.
  /// Close the file before parsing to release the shared lock promptly.
  private static func snapshot(from url: URL) throws -> Data {
    #if canImport(Darwin)
      guard let file = try lockedFile(at: url, writing: false) else { return Data() }
    #else
      let file: FileHandle
      do {
        file = try FileHandle(forReadingFrom: url)
      } catch CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile {
        return Data()
      }
    #endif
    defer { try? file.close() }
    return try file.readToEnd() ?? Data()
  }

  /// Split bytes before decoding so a malformed UTF-8 line cannot hide its neighbours.
  /// The stable sort keeps file order for equal timestamps.
  public static func read(from url: URL) throws -> [LocalTimelineEvent] {
    let data = try snapshot(from: url)
    var events: [LocalTimelineEvent] = []
    for bytes in data.split(separator: 0x0a) where bytes.count <= maximumLineBytes {
      guard let line = String(data: bytes, encoding: .utf8), let event = event(from: line) else { continue }
      events.append(event)
    }
    events.sort { $0.timeMilliseconds < $1.timeMilliseconds }
    return events
  }

  private static func token(_ value: String) -> Bool {
    let bytes = Array(value.utf8)
    guard (1...64).contains(bytes.count) else { return false }
    for (index, byte) in bytes.enumerated() {
      let letter = (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122)
      let digit = byte >= 48 && byte <= 57
      let mark = byte == 46 || byte == 95 || byte == 45
      if index == 0 {
        if !(letter || digit) { return false }
      } else if !(letter || digit || mark) {
        return false
      }
    }
    return true
  }

  private static func integer(_ value: Any?) -> Int64? {
    guard let number = value as? NSNumber else { return nil }
    guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
    return number as? Int64
  }
}

public struct LocalTimelineEvent: Equatable, Sendable {
  public var timeMilliseconds: Int64
  public var source: String
  public var kind: String
  public var id: String?
  public var name: String?
  public var ok: Bool?

  public init(
    timeMilliseconds: Int64,
    source: String,
    kind: String,
    id: String? = nil,
    name: String? = nil,
    ok: Bool? = nil
  ) {
    self.timeMilliseconds = timeMilliseconds
    self.source = source
    self.kind = kind
    self.id = id
    self.name = name
    self.ok = ok
  }
}

public enum LocalTimelineError: Error, Equatable {
  case lineTooLong
  case unwritable
}
