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
public enum LocalTimeline {
  public static let source = "rill"
  public static let dictationStarted = "dictation.started"
  public static let dictationSubmitted = "dictation.submitted"
  public static let dictationInserted = "dictation.inserted"

  private static let queue = DispatchQueue(label: "local-timeline.rill", qos: .utility)

  /// Speech workflows that put text on the timeline. Voice assistant and command mode stay off it.
  public static func recordsDictation(titleKey: WorkflowTitleKey?, recognizesSpeech: Bool) -> Bool {
    guard recognizesSpeech else { return false }
    switch titleKey {
    case .voiceAssistant, .commandMode, .ambiguousDemoStack, .directDemoClipboard, .rewriteDemoStack,
      .recordDelivery:
      return false
    case .pushToTalkCapture, .pushToTalkPolish, .rawInput, .cleanInput, .speechRecognition,
      .bufferDictation, .bufferDraftDictation, .formalWriting, .smartCleanup, .translateInput,
      .localDictation, .cloudDictation, .streamingInput, nil:
      return true
    }
  }

  public static func fileURL(home: URL) -> URL {
    home.appendingPathComponent("Library/Application Support/LocalTimeline/events.jsonl")
  }

  public static func fileURL() -> URL {
    fileURL(home: FileManager.default.homeDirectoryForCurrentUser)
  }

  /// Queues one record for the shared file and returns without waiting for the disk.
  public static func note(kind: String, id: String? = nil, name: String? = nil, ok: Bool? = nil) {
    let milliseconds = Int64((Date().timeIntervalSince1970 * 1000).rounded())
    guard
      let line = recordLine(
        timeMilliseconds: milliseconds,
        source: source,
        kind: kind,
        id: id,
        name: name,
        ok: ok
      )
    else { return }
    queue.async {
      try? append(line, to: fileURL())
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
    guard line.utf8.count <= 511 else { return nil }
    return line
  }

  public static func event(from line: String) -> LocalTimelineEvent? {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let data = trimmed.data(using: .utf8),
      let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      (object["v"] as? Int) == 1,
      let timeMilliseconds = milliseconds(object["t"]),
      let source = object["src"] as? String, token(source),
      let kind = object["kind"] as? String, token(kind)
    else { return nil }
    if object["id"] != nil, (object["id"] as? String).map(token) != true { return nil }
    if object["name"] != nil, (object["name"] as? String).map(token) != true { return nil }
    let ok: Bool?
    if object.keys.contains("ok") {
      guard let flag = object["ok"] as? Bool else { return nil }
      ok = flag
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
    let directory = url.deletingLastPathComponent()
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    let text = line.hasSuffix("\n") ? line : line + "\n"
    let payload = Data(text.utf8)
    guard payload.count <= 512 else { throw LocalTimelineError.lineTooLong }
    #if canImport(Darwin)
      let descriptor = Darwin.open(url.path, O_RDWR | O_CREAT | O_APPEND | O_CLOEXEC, 0o600)
      guard descriptor >= 0 else { throw LocalTimelineError.unwritable }
      defer { _ = Darwin.close(descriptor) }
      _ = fchmod(descriptor, 0o600)
      guard flock(descriptor, LOCK_EX) == 0 else { throw LocalTimelineError.unwritable }
      defer { _ = flock(descriptor, LOCK_UN) }
      let written = payload.withUnsafeBytes { buffer -> Int in
        guard let base = buffer.baseAddress else { return -1 }
        return Darwin.write(descriptor, base, buffer.count)
      }
      guard written == payload.count else { throw LocalTimelineError.unwritable }
      var info = stat()
      guard fstat(descriptor, &info) == 0 else { throw LocalTimelineError.unwritable }
      if Int64(info.st_size) > Int64(limit) {
        try trimOldest(descriptor, limit: limit)
      }
    #else
      throw LocalTimelineError.unwritable
    #endif
  }

  public static let maximumFileBytes = 1 << 20

  #if canImport(Darwin)
    private static func trimOldest(_ descriptor: Int32, limit: Int) throws {
      let end = lseek(descriptor, 0, SEEK_END)
      guard end >= 0 else { throw LocalTimelineError.unwritable }
      let size = Int(end)
      guard size > limit else { return }
      guard lseek(descriptor, 0, SEEK_SET) == 0 else { throw LocalTimelineError.unwritable }
      var data = Data(count: size)
      let readCount = data.withUnsafeMutableBytes { buffer -> Int in
        guard let base = buffer.baseAddress else { return -1 }
        return Darwin.read(descriptor, base, size)
      }
      guard readCount == size else { throw LocalTimelineError.unwritable }
      var rest = data
      while rest.count > limit, let newline = rest.firstIndex(of: 0x0A) {
        rest = rest[(rest.index(after: newline))...]
      }
      if rest.count > limit { rest = Data() }
      guard ftruncate(descriptor, 0) == 0, lseek(descriptor, 0, SEEK_SET) == 0 else {
        throw LocalTimelineError.unwritable
      }
      guard !rest.isEmpty else { return }
      let written = rest.withUnsafeBytes { buffer -> Int in
        guard let base = buffer.baseAddress else { return -1 }
        return Darwin.write(descriptor, base, buffer.count)
      }
      guard written == rest.count else { throw LocalTimelineError.unwritable }
    }
  #endif

  /// Events in time order. Equal timestamps keep file order. Unreadable lines are skipped.
  public static func read(from url: URL) throws -> [LocalTimelineEvent] {
    guard FileManager.default.fileExists(atPath: url.path) else { return [] }
    let text = try String(contentsOf: url, encoding: .utf8)
    var indexed: [(Int, LocalTimelineEvent)] = []
    for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
      guard let event = event(from: String(line)) else { continue }
      indexed.append((indexed.count, event))
    }
    indexed.sort { lhs, rhs in
      if lhs.1.timeMilliseconds != rhs.1.timeMilliseconds {
        return lhs.1.timeMilliseconds < rhs.1.timeMilliseconds
      }
      return lhs.0 < rhs.0
    }
    return indexed.map(\.1)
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

  private static func milliseconds(_ value: Any?) -> Int64? {
    guard let number = value as? NSNumber else { return nil }
    #if canImport(Darwin)
      if CFGetTypeID(number as CFTypeRef) == CFBooleanGetTypeID() { return nil }
    #endif
    return number.int64Value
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
