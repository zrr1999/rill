import XCTest

@testable import RillCore

final class LocalTimelineTests: XCTestCase {
  func testRecordLineMatchesTheSharedFormat() {
    XCTAssertEqual(
      LocalTimeline.recordLine(
        timeMilliseconds: 10,
        source: "rill",
        kind: LocalTimeline.dictationStarted,
        id: "run"
      ),
      #"{"v":1,"t":10,"src":"rill","kind":"dictation.started","id":"run"}"#
    )
    XCTAssertEqual(
      LocalTimeline.recordLine(
        timeMilliseconds: 30,
        source: "rill",
        kind: LocalTimeline.dictationInserted,
        id: "run",
        ok: false
      ),
      #"{"v":1,"t":30,"src":"rill","kind":"dictation.inserted","id":"run","ok":false}"#
    )
    XCTAssertEqual(
      LocalTimeline.recordLine(
        timeMilliseconds: 40,
        source: "weft",
        kind: "agent.action",
        name: "page_click"
      ),
      #"{"v":1,"t":40,"src":"weft","kind":"agent.action","name":"page_click"}"#
    )
  }

  func testRecordLineDropsTextThatIsNotAToken() {
    let line = LocalTimeline.recordLine(
      timeMilliseconds: 1,
      source: "rill",
      kind: LocalTimeline.dictationStarted,
      id: "run",
      name: "https://user:secret@example.com/note"
    )
    XCTAssertEqual(line, #"{"v":1,"t":1,"src":"rill","kind":"dictation.started","id":"run"}"#)
    XCTAssertNil(
      LocalTimeline.recordLine(
        timeMilliseconds: 1,
        source: "rill",
        kind: "dictation started"
      )
    )
  }

  func testInterleavedEventsSurviveInvalidUTF8AndRotation() throws {
    let url = try temporaryFile()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let first = #"{"v":1,"t":10,"src":"weft","kind":"page.opened","id":"tab"}"#
    let last = #"{"v":1,"t":10,"src":"rill","kind":"dictation.inserted","ok":false}"#
    let next = #"{"v":1,"t":20,"src":"weft","kind":"agent.action","name":"page_click"}"#
    try LocalTimeline.append(first, to: url)
    // A lossy UTF-8 decode would turn this into valid JSON with an extra event.
    var data = try Data(contentsOf: url)
    data.append(contentsOf: #"{"v":1,"t":15,"src":"weft","kind":"agent.action","extra":""#.utf8)
    data.append(contentsOf: [0xff, 0x22, 0x7d, 0x0a])
    try data.write(to: url)
    try LocalTimeline.append(last, to: url)

    let before = try LocalTimeline.read(from: url)
    XCTAssertEqual(before.map(\.kind), ["page.opened", "dictation.inserted"])
    XCTAssertEqual(before.last?.ok, false)
    try LocalTimeline.append(next, to: url, limit: last.utf8.count + next.utf8.count + 2)
    let after = try LocalTimeline.read(from: url)
    XCTAssertEqual(after.map(\.source), ["rill", "weft"])
    XCTAssertEqual(after.last?.name, "page_click")
  }

  func testAppendSeparatesAnUnterminatedLastLine() throws {
    let url = try temporaryFile()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let first = #"{"v":1,"t":10,"src":"weft","kind":"page.opened"}"#
    let next = #"{"v":1,"t":20,"src":"rill","kind":"dictation.started"}"#
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(first.utf8).write(to: url)
    try LocalTimeline.append(next, to: url)
    let both = try LocalTimeline.read(from: url)
    XCTAssertEqual(both.map(\.source), ["weft", "rill"])

    // A torn final line is not part of the next record, even at the rotation boundary.
    try Data([0x7b, 0xff]).write(to: url)
    try LocalTimeline.append(next, to: url, limit: next.utf8.count + 1)
    let recovered = try LocalTimeline.read(from: url)
    XCTAssertEqual(recovered.map(\.source), ["rill"])
  }

  func testRejectsValuesThatBridgeBetweenJSONNumbersAndBooleans() {
    for line in [
      #"{"v":true,"t":1,"src":"rill","kind":"dictation.started"}"#,
      #"{"v":1,"t":1.5,"src":"weft","kind":"page.opened"}"#,
      #"{"v":1,"t":9223372036854775808,"src":"weft","kind":"page.opened"}"#,
      #"{"v":1,"t":1,"src":"rill","kind":"dictation.inserted","ok":0}"#,
    ] {
      XCTAssertNil(LocalTimeline.event(from: line), line)
    }
  }

  @MainActor
  func testReaderSeesOnlyWholeSnapshotsDuringRotation() async throws {
    let url = try temporaryFile()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let first = #"{"v":1,"t":10,"src":"weft","kind":"page.opened","id":"tab"}"#
    let last = #"{"v":1,"t":20,"src":"rill","kind":"dictation.inserted","ok":true}"#
    let limit = max(first.utf8.count, last.utf8.count) + 1
    try LocalTimeline.append(first, to: url, limit: limit)
    let writer = Task.detached {
      for _ in 0..<256 { try LocalTimeline.append(last, to: url, limit: limit) }
    }
    for _ in 0..<256 {
      let events = try LocalTimeline.read(from: url)
      guard events.count == 1 else {
        XCTFail("Saw \(events.count) events while replacing the oldest line")
        break
      }
    }
    try await writer.value
  }

  func testReaderSortsBothAppsByTimeAndSkipsBrokenLines() throws {
    let url = try temporaryFile()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let later = try XCTUnwrap(
      LocalTimeline.recordLine(
        timeMilliseconds: 30,
        source: "rill",
        kind: LocalTimeline.dictationInserted,
        id: "run",
        ok: true
      )
    )
    let earlier = try XCTUnwrap(
      LocalTimeline.recordLine(
        timeMilliseconds: 10,
        source: "rill",
        kind: LocalTimeline.dictationStarted,
        id: "run"
      )
    )
    let middle = #"{"v":1,"t":20,"src":"weft","kind":"page.opened","id":"tab"}"#
    try LocalTimeline.append(later, to: url)
    try LocalTimeline.append("not json", to: url)
    try LocalTimeline.append(middle, to: url)
    try LocalTimeline.append(earlier, to: url)
    let sameTime = try XCTUnwrap(
      LocalTimeline.recordLine(
        timeMilliseconds: 20,
        source: "rill",
        kind: LocalTimeline.dictationSubmitted,
        id: "run"
      )
    )
    try LocalTimeline.append(sameTime, to: url)

    let events = try LocalTimeline.read(from: url)
    XCTAssertEqual(events.map(\.timeMilliseconds), [10, 20, 20, 30])
    XCTAssertEqual(
      events.map(\.kind),
      [
        "dictation.started",
        "page.opened",
        "dictation.submitted",
        "dictation.inserted",
      ]
    )
    XCTAssertEqual(events.map(\.source), ["rill", "weft", "rill", "rill"])
    XCTAssertEqual(events[3].ok, true)
    XCTAssertEqual(events[1].id, "tab")
  }

  private enum Link: CaseIterable { case directory, symbolic, hard }

  func testLinkedPathsAreNeverReadOrRotated() throws {
    for link in Link.allCases {
      let files = FileManager.default
      let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
      defer { try? files.removeItem(at: root) }
      let other = root.appendingPathComponent("other", isDirectory: true)
      let original = other.appendingPathComponent("events.jsonl")
      let content = #"{"v":1,"t":1,"src":"rill","kind":"dictation.started"}"# + "\n"
      try files.createDirectory(at: other, withIntermediateDirectories: true)
      try Data(content.utf8).write(to: original)
      try files.setAttributes([.posixPermissions: 0o750], ofItemAtPath: other.path)
      try files.setAttributes([.posixPermissions: 0o640], ofItemAtPath: original.path)

      let folder = root.appendingPathComponent("LocalTimeline", isDirectory: true)
      let file = folder.appendingPathComponent("events.jsonl")
      if link == .directory {
        try files.createSymbolicLink(at: folder, withDestinationURL: other)
      } else {
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        if link == .symbolic {
          try files.createSymbolicLink(at: file, withDestinationURL: original)
        } else {
          try files.linkItem(at: original, to: file)
        }
      }

      XCTAssertThrowsError(try LocalTimeline.read(from: file), "\(link)")
      XCTAssertThrowsError(try LocalTimeline.append("new", to: file, limit: 4), "\(link)")
      XCTAssertEqual(try String(contentsOf: original, encoding: .utf8), content, "\(link)")
      XCTAssertEqual(try mode(of: original) & 0o777, 0o640, "\(link)")
      XCTAssertEqual(try mode(of: other) & 0o777, 0o750, "\(link)")
    }
  }

  func testMissingFileReadsAsEmptyAndPermissionsStayPrivate() throws {
    let missing = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
      .appendingPathComponent("events.jsonl")
    XCTAssertTrue(try LocalTimeline.read(from: missing).isEmpty)

    let url = try temporaryFile()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let line = try XCTUnwrap(
      LocalTimeline.recordLine(timeMilliseconds: 1, source: "rill", kind: "dictation.started", id: "run")
    )
    try LocalTimeline.append(line, to: url)
    let fileMode = try mode(of: url)
    let directoryMode = try mode(of: url.deletingLastPathComponent())
    XCTAssertEqual(fileMode & 0o777, 0o600)
    XCTAssertEqual(directoryMode & 0o777, 0o700)
    XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), line + "\n")
  }

  func testFileURLAndDictationSelection() {
    let home = URL(fileURLWithPath: "/Users/example", isDirectory: true)
    XCTAssertEqual(
      LocalTimeline.fileURL(home: home).path,
      "/Users/example/Library/Application Support/LocalTimeline/events.jsonl"
    )
    XCTAssertTrue(LocalTimeline.recordsDictation(titleKey: .speechRecognition, recognizesSpeech: true))
    XCTAssertTrue(LocalTimeline.recordsDictation(titleKey: nil, recognizesSpeech: true))
    XCTAssertFalse(LocalTimeline.recordsDictation(titleKey: .speechRecognition, recognizesSpeech: false))
    XCTAssertFalse(LocalTimeline.recordsDictation(titleKey: .voiceAssistant, recognizesSpeech: true))
    XCTAssertFalse(LocalTimeline.recordsDictation(titleKey: .commandMode, recognizesSpeech: true))
    XCTAssertFalse(LocalTimeline.recordsDictation(titleKey: .recordDelivery, recognizesSpeech: true))
  }

  func testDefaultRotationLeavesRoomForMoreWholeLines() throws {
    let url = try temporaryFile()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let line = #"{"v":1,"t":10,"src":"weft","kind":"page.opened"}"#.padding(toLength: 127, withPad: " ", startingAt: 0) + "\n"
    let next = #"{"v":1,"t":20,"src":"rill","kind":"dictation.started"}"#.padding(toLength: 127, withPad: " ", startingAt: 0) + "\n"
    let limit = 1 << 20
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(String(repeating: line, count: limit / 128 - 1).utf8).write(to: url)
    try LocalTimeline.append(line, to: url)
    XCTAssertEqual(try Data(contentsOf: url).count, limit)

    try LocalTimeline.append(next, to: url)
    let rotated = try Data(contentsOf: url)
    XCTAssertEqual(rotated.count, limit - 16 * 1024)
    XCTAssertTrue(rotated.starts(with: line.utf8))
    XCTAssertTrue(rotated.suffix(128).elementsEqual(next.utf8))
    try LocalTimeline.append(line, to: url)
    XCTAssertEqual(try Data(contentsOf: url).count, rotated.count + 128)
  }

  func testAppendDropsTheOldestLinesPastTheLimit() throws {
    let url = try temporaryFile()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let lines = try [10, 20, 30].map { time in
      try XCTUnwrap(
        LocalTimeline.recordLine(timeMilliseconds: Int64(time), source: "rill", kind: "dictation.started", id: "run")
      )
    }
    let limit = lines[0].utf8.count + 1
    for line in lines {
      try LocalTimeline.append(line, to: url, limit: limit)
    }
    let events = try LocalTimeline.read(from: url)
    XCTAssertEqual(events.map(\.timeMilliseconds), [30])
  }

  func testReadersEnforceTheSharedByteLimit() {
    let line = #"{"v":1,"t":7,"src":"weft","kind":"page.opened"}"#
    let atLimit = line.padding(toLength: 511, withPad: " ", startingAt: 0)
    XCTAssertEqual(LocalTimeline.event(from: atLimit)?.timeMilliseconds, 7)
    XCTAssertNil(LocalTimeline.event(from: atLimit + " "))
  }

  func testAppendRejectsAnOversizedLineAndAnUnusablePath() throws {
    let url = try temporaryFile()
    defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
    let oversized = String(repeating: "a", count: 513)
    XCTAssertThrowsError(try LocalTimeline.append(oversized, to: url)) { error in
      XCTAssertEqual(error as? LocalTimelineError, .lineTooLong)
    }
    XCTAssertThrowsError(
      try LocalTimeline.append("x", to: URL(fileURLWithPath: "/dev/null/events.jsonl"))
    )
  }

  func testEventRejectsTheWrongVersionAndANonTokenField() {
    XCTAssertNil(LocalTimeline.event(from: #"{"v":2,"t":1,"src":"rill","kind":"dictation.started"}"#))
    XCTAssertNil(LocalTimeline.event(from: #"{"v":1,"t":1,"src":"rill","kind":"dictation.started","ok":"yes"}"#))
    XCTAssertNil(LocalTimeline.event(from: #"{"v":1,"t":1,"src":"rill","kind":"dictation.started","id":"has space"}"#))
    let parsed = LocalTimeline.event(from: #"{"v":1,"t":15,"src":"weft","kind":"page.opened","id":"tab"}"#)
    XCTAssertEqual(parsed?.source, "weft")
    XCTAssertEqual(parsed?.timeMilliseconds, 15)
  }

  private func temporaryFile() throws -> URL {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    return directory.appendingPathComponent("events.jsonl")
  }

  private func mode(of url: URL) throws -> Int {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
  }
}
