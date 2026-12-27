import RillPlatform
@testable import RillSpeechContracts
@testable import RillSpeech
import Darwin
import Foundation
import XCTest

@testable import RillCore
@testable import RillProviders

private let speechWorkerTestRequestID = UUID(
  uuidString: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
)!

final class SpeechWorkerSupervisorTests: XCTestCase {
  func testPauseAwarePreviewBindsOnlyAnActiveAdmittedDictation() throws {
    var workflow = try XCTUnwrap(try BuiltinWorkflowCatalog().manifest().workflows.first { $0.preservesTranscriptContent })
    workflow.id = UUID()
    workflow.titleKey = nil
    let encoded = try XDGWorkflowFileStore.encode(workflow: workflow, isEnabled: true)
    let document = try XDGWorkflowFileStore.decode(String(decoding: encoded, as: UTF8.self))
    let id = UUID()
    let lifetime = AudioCaptureLifetime(runID: id)
    let model = MLXAudioModelID.qwen3ASR06BInt8.rawValue
    var request = AudioCaptureRequest(
      runID: id, workflow: document.workflow, options: .init(modelID: model, hints: .init(keyterms: [" Swift ", "Swift", "x,y"])),
      audioLifetime: lifetime)
    func start(_ request: AudioCaptureRequest) throws -> SpeechWorkerStreamStart {
      try XCTUnwrap(SpeechWorkerStreamingPreviewService.streamStart(for: request, settings: .init(enabledModelIDs: [model])))
    }
    XCTAssertNil(try start(request).recognitionRunID)
    request.options.allowsPauseSegmentation = true
    let bound = try start(request)
    XCTAssertEqual(bound.recognitionRunID, id)
    XCTAssertEqual(bound.profile, .realtime)
    XCTAssertEqual(bound.keyterms, ["Swift"])
    var other = request
    other.runID = UUID()
    XCTAssertNil(try start(other).recognitionRunID)
    for profile in ["realtime", nil] {
      other = request
      other.configuration.streamingProfile = profile
      XCTAssertEqual(try start(other).recognitionRunID, id)
    }
    for profile in ["agent", "subtitle"] {
      other = request
      other.configuration.streamingProfile = profile
      XCTAssertNil(try start(other).recognitionRunID)
      XCTAssertTrue(try start(other).keyterms.isEmpty)
    }
    other = request
    other.triggerEvent = WorkflowTriggerEvent(binding: .wakeWord, workflowID: workflow.id, sourceID: "wake-word.qwen-asr")
    XCTAssertNil(try start(other).recognitionRunID)
    other = request
    other.audioLifetime = nil
    XCTAssertNil(try start(other).recognitionRunID)
    other = request
    other.configuration.livePreviewEnabled = false
    XCTAssertNil(SpeechWorkerStreamingPreviewService.streamStart(for: other, settings: .init(enabledModelIDs: [model])))
    _ = lifetime.revoke(.captureCancelled)
    XCTAssertNil(try start(request).recognitionRunID)
  }

  func testFrozenHotwordRunKeepsModelAndAutomaticLanguageDespiteNewSettings() async throws {
    let frozenModel = MLXAudioModelID.qwen3ASR06BInt8.rawValue
    let changedModel = MLXAudioModelID.qwen3ASR17BInt8.rawValue
    let requestURL = FileManager.default.temporaryDirectory.appendingPathComponent("hotword-request-\(UUID()).json")
    let audioURL = try makeManagedAudioFile()
    defer {
      try? FileManager.default.removeItem(at: requestURL)
      try? FileManager.default.removeItem(at: audioURL)
    }
    let script = """
      while IFS= read -r request; do
        printf '%s' "$request" > "$1"
        printf '%s' "$2"
      done
      """
    let supervisor = SpeechWorkerSupervisor(
      configuration: .init(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: [
          "-c", script, "rill-hotwords", requestURL.path,
          makeSuccessResponse(requestID: speechWorkerTestRequestID, generation: 1),
        ]),
      requestIDGenerator: { speechWorkerTestRequestID })
    let recognizer = MLXAudioSwiftWorkerRecognizer(
      supervisor: supervisor,
      settingsProvider: {
        LocalSpeechSettings(
          model: changedModel, language: "English", downloadIfNeeded: false,
          enabledModelIDs: [frozenModel, changedModel])
      }, workerTimeout: .seconds(2))
    let audio = try CapturedAudio(
      durationSeconds: 1,
      format: .init(sampleRateHz: 16_000, channelCount: 1, encoding: .float32),
      fileURL: audioURL, fileOwnership: .managedTemporary)
    do {
      _ = try await recognizer.recognize(
        .init(
          runID: UUID(),
          contextSnapshot: .empty, capturedAudio: audio,
          options: .init(modelID: frozenModel, language: nil, hints: .init(keyterms: ["Spore", "Rill"]))))
      let request = try SpeechWorkerProtocolCodec.decodeRequestLine(Data(contentsOf: requestURL))
      let payload = try XCTUnwrap(request.recognitionPayload)
      XCTAssertEqual(payload.modelID, frozenModel)
      XCTAssertNil(payload.language)
      XCTAssertEqual(payload.keyterms, ["Spore", "Rill"])
      try await recognizer.stopRuntime()
    } catch {
      try? await recognizer.stopRuntime()
      throw error
    }
  }

  func testEmbeddingPreparationAndInferenceUseSupervisedProcessAndShutdownDrainsIt() async throws {
    let modelID = RecordEmbeddingModelCatalog.modelID
    let prepared = SpeechWorkerResponse(requestID: speechWorkerTestRequestID, generation: 1, payload: .modelPrepared(modelID))
    let expected = RecordTextEmbedding(vectors: [[Float](repeating: 0, count: 1_024)], coverageLimited: false)
    let completed = SpeechWorkerResponse(requestID: speechWorkerTestRequestID, generation: 1, payload: .embeddingCompleted(expected))
    let responses = try [prepared, completed].map {
      String(decoding: try SpeechWorkerProtocolCodec.encodeResponseLine($0), as: UTF8.self)
    }
    let script = """
      count=0
      while IFS= read -r request; do
        count=$((count + 1))
        if [ "$count" -eq 1 ]; then printf '%s' "$1"; else printf '%s' "$2"; fi
      done
      """
    let supervisor = SpeechWorkerSupervisor(
      configuration: .init(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", script, "rill-embedding-fixture"] + responses), requestIDGenerator: { speechWorkerTestRequestID })
    let provider = RecordWorkerEmbedder(supervisor: supervisor)
    try await provider.prepare(downloadIfNeeded: false, progress: { _ in })
    let result = try await provider.embed("query", purpose: .query)
    XCTAssertEqual(result, expected)
    let running = await supervisor.activeProcessIdentifier()
    XCTAssertNotNil(running)
    await provider.shutdown()
    let stopped = await supervisor.activeProcessIdentifier()
    XCTAssertNil(stopped)
  }

  func testSynthesisChecksModelAndAudioRepliesOnTheSameWorker() async throws {
    let modelID = SpeechSynthesisModelCatalog.defaultModel.id.rawValue
    let audio = SpeechWorkerSynthesisResult(
      audioFilePath: "/tmp/rill-speech-protocol.wav", sampleRate: 24_000, channelCount: 1, durationSeconds: 0.5)
    let replies: [SpeechWorkerResponsePayload] = [.modelPrepared(modelID), .synthesisCompleted(audio), .modelReleased(modelID)]
    let responses = try replies.map { reply in
      let frame = SpeechWorkerResponse(requestID: speechWorkerTestRequestID, generation: 1, payload: reply)
      return String(decoding: try SpeechWorkerProtocolCodec.encodeResponseLine(frame), as: UTF8.self)
    }
    let script = """
      while IFS= read -r request; do
        case "$request" in
          *prepareTTSModel*) printf '%s' "$1" ;;
          *synthesizeSpeech*) printf '%s' "$2" ;;
          *releaseTTSModel*) printf '%s' "$3" ;;
          *) exit 1 ;;
        esac
      done
      """
    let supervisor = SpeechWorkerSupervisor(
      configuration: .init(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", script, "rill-tts-fixture"] + responses), requestIDGenerator: { speechWorkerTestRequestID })
    let prepared = try await supervisor.prepareTTSModel(.init(modelID: modelID, downloadIfNeeded: false), timeout: .seconds(2))
    XCTAssertEqual(prepared, modelID)
    let pid = try await waitForPID(supervisor)
    let result = try await supervisor.synthesize(
      .init(runID: UUID(), modelID: modelID, text: "你好", voice: Qwen3TTSVoice.vivian.rawValue, language: "zh-CN"), timeout: .seconds(2))
    XCTAssertEqual(result, audio)
    try await supervisor.releaseTTSModel(modelID: modelID, timeout: .seconds(2))
    let current = await supervisor.activeProcessIdentifier()
    XCTAssertEqual(current, pid)
    try await supervisor.shutdown()
  }

  func testInteractiveRecognitionPreemptsAndRequeuesActiveBackgroundRequest() async throws {
    let backgroundID = UUID(uuidString: "10000000-0000-4000-8000-000000000001")!
    let interactiveID = UUID(uuidString: "10000000-0000-4000-8000-000000000002")!
    let retryID = UUID(uuidString: "10000000-0000-4000-8000-000000000003")!
    let identifiers = SequentialSpeechWorkerRequestIDGenerator(
      identifiers: [backgroundID, interactiveID, retryID]
    )
    let preempted = makeFailureResponse(
      requestID: backgroundID,
      generation: 1,
      code: .requestPreempted
    )
    let interactive = makeSuccessResponse(
      requestID: interactiveID,
      generation: 1,
      text: "interactive"
    )
    let resumed = makeSuccessResponse(
      requestID: retryID,
      generation: 1,
      text: "background-resumed"
    )
    let script = """
      count=0
      while IFS= read -r frame; do
        case "$frame" in
          *cancelRequest*) printf '%s' "$1" ;;
          *)
            count=$((count + 1))
            if [ "$count" -eq 2 ]; then
              printf '%s' "$2"
            elif [ "$count" -eq 3 ]; then
              printf '%s' "$3"
            fi
            ;;
        esac
      done
      """
    let supervisor = SpeechWorkerSupervisor(
      configuration: .init(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", script, "rill-fake", preempted, interactive, resumed]
      ),
      requestIDGenerator: { identifiers.next() }
    )

    let backgroundPayload = makePayload()
    let interactivePayload = makePayload()
    let backgroundTask = Task {
      try await supervisor.recognize(
        backgroundPayload,
        timeout: .seconds(2),
        priority: .background
      )
    }
    try await Task.sleep(for: .milliseconds(50))
    let interactiveResult = try await supervisor.recognize(
      interactivePayload,
      timeout: .seconds(2),
      priority: .interactive
    )
    let backgroundResult = try await backgroundTask.value

    XCTAssertEqual(interactiveResult.bestText, "interactive")
    XCTAssertEqual(backgroundResult.bestText, "background-resumed")
    try await supervisor.shutdown()
  }

  func testModelPreparationUsesPersistentWorkerProtocol() async throws {
    let response = makePreparationResponse(
      requestID: speechWorkerTestRequestID,
      generation: 1
    )
    let supervisor = makeSupervisor(script: persistentResponseScript, response: response)

    let prepared = try await supervisor.prepareModel(
      SpeechWorkerModelPreparationPayload(
        modelID: MLXAudioModelID.qwen3ASR17BInt8.rawValue,
        downloadIfNeeded: true
      ),
      timeout: .seconds(2)
    )

    XCTAssertEqual(prepared, MLXAudioModelID.qwen3ASR17BInt8.rawValue)
    let activeProcessIdentifier = await supervisor.activeProcessIdentifier()
    XCTAssertNotNil(activeProcessIdentifier)
    try await supervisor.shutdown()
  }

  func testOnDemandPreparationReleasesModelWithoutARecognitionRequest() async throws {
    let released = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: released) }
    let modelID = MLXAudioModelID.qwen3ASR17BInt8.rawValue
    let request = SpeechWorkerRequest(
      requestID: speechWorkerTestRequestID, generation: 1,
      modelPreparationPayload: .init(modelID: modelID, downloadIfNeeded: false))
    let response = try SpeechWorkerProtocolCodec.encodeResponseLine(.released(request: request, modelID: modelID))
    let script = """
      while IFS= read -r frame; do
        case "$frame" in
          *releaseModel*) printf '%s' "$2"; touch "$3" ;;
          *) printf '%s' "$1" ;;
        esac
      done
      """
    let supervisor = SpeechWorkerSupervisor(
      configuration: .init(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: [
          "-c", script, "rill-fake", makePreparationResponse(requestID: speechWorkerTestRequestID, generation: 1),
          String(decoding: response, as: UTF8.self), released.path,
        ]),
      requestIDGenerator: { speechWorkerTestRequestID }
    )
    let recognizer = MLXAudioSwiftWorkerRecognizer(
      supervisor: supervisor, settingsProvider: { .init(enabledModelIDs: [modelID]) }, idleReleaseDelay: .milliseconds(10))
    _ = try await recognizer.prepareModel(modelIdentifier: modelID, downloadIfNeeded: true, releaseWhenIdle: true)
    await waitUntil { FileManager.default.fileExists(atPath: released.path) }
    XCTAssertTrue(FileManager.default.fileExists(atPath: released.path))
    try await recognizer.stopRuntime()
  }

  func testModelPreparationForwardsProgressFramesBeforeFinalResponse() async throws {
    let progressResponse = makePreparationProgressResponse(
      requestID: speechWorkerTestRequestID,
      generation: 1
    )
    let finalResponse = makePreparationResponse(
      requestID: speechWorkerTestRequestID,
      generation: 1,
      sequence: 1
    )
    let recorder = WorkerProgressRecorder()
    let supervisor = makeSupervisor(
      script: persistentResponseScript,
      response: progressResponse + finalResponse
    )

    let prepared = try await supervisor.prepareModel(
      SpeechWorkerModelPreparationPayload(
        modelID: MLXAudioModelID.qwen3ASR17BInt8.rawValue,
        downloadIfNeeded: true
      ),
      timeout: .seconds(2),
      progress: recorder.record
    )

    XCTAssertEqual(prepared, MLXAudioModelID.qwen3ASR17BInt8.rawValue)
    XCTAssertEqual(
      recorder.snapshot(),
      [
        SpeechWorkerProgress(
          phase: .downloading,
          completedUnitCount: 25,
          totalUnitCount: 100
        )
      ]
    )
    try await supervisor.shutdown()
  }

  func testConcurrentRecognitionRequestsUseTheSingleWorkerLaneInOrder() async throws {
    let response = makeSuccessResponse(
      requestID: speechWorkerTestRequestID,
      generation: 1
    )
    let supervisor = makeSupervisor(
      script: "while IFS= read -r request; do sleep 0.05; printf '%s' \"$1\"; done",
      response: response
    )
    let payload = makePayload()

    async let first = supervisor.recognize(payload, timeout: .seconds(2))
    async let second = supervisor.recognize(payload, timeout: .seconds(2))
    let results = try await [first, second]

    XCTAssertEqual(results.map(\.bestText), ["worker result", "worker result"])
    try await supervisor.shutdown()
  }

  func testTenMixedPriorityRequestsShareOneWorkerAndOneUnaryLane() async throws {
    let response = makeSuccessResponse(
      requestID: speechWorkerTestRequestID,
      generation: 1
    )
    let supervisor = makeSupervisor(
      script: "while IFS= read -r request; do sleep 0.02; printf '%s' \"$1\"; done",
      response: response
    )
    let payload = makePayload()
    let leadingInteractive = Task {
      try await supervisor.recognize(
        payload,
        timeout: .seconds(3),
        priority: .interactive
      )
    }
    let originalPID = try await waitForPID(supervisor)
    try await Task.sleep(for: .milliseconds(10))
    let priorities: [SpeechWorkerTaskPriority] = [
      .background, .wakeCandidate, .foregroundFinal,
      .background, .wakeCandidate, .foregroundFinal,
      .background, .wakeCandidate, .foregroundFinal,
    ]

    let queuedResults = try await withThrowingTaskGroup(
      of: SpeechWorkerRecognitionResult.self,
      returning: [SpeechWorkerRecognitionResult].self
    ) { group in
      for priority in priorities {
        group.addTask {
          try await supervisor.recognize(
            payload,
            timeout: .seconds(3),
            priority: priority
          )
        }
      }
      var results: [SpeechWorkerRecognitionResult] = []
      for try await result in group { results.append(result) }
      return results
    }
    let leadingResult = try await leadingInteractive.value

    XCTAssertEqual(queuedResults.count + 1, 10)
    XCTAssertTrue((queuedResults + [leadingResult]).allSatisfy { $0.bestText == "worker result" })
    let finalPID = await supervisor.activeProcessIdentifier()
    XCTAssertEqual(finalPID, originalPID)
    try await supervisor.shutdown()
  }

  func testCancellingAQueuedRecognitionDoesNotCancelTheActiveRequest() async throws {
    let response = makeSuccessResponse(
      requestID: speechWorkerTestRequestID,
      generation: 1
    )
    let supervisor = makeSupervisor(
      script: "while IFS= read -r request; do sleep 0.1; printf '%s' \"$1\"; done",
      response: response
    )
    let payload = makePayload()
    let first = Task {
      try await supervisor.recognize(payload, timeout: .seconds(2))
    }
    _ = try await waitForPID(supervisor)
    let second = Task {
      try await supervisor.recognize(payload, timeout: .seconds(2))
    }
    await waitUntil {
      await supervisor.queuedRequestCountForTesting() == 1
    }
    let queuedRequestCount = await supervisor.queuedRequestCountForTesting()
    XCTAssertEqual(queuedRequestCount, 1)

    second.cancel()
    do {
      _ = try await second.value
      XCTFail("Expected the queued request to be cancelled")
    } catch {
      XCTAssertTrue(error is CancellationError)
    }

    let firstResult = try await first.value
    XCTAssertEqual(firstResult.bestText, "worker result")
    let thirdResult = try await supervisor.recognize(
      payload,
      timeout: .seconds(2)
    )
    XCTAssertEqual(thirdResult.bestText, "worker result")
    try await supervisor.shutdown()
  }

  func testRecognizerAdapterUsesWorkerResultWithoutInProcessFallback() async throws {
    let response = makeSuccessResponse(requestID: speechWorkerTestRequestID, generation: 1)
    let supervisor = makeSupervisor(script: persistentResponseScript, response: response)
    let recognizer = MLXAudioSwiftWorkerRecognizer(
      supervisor: supervisor,
      settingsProvider: {
        LocalSpeechSettings(
          model: MLXAudioModelID.qwen3ASR06BInt8.rawValue,
          downloadIfNeeded: false
        )
      },
      workerTimeout: .seconds(2)
    )
    let audioURL = try makeManagedAudioFile()
    defer { try? FileManager.default.removeItem(at: audioURL) }
    let audio = try CapturedAudio(
      durationSeconds: 1,
      format: AudioFormat(sampleRateHz: 16_000, channelCount: 1, encoding: .float32),
      fileURL: audioURL,
      fileOwnership: .managedTemporary
    )

    let result = try await recognizer.recognize(
      RecognitionRequest(
        runID: UUID(),
        contextSnapshot: .empty,
        capturedAudio: audio,
        options: SpeechRecognitionRequestOptions(
          modelID: MLXAudioModelID.qwen3ASR06BInt8.rawValue,
          language: "zh-CN",
          hints: RecognitionHints(keyterms: ["Rill"])
        )
      )
    )

    XCTAssertEqual(result.bestText, "worker result")
    XCTAssertEqual(result.metadata["provider.kind"], "mlx-audio-swift")
    try await recognizer.stopRuntime()
    let activePID = await supervisor.activeProcessIdentifier()
    XCTAssertNil(activePID)
  }

  func testBuiltinSpeechWorkflowsUseGlobalModelAndRejectDisabledSelection() async throws {
    let selectedModel = MLXAudioModelID.qwen3ASR17BInt8.rawValue
    let disabledModel = MLXAudioModelID.qwen3ASR06BInt8.rawValue
    let response = makeSuccessResponse(requestID: speechWorkerTestRequestID, generation: 1)
    let supervisor = makeSupervisor(script: persistentResponseScript, response: response)
    let diagnostics = WorkerDiagnosticRecorder()
    let recognizer = MLXAudioSwiftWorkerRecognizer(
      supervisor: supervisor,
      settingsProvider: {
        LocalSpeechSettings(
          model: disabledModel,
          downloadIfNeeded: false,
          enabledModelIDs: [selectedModel]
        )
      },
      workerTimeout: .seconds(2),
      diagnosticReporter: { event in
        diagnostics.record(DiagnosticEventSanitizer.sanitize(event))
      }
    )
    let audioURL = try makeManagedAudioFile()
    defer { try? FileManager.default.removeItem(at: audioURL) }
    let audio = try CapturedAudio(
      durationSeconds: 3,
      format: AudioFormat(sampleRateHz: 16_000, channelCount: 1, encoding: .float32),
      fileURL: audioURL,
      fileOwnership: .managedTemporary
    )
    let workflows = try BuiltinWorkflowCatalog().manifest().workflows
    do {
      for workflow in workflows {
        let result = try await recognizer.recognize(
          RecognitionRequest(
            runID: UUID(), contextSnapshot: .empty, capturedAudio: audio,
            options: LocalSpeechModelCatalog.recognitionOptions(
              settings: LocalSpeechSettings(model: selectedModel, enabledModelIDs: [selectedModel]), workflow: workflow)
          )
        )
        XCTAssertEqual(result.bestText, "worker result")
      }
    } catch {
      try await recognizer.stopRuntime()
      throw error
    }
    try await recognizer.stopRuntime()
    XCTAssertTrue(diagnostics.snapshot().isEmpty)

    let workflow = try XCTUnwrap(workflows.first { $0.titleKey == .smartCleanup })
    let failedRunID = UUID()
    do {
      _ = try await recognizer.recognize(
        RecognitionRequest(
          runID: failedRunID, contextSnapshot: .empty, capturedAudio: audio,
          options: LocalSpeechModelCatalog.recognitionOptions(
            settings: LocalSpeechSettings(model: disabledModel, enabledModelIDs: [selectedModel]), workflow: workflow)
        )
      )
      XCTFail("The disabled global model must fail before starting the worker.")
    } catch {
      XCTAssertEqual(error as? LocalSpeechModelSelectionError, .modelNotEnabled(disabledModel))
    }
    let activePID = await supervisor.activeProcessIdentifier()
    XCTAssertNil(activePID)
    let failure = try XCTUnwrap(diagnostics.snapshot().first)
    XCTAssertEqual(diagnostics.snapshot().count, 1)
    XCTAssertEqual(failure.runID, failedRunID)
    XCTAssertEqual(failure.event, "provider.local-speech.recognition.failed")
    XCTAssertEqual(failure.message, DiagnosticEventSanitizer.sanitizedMessage)
    XCTAssertEqual(
      failure.metadata,
      [
        "provider": "local-speech",
        "provider.kind": "mlx-audio-swift",
        "recognizerID": "local-speech",
        "stage": "recognizing",
        "outcome": "failed",
        "failureCode": "model-disabled",
      ])
  }

  func testRecognizerRestartsWorkerAndRetriesOnceAfterRecognitionFailure() async throws {
    let markerURL = FileManager.default.temporaryDirectory.appendingPathComponent(
      "rill-worker-retry-marker-\(UUID().uuidString)"
    )
    defer { try? FileManager.default.removeItem(at: markerURL) }
    let firstFailure = makeFailureResponse(
      requestID: speechWorkerTestRequestID,
      generation: 1,
      code: .recognitionFailed
    )
    let recoveredResponse = makeSuccessResponse(
      requestID: speechWorkerTestRequestID,
      generation: 3
    )
    let script = """
      if [ -e "$1" ]; then
        while IFS= read -r request; do printf '%s' "$3"; done
      else
        : > "$1"
        while IFS= read -r request; do printf '%s' "$2"; done
      fi
      """
    let supervisor = SpeechWorkerSupervisor(
      configuration: .init(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", script, "rill-fake", markerURL.path, firstFailure, recoveredResponse]
      ),
      requestIDGenerator: { speechWorkerTestRequestID }
    )
    let diagnostics = WorkerDiagnosticRecorder()
    let recognizer = MLXAudioSwiftWorkerRecognizer(
      supervisor: supervisor,
      settingsProvider: {
        LocalSpeechSettings(
          model: MLXAudioModelID.qwen3ASR06BInt8.rawValue,
          downloadIfNeeded: false
        )
      },
      workerTimeout: .seconds(2),
      diagnosticReporter: { event in
        diagnostics.record(event)
      }
    )
    let audioURL = try makeManagedAudioFile()
    defer { try? FileManager.default.removeItem(at: audioURL) }
    let audio = try CapturedAudio(
      durationSeconds: 15,
      format: AudioFormat(sampleRateHz: 16_000, channelCount: 1, encoding: .float32),
      fileURL: audioURL,
      fileOwnership: .managedTemporary
    )

    let result = try await recognizer.recognize(
      RecognitionRequest(
        runID: UUID(),
        contextSnapshot: .empty,
        capturedAudio: audio,
        options: .init(modelID: MLXAudioModelID.qwen3ASR06BInt8.rawValue)
      )
    )

    XCTAssertEqual(result.bestText, "worker result")
    let events = diagnostics.snapshot()
    let retryOutcomes = Set(
      events
        .filter { $0.event == "provider.local-speech.recognition.retry" }
        .compactMap { $0.metadata["outcome"] }
    )
    XCTAssertEqual(retryOutcomes, ["pending", "completed"])
    XCTAssertTrue(
      events.allSatisfy { event in
        event.metadata["failureCode"] == "recognitionFailed"
      })
    try await recognizer.stopRuntime()
  }

  func testTimeoutWaitsForTermThenKillAndReapsPID() async throws {
    let response = makeSuccessResponse(requestID: speechWorkerTestRequestID, generation: 1)
    let script = """
      trap '' TERM
      IFS= read -r request || exit 0
      printf '%s' "$1"
      IFS= read -r request || exit 0
      while :; do :; done
      """
    let supervisor = makeSupervisor(script: script, response: response)
    let payload = makePayload()
    // A completed exchange confirms the child installed its TERM handler.
    let ready = try await supervisor.recognize(payload, timeout: .seconds(2))
    XCTAssertEqual(ready.bestText, "worker result")
    let activePIDBeforeTimeout = await supervisor.activeProcessIdentifier()
    let pid = try XCTUnwrap(activePIDBeforeTimeout)
    let startedAt = ContinuousClock.now

    do {
      _ = try await supervisor.recognize(payload, timeout: .milliseconds(20))
      XCTFail("Expected the worker request to time out")
    } catch {
      XCTAssertEqual(error as? SpeechWorkerClientError, .requestTimedOut)
    }

    let elapsed = startedAt.duration(to: .now)
    XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(450))
    XCTAssertLessThan(elapsed, .seconds(2))
    let pidIsGone = await waitUntilPIDIsGone(pid)
    let activePID = await supervisor.activeProcessIdentifier()
    XCTAssertTrue(pidIsGone)
    XCTAssertNil(activePID)
  }

  func testCancellationDoesNotReturnUntilTermIgnoringWorkerIsReaped() async throws {
    let markerURL = FileManager.default.temporaryDirectory.appendingPathComponent(
      "rill-worker-ready-\(UUID().uuidString)"
    )
    defer { try? FileManager.default.removeItem(at: markerURL) }
    let script = """
      trap '' TERM
      : > "$1"
      IFS= read -r request || exit 0
      while :; do :; done
      """
    let supervisor = SpeechWorkerSupervisor(
      configuration: .init(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", script, "rill-fake", markerURL.path]
      ),
      requestIDGenerator: { speechWorkerTestRequestID }
    )
    let payload = makePayload()
    let task = Task {
      try await supervisor.recognize(payload, timeout: .seconds(30))
    }
    let pid = try await waitForPID(supervisor)
    await waitUntil {
      FileManager.default.fileExists(atPath: markerURL.path)
    }
    XCTAssertTrue(FileManager.default.fileExists(atPath: markerURL.path))
    let cancellationStartedAt = ContinuousClock.now
    task.cancel()

    do {
      _ = try await task.value
      XCTFail("Expected cancellation")
    } catch {
      XCTAssertTrue(error is CancellationError)
    }

    let elapsed = cancellationStartedAt.duration(to: .now)
    XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(450))
    XCTAssertLessThan(elapsed, .seconds(2))
    let pidIsGone = await waitUntilPIDIsGone(pid)
    XCTAssertTrue(pidIsGone)
  }

  func testProtocolFailureRetiresDesynchronizedWorkerAndNextRequestUsesNewPID() async throws {
    try await assertQueuedRecognitionSurvivesReplacement(firstReply: "not-json\n", replacementGeneration: 2)
  }

  func testWrongResultRetiresWorkerBeforeQueuedRecognitionStarts() async throws {
    let prepared = makePreparationResponse(requestID: speechWorkerTestRequestID, generation: 1)
    try await assertQueuedRecognitionSurvivesReplacement(firstReply: prepared, replacementGeneration: 3)
  }

  private func assertQueuedRecognitionSurvivesReplacement(firstReply: String, replacementGeneration: UInt64) async throws {
    let markerURL = FileManager.default.temporaryDirectory.appendingPathComponent(
      "rill-worker-marker-\(UUID().uuidString)"
    )
    defer { try? FileManager.default.removeItem(at: markerURL) }
    let response = makeSuccessResponse(
      requestID: speechWorkerTestRequestID,
      generation: replacementGeneration
    )
    let script = """
      IFS= read -r request || exit 0
      if [ -e "$1" ]; then
        printf '%s' "$2"
        while IFS= read -r request; do printf '%s' "$2"; done
      else
        : > "$1"
        while [ ! -s "$1" ]; do sleep 0.01; done
        printf '%s' "$3"
        while IFS= read -r request; do :; done
      fi
      """
    let supervisor = SpeechWorkerSupervisor(
      configuration: .init(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", script, "rill-fake", markerURL.path, response, firstReply]
      ),
      requestIDGenerator: { speechWorkerTestRequestID }
    )
    let payload = makePayload()
    let firstTask = Task {
      try await supervisor.recognize(payload, timeout: .seconds(2))
    }
    let firstPID = try await waitForPID(supervisor)
    await waitUntil { FileManager.default.fileExists(atPath: markerURL.path) }
    XCTAssertTrue(FileManager.default.fileExists(atPath: markerURL.path))
    async let queued = supervisor.recognize(payload, timeout: .seconds(2))
    await waitUntil { await supervisor.queuedRequestCountForTesting() == 1 }
    let waiting = await supervisor.queuedRequestCountForTesting()
    XCTAssertEqual(waiting, 1)
    try Data([1]).write(to: markerURL)

    do {
      _ = try await firstTask.value
      XCTFail("Expected a protocol violation")
    } catch {
      XCTAssertEqual(error as? SpeechWorkerClientError, .protocolViolation)
    }
    let firstPIDIsGone = await waitUntilPIDIsGone(firstPID)
    XCTAssertTrue(firstPIDIsGone)

    let secondResult = try await queued
    let activePID = await supervisor.activeProcessIdentifier()
    let secondPID = try XCTUnwrap(activePID)
    XCTAssertNotEqual(secondPID, firstPID)
    XCTAssertEqual(secondResult.bestText, "worker result")
    let nextResult = try await supervisor.recognize(payload, timeout: .seconds(2))
    XCTAssertEqual(nextResult.bestText, "worker result")
    let nextPID = await supervisor.activeProcessIdentifier()
    XCTAssertEqual(nextPID, secondPID)
    try await supervisor.shutdown()
  }

  func testStderrIsDrainedWithoutUnboundedRetention() async throws {
    let response = makeSuccessResponse(requestID: speechWorkerTestRequestID, generation: 1)
    let script = """
      i=0
      while [ "$i" -lt 12000 ]; do
        printf 'worker-diagnostic-padding\\n' >&2
        i=$((i + 1))
      done
      while IFS= read -r request; do printf '%s' "$1"; done
      """
    let supervisor = makeSupervisor(script: script, response: response)

    let result = try await supervisor.recognize(makePayload(), timeout: .seconds(3))

    XCTAssertEqual(result.bestText, "worker result")
    await waitUntil {
      await supervisor.retainedStderrByteCount() == 64 * 1_024
    }
    let retainedStderrByteCount = await supervisor.retainedStderrByteCount()
    XCTAssertEqual(retainedStderrByteCount, 64 * 1_024)
    try await supervisor.shutdown()
  }

  func testReleaseLoadedModelHasBoundedTerminationAndReapsPID() async throws {
    let response = makeSuccessResponse(requestID: speechWorkerTestRequestID, generation: 1)
    let script = """
      trap '' TERM
      IFS= read -r request || exit 0
      printf '%s' "$1"
      while :; do :; done
      """
    let supervisor = makeSupervisor(script: script, response: response)
    _ = try await supervisor.recognize(makePayload(), timeout: .seconds(2))
    let activePIDBeforeRelease = await supervisor.activeProcessIdentifier()
    let pid = try XCTUnwrap(activePIDBeforeRelease)
    let startedAt = ContinuousClock.now

    try await supervisor.releaseLoadedModel()

    let elapsed = startedAt.duration(to: .now)
    XCTAssertGreaterThanOrEqual(elapsed, .milliseconds(450))
    XCTAssertLessThan(elapsed, .seconds(2))
    let pidIsGone = await waitUntilPIDIsGone(pid)
    let activePIDAfterRelease = await supervisor.activeProcessIdentifier()
    XCTAssertTrue(pidIsGone)
    XCTAssertNil(activePIDAfterRelease)
  }

  func testIdleRetirementDrainsQueuedRequestsAndRestartsOnDemand() async throws {
    let gate = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: gate) }
    let script = """
      while IFS= read -r frame; do
        while [ ! -f "$1" ]; do sleep 0.01; done
        case "$frame" in
          *'"generation":1'*) printf '%s' "$2" ;;
          *) printf '%s' "$3" ;;
        esac
      done
      """
    let supervisor = SpeechWorkerSupervisor(
      configuration: .init(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: [
          "-c", script, "rill-fake", gate.path,
          makeSuccessResponse(requestID: speechWorkerTestRequestID, generation: 1),
          makeSuccessResponse(requestID: speechWorkerTestRequestID, generation: 3),
        ]),
      requestIDGenerator: { speechWorkerTestRequestID }
    )
    let payload = makePayload()
    async let first = supervisor.recognize(payload, timeout: .seconds(4))
    async let second = supervisor.recognize(payload, timeout: .seconds(4))
    await waitUntil { await supervisor.queuedRequestCountForTesting() == 1 }
    let queued = await supervisor.queuedRequestCountForTesting()
    XCTAssertEqual(queued, 1)
    let pid = try await waitForPID(supervisor)
    try await supervisor.retireWhenIdle { true }
    try Data().write(to: gate)
    let completed = try await [first, second]
    XCTAssertEqual(completed.map(\.bestText), ["worker result", "worker result"])
    let exited = await waitUntilPIDIsGone(pid)
    XCTAssertTrue(exited)
    let result = try await supervisor.recognize(payload, timeout: .seconds(2))
    XCTAssertEqual(result.bestText, "worker result")
    let replacement = try await waitForPID(supervisor)
    XCTAssertNotEqual(replacement, pid)
    try await supervisor.shutdown()
  }

  func testRequestArrivingDuringIdleTerminationUsesReplacementWorker() async throws {
    let signal = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: signal) }
    let script = """
      IFS= read -r frame || exit 0
      if [ -f "$1" ]; then
        printf '%s' "$3"
        while IFS= read -r frame; do :; done
      else
        trap ': > "$1"' TERM
        printf '%s' "$2"
        while :; do :; done
      fi
      """
    let supervisor = SpeechWorkerSupervisor(
      configuration: .init(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: [
          "-c", script, "rill-fake", signal.path,
          makeSuccessResponse(requestID: speechWorkerTestRequestID, generation: 1),
          makeSuccessResponse(requestID: speechWorkerTestRequestID, generation: 3),
        ]),
      requestIDGenerator: { speechWorkerTestRequestID }
    )
    let payload = makePayload()
    _ = try await supervisor.recognize(payload, timeout: .seconds(2))
    async let retirement: Void = supervisor.retireWhenIdle { true }
    await waitUntil { FileManager.default.fileExists(atPath: signal.path) }
    let result = try await supervisor.recognize(payload, timeout: .seconds(2))
    XCTAssertEqual(result.bestText, "worker result")
    try await retirement
    try await supervisor.shutdown()
  }

  func testPreviewRestartDoesNotRaceCancellationOrProcessExit() async throws {
    for acknowledged in [false, true] {
      let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
      defer { try? FileManager.default.removeItem(at: folder) }
      // Hold the old process at either side of its cancellation reply. A second
      // start sent to that process cannot complete the replacement stream.
      let supervisor = makeSupervisor(
        script: """
          IFS= read -r frame || exit 0
          if [ -e "$1/started" ]; then
            IFS= read -r frame || exit 0
            cat "$1/completed"
            while IFS= read -r frame; do :; done
            exit 0
          fi
          trap ': > "$1/retiring"' TERM
          : > "$1/started"
          IFS= read -r frame || exit 0
          if [ -e "$1/cancelled" ]; then cat "$1/cancelled"; fi
          while :; do :; done
          """,
        response: folder.path)
      let start = SpeechWorkerStreamStart(
        modelID: MLXAudioModelID.qwen3ASR06BInt8.rawValue, language: nil, keyterms: [],
        mode: .vadAndTranscription, profile: .realtime, priority: .interactive)
      do {
        let original = try await supervisor.startStreaming(start)
        let oldPID = try await waitForPID(supervisor)
        let started = folder.appendingPathComponent("started").path
        await waitUntil { FileManager.default.fileExists(atPath: started) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: started))
        if acknowledged {
          let reply = SpeechWorkerFrame(
            requestID: speechWorkerTestRequestID, generation: 1, sessionID: original.id, sequence: 0,
            body: .event(.failure(.cancelled)))
          try SpeechWorkerFrameCodec.encodeEventLine(reply).write(to: folder.appendingPathComponent("cancelled"))
        }
        try original.cancel()
        if acknowledged {
          let retiring = folder.appendingPathComponent("retiring").path
          await waitUntil { FileManager.default.fileExists(atPath: retiring) }
          XCTAssertTrue(FileManager.default.fileExists(atPath: retiring))
        }
        let next = try await supervisor.startStreaming(start)
        let newPID = try await waitForPID(supervisor)
        XCTAssertNotEqual(newPID, oldPID)
        if newPID != oldPID {
          XCTAssertEqual(Darwin.kill(oldPID, 0), -1)
          let reply = SpeechWorkerFrame(
            requestID: speechWorkerTestRequestID, generation: 3, sessionID: next.id, sequence: 0,
            body: .event(.completed(previewText: "next")))
          try SpeechWorkerFrameCodec.encodeEventLine(reply).write(to: folder.appendingPathComponent("completed"))
          try next.finish()
          var events = [SpeechWorkerStreamEvent]()
          for try await event in next.events { events.append(event) }
          XCTAssertEqual(events, [.completed(previewText: "next")])
        }
      } catch {
        try? await supervisor.shutdown()
        throw error
      }
      try await supervisor.shutdown()
    }
  }

  func testIdleRetirementRechecksResidencyAfterStreamFinishes() async throws {
    let terminal = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: terminal) }
    let supervisor = makeSupervisor(
      script: """
        while IFS= read -r frame; do
          case "$frame" in *finish*) cat "$1" ;; esac
        done
        """,
      response: terminal.path
    )
    let source = LocalSpeechSettingsSource(initialSettings: .init(residentModelIDs: []))
    let modelID = MLXAudioModelID.qwen3ASR06BInt8.rawValue
    for repinned in [true, false] {
      let stream = try await supervisor.startStreaming(
        .init(
          modelID: modelID, language: nil, keyterms: [], mode: .vadOnly,
          profile: .agent, priority: .voiceActivity))
      let pid = try await waitForPID(supervisor)
      source.update(.init(residentModelIDs: []))
      try await supervisor.retireWhenIdle {
        (try? source.currentSettings().residentModelIDs.isEmpty) == true
      }
      if repinned { source.update(.init(residentModelIDs: [modelID])) }
      let event = SpeechWorkerFrame(
        requestID: speechWorkerTestRequestID, generation: 1, sessionID: stream.id, sequence: 0,
        body: .event(.completed(previewText: "")))
      try SpeechWorkerFrameCodec.encodeEventLine(event).write(to: terminal)
      try stream.finish()
      var events = [SpeechWorkerStreamEvent]()
      for try await event in stream.events { events.append(event) }
      XCTAssertEqual(events, [.completed(previewText: "")])
      if repinned {
        let activePID = await supervisor.activeProcessIdentifier()
        XCTAssertEqual(activePID, pid)
      } else {
        let exited = await waitUntilPIDIsGone(pid)
        XCTAssertTrue(exited)
      }
    }
    try await supervisor.shutdown()
  }

  func testShutdownJoinsInFlightReleaseAndBlocksReplacementWorker() async throws {
    let response = makeSuccessResponse(requestID: speechWorkerTestRequestID, generation: 1)
    let script = """
      trap '' TERM
      IFS= read -r request || exit 0
      printf '%s' "$1"
      while :; do :; done
      """
    let supervisor = makeSupervisor(script: script, response: response)
    let payload = makePayload()
    _ = try await supervisor.recognize(payload, timeout: .seconds(2))
    let activePIDBeforeRelease = await supervisor.activeProcessIdentifier()
    let pid = try XCTUnwrap(activePIDBeforeRelease)
    let release = Task {
      try await supervisor.releaseLoadedModel()
    }
    try await Task.sleep(for: .milliseconds(25))

    do {
      _ = try await supervisor.recognize(payload, timeout: .seconds(2))
      XCTFail("A replacement worker must not launch during retirement")
    } catch {
      XCTAssertEqual(error as? SpeechWorkerClientError, .workerUnavailable)
    }
    let retiringPID = await supervisor.activeProcessIdentifier()
    XCTAssertEqual(retiringPID, pid)

    try await supervisor.shutdown()
    try await release.value

    let pidIsGone = await waitUntilPIDIsGone(pid)
    let activePID = await supervisor.activeProcessIdentifier()
    XCTAssertTrue(pidIsGone)
    XCTAssertNil(activePID)
  }

  func testShutdownPermanentlySealsSupervisorAgainstRelaunch() async throws {
    let response = makeSuccessResponse(requestID: speechWorkerTestRequestID, generation: 1)
    let supervisor = makeSupervisor(script: persistentResponseScript, response: response)
    let payload = makePayload()
    _ = try await supervisor.recognize(payload, timeout: .seconds(2))
    let activePIDBeforeShutdown = await supervisor.activeProcessIdentifier()
    let originalPID = try XCTUnwrap(activePIDBeforeShutdown)

    try await supervisor.shutdown()

    do {
      _ = try await supervisor.recognize(payload, timeout: .seconds(2))
      XCTFail("A terminally shut down supervisor must not relaunch")
    } catch {
      XCTAssertEqual(error as? SpeechWorkerClientError, .workerUnavailable)
    }
    let originalPIDIsGone = await waitUntilPIDIsGone(originalPID)
    let activePID = await supervisor.activeProcessIdentifier()
    XCTAssertTrue(originalPIDIsGone)
    XCTAssertNil(activePID)
  }

  private var persistentResponseScript: String {
    "while IFS= read -r request; do printf '%s' \"$1\"; done"
  }

  private func makeSupervisor(script: String, response: String) -> SpeechWorkerSupervisor {
    SpeechWorkerSupervisor(
      configuration: .init(
        executableURL: URL(fileURLWithPath: "/bin/sh"),
        arguments: ["-c", script, "rill-fake", response]
      ),
      requestIDGenerator: { speechWorkerTestRequestID }
    )
  }

  private func makePayload() -> SpeechWorkerRecognitionPayload {
    SpeechWorkerRecognitionPayload(
      runID: UUID(),
      modelID: MLXAudioModelID.qwen3ASR06BInt8.rawValue,
      language: "zh-CN",
      keyterms: ["Rill"],
      threadCount: 2,
      audioFilePath: "/tmp/rill-recognition-supervisor-test.wav",
      audioDurationSeconds: 1,
      audioFormat: AudioFormat(sampleRateHz: 16_000, channelCount: 1, encoding: .float32)
    )
  }

  private func makeSuccessResponse(
    requestID: UUID,
    generation: UInt64,
    text: String = "worker result"
  ) -> String {
    let request = SpeechWorkerRequest(
      requestID: requestID,
      generation: generation,
      payload: makePayload()
    )
    let response = SpeechWorkerResponse.success(
      request: request,
      result: SpeechWorkerRecognitionResult(
        rawText: text,
        bestText: text,
        metadata: ["provider.kind": "mlx-audio-swift"],
        processingDurationMillis: 10
      )
    )
    let data = try! SpeechWorkerProtocolCodec.encodeResponseLine(response)
    return String(data: data, encoding: .utf8)!
  }

  private func makeFailureResponse(
    requestID: UUID,
    generation: UInt64,
    code: SpeechWorkerFailureCode
  ) -> String {
    let request = SpeechWorkerRequest(
      requestID: requestID,
      generation: generation,
      payload: makePayload()
    )
    let response = SpeechWorkerResponse.failure(request: request, code: code)
    let data = try! SpeechWorkerProtocolCodec.encodeResponseLine(response)
    return String(data: data, encoding: .utf8)!
  }

  private func makePreparationResponse(
    requestID: UUID,
    generation: UInt64,
    sequence: UInt64 = 0
  ) -> String {
    let request = SpeechWorkerRequest(
      requestID: requestID,
      generation: generation,
      modelPreparationPayload: SpeechWorkerModelPreparationPayload(
        modelID: MLXAudioModelID.qwen3ASR17BInt8.rawValue,
        downloadIfNeeded: true
      )
    )
    var response = SpeechWorkerResponse.prepared(
      request: request,
      modelID: MLXAudioModelID.qwen3ASR17BInt8.rawValue
    )
    response.sequence = sequence
    let data = try! SpeechWorkerProtocolCodec.encodeResponseLine(response)
    return String(data: data, encoding: .utf8)!
  }

  private func makePreparationProgressResponse(
    requestID: UUID,
    generation: UInt64
  ) -> String {
    let request = SpeechWorkerRequest(
      requestID: requestID,
      generation: generation,
      modelPreparationPayload: SpeechWorkerModelPreparationPayload(
        modelID: MLXAudioModelID.qwen3ASR17BInt8.rawValue,
        downloadIfNeeded: true
      )
    )
    let response = SpeechWorkerResponse.progress(
      request: request,
      update: SpeechWorkerProgress(
        phase: .downloading,
        completedUnitCount: 25,
        totalUnitCount: 100
      )
    )
    let data = try! SpeechWorkerProtocolCodec.encodeResponseLine(response)
    return String(data: data, encoding: .utf8)!
  }

  private func makeManagedAudioFile() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(
      "rill-recognition-worker-adapter-\(UUID().uuidString).wav"
    )
    guard FileManager.default.createFile(atPath: url.path, contents: Data([0])) else {
      throw CocoaError(.fileWriteUnknown)
    }
    return url
  }

  private func waitForPID(
    _ supervisor: SpeechWorkerSupervisor,
    file: StaticString = #filePath,
    line: UInt = #line
  ) async throws -> pid_t {
    for _ in 0..<200 {
      if let pid = await supervisor.activeProcessIdentifier() {
        return pid
      }
      try await Task.sleep(for: .milliseconds(5))
    }
    XCTFail("Worker did not launch", file: file, line: line)
    throw SpeechWorkerClientError.workerUnavailable
  }

  private func waitUntilPIDIsGone(_ pid: pid_t) async -> Bool {
    for _ in 0..<200 {
      if Darwin.kill(pid, 0) != 0, errno == ESRCH {
        return true
      }
      try? await Task.sleep(for: .milliseconds(5))
    }
    return false
  }

  private func waitUntil(_ condition: @escaping @Sendable () async -> Bool) async {
    for _ in 0..<200 {
      if await condition() { return }
      try? await Task.sleep(for: .milliseconds(5))
    }
  }
}

private final class SequentialSpeechWorkerRequestIDGenerator: @unchecked Sendable {
  private let lock = NSLock()
  private let identifiers: [UUID]
  private var index = 0

  init(identifiers: [UUID]) {
    precondition(!identifiers.isEmpty)
    self.identifiers = identifiers
  }

  func next() -> UUID {
    lock.withLock {
      defer { index += 1 }
      return identifiers[min(index, identifiers.count - 1)]
    }
  }
}

private final class WorkerProgressRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var values: [SpeechWorkerProgress] = []

  func record(_ progress: SpeechWorkerProgress) {
    lock.withLock {
      values.append(progress)
    }
  }

  func snapshot() -> [SpeechWorkerProgress] {
    lock.withLock { values }
  }
}

private final class WorkerDiagnosticRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var values: [DiagnosticEvent] = []

  func record(_ event: DiagnosticEvent) {
    lock.withLock {
      values.append(event)
    }
  }

  func snapshot() -> [DiagnosticEvent] {
    lock.withLock { values }
  }
}
