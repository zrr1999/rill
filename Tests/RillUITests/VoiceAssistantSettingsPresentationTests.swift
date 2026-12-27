import RillTestSupport
import Synchronization
import Testing
import XCTest

@testable import RillCore
@testable import RillUI

@MainActor
@Test(arguments: ["qwen3-tts-0.6b-customvoice-mlx-4bit", "qwen3-tts-0.6b-customvoice-mlx-bf16"])
func retiredTTSSelectionMigratesWithoutEnablingOrPinningAReplacement(_ retired: String) async {
  let asr = "qwen3-asr-1.7b-mlx-8bit"
  let store = UITestSettingsStore(storage: [
    .ttsModel: retired, .localSpeechModel: asr,
    .enabledSpeechModels: "[\"\(asr)\",\"\(retired)\"]",
    .residentSpeechModels: "[\"\(retired)\"]",
  ])
  let model = makeHarness(settingsStore: store, ttsModelOptions: testTTSModels).model
  await model.waitForInitialVoiceConfiguration()
  await model.flushPendingPersistenceWrites()
  #expect(model.settings.ttsModelIdentifier == testTTSModels[0].id)
  #expect(model.settings.localSpeechModel == asr)
  #expect(model.settings.enabledSpeechModelIDs == [asr])
  #expect(model.settings.residentSpeechModelIDs.isEmpty)
  #expect(!model.setPreferredTTSModel(retired))
  let snapshot = await store.activitySnapshot()
  #expect(snapshot.storage[.ttsModel] == testTTSModels[0].id)
  #expect(snapshot.setCounts[.ttsModel] == 1)
}

final class VoiceAssistantSettingsPresentationTests: XCTestCase {
  @MainActor
  func testTTSSelectionDefaultsToCompactAndTracksEnabledDownloads() async {
    let compact = testTTSModels[0]
    let large = testTTSModels[1]
    let installed = Mutex<Set<String>>([])
    let model = makeHarness(
      ttsModelOptions: testTTSModels,
      prepareEnabledSpeechModelAction: { id in
        _ = installed.withLock { $0.insert(id) }
      },
      voiceResourceServices: makeVoiceResourceServicesForTesting(
        downloadedTTSModelIdentifiers: { installed.withLock { $0 } }
      )
    ).model

    XCTAssertEqual(model.settings.ttsModelIdentifier, compact.id)
    XCTAssertEqual(model.voice.ttsResourceState, .notInstalled)
    model.setSpeechModelEnabled(large.id, enabled: true)
    XCTAssertTrue(model.setPreferredTTSModel(large.id))
    await model.voice.enabledSpeechModelPreparationTasks[large.id]?.value
    XCTAssertEqual(model.voice.ttsResourceState, .ready)
    XCTAssertFalse(model.setPreferredTTSModel("unreviewed"))
    XCTAssertEqual(model.settings.ttsModelIdentifier, large.id)
    model.setSpeechModelEnabled(large.id, enabled: false)
    XCTAssertEqual(model.voice.ttsResourceState, .notInstalled)
    XCTAssertTrue(model.voice.downloadedTTSModelIdentifiers.contains(large.id))
  }

  @MainActor
  func testTTSSelectionLoadsAndPersistsReviewedModel() async {
    let compact = testTTSModels[0]
    let large = testTTSModels[1]
    let store = UITestSettingsStore(storage: [.ttsModel: large.id])
    let harness = makeHarness(
      settingsStore: store,
      settingsWriteDebounceDuration: .zero,
      ttsModelOptions: testTTSModels
    )

    await harness.model.waitForInitialVoiceConfiguration()
    XCTAssertEqual(harness.model.settings.ttsModelIdentifier, large.id)
    XCTAssertTrue(harness.model.setPreferredTTSModel(compact.id))
    await harness.model.flushPendingPersistenceWrites()

    let activity = await store.activitySnapshot()
    XCTAssertEqual(activity.storage[.ttsModel], compact.id)
    XCTAssertEqual(activity.setCounts[.ttsModel], 1)
  }

  @MainActor
  func testWakeWordSettingsCreateAndEnableDefaultDictationWorkflow() async {
    let harness = makeHarness(
      permissionSnapshot: PermissionSnapshot(
        accessibility: .granted,
        microphone: .granted
      ),
      voiceResourceServices: makeVoiceResourceServicesForTesting(validateWakeWordConfiguration: {
        configuration in
        guard configuration.phrases == ["Hey Rill", "你好 Rill"] else {
          throw WakeWordSettingsTestError.unexpectedConfiguration
        }
      }))
    harness.model.updateWakeWordResourceState(.ready)

    XCTAssertEqual(
      harness.model.wakeWordSettingsSnapshot,
      WakeWordSettingsSnapshot(
        phrases: WakeWordConfiguration.defaultPhrases,
        isEnabled: false,
        workflowName: nil
      )
    )

    let result = await harness.model.updateWakeWordSettings(
      phrases: ["Hey Rill", "你好 Rill"],
      enableListening: true
    )

    XCTAssertEqual(result, .saved)
    guard
      let workflow = harness.model.workflowLibrary.customWorkflows.first(where: {
        $0.trigger == .wakeWord
      })
    else {
      XCTFail("Expected a saved wake-word workflow")
      return
    }
    XCTAssertEqual(workflow.plan.setup.wakeWord?.phrases, ["Hey Rill", "你好 Rill"])
    XCTAssertTrue(harness.model.isWorkflowEnabled(workflow))
    XCTAssertEqual(
      WorkflowEditorDraft.DestinationChoice(workflow: workflow),
      .pasteIntoApp
    )
  }

  @MainActor
  func testWakeWordSettingsPreserveExistingWorkflowPipeline() async throws {
    let harness = makeHarness(
      permissionSnapshot: PermissionSnapshot(
        accessibility: .granted,
        microphone: .granted
      ),
      voiceResourceServices: makeVoiceResourceServicesForTesting(validateWakeWordConfiguration: {
        _ in
      }))
    harness.model.updateWakeWordResourceState(.ready)

    await harness.model.saveWorkflowDraft(
      WorkflowEditorDraft(
        name: "Assistant",
        eventType: .wakeWord,
        wakePhrasesText: "Hey Rill",
        postProcessSteps: [.init(kind: .normalizeWhitespace)],
        destination: .copyToClipboard
      )
    )
    let before = try XCTUnwrap(harness.model.workflowLibrary.customWorkflows.first)

    let result = await harness.model.updateWakeWordSettings(
      phrases: ["你好 Rill"],
      enableListening: true
    )

    XCTAssertEqual(result, .saved)
    let after = try XCTUnwrap(
      harness.model.workflowLibrary.customWorkflows.first(where: { $0.id == before.id })
    )
    XCTAssertEqual(after.plan.setup.wakeWord?.phrases, ["你好 Rill"])
    XCTAssertEqual(after.plan.process, before.plan.process)
    XCTAssertEqual(after.plan.output, before.plan.output)
    XCTAssertEqual(after.properties, before.properties)
  }

  @MainActor
  func testWakeWordSettingsCustomizeBuiltinVoiceAssistantWithoutLosingLLMOrTTS() async throws {
    let builtinAssistant = WorkflowDefinition(
      name: "Voice Assistant",
      titleKey: .voiceAssistant,
      trigger: .wakeWord,
      plan: WorkflowPlan(
        setup: WorkflowSetupPhase(
          speechRoute: WorkflowSpeechRoute(
            selection: .automatic,
            recognizerID: AppModel.localSpeechRecognizerID
          ),
          vocabularyBindings: [
            VocabularyCollectionBinding(
              collectionID: VocabularyCollection.personalID
            )
          ],
          wakeWord: WakeWordConfiguration(phrases: ["Hey Rill"])
        ),
        process: WorkflowProcessPhase(steps: [
          WorkflowProcessStep(kind: .recognizeSpeech),
          WorkflowProcessStep(kind: .applyVocabulary),
          WorkflowProcessStep(kind: .normalizeWhitespace),
          WorkflowProcessStep(
            kind: .llmRewrite,
            prompt: "Answer briefly for speech.", reasoning: .some(.none)
          ),
        ]),
        output: WorkflowOutputPhase(
          actions: [
            OutputActionReference(
              id: SpeechOutputActionID.speak,
              configuration: .init(voice: Qwen3TTSVoice.vivian.rawValue)
            )
          ]
        )
      ),
      ui: WorkflowUIConfig(symbolName: "sparkles", accentColorName: "purple"),
      properties: .init(defaultEnabled: false, isBuiltin: true))
    let harness = makeHarness(
      workflows: [builtinAssistant],
      credentialStore: UITestSecureCredentialStore(
        storage: [.openAIAPIKey: "test-openai-key"]
      ),
      permissionSnapshot: PermissionSnapshot(
        accessibility: .granted,
        microphone: .granted
      ),
      voiceResourceServices: makeVoiceResourceServicesForTesting(validateWakeWordConfiguration: {
        _ in
      }))

    await waitUntil {
      !harness.model.settings.isLoading
        && harness.model.settings.openAICredentialAvailability == .available
    }
    harness.model.updateWakeWordResourceState(.ready)

    let result = await harness.model.updateWakeWordSettings(
      phrases: ["你好 Rill"],
      enableListening: true
    )

    XCTAssertEqual(result, .saved)
    let customized = try XCTUnwrap(harness.model.workflowLibrary.customWorkflows.first)
    XCTAssertEqual(customized.id, builtinAssistant.id)
    XCTAssertEqual(customized.plan.setup.wakeWord?.phrases, ["你好 Rill"])
    XCTAssertEqual(customized.plan.process, builtinAssistant.plan.process)
    XCTAssertEqual(customized.plan.output, builtinAssistant.plan.output)
    XCTAssertTrue(harness.model.isWorkflowEnabled(customized))
    XCTAssertTrue(harness.model.isWorkflowEnabled(builtinAssistant))
    XCTAssertEqual(harness.model.workflowLibrary.workflows.map(\.id), [builtinAssistant.id])
  }

  @MainActor
  func testVoiceAssistantReadinessAllowsConfiguredLLMAndSystemVoiceFallback() async {
    let assistant = makeAssistantWorkflow()
    let harness = makeHarness(
      workflows: [assistant],
      credentialStore: UITestSecureCredentialStore(
        storage: [.openAIAPIKey: "test-openai-key"]
      ),
      permissionSnapshot: PermissionSnapshot(
        accessibility: .granted,
        microphone: .granted
      )
    )
    await waitUntil {
      !harness.model.settings.isLoading
        && harness.model.settings.openAICredentialAvailability == .available
    }
    harness.model.updateWakeWordResourceState(.ready)

    XCTAssertEqual(harness.model.voiceAssistantReadiness.llm, .configured)
    XCTAssertEqual(
      harness.model.voiceAssistantReadiness.speechOutput,
      .systemFallback
    )
    XCTAssertTrue(harness.model.voiceAssistantReadiness.canEnableListening)
  }

  @MainActor
  func testOptionalLLMAndDisabledSpeechOutputDoNotBlockWakeReadiness() async throws {
    var assistant = makeAssistantWorkflow()
    for index in assistant.plan.process.steps.indices where assistant.plan.process.steps[index].kind == .llmRewrite {
      assistant.plan.process.steps[index].optional = true
    }
    for index in assistant.plan.output.actions.indices where assistant.plan.output.actions[index].id == SpeechOutputActionID.speak {
      assistant.plan.output.actions[index].documentID = "speak"
      assistant.plan.output.actions[index].optional = true
    }
    let model = makeHarness(workflows: [assistant], permissionSnapshot: .init(accessibility: .granted, microphone: .granted)).model
    await model.waitForInitialVoiceConfiguration()
    model.workflowLibrary.outputStatesByID[assistant.id] = .init(workflowID: assistant.id, outputs: ["speak": false])
    model.updateWakeWordResourceState(.ready)
    XCTAssertEqual(model.voiceAssistantReadiness.llm, .notRequired)
    XCTAssertEqual(model.voiceAssistantReadiness.speechOutput, .notRequired)
    XCTAssertTrue(model.voiceAssistantReadiness.canEnableListening)
    await model.stopSettingsReadTasksForApplicationShutdown()
  }

  @MainActor
  func testVoiceAssistantReadinessBlocksKnownInvalidOrFailedLLMConfiguration() async {
    let assistant = makeAssistantWorkflow()
    let harness = makeHarness(
      workflows: [assistant],
      credentialStore: UITestSecureCredentialStore(
        storage: [.openAIAPIKey: "test-openai-key"]
      ),
      permissionSnapshot: PermissionSnapshot(
        accessibility: .granted,
        microphone: .granted
      )
    )
    await waitUntil {
      !harness.model.settings.isLoading
        && harness.model.settings.openAICredentialAvailability == .available
    }
    harness.model.updateWakeWordResourceState(.ready)
    harness.model.applyLanguage(.english)

    harness.model.applyOpenAIBaseURL("http://not-a-loopback.example")
    XCTAssertEqual(
      harness.model.voiceAssistantReadiness.llm,
      .configurationInvalid
    )
    XCTAssertFalse(harness.model.voiceAssistantReadiness.canEnableListening)

    harness.model.applyOpenAIBaseURL(OpenAISettings.defaultBaseURL)
    harness.model.setWorkflowEnabled(true, for: assistant.id)
    await harness.model.flushPendingPersistenceWrites()
    XCTAssertEqual(
      harness.model.enabledWorkflows(for: .wakeWord).map(\.id),
      [assistant.id]
    )

    harness.model.settings.openAIConfigurationVerificationState = .failed
    harness.model.settings.openAIVerificationFailure = .authenticationFailed
    XCTAssertEqual(
      harness.model.voiceAssistantReadiness.llm,
      .verificationFailed(.authenticationFailed)
    )
    XCTAssertFalse(harness.model.voiceAssistantReadiness.canEnableListening)
    XCTAssertTrue(harness.model.isWorkflowEnabled(assistant))
    XCTAssertTrue(harness.model.enabledWorkflows(for: .wakeWord).isEmpty)

    harness.model.setWorkflowEnabled(false, for: assistant.id)
    await harness.model.flushPendingPersistenceWrites()
    harness.model.setWorkflowEnabled(true, for: assistant.id)
    await harness.model.flushPendingPersistenceWrites()
    XCTAssertFalse(harness.model.isWorkflowEnabled(assistant))
    XCTAssertEqual(
      harness.model.workflowLibrary.workflowLibraryError,
      "The current LLM configuration failed verification. Fix it or verify it again before enabling this workflow."
    )
  }

  @MainActor
  func testVoiceAssistantActivationRequiresMicrophoneAndPreparedLocalASR() async {
    let assistant = makeAssistantWorkflow()
    let harness = makeHarness(
      workflows: [assistant],
      credentialStore: UITestSecureCredentialStore(
        storage: [.openAIAPIKey: "test-openai-key"]
      ),
      permissionSnapshot: PermissionSnapshot(
        accessibility: .granted,
        microphone: .denied
      )
    )
    await waitUntil {
      !harness.model.settings.isLoading
        && harness.model.settings.openAICredentialAvailability == .available
    }
    harness.model.applyLanguage(.english)

    harness.model.setWorkflowEnabled(true, for: assistant.id)
    await harness.model.flushPendingPersistenceWrites()
    XCTAssertEqual(
      harness.model.workflowLibrary.workflowLibraryError,
      "Grant microphone access before enabling wake-word listening."
    )

    harness.model.updatePermissionSnapshot(
      PermissionSnapshot(accessibility: .granted, microphone: .granted)
    )
    harness.model.setWorkflowEnabled(true, for: assistant.id)
    await harness.model.flushPendingPersistenceWrites()
    XCTAssertEqual(
      harness.model.workflowLibrary.workflowLibraryError,
      "Prepare the selected local ASR model before enabling wake-word listening."
    )

    harness.model.updateWakeWordResourceState(.ready)
    harness.model.setWorkflowEnabled(true, for: assistant.id)
    await harness.model.flushPendingPersistenceWrites()
    XCTAssertTrue(harness.model.isWorkflowEnabled(assistant))
    XCTAssertNil(harness.model.workflowLibrary.workflowLibraryError)
  }

  @MainActor
  func testWakeWordSettingsRejectInvalidPhraseWithoutCreatingWorkflow() async {
    let harness = makeHarness(
      voiceResourceServices: makeVoiceResourceServicesForTesting(validateWakeWordConfiguration: {
        _ in
      }))

    let result = await harness.model.updateWakeWordSettings(
      phrases: [],
      enableListening: true
    )

    guard case .failed = result else {
      XCTFail("Expected invalid wake-word settings to fail")
      return
    }
    XCTAssertTrue(harness.model.workflowLibrary.customWorkflows.isEmpty)
  }

  @MainActor
  private func waitUntil(
    timeout: Duration = .seconds(1),
    predicate: @escaping @MainActor () -> Bool
  ) async {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while !predicate() && clock.now < deadline {
      await Task.yield()
    }
    XCTAssertTrue(predicate())
  }

  private func makeAssistantWorkflow() -> WorkflowDefinition {
    WorkflowDefinition(
      name: "Voice Assistant",
      titleKey: .voiceAssistant,
      trigger: .wakeWord,
      plan: WorkflowPlan(
        setup: WorkflowSetupPhase(
          speechRoute: WorkflowSpeechRoute(
            selection: .automatic,
            recognizerID: AppModel.localSpeechRecognizerID
          ),
          wakeWord: WakeWordConfiguration(phrases: ["Hey Rill"])
        ),
        process: WorkflowProcessPhase(steps: [
          WorkflowProcessStep(kind: .recognizeSpeech),
          WorkflowProcessStep(kind: .llmRewrite, prompt: "Answer briefly.", reasoning: .some(.none)),
        ]),
        output: WorkflowOutputPhase(actions: [
          OutputActionReference(id: SpeechOutputActionID.speak)
        ])
      ),
      ui: WorkflowUIConfig(symbolName: "sparkles", accentColorName: "purple"),
      properties: .init(defaultEnabled: false))
  }
}

private enum WakeWordSettingsTestError: Error {
  case unexpectedConfiguration
}
