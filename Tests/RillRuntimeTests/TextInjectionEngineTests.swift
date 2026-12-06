import AppKit
import XCTest
@testable import RillCore
@testable import RillPlatform

final class TextInjectionEngineTests: XCTestCase {
  func testPasteDiagnosticsPreserveRunIdentityAndSeparateDispatchFromRestore() async throws {
    let pasteboard = await makePasteboard()
    _ = await pasteboard.writeSnapshot(SystemClipboardSnapshot(plainText: "original", changeCount: 0))
    let probe = TextInjectionDiagnosticProbe()
    let runID = UUID()
    let engine = TextInjectionEngine(
      pasteboard: pasteboard, accessibilityChecker: { true },
      diagnosticReporter: { await probe.record($0) },
      pasteCommandSender: { true },
      temporaryClipboardRestorer: { transaction, expected in
        let events = await probe.snapshot()
        XCTAssertTrue(events.contains { $0.event == "clipboard.inject.paste.posted" })
        XCTAssertTrue(events.contains { $0.event == "clipboard.inject.paste.end" })
        return await pasteboard.restore(transaction, ifChangeCountIs: expected)
      }
    )
    try await engine.inject("replacement", runID: runID)
    let events = await probe.snapshot()
    XCTAssertFalse(events.isEmpty)
    XCTAssertTrue(events.allSatisfy { $0.runID == runID })
    let posted = try XCTUnwrap(events.first { $0.event == "clipboard.inject.paste.posted" })
    let restored = try XCTUnwrap(events.first { $0.event == "clipboard.inject.restore" })
    XCTAssertNotNil(posted.metadata["pasteDispatchMillis"].flatMap(Int.init))
    XCTAssertNotNil(restored.metadata["durationMillis"].flatMap(Int.init))
    let original = await pasteboard.currentSnapshot()
    XCTAssertEqual(original.plainText, "original")
    XCTAssertEqual(DiagnosticEventSanitizer.sanitize(posted).event, posted.event)
  }

  func testPostPasteSettleDoesNotWaitForUnobservedTargetDisplay() async throws {
    let pasteboard = await makePasteboard()
    _ = await pasteboard.writeSnapshot(SystemClipboardSnapshot(plainText: "original", changeCount: 0))
    let probe = TextInjectionDiagnosticProbe()
    let engine = TextInjectionEngine(
      pasteboard: pasteboard,
      accessibilityChecker: { true },
      diagnosticReporter: { await probe.record($0) },
      pasteCommandSender: { true },
      temporaryClipboardRestorer: { transaction, expected in
        await pasteboard.restore(transaction, ifChangeCountIs: expected)
      }
    )
    try await engine.inject("replacement")
    let events = await probe.snapshot()
    let settled = try XCTUnwrap(events.first { $0.event == "clipboard.inject.paste.end" })
    let settleMillis = try XCTUnwrap(settled.metadata["pasteSettleMillis"].flatMap(Int.init))
    XCTAssertLessThan(
      settleMillis,
      400,
      "Paste completion must not keep the old 800 ms wait that never checks whether the target displayed the text."
    )
  }

  func testInjectFailsWhenAccessibilityPermissionIsMissing() async {
    let pasteboard = await MainActor.run { SystemClipboardPort() }
    let engine = TextInjectionEngine(
      pasteboard: pasteboard,
      accessibilityChecker: { false }
    )

    do {
      try await engine.inject("hello")
      XCTFail("Expected injection to fail without Accessibility permission.")
    } catch let error as TextInjectionEngine.InjectionError {
      XCTAssertEqual(error, .accessibilityPermissionRequired)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
  }

  func testKeyboardChunksRoundTripAtEveryScalarBoundary() {
    for limit in 2...20 {
      for prefixLength in 0...2 * limit {
        for suffix in ["", "字", "👋🏽", "e\u{301}", "家👨‍👩‍👧‍👦\n"] {
          let text = String(repeating: "a", count: prefixLength) + suffix
          let chunks = TextInjectionEngine.utf16Chunks(for: text, maxLength: limit)
          let context = "limit=\(limit), prefix=\(prefixLength), suffix=\(suffix.debugDescription)"
          XCTAssertTrue(chunks.allSatisfy { (1...limit).contains($0.count) }, context)
          let independentlyDecoded = chunks.map { String(decoding: $0, as: UTF16.self) }.joined()
          XCTAssertEqual(Array(independentlyDecoded.utf16), Array(text.utf16), context)
        }
      }
    }
  }

  @MainActor
  func testKeyboardEventRetainsUnicodeAndRejectsRelaunchedTarget() throws {
    let text = "字👋 Rill\n第二行"
    let target = TextInjectionEngine.FocusIdentity(bundleIdentifier: "com.example.editor", processIdentifier: 42)
    let chunk = Array(text.utf16)
    var posted: [(event: CGEvent, pid: Int32)] = []
    let post: @MainActor (CGEvent, Int32) -> Void = { posted.append(($0, $1)) }

    try TextInjectionEngine.postKeyboardChunk(chunk, target: target, currentIdentity: { target }, canPost: { true }, post: post)
    XCTAssertEqual(posted.map(\.pid), [42, 42])
    XCTAssertEqual(posted.map { $0.event.type }, [.keyDown, .keyUp])
    XCTAssertEqual(posted.map { $0.event.flags }, [[], []])
    XCTAssertEqual(posted.first.flatMap { NSEvent(cgEvent: $0.event)?.characters }, text)

    let relaunched = TextInjectionEngine.FocusIdentity(bundleIdentifier: "com.example.editor", processIdentifier: 43)
    XCTAssertThrowsError(
      try TextInjectionEngine.postKeyboardChunk(chunk, target: target, currentIdentity: { relaunched }, canPost: { true }, post: post)
    ) { error in
      XCTAssertEqual(error as? TextInjectionEngine.InjectionError, .targetFocusChanged)
    }
    XCTAssertThrowsError(
      try TextInjectionEngine.postKeyboardChunk(chunk, target: target, currentIdentity: { target }, canPost: { false }, post: post)
    ) { error in
      XCTAssertEqual(error as? TextInjectionEngine.InjectionError, .unableToCreateKeyboardEvent)
    }
    XCTAssertEqual(posted.count, 2)
  }

  func testProtectedClipboardKeyboardFallbackRestoresAndVerifiesTarget() async throws {
    let pasteboard = await makePasteboard()
    _ = await pasteboard.writeSnapshot(
      SystemClipboardSnapshot(
        plainText: "protected clipboard",
        changeCount: 0,
        protections: [.concealed]
      )
    )
    let target = makeFocus(bundleIdentifier: "com.example.target", processIdentifier: 42)
    let focus = TextInjectionFocusProbe(
      currentIdentity: .init(
        bundleIdentifier: "com.example.other",
        processIdentifier: 7
      ),
      activationResult: true,
      updateIdentityOnActivation: true
    )
    let keyboard = TextInjectionKeyboardProbe()
    let diagnostics = TextInjectionDiagnosticProbe()
    let engine = TextInjectionEngine(
      pasteboard: pasteboard,
      accessibilityChecker: { true },
      diagnosticReporter: { event in
        await diagnostics.record(event)
      },
      focusController: makeFocusController(focus),
      keyboardChunkSender: { chunk in
        _ = await keyboard.send(chunk)
        return true
      }
    )

    try await engine.inject("protected fallback", targetFocus: target)

    let focusState = await focus.snapshot()
    let sentChunks = await keyboard.snapshot()
    let preserved = await pasteboard.currentSnapshot()
    let events = await diagnostics.snapshot()
    XCTAssertEqual(focusState.activationRequestCount, 1)
    XCTAssertEqual(sentChunks.count, 1)
    XCTAssertEqual(preserved.plainText, "protected clipboard")
    XCTAssertEqual(preserved.protections, [.concealed])
    XCTAssertTrue(events.contains { $0.event == "clipboard.inject.keyboard-fallback" })
    XCTAssertFalse(
      events.contains { event in
        event.metadata.keys.contains("bundleID")
          || event.metadata.keys.contains("frontmostBundleIdentifier")
          || event.metadata.keys.contains("targetBundleIdentifier")
          || event.metadata.values.contains("com.example.target")
      })
  }

  func testExplicitKeyboardInjectionFailsClosedWhenTargetActivationFails() async throws {
    let pasteboard = await makePasteboard()
    let target = makeFocus(bundleIdentifier: "com.example.target", processIdentifier: 42)
    let focus = TextInjectionFocusProbe(
      currentIdentity: .init(
        bundleIdentifier: "com.example.other",
        processIdentifier: 7
      ),
      activationResult: false
    )
    let keyboard = TextInjectionKeyboardProbe()
    let engine = TextInjectionEngine(
      pasteboard: pasteboard,
      accessibilityChecker: { true },
      focusController: makeFocusController(focus),
      keyboardChunkSender: { chunk in
        _ = await keyboard.send(chunk)
        return true
      }
    )

    do {
      try await engine.inject("must not be sent", method: .keyboard, targetFocus: target)
      XCTFail("Expected target activation failure to block keyboard injection.")
    } catch let error as TextInjectionEngine.InjectionError {
      XCTAssertEqual(error, .targetFocusActivationFailed)
    }

    let sentChunks = await keyboard.snapshot()
    XCTAssertTrue(sentChunks.isEmpty)
  }

  func testExplicitKeyboardInjectionStopsWhenFocusDriftsBetweenChunks() async throws {
    let pasteboard = await makePasteboard()
    let targetIdentity = TextInjectionEngine.FocusIdentity(
      bundleIdentifier: "com.example.target",
      processIdentifier: 42
    )
    let focus = TextInjectionFocusProbe(currentIdentity: targetIdentity)
    let keyboard = TextInjectionKeyboardProbe()
    let engine = TextInjectionEngine(
      pasteboard: pasteboard,
      accessibilityChecker: { true },
      focusController: makeFocusController(focus),
      keyboardChunkSender: { chunk in
        let sentCount = await keyboard.send(chunk)
        if sentCount == 1 {
          await focus.setCurrentIdentity(
            .init(
              bundleIdentifier: "com.example.other",
              processIdentifier: 7
            )
          )
        }
        return true
      }
    )

    do {
      try await engine.inject(
        String(repeating: "a", count: 45),
        method: .keyboard,
        targetFocus: makeFocus(targetIdentity)
      )
      XCTFail("Expected focus drift to stop the remaining keyboard chunks.")
    } catch let error as TextInjectionEngine.InjectionError {
      XCTAssertEqual(error, .targetFocusChanged)
    }

    let sentChunks = await keyboard.snapshot()
    XCTAssertEqual(sentChunks.map(\.count), [20])
  }

  func testClipboardPasteReverifiesTargetAndRestoresClipboardOnFocusDrift() async throws {
    let pasteboard = await makePasteboard()
    _ = await pasteboard.writePlainText("original clipboard")
    let targetIdentity = TextInjectionEngine.FocusIdentity(
      bundleIdentifier: "com.example.target",
      processIdentifier: 42
    )
    let focus = TextInjectionFocusProbe(
      currentIdentity: targetIdentity,
      queuedCurrentIdentities: [
        targetIdentity,
        .init(bundleIdentifier: "com.example.other", processIdentifier: 7),
      ]
    )
    let paste = TextInjectionPasteProbe()
    let engine = TextInjectionEngine(
      pasteboard: pasteboard,
      accessibilityChecker: { true },
      focusController: makeFocusController(focus),
      pasteCommandSender: {
        await paste.send()
      }
    )

    do {
      try await engine.inject(
        "temporary injection",
        targetFocus: makeFocus(targetIdentity)
      )
      XCTFail("Expected the final target check to block paste delivery.")
    } catch let error as TextInjectionEngine.InjectionError {
      XCTAssertEqual(error, .targetFocusChanged)
    }

    let pasteSendCount = await paste.snapshot()
    let restoredClipboard = await pasteboard.currentSnapshot()
    XCTAssertEqual(pasteSendCount, 0)
    XCTAssertEqual(restoredClipboard.plainText, "original clipboard")
  }

  func testKeyboardInjectionWithoutTargetUsesCurrentApplicationWithoutFocusChecks() async throws {
    let pasteboard = await makePasteboard()
    let focus = TextInjectionFocusProbe(
      currentIdentity: nil,
      activationResult: false
    )
    let keyboard = TextInjectionKeyboardProbe()
    let engine = TextInjectionEngine(
      pasteboard: pasteboard,
      accessibilityChecker: { true },
      focusController: makeFocusController(focus),
      keyboardChunkSender: { chunk in
        _ = await keyboard.send(chunk)
        return true
      }
    )

    try await engine.inject(
      String(repeating: "a", count: 45),
      method: .keyboard,
      targetFocus: nil
    )

    let focusState = await focus.snapshot()
    XCTAssertEqual(focusState.currentIdentityRequestCount, 0)
    XCTAssertEqual(focusState.activationRequestCount, 0)
    let sentChunks = await keyboard.snapshot()
    XCTAssertEqual(sentChunks.map(\.count), [20, 20, 5])
  }

  func testNonIdentifiableTargetFailsClosedBeforeKeyboardInjection() async throws {
    let pasteboard = await makePasteboard()
    let focus = TextInjectionFocusProbe(currentIdentity: nil)
    let keyboard = TextInjectionKeyboardProbe()
    let engine = TextInjectionEngine(
      pasteboard: pasteboard,
      accessibilityChecker: { true },
      focusController: makeFocusController(focus),
      keyboardChunkSender: { chunk in
        _ = await keyboard.send(chunk)
        return true
      }
    )
    let target = makeFocus(bundleIdentifier: nil, processIdentifier: nil)

    do {
      try await engine.inject("must not be sent", method: .keyboard, targetFocus: target)
      XCTFail("Expected a target without identity to fail closed.")
    } catch let error as TextInjectionEngine.InjectionError {
      XCTAssertEqual(error, .targetFocusCannotBeVerified)
    }

    let focusState = await focus.snapshot()
    XCTAssertEqual(focusState.currentIdentityRequestCount, 0)
    let sentChunks = await keyboard.snapshot()
    XCTAssertTrue(sentChunks.isEmpty)
  }

  func testClipboardChangeInPrewriteWindowFailsClosedWithoutOverwriteOrRestore() async {
    let pasteboard = await makePasteboard()
    _ = await pasteboard.writePlainText("authorized baseline")
    let paste = TextInjectionPasteProbe()
    let engine = TextInjectionEngine(
      pasteboard: pasteboard,
      accessibilityChecker: { true },
      diagnosticReporter: { event in
        guard event.event == "clipboard.inject.text.prepare" else { return }
        _ = await pasteboard.writePlainText("external winner")
      },
      pasteCommandSender: {
        await paste.send()
      }
    )

    do {
      try await engine.inject("must not overwrite")
      XCTFail("Expected the conditional temporary write to reject stale authorization.")
    } catch let error as TextInjectionEngine.InjectionError {
      XCTAssertEqual(error, .clipboardChangedBeforeTemporaryWrite)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    let current = await pasteboard.currentSnapshot()
    let pasteSendCount = await paste.snapshot()
    XCTAssertEqual(current.plainText, "external winner")
    XCTAssertEqual(pasteSendCount, 0)
  }

  func testProtectedClipboardChangeInPrewriteWindowFallsBackWithoutOverwrite() async throws {
    let pasteboard = await makePasteboard()
    _ = await pasteboard.writePlainText("authorized baseline")
    let paste = TextInjectionPasteProbe()
    let keyboard = TextInjectionKeyboardProbe()
    let engine = TextInjectionEngine(
      pasteboard: pasteboard,
      accessibilityChecker: { true },
      diagnosticReporter: { event in
        guard event.event == "clipboard.inject.text.prepare" else { return }
        _ = await pasteboard.writeSnapshot(
          SystemClipboardSnapshot(
            plainText: "protected winner",
            changeCount: 0,
            protections: [.concealed]
          )
        )
      },
      pasteCommandSender: {
        await paste.send()
      },
      keyboardChunkSender: { chunk in
        _ = await keyboard.send(chunk)
        return true
      }
    )

    try await engine.inject("keyboard fallback")

    let current = await pasteboard.currentSnapshot()
    let pasteSendCount = await paste.snapshot()
    let keyboardChunks = await keyboard.snapshot()
    XCTAssertEqual(current.plainText, "protected winner")
    XCTAssertEqual(current.protections, [.concealed])
    XCTAssertEqual(pasteSendCount, 0)
    XCTAssertEqual(keyboardChunks.count, 1)
  }

  func testRichClipboardChangeInPrewriteWindowFailsClosedWithoutOverwrite() async {
    let pasteboard = await makePasteboard()
    _ = await pasteboard.writePlainText("authorized baseline")
    let paste = TextInjectionPasteProbe()
    let engine = TextInjectionEngine(
      pasteboard: pasteboard,
      accessibilityChecker: { true },
      diagnosticReporter: { event in
        guard event.event == "clipboard.inject.snapshot.prepare" else { return }
        _ = await pasteboard.writePlainText("external rich winner")
      },
      pasteCommandSender: {
        await paste.send()
      }
    )

    do {
      try await engine.injectClipboardSnapshot(
        SystemClipboardSnapshot(
          plainText: "",
          imagePNGData: Data([0x89, 0x50, 0x4E, 0x47]),
          changeCount: 0
        )
      )
      XCTFail("Expected the conditional rich write to reject stale authorization.")
    } catch let error as TextInjectionEngine.InjectionError {
      XCTAssertEqual(error, .clipboardChangedBeforeTemporaryWrite)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    let current = await pasteboard.currentSnapshot()
    let pasteSendCount = await paste.snapshot()
    XCTAssertEqual(current.plainText, "external rich winner")
    XCTAssertEqual(pasteSendCount, 0)
  }

  func testFailedPlainTextPasteRestoresOriginalClipboard() async throws {
    let pasteboard = await makePasteboard()
    _ = await pasteboard.writePlainText("original clipboard")
    let engine = TextInjectionEngine(
      pasteboard: pasteboard,
      accessibilityChecker: { true },
      pasteCommandSender: { false }
    )

    do {
      try await engine.inject("temporary injection")
      XCTFail("Expected the simulated paste failure.")
    } catch let error as TextInjectionEngine.InjectionError {
      XCTAssertEqual(error, .unableToCreatePasteEvent)
    }

    let restored = await pasteboard.currentSnapshot()
    XCTAssertEqual(restored.plainText, "original clipboard")
  }

  func testSuccessfulPlainTextPasteRestoresOriginalClipboard() async throws {
    let fixture = await makeLosslessPasteboard()
    let pasteboard = fixture.controller
    let diagnostics = TextInjectionDiagnosticProbe()
    let engine = TextInjectionEngine(
      pasteboard: pasteboard,
      accessibilityChecker: { true },
      diagnosticReporter: { event in
        await diagnostics.record(event)
      },
      pasteCommandSender: { true }
    )

    try await engine.inject("temporary injection")

    let restored = await rawContents(ofPasteboardNamed: fixture.name)
    let events = await diagnostics.snapshot()
    let restoreEvent = try XCTUnwrap(
      events.first { event in
        event.event == "clipboard.inject.restore"
      })
    XCTAssertEqual(restored, fixture.originalContents)
    XCTAssertEqual(restoreEvent.level, .debug)
    XCTAssertEqual(
      restoreEvent.metadata.filter { $0.key != "durationMillis" },
      [
        "outcome": "restored",
        "reason": "paste-finished",
      ]
    )
  }

  func testSuccessfulDeliveryWithRestoreWriteFailureReturnsNonRetryableFixedError() async throws {
    let runID = UUID()
    let pasteboard = await makePasteboard()
    _ = await pasteboard.writePlainText("original clipboard")
    let diagnostics = TextInjectionDiagnosticProbe()
    let paste = TextInjectionPasteProbe()
    let payloadCanary = "delivered-payload-canary"
    let engine = TextInjectionEngine(
      pasteboard: pasteboard,
      accessibilityChecker: { true },
      diagnosticReporter: { event in
        await diagnostics.record(event)
      },
      pasteCommandSender: {
        await paste.send()
      },
      temporaryClipboardRestorer: { _, expectedChangeCount in
        .writeFailed(retryChangeCount: expectedChangeCount + 1)
      }
    )

    do {
      try await engine.inject(payloadCanary, runID: runID)
      XCTFail("A failed exact restore after delivery must not report success.")
    } catch let error as TextInjectionEngine.InjectionError {
      XCTAssertEqual(error, .deliveredButClipboardRestorationFailed)
      XCTAssertEqual(
        error.localizedDescription,
        CommittedOutputFailure
          .clipboardRestorationFailedAfterInjection
          .message
      )
      XCTAssertFalse(error.localizedDescription.contains(payloadCanary))
      XCTAssertEqual(
        HistoryFailureSanitizer.sanitize(error.localizedDescription),
        error.localizedDescription,
        "Run history must not turn a committed injection into a retry prompt."
      )
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    let pasteSendCount = await paste.snapshot()
    let current = await pasteboard.currentSnapshot()
    let events = await diagnostics.snapshot()
    let restoreEvent = try XCTUnwrap(
      events.first { event in
        event.event == "clipboard.inject.restore"
      })
    let sanitizedRestoreEvent = DiagnosticEventSanitizer.sanitize(restoreEvent)
    XCTAssertEqual(pasteSendCount, 1, "The error describes an already-completed delivery.")
    XCTAssertEqual(current.plainText, payloadCanary)
    XCTAssertEqual(restoreEvent.level, .error)
    XCTAssertEqual(
      restoreEvent.metadata.filter { $0.key != "durationMillis" },
      [
        "deliveryCompleted": "true",
        "outcome": "write-failed",
        "reason": "paste-finished",
        "retrySafe": "false",
      ]
    )
    XCTAssertEqual(sanitizedRestoreEvent.metadata, restoreEvent.metadata)
    XCTAssertFalse(
      events.contains { event in
        event.message.contains(payloadCanary)
          || event.metadata.values.contains(payloadCanary)
      })

    do {
      try await engine.inject("new delivery must remain blocked", runID: UUID())
      XCTFail("Pending clipboard recovery must settle before another delivery starts.")
    } catch let error as TextInjectionEngine.InjectionError {
      XCTAssertEqual(error, .temporaryClipboardTransactionInProgress)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }
    let pasteCountAfterBlockedRecovery = await paste.snapshot()
    XCTAssertEqual(pasteCountAfterBlockedRecovery, 1)
    let recoveryEvents = await diagnostics.snapshot().filter { $0.event == "clipboard.inject.restore" }
    XCTAssertTrue(recoveryEvents.allSatisfy { $0.runID == runID })
  }

  func testRestoreWriteFailureRetriesWithoutRepeatingDeliveredPaste() async throws {
    let pasteboard = await makePasteboard()
    _ = await pasteboard.writePlainText("original clipboard")
    let paste = TextInjectionPasteProbe()
    let restore = TextInjectionRestoreProbe()
    let engine = TextInjectionEngine(
      pasteboard: pasteboard,
      accessibilityChecker: { true },
      pasteCommandSender: { await paste.send() },
      temporaryClipboardRestorer: { transaction, expectedChangeCount in
        let attempt = await restore.begin(expectedChangeCount: expectedChangeCount)
        if attempt == 1 {
          let retryChangeCount = await pasteboard.writePlainText("partial restore")
          await restore.recordRetryChangeCount(retryChangeCount)
          return .writeFailed(retryChangeCount: retryChangeCount)
        }
        return await pasteboard.restore(
          transaction,
          ifChangeCountIs: expectedChangeCount
        )
      }
    )

    try await engine.inject("delivered once")

    let current = await pasteboard.currentSnapshot()
    let pasteSendCount = await paste.snapshot()
    let restoreSnapshot = await restore.snapshot()
    XCTAssertEqual(current.plainText, "original clipboard")
    XCTAssertEqual(pasteSendCount, 1)
    XCTAssertEqual(restoreSnapshot.expectedChangeCounts.count, 2)
    XCTAssertEqual(
      restoreSnapshot.expectedChangeCounts.last,
      restoreSnapshot.retryChangeCount
    )
  }

  func testRestoreRetryNeverOverwritesExternalClipboardWinner() async throws {
    let pasteboard = await makePasteboard()
    _ = await pasteboard.writePlainText("original clipboard")
    let paste = TextInjectionPasteProbe()
    let restore = TextInjectionRestoreProbe()
    let engine = TextInjectionEngine(
      pasteboard: pasteboard,
      accessibilityChecker: { true },
      pasteCommandSender: { await paste.send() },
      temporaryClipboardRestorer: { transaction, expectedChangeCount in
        let attempt = await restore.begin(expectedChangeCount: expectedChangeCount)
        if attempt == 1 {
          let retryChangeCount = await pasteboard.writePlainText("partial restore")
          await restore.recordRetryChangeCount(retryChangeCount)
          return .writeFailed(retryChangeCount: retryChangeCount)
        }
        _ = await pasteboard.writePlainText("external winner")
        return await pasteboard.restore(
          transaction,
          ifChangeCountIs: expectedChangeCount
        )
      }
    )

    try await engine.inject("delivered once")

    let current = await pasteboard.currentSnapshot()
    let pasteSendCount = await paste.snapshot()
    let restoreSnapshot = await restore.snapshot()
    XCTAssertEqual(current.plainText, "external winner")
    XCTAssertEqual(pasteSendCount, 1)
    XCTAssertEqual(restoreSnapshot.expectedChangeCounts.count, 2)
  }

  func testApplicationShutdownDrainsPendingArchiveWithoutRepeatingDelivery() async throws {
    let pasteboard = await makePasteboard()
    _ = await pasteboard.writePlainText("original clipboard")
    let paste = TextInjectionPasteProbe()
    let restoreFailures = TextInjectionRestoreFailureBudget(count: 3)
    let engine = TextInjectionEngine(
      pasteboard: pasteboard,
      accessibilityChecker: { true },
      pasteCommandSender: { await paste.send() },
      temporaryClipboardRestorer: { transaction, expectedChangeCount in
        if await restoreFailures.consumeFailure() {
          let retryChangeCount = await pasteboard.writePlainText("partial restore")
          return .writeFailed(retryChangeCount: retryChangeCount)
        }
        return await pasteboard.restore(
          transaction,
          ifChangeCountIs: expectedChangeCount
        )
      }
    )

    do {
      try await engine.inject("delivered once")
      XCTFail("The initial bounded retries should leave recovery pending.")
    } catch let error as TextInjectionEngine.InjectionError {
      XCTAssertEqual(error, .deliveredButClipboardRestorationFailed)
    }

    await engine.drainPendingClipboardRecoveryForApplicationShutdown()

    let current = await pasteboard.currentSnapshot()
    var pasteSendCount = await paste.snapshot()
    XCTAssertEqual(current.plainText, "original clipboard")
    XCTAssertEqual(pasteSendCount, 1)

    do {
      try await engine.inject("must not start after shutdown")
      XCTFail("Shutdown must seal new clipboard deliveries.")
    } catch let error as TextInjectionEngine.InjectionError {
      XCTAssertEqual(error, .temporaryClipboardTransactionInProgress)
    }
    pasteSendCount = await paste.snapshot()
    XCTAssertEqual(pasteSendCount, 1)
  }

  func testSuccessfulDeliveryPreservesExternalClipboardWinner() async throws {
    let pasteboard = await makePasteboard()
    _ = await pasteboard.writePlainText("original clipboard")
    let diagnostics = TextInjectionDiagnosticProbe()
    let paste = TextInjectionPasteProbe()
    let engine = TextInjectionEngine(
      pasteboard: pasteboard,
      accessibilityChecker: { true },
      diagnosticReporter: { event in
        await diagnostics.record(event)
      },
      pasteCommandSender: {
        _ = await paste.send()
        _ = await pasteboard.writePlainText("external winner")
        return true
      }
    )

    try await engine.inject("temporary injection")

    let pasteSendCount = await paste.snapshot()
    let current = await pasteboard.currentSnapshot()
    let events = await diagnostics.snapshot()
    let restoreEvent = try XCTUnwrap(
      events.first { event in
        event.event == "clipboard.inject.restore"
      })
    XCTAssertEqual(pasteSendCount, 1)
    XCTAssertEqual(current.plainText, "external winner")
    XCTAssertEqual(restoreEvent.level, .debug)
    XCTAssertEqual(
      restoreEvent.metadata.filter { $0.key != "durationMillis" },
      [
        "outcome": "skipped-change-count",
        "reason": "paste-finished",
      ]
    )
  }

  func testFailedRichSnapshotPasteRestoresAllOriginalRepresentations() async throws {
    let fixture = await makeLosslessPasteboard()
    let pasteboard = fixture.controller
    let engine = TextInjectionEngine(
      pasteboard: pasteboard,
      accessibilityChecker: { true },
      pasteCommandSender: { false }
    )

    do {
      try await engine.injectClipboardSnapshot(
        SystemClipboardSnapshot(
          plainText: "temporary rich injection",
          imagePNGData: Data([0x01, 0x02]),
          changeCount: 0
        )
      )
      XCTFail("Expected the simulated paste failure.")
    } catch let error as TextInjectionEngine.InjectionError {
      XCTAssertEqual(error, .unableToCreatePasteEvent)
    }

    let restored = await rawContents(ofPasteboardNamed: fixture.name)
    XCTAssertEqual(restored, fixture.originalContents)
  }

  func testExternalClipboardChangeDuringFailureIsNeverOverwritten() async throws {
    let pasteboard = await makePasteboard()
    _ = await pasteboard.writePlainText("original clipboard")
    let diagnostics = TextInjectionDiagnosticProbe()
    let engine = TextInjectionEngine(
      pasteboard: pasteboard,
      accessibilityChecker: { true },
      diagnosticReporter: { event in
        await diagnostics.record(event)
      },
      pasteCommandSender: {
        _ = await pasteboard.writePlainText("user copied while paste was pending")
        return false
      }
    )

    do {
      try await engine.inject("temporary injection")
      XCTFail("Expected the simulated paste failure.")
    } catch let error as TextInjectionEngine.InjectionError {
      XCTAssertEqual(error, .unableToCreatePasteEvent)
    }

    let current = await pasteboard.currentSnapshot()
    let events = await diagnostics.snapshot()
    XCTAssertEqual(current.plainText, "user copied while paste was pending")
    XCTAssertTrue(
      events.contains { event in
        event.event == "clipboard.inject.restore"
          && event.metadata["outcome"] == "skipped-change-count"
          && event.metadata["reason"] == "paste-failed"
      })
    XCTAssertFalse(
      events.contains { event in
        event.message.contains("temporary injection")
          || event.metadata.values.contains("temporary injection")
      })
  }

  func testCancellationRestoresOriginalClipboard() async throws {
    let fixture = await makeLosslessPasteboard()
    let pasteboard = fixture.controller
    let engine = TextInjectionEngine(
      pasteboard: pasteboard,
      accessibilityChecker: { true },
      pasteCommandSender: {
        try await Task.sleep(for: .seconds(30))
        return true
      }
    )
    let injection = Task {
      try await engine.inject("temporary injection")
    }

    try await waitForClipboardText("temporary injection", on: pasteboard)
    injection.cancel()

    do {
      try await injection.value
      XCTFail("Expected cancellation to leave the paste command incomplete.")
    } catch is CancellationError {
      // Expected. Restoration must happen before the cancellation escapes.
    }

    let restored = await rawContents(ofPasteboardNamed: fixture.name)
    XCTAssertEqual(restored, fixture.originalContents)
  }

  func testConcurrentTemporaryInjectionIsRejectedWithoutTouchingClipboard() async throws {
    let pasteboard = await makePasteboard()
    _ = await pasteboard.writePlainText("original clipboard")
    let engine = TextInjectionEngine(
      pasteboard: pasteboard,
      accessibilityChecker: { true },
      pasteCommandSender: {
        try await Task.sleep(for: .seconds(30))
        return true
      }
    )
    let firstInjection = Task {
      try await engine.inject("first temporary injection")
    }
    try await waitForClipboardText("first temporary injection", on: pasteboard)

    do {
      try await engine.inject("second temporary injection")
      XCTFail("Expected the overlapping transaction to be rejected.")
    } catch let error as TextInjectionEngine.InjectionError {
      XCTAssertEqual(error, .temporaryClipboardTransactionInProgress)
    }
    let duringFirstInjection = await pasteboard.currentSnapshot()
    XCTAssertEqual(duringFirstInjection.plainText, "first temporary injection")

    firstInjection.cancel()
    _ = try? await firstInjection.value
    let restored = await pasteboard.currentSnapshot()
    XCTAssertEqual(restored.plainText, "original clipboard")
  }

  private func makePasteboard() async -> SystemClipboardPort {
    await MainActor.run {
      let systemPasteboard = NSPasteboard(
        name: NSPasteboard.Name("dev.rill.tests.\(UUID().uuidString)")
      )
      systemPasteboard.clearContents()
      return SystemClipboardPort(pasteboard: systemPasteboard)
    }
  }

  private func makeLosslessPasteboard() async -> LosslessPasteboardFixture {
    await MainActor.run {
      let name = "dev.rill.tests.\(UUID().uuidString)"
      let systemPasteboard = NSPasteboard(name: .init(name))
      let firstItem = NSPasteboardItem()
      firstItem.setData(Data("{\\rtf1 original}".utf8), forType: .rtf)
      firstItem.setData(
        Data([0x00, 0xFF, 0x10, 0x80]),
        forType: .init("com.example.rill-private")
      )
      firstItem.setString("original clipboard", forType: .string)
      let secondItem = NSPasteboardItem()
      secondItem.setData(
        Data("second-item".utf8),
        forType: .init("com.example.rill-second-item")
      )
      systemPasteboard.clearContents()
      XCTAssertTrue(systemPasteboard.writeObjects([firstItem, secondItem]))
      return LosslessPasteboardFixture(
        controller: SystemClipboardPort(pasteboard: systemPasteboard),
        name: name,
        originalContents: Self.rawContents(of: systemPasteboard)
      )
    }
  }

  private func rawContents(
    ofPasteboardNamed name: String
  ) async -> [LosslessPasteboardItem] {
    await MainActor.run {
      Self.rawContents(of: NSPasteboard(name: .init(name)))
    }
  }

  @MainActor
  private static func rawContents(of pasteboard: NSPasteboard) -> [LosslessPasteboardItem] {
    (pasteboard.pasteboardItems ?? []).map { item in
      LosslessPasteboardItem(
        representations: item.types.map { type in
          LosslessPasteboardRepresentation(
            typeName: type.rawValue,
            data: item.data(forType: type)
          )
        }
      )
    }
  }

  private func makeFocusController(
    _ probe: TextInjectionFocusProbe
  ) -> TextInjectionEngine.FocusController {
    TextInjectionEngine.FocusController(
      currentIdentity: {
        await probe.readCurrentIdentity()
      },
      activate: { target in
        await probe.activate(target)
      }
    )
  }

  private func makeFocus(
    bundleIdentifier: String?,
    processIdentifier: Int32?
  ) -> FocusSnapshot {
    makeFocus(
      .init(
        bundleIdentifier: bundleIdentifier,
        processIdentifier: processIdentifier
      )
    )
  }

  private func makeFocus(
    _ identity: TextInjectionEngine.FocusIdentity
  ) -> FocusSnapshot {
    FocusSnapshot(
      applicationName: "Target",
      bundleIdentifier: identity.bundleIdentifier,
      processIdentifier: identity.processIdentifier,
      focusedRole: "AXTextArea",
      selectedText: "",
      secureInput: false
    )
  }

  private func waitForClipboardText(
    _ expectedText: String,
    on pasteboard: SystemClipboardPort
  ) async throws {
    for _ in 0..<100 {
      let snapshot = await pasteboard.currentSnapshot()
      if snapshot.plainText == expectedText {
        return
      }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTFail("Timed out waiting for the temporary clipboard write.")
  }
}

private struct LosslessPasteboardFixture: Sendable {
  let controller: SystemClipboardPort
  let name: String
  let originalContents: [LosslessPasteboardItem]
}

private struct LosslessPasteboardItem: Sendable, Equatable {
  let representations: [LosslessPasteboardRepresentation]
}

private struct LosslessPasteboardRepresentation: Sendable, Equatable {
  let typeName: String
  let data: Data?
}

private actor TextInjectionFocusProbe {
  struct Snapshot: Sendable {
    let currentIdentityRequestCount: Int
    let activationRequestCount: Int
  }

  private var currentIdentity: TextInjectionEngine.FocusIdentity?
  private var queuedCurrentIdentities: [TextInjectionEngine.FocusIdentity?]
  private let activationResult: Bool
  private let updateIdentityOnActivation: Bool
  private var currentIdentityRequestCount = 0
  private var activationRequestCount = 0

  init(
    currentIdentity: TextInjectionEngine.FocusIdentity?,
    queuedCurrentIdentities: [TextInjectionEngine.FocusIdentity?] = [],
    activationResult: Bool = false,
    updateIdentityOnActivation: Bool = false
  ) {
    self.currentIdentity = currentIdentity
    self.queuedCurrentIdentities = queuedCurrentIdentities
    self.activationResult = activationResult
    self.updateIdentityOnActivation = updateIdentityOnActivation
  }

  func readCurrentIdentity() -> TextInjectionEngine.FocusIdentity? {
    currentIdentityRequestCount += 1
    if !queuedCurrentIdentities.isEmpty {
      return queuedCurrentIdentities.removeFirst()
    }
    return currentIdentity
  }

  func activate(_ target: TextInjectionEngine.FocusIdentity) -> Bool {
    activationRequestCount += 1
    if activationResult, updateIdentityOnActivation {
      currentIdentity = target
    }
    return activationResult
  }

  func setCurrentIdentity(_ identity: TextInjectionEngine.FocusIdentity?) {
    currentIdentity = identity
  }

  func snapshot() -> Snapshot {
    Snapshot(
      currentIdentityRequestCount: currentIdentityRequestCount,
      activationRequestCount: activationRequestCount
    )
  }
}

private actor TextInjectionKeyboardProbe {
  private var chunks: [[UInt16]] = []

  @discardableResult
  func send(_ chunk: [UInt16]) -> Int {
    chunks.append(chunk)
    return chunks.count
  }

  func snapshot() -> [[UInt16]] {
    chunks
  }
}

private actor TextInjectionPasteProbe {
  private var sendCount = 0

  func send() -> Bool {
    sendCount += 1
    return true
  }

  func snapshot() -> Int {
    sendCount
  }
}

private actor TextInjectionRestoreProbe {
  struct Snapshot: Sendable {
    var expectedChangeCounts: [Int]
    var retryChangeCount: Int?
  }

  private var expectedChangeCounts: [Int] = []
  private var retryChangeCount: Int?

  func begin(expectedChangeCount: Int) -> Int {
    expectedChangeCounts.append(expectedChangeCount)
    return expectedChangeCounts.count
  }

  func recordRetryChangeCount(_ changeCount: Int) {
    retryChangeCount = changeCount
  }

  func snapshot() -> Snapshot {
    Snapshot(
      expectedChangeCounts: expectedChangeCounts,
      retryChangeCount: retryChangeCount
    )
  }
}

private actor TextInjectionRestoreFailureBudget {
  private var remainingFailures: Int

  init(count: Int) {
    remainingFailures = count
  }

  func consumeFailure() -> Bool {
    guard remainingFailures > 0 else { return false }
    remainingFailures -= 1
    return true
  }
}

private actor TextInjectionDiagnosticProbe {
  private var events: [DiagnosticEvent] = []

  func record(_ event: DiagnosticEvent) {
    events.append(event)
  }

  func snapshot() -> [DiagnosticEvent] {
    events
  }
}
