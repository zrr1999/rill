import RillDomainTestSupport
import XCTest
@testable import RillCore
@testable import RillUI

@MainActor
final class VoiceSetupReadinessTests: XCTestCase {
  func testStartupRequestsMicrophoneOnlyOnceInForegroundAndShortcutNeverRequestsIt() async throws {
    var requests = 0
    let workflow = makeBuiltinPushToTalkWorkflow()
    let model = makeHarness(workflow: workflow, requestMicrophoneAction: { requests += 1 }).model
    await model.waitForInitialVoiceConfiguration()
    model.considerInitialVoiceSetup()
    XCTAssertEqual(model.voiceSetupPresentation, .presented)
    model.requestInitialMicrophoneAccessIfNeeded(isActive: false)
    XCTAssertEqual(requests, 0)
    model.requestInitialMicrophoneAccessIfNeeded(isActive: true)
    XCTAssertEqual(requests, 1)
    model.considerInitialVoiceSetup()
    model.requestInitialMicrophoneAccessIfNeeded(isActive: true)
    for state in [PermissionState.unknown, .denied] {
      XCTAssertThrowsError(try model.recordingWorkflows(microphone: state)) {
        XCTAssertEqual($0 as? RecordingStartFailure, .microphonePermissionRequired)
      }
    }
    XCTAssertEqual(try model.recordingWorkflows(microphone: .granted).map(\.id), [workflow.id])
    XCTAssertEqual(requests, 1)
  }

  func testStartupSkipsDecidedPermissionsAndDoesNotPromptAfterDeferralOrShutdown() async {
    var requests = 0
    for state in [PermissionState.granted, .denied, .unknown] {
      let model = makeHarness(
        workflow: makeBuiltinPushToTalkWorkflow(),
        permissionSnapshot: .init(accessibility: .granted, microphone: state),
        requestMicrophoneAction: { requests += 1 }
      ).model
      await model.waitForInitialVoiceConfiguration()
      model.considerInitialVoiceSetup()
      if state == .unknown {
        model.voiceSetupPresentation = .dismissed
        model.voiceSetupPresentation = .presented
      }
      model.requestInitialMicrophoneAccessIfNeeded(isActive: true)
    }
    let closing = makeHarness(workflow: makeBuiltinPushToTalkWorkflow(), requestMicrophoneAction: { requests += 1 }).model
    await closing.waitForInitialVoiceConfiguration()
    closing.considerInitialVoiceSetup()
    closing.beginApplicationShutdown()
    closing.requestInitialMicrophoneAccessIfNeeded(isActive: true)
    let inactive = makeHarness(workflows: [], requestMicrophoneAction: { requests += 1 }).model
    await inactive.waitForInitialVoiceConfiguration()
    inactive.considerInitialVoiceSetup()
    inactive.requestInitialMicrophoneAccessIfNeeded(isActive: true)
    XCTAssertEqual(requests, 0)
  }

  func testTrialOpensWhenReadyAndOnlyShowsItsOwnTranscript() async throws {
    let store = UITestSettingsStore()
    let harness = makeHarness(settingsStore: store, permissionSnapshot: .init(accessibility: .granted, microphone: .granted))
    let model = harness.model
    await model.waitForInitialVoiceConfiguration()
    model.considerInitialVoiceSetup()
    let runID = UUID()
    XCTAssertNil(model.beginVoiceSetupPractice(runID: runID))
    model.prepareLocalSpeechModel(enablingSelection: true)
    await model.voice.waitForLocalSpeechPreparation()
    model.considerInitialVoiceSetup()
    XCTAssertEqual(model.voiceSetupPresentation, .presented)
    let trial = try XCTUnwrap(model.beginVoiceSetupPractice(runID: runID))
    XCTAssertEqual(trial.plan.process.steps.map(\.kind), [.recognizeSpeech])
    XCTAssertTrue(trial.plan.output.actions.isEmpty)
    var summary = WorkflowRunSummary(runID: UUID(), workflowID: trial.id, workflow: trial.presentation, trigger: .hotkey, finalText: "First note")
    model.handle(.runCompleted(summary))
    XCTAssertEqual(model.voiceSetupPractice.phase, .ready)
    model.handle(.recordingReleaseChanged(runID: runID, isReleased: true))
    XCTAssertEqual(model.voiceSetupPractice.phase, .processing)
    model.handle(.runFailed(runID: UUID(), workflow: nil, message: "Unrelated failure"))
    XCTAssertEqual(model.voiceSetupPractice.phase, .processing)
    summary.runID = runID
    model.handle(.runCompleted(summary))
    XCTAssertEqual(model.voiceSetupPractice.phase, .result("First note"))
    let secondRun = UUID()
    XCTAssertNotNil(model.beginVoiceSetupPractice(runID: secondRun))
    model.handle(.runDiscarded(runID: secondRun))
    XCTAssertEqual(model.voiceSetupPractice.phase, .retry)
    model.finishVoiceSetup()
    XCTAssertEqual(model.voiceSetupPractice.phase, .ready)
    XCTAssertEqual(model.voiceSetupPresentation, .complete)
    await model.flushPendingPersistenceWrites()
    let relaunched = makeHarness(settingsStore: store, permissionSnapshot: .init(accessibility: .granted, microphone: .granted)).model
    await relaunched.waitForInitialVoiceConfiguration()
    relaunched.considerInitialVoiceSetup()
    XCTAssertEqual(relaunched.voiceSetupPresentation, .complete)
  }

  func testInitialSetupWaitsForLoadingAndDoesNotReopenAfterSkipping() {
    let model = makeHarness().model
    model.settings.isLoading = true
    model.considerInitialVoiceSetup()
    XCTAssertEqual(model.voiceSetupPresentation, .waiting)
    model.settings.isLoading = false
    model.settings.isLoadingPrivacySettings = false
    model.globalInputCapability = .permissionRequired
    model.considerInitialVoiceSetup()
    XCTAssertEqual(model.voiceSetupPresentation, .presented)
    model.voiceSetupPresentation = .dismissed
    model.globalInputCapability = .available
    model.considerInitialVoiceSetup()
    XCTAssertEqual(model.voiceSetupPresentation, .dismissed)
    model.voiceSetupPresentation = .presented
    model.considerInitialVoiceSetup()
    XCTAssertEqual(model.voiceSetupPresentation, .presented)
  }

  func testMissingProductionTrustMaterialOverridesHistoryAndCurrentReadyState() async {
    let prepareProbe = SpeechPreparationProbe()
    let harness = makeHarness(
      localSpeechTrustMaterialAvailable: false,
      permissionSnapshot: PermissionSnapshot(accessibility: .granted, microphone: .granted),
      prepareLocalSpeechAction: { settings, _ in
        await prepareProbe.recordPreparation(settings: settings)
        return settings.model
      }
    )
    harness.model.settings.isLoading = false
    // Production defaults to cloud when trusted local model material is
    // unavailable. Select local explicitly so this test exercises the
    // fail-closed local readiness path rather than the cloud fallback.
    harness.model.applyPreferredSpeechEngine(.local)
    harness.model.voice.downloadedLocalSpeechModels = ["qwen3-asr-0.6b-mlx-8bit"]
    harness.model.voice.localSpeechPreparationState = .ready
    harness.model.voice.localSpeechPreparedModelIdentifier = "qwen3-asr-0.6b-mlx-8bit"

    XCTAssertEqual(
      harness.model.voiceSetupReadiness.provider,
      .localUnavailable(.trustMaterialUnavailable)
    )
    XCTAssertFalse(harness.model.voiceSetupReadiness.isComplete)

    harness.model.prepareLocalSpeechModel()
    await waitForEventProcessing(harness)

    let prepareSnapshot = await prepareProbe.snapshot()
    XCTAssertEqual(prepareSnapshot.prepareCount, 0)
    XCTAssertEqual(harness.model.voice.localSpeechPreparationState, .idle)
    XCTAssertNil(harness.model.voice.localSpeechPreparedModelIdentifier)
    XCTAssertEqual(
      harness.model.voice.localSpeechPreparationError,
      L10n.text(.localSpeechTrustMaterialUnavailable, language: harness.model.settings.language)
    )
  }

  func testIncompatibleRuntimeRemainsUnavailableWithAccurateProductReason() {
    let harness = makeHarness(
      localSpeechAvailability: .architectureUnsupported,
      permissionSnapshot: PermissionSnapshot(accessibility: .granted, microphone: .granted)
    )
    harness.model.settings.isLoading = false

    XCTAssertEqual(harness.model.localSpeechAvailability, .architectureUnsupported)
    XCTAssertFalse(harness.model.localSpeechTrustMaterialAvailable)
    XCTAssertFalse(harness.model.setPreferredSpeechEngine(.local))
    XCTAssertEqual(harness.model.settings.preferredSpeechEngine, .local)
    XCTAssertEqual(
      L10n.localSpeechAvailabilityDescription(
        harness.model.localSpeechAvailability,
        language: .english
      ),
      "This build does not include a compatible MLX speech worker. Use a supported Rill build."
    )
    XCTAssertEqual(
      L10n.localSpeechAvailabilityDescription(
        harness.model.localSpeechAvailability,
        language: .simplifiedChinese
      ),
      "此构建未包含兼容的 MLX 语音 worker，请使用受支持的 Rill 构建。"
    )

    // A historical local preference remains fail-closed and reports the
    // runtime compatibility boundary instead of claiming trust material is missing.
    harness.model.applyPreferredSpeechEngine(.local)
    XCTAssertEqual(
      harness.model.voiceSetupReadiness.provider,
      .localUnavailable(.architectureUnsupported)
    )
    harness.model.prepareLocalSpeechModel()
    XCTAssertEqual(
      harness.model.voice.localSpeechPreparationError,
      L10n.text(.localSpeechArchitectureUnsupported, language: harness.model.settings.language)
    )
  }

  func testLocalModelLoadedInCurrentSessionCompletesRequiredSetup() {
    let harness = makeHarness(
      permissionSnapshot: PermissionSnapshot(accessibility: .granted, microphone: .granted)
    )
    harness.model.applyPreferredSpeechEngine(.local)
    harness.model.voice.localSpeechPreparationState = .ready
    harness.model.voice.localSpeechPreparedModelIdentifier = "qwen3-asr-0.6b-mlx-8bit"

    XCTAssertEqual(harness.model.voiceSetupReadiness.provider, .localReady)
    XCTAssertTrue(harness.model.voiceSetupReadiness.isComplete)
  }

  func testVoiceGroupOutputStillRequiresInstalledGlobalInput() {
    let harness = makeHarness(
      permissionSnapshot: PermissionSnapshot(accessibility: .denied, microphone: .granted),
      globalInputCapability: .permissionRequired
    )
    harness.model.applyPreferredSpeechEngine(.local)
    for index in harness.model.workflowLibrary.workflows.indices {
      harness.model.workflowLibrary.workflows[index].plan.output.actions = []
    }
    harness.model.voice.localSpeechPreparationState = .ready
    harness.model.voice.localSpeechPreparedModelIdentifier = "qwen3-asr-0.6b-mlx-8bit"

    XCTAssertFalse(harness.model.voiceSetupReadiness.accessibilityRequired)
    XCTAssertFalse(harness.model.voiceSetupReadiness.isComplete)

    harness.model.updateGlobalInputCapability(.available)
    XCTAssertTrue(harness.model.voiceSetupReadiness.isComplete)
  }

  func testDirectInsertionRequiresBothGlobalInputAndAccessibility() {
    let harness = makeHarness(
      workflow: makeBuiltinPushToTalkWorkflow(),
      permissionSnapshot: PermissionSnapshot(accessibility: .denied, microphone: .granted),
      globalInputCapability: .available
    )
    harness.model.applyPreferredSpeechEngine(.local)
    harness.model.voice.localSpeechPreparationState = .ready
    harness.model.voice.localSpeechPreparedModelIdentifier = "qwen3-asr-0.6b-mlx-8bit"

    XCTAssertTrue(harness.model.voiceSetupReadiness.accessibilityRequired)
    XCTAssertFalse(harness.model.voiceSetupReadiness.isComplete)

    harness.model.updatePermissionSnapshot(
      PermissionSnapshot(accessibility: .granted, microphone: .granted)
    )
    XCTAssertTrue(harness.model.voiceSetupReadiness.isComplete)
  }

  func testCursorLivePreviewRequiresAccessibilityEvenWithoutDirectInsertion() {
    let harness = makeHarness(
      permissionSnapshot: PermissionSnapshot(accessibility: .denied, microphone: .granted),
      globalInputCapability: .available
    )
    for index in harness.model.workflowLibrary.workflows.indices {
      harness.model.workflowLibrary.workflows[index].plan.output.actions = []
    }
    harness.model.workflowLibrary.workflows.append(
      WorkflowDefinition(
        name: "Cursor preview",
        trigger: .manual,
        plan: {
          var plan = makeTestAudioPlan(recognizerID: "local-speech", actions: [OutputActionReference(id: "record.store")])
          plan.setup.speechRoute?.livePreviewEnabled = "true" != "false"
          plan.setup.speechRoute?.livePreviewPlacement = LivePreviewPlacement(rawValue: "cursor") ?? .overlay
          return plan
        }(),
        ui: WorkflowUIConfig(symbolName: "cursorarrow.rays", accentColorName: "blue"),
        properties: .init())
    )

    XCTAssertTrue(harness.model.voiceSetupReadiness.accessibilityRequired)
  }

  func testSelectingRecordedLocalModelRunsPreparationAndDoesNotFabricateReadyOnFailure() async {
    let probe = SpeechPreparationProbe()
    let expectedError = NSError(
      domain: "VoiceSetupReadinessTests",
      code: 1,
      userInfo: [NSLocalizedDescriptionKey: "model cache is unavailable"]
    )
    let harness = makeHarness(
      permissionSnapshot: PermissionSnapshot(accessibility: .granted, microphone: .granted),
      prepareLocalSpeechAction: { settings, _ in
        await probe.recordPreparation(settings: settings)
        throw expectedError
      }
    )
    harness.model.applyPreferredSpeechEngine(.local)
    harness.model.voice.downloadedLocalSpeechModels = ["qwen3-asr-0.6b-mlx-8bit"]

    harness.model.useDownloadedLocalSpeechModel("qwen3-asr-0.6b-mlx-8bit")
    await waitForEventProcessing(harness)

    let snapshot = await probe.snapshot()
    XCTAssertEqual(snapshot.prepareCount, 1)
    XCTAssertEqual(snapshot.lastSettings?.model, "qwen3-asr-0.6b-mlx-8bit")
    XCTAssertEqual(harness.model.voice.localSpeechPreparationState, .idle)
    XCTAssertEqual(harness.model.voiceSetupReadiness.provider, .localPreparationFailed)
    XCTAssertFalse(harness.model.voiceSetupReadiness.isComplete)
  }

  func testExplicitPreparationFailureIsVisibleInReadiness() async {
    let providerCanary =
      "path=/Users/private/background-model token=background-secret digest=abcdef0123456789"
    let settingsStore = UITestSettingsStore(
      storage: [
        .preferredSpeechEngine: PreferredSpeechEngine.local.rawValue,
        .localSpeechModel: "qwen3-asr-0.6b-mlx-8bit",
        .localSpeechPrewarm: "true",
      ]
    )
    let harness = makeHarness(
      settingsStore: settingsStore,
      permissionSnapshot: PermissionSnapshot(accessibility: .granted, microphone: .granted),
      prepareLocalSpeechAction: { _, _ in
        throw NSError(
          domain: "VoiceSetupReadinessTests",
          code: 2,
          userInfo: [NSLocalizedDescriptionKey: providerCanary]
        )
      }
    )

    await harness.model.waitForInitialVoiceConfiguration()
    harness.model.prepareLocalSpeechModel()
    await harness.model.voice.waitForLocalSpeechPreparation()

    XCTAssertEqual(harness.model.voice.localSpeechPreparationState, .idle)
    let expected = L10n.localSpeechPreparationFailure(.generic)
    XCTAssertEqual(
      harness.model.voice.localSpeechPreparationError,
      expected.string(for: harness.model.settings.language)
    )
    XCTAssertEqual(harness.model.voiceSetupReadiness.provider, .localPreparationFailed)
    XCTAssertFalse(harness.model.voiceSetupReadiness.isComplete)
    let exposedText = AppLanguage.allCases.map { language in
      harness.model.settings.language = language
      let text = harness.model.voice.localSpeechPreparationError ?? ""
      XCTAssertEqual(text, expected.string(for: language))
      return text
    }.joined(separator: " ")
    XCTAssertFalse(exposedText.contains("/Users/private/background-model"))
    XCTAssertFalse(exposedText.contains("background-secret"))
    XCTAssertFalse(exposedText.contains("abcdef0123456789"))
  }
  func testSetupEnablesSelectedModelBeforeOfferingPractice() async {
    let descriptor = LocalSpeechModelDescriptor(
      id: "qwen3-asr-0.6b-mlx-8bit", englishName: "Qwen3-ASR", simplifiedChineseName: "Qwen3-ASR")
    let model = makeHarness(
      trustedLocalSpeechModels: [descriptor], defaultLocalSpeechModelIdentifier: descriptor.id,
      permissionSnapshot: .init(accessibility: .granted, microphone: .granted)
    ).model
    await model.waitForInitialVoiceConfiguration()
    model.applyEnabledSpeechModelIDs([])
    model.voice.localSpeechPreparationState = .ready
    model.voice.localSpeechPreparedModelIdentifier = descriptor.id
    model.voiceSetupPresentation = .presented
    XCTAssertNil(model.beginVoiceSetupPractice(runID: UUID()))

    model.prepareLocalSpeechModel(enablingSelection: true)
    await model.voice.waitForLocalSpeechPreparation()
    XCTAssertTrue(model.settings.enabledSpeechModelIDs.contains(descriptor.id))
    XCTAssertNotNil(model.beginVoiceSetupPractice(runID: UUID()))
  }

  func testRelaunchRequiresBothEnabledModelAndItsDownloadRecord() {
    let descriptor = LocalSpeechModelDescriptor(
      id: "qwen3-asr-0.6b-mlx-8bit", englishName: "Qwen3-ASR", simplifiedChineseName: "Qwen3-ASR"
    )
    for enabled in [false, true] {
      for recorded in [false, true] {
        let model = makeHarness(
          trustedLocalSpeechModels: [descriptor], defaultLocalSpeechModelIdentifier: descriptor.id,
          permissionSnapshot: PermissionSnapshot(accessibility: .granted, microphone: .granted)
        ).model
        model.applyPreferredSpeechEngine(.local)
        model.applyLocalSpeechModel(descriptor.id)
        model.applyEnabledSpeechModelIDs(enabled ? [descriptor.id] : [])
        model.voice.downloadedLocalSpeechModels = recorded ? [descriptor.id] : []
        XCTAssertEqual(model.voice.localSpeechPreparationState, .idle)
        XCTAssertEqual(
          model.voiceSetupReadiness.provider,
          enabled && recorded ? .localReady : .localNeedsPreparation(downloadIfNeeded: true),
          "enabled=\(enabled), recorded=\(recorded)"
        )
        XCTAssertEqual(model.voiceSetupReadiness.isComplete, enabled && recorded)
      }
    }
  }

  func testTrustedPoolModelReportsLegacyPreparingAndFailureStates() {
    let descriptor = LocalSpeechModelDescriptor(
      id: "qwen3-asr-0.6b-mlx-8bit",
      englishName: "Qwen3-ASR 0.6B",
      simplifiedChineseName: "Qwen3-ASR 0.6B"
    )
    let harness = makeHarness(
      trustedLocalSpeechModels: [descriptor],
      defaultLocalSpeechModelIdentifier: descriptor.id,
      permissionSnapshot: PermissionSnapshot(accessibility: .granted, microphone: .granted)
    )
    harness.model.applyPreferredSpeechEngine(.local)
    harness.model.applyLocalSpeechModel(descriptor.id)
    harness.model.applyEnabledSpeechModelIDs([descriptor.id])
    harness.model.voice.downloadedLocalSpeechModels = [descriptor.id]

    harness.model.voice.localSpeechPreparationState = .preparing
    XCTAssertEqual(harness.model.voiceSetupReadiness.provider, .localPreparing(progress: 0))

    harness.model.voice.localSpeechPreparationState = .idle
    harness.model.voice.localSpeechPreparationFailure = LocalizedStringResource("failed")
    XCTAssertEqual(harness.model.voiceSetupReadiness.provider, .localPreparationFailed)
  }

}
