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
