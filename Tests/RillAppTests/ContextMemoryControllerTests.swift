import RillPlatform
import RillDomainTestSupport
import RillTestSupport
import Foundation
import Testing
@testable import RillApp
import RillCore
import RillPersistence
import RillProviders
import RillWorkflows
import RillRecords
import RillKnowledge
@testable import RillUI

@MainActor
struct ContextMemoryControllerTests {
  enum Startup: CaseIterable {
    case matching, disabled, noConsent, changedProvider, changedCredential, changedModel, missingCredential, missingPrivacy
    case revoked, unknownFocus, otherWorkflow, shutdown
  }

  // Each case starts an app model on the main actor. Concurrent fixtures can consume
  // another recording's 250 ms reference preparation budget.
  @Test(.serialized, arguments: Startup.allCases)
  func restoresOnlyCurrentConsentWhenContextLoadsBeforeCredentials(_ scenario: Startup) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rill-context-startup-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let protector = try AESGCMDataProtector(key: Data(repeating: 0x42, count: AESGCMDataProtector.keyByteCount))
    let store = try SQLitePersistenceStore(databaseURL: directory.appendingPathComponent("rill.sqlite"), localDataProtector: protector)
    let workflow = try #require(try BuiltinWorkflowCatalog().manifest().workflows.first { $0.titleKey == .smartCleanup })
    var saved = ContextFeatureSettings()
    saved.screenContextEnabled = scenario != .disabled
    saved.memoryEnabled = scenario != .disabled
    saved.vocabularyCorrectionEnabled = scenario != .disabled
    saved.authorizedWorkflowIDs = [scenario == .otherWorkflow ? UUID() : workflow.id]
    if scenario != .noConsent {
      saved.providerFingerprint = ContextProviderIdentity.fingerprint(
        .init(
          apiKey: scenario == .changedCredential ? "previous" : "fixture",
          baseURL: scenario == .changedProvider ? "https://previous.invalid/v1" : LLMTextProcessing.deepSeekBaseURL,
          model: scenario == .changedModel ? "deepseek-v4-pro" : LLMTextProcessing.deepSeekModel))
    }
    let encoded = String(decoding: try JSONEncoder().encode(saved), as: UTF8.self)
    try await store.setStringsAtomically([
      .contextFeatureSettings: encoded, .openAIBaseURL: LLMTextProcessing.deepSeekBaseURL, .openAIModel: LLMTextProcessing.deepSeekModel,
      .privacyClipboardSecretHandling: scenario == .missingPrivacy ? "invalid" : "ignore",
    ])
    let credentials = DeferredCredentialStore(value: scenario == .missingCredential ? nil : "fixture")
    let model = makeModel(store: store, credentials: credentials)
    let source = model.languageModelSettingsSource
    let capture = try StartupScreenCapture()
    let controller = ContextMemoryController(
      repository: store, history: store, settingsStore: store,
      providerSettings: { try source.currentSettings() },
      privacySettings: model.privacySettingsSource, capture: capture)
    controller.attach(model)
    let memory = try #require(model.contextMemory)
    let deadline = ContinuousClock.now.advanced(by: .seconds(3))
    while memory.settings != saved && ContinuousClock.now < deadline { await Task.yield() }
    #expect(memory.settings == saved)
    #expect(model.settings.isLoading)
    #expect(!model.privacySettingsSource.hasAvailableSettings)
    #expect(!memory.isAuthorized)
    if scenario == .shutdown {
      async let stopping: Void = controller.shutdown()
      await model.stopSettingsReadTasksForApplicationShutdown()
      await stopping
      #expect(!memory.isAuthorized)
      #expect(try await store.string(forKey: .contextFeatureSettings) == encoded)
      return
    }
    if scenario == .revoked { memory.invalidateAuthorization() }
    credentials.release()
    await model.waitForInitialVoiceConfiguration()
    #expect(model.privacySettingsSource.hasAvailableSettings == (scenario != .missingPrivacy))
    #expect(memory.isAuthorized == [.matching, .unknownFocus, .otherWorkflow].contains(scenario))
    #expect(memory.error == nil)
    let runID = UUID()
    var context = ContextSnapshot.empty
    if scenario != .unknownFocus { context.focus.bundleIdentifier = "test.editor" }
    let preparation = try await controller.prepare(
      runID: runID, workflow: workflow, context: context, recognitionOptions: .init(),
      audioLifetime: AudioCaptureLifetime(runID: runID),
      vocabularyCandidates: [.init(id: UUID(), term: "Rill", priority: 0)],
      modelSnapshot: .init(languageModel: try source.currentSettings()))
    #expect((preparation != nil) == (scenario == .matching))
    #expect(await capture.calls == (scenario == .matching ? 1 : 0))
    if let preparation {
      let frozen = try preparation.freeze(transcript: "打开应用")
      #expect(frozen.request.vocabularyReference?.terms == ["Rill"])
      #expect(frozen.request.referenceImage == capture.image)
      #expect(frozen.receipt.image == .ready)
      #expect(frozen.receipt.memorySummary == .pending)
    }
    await controller.shutdown()
    await model.stopSettingsReadTasksForApplicationShutdown()
    if scenario != .revoked { #expect(try await store.string(forKey: .contextFeatureSettings) == encoded) }
  }

  @Test func vocabularyOnlyUsesFrozenCandidatesWithoutAwaitingProviderAndRevokes() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rill-vocabulary-controller-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let protector = try AESGCMDataProtector(key: Data(repeating: 0x42, count: AESGCMDataProtector.keyByteCount))
    let store = try SQLitePersistenceStore(databaseURL: directory.appendingPathComponent("rill.sqlite"), localDataProtector: protector)
    var workflow = try #require(try BuiltinWorkflowCatalog().manifest().workflows.first { $0.titleKey == .smartCleanup })
    #expect(workflow.supportsVocabularyCorrection)
    let provider = ContextSettingsGate()
    var settings = ContextFeatureSettings()
    settings.vocabularyCorrectionEnabled = true
    settings.authorizedWorkflowIDs = [workflow.id]
    settings.providerFingerprint = ContextProviderIdentity.fingerprint(await provider.read())
    try await store.setString(String(decoding: JSONEncoder().encode(settings), as: UTF8.self), forKey: .contextFeatureSettings)
    let privacy = PrivacyPolicySettingsSource(initialSettings: .init())
    let controller = ContextMemoryController(
      repository: store, history: store, settingsStore: store,
      providerSettings: { await provider.read() }, privacySettings: privacy)
    let model = makeModel()
    controller.attach(model)
    let memory = try #require(model.contextMemory)
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while memory.isLoading && ContinuousClock.now < deadline { await Task.yield() }
    try #require(memory.isAuthorized)
    let modelSnapshot = WorkflowModelSnapshot(languageModel: await provider.read())
    await provider.block()
    let context = ContextSnapshot(
      focus: .init(
        applicationName: "Editor", bundleIdentifier: "test.editor", processIdentifier: 1,
        focusedRole: "AXTextArea", selectedText: "", secureInput: false), clipboard: .init(plainText: "", changeCount: 0))
    let runID = UUID()
    let candidates = (0..<70).map { HotwordCandidate(id: UUID(), term: "Term\($0)", priority: 70 - $0) }
    do {
      let result = try await BoundedOperation().run(timeout: .seconds(1)) { [workflow] in
        try await controller.prepare(
          runID: runID, workflow: workflow, context: context,
          recognitionOptions: .init(), audioLifetime: AudioCaptureLifetime(runID: runID), vocabularyCandidates: candidates, modelSnapshot: modelSnapshot)
      }
      let preparation = try #require(result)
      preparation.recordingStarted()
      let frozen = try preparation.freeze(transcript: "正文")
      #expect(frozen.request.vocabularyReference?.terms == candidates.map(\.term))
      #expect(frozen.receipt.image == .disabled)
      #expect(frozen.receipt.memorySummary == .disabled)
      #expect(try await store.memoryMaintenanceStatus(now: Date()).foregroundRequestsToday == 0)
      var secure = context
      secure.focus.secureInput = true
      #expect(
        try await controller.prepare(
          runID: UUID(), workflow: workflow, context: secure,
          recognitionOptions: .init(), audioLifetime: AudioCaptureLifetime(runID: UUID()), vocabularyCandidates: candidates, modelSnapshot: modelSnapshot)
          == nil)
      privacy.update(.init(sensitiveAppRules: [.init(bundleIdentifier: "test.editor")]))
      #expect(
        try await controller.prepare(
          runID: UUID(), workflow: workflow, context: context,
          recognitionOptions: .init(), audioLifetime: AudioCaptureLifetime(runID: UUID()), vocabularyCandidates: candidates, modelSnapshot: modelSnapshot)
          == nil)
      privacy.update(.init())
      workflow.properties.isBuiltin = false
      #expect(
        try await controller.prepare(
          runID: UUID(), workflow: workflow, context: context,
          recognitionOptions: .init(), audioLifetime: AudioCaptureLifetime(runID: UUID()), vocabularyCandidates: candidates, modelSnapshot: modelSnapshot)
          != nil)
      memory.invalidateAuthorization()
      #expect(frozen.request.authorization?.isValid == false)
    } catch {
      await provider.release()
      await controller.shutdown()
      throw error
    }
    await provider.release()
    await controller.shutdown()
  }

  @Test func frozenProviderAvoidsLiveSettingsReadsDuringContextPreparation() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rill-context-controller-\(UUID())")
    defer { try? FileManager.default.removeItem(at: directory) }
    let protector = try AESGCMDataProtector(key: Data(repeating: 0x42, count: AESGCMDataProtector.keyByteCount))
    let store = try SQLitePersistenceStore(databaseURL: directory.appendingPathComponent("rill.sqlite"), localDataProtector: protector)
    let workflow = try #require(try BuiltinWorkflowCatalog().manifest().workflows.first { $0.titleKey == .smartCleanup })
    let provider = ContextSettingsGate()
    var settings = ContextFeatureSettings()
    settings.memoryEnabled = true
    settings.vocabularyCorrectionEnabled = true
    settings.authorizedWorkflowIDs = [workflow.id]
    settings.providerFingerprint = ContextProviderIdentity.fingerprint(await provider.read())
    try await store.setString(String(decoding: JSONEncoder().encode(settings), as: UTF8.self), forKey: .contextFeatureSettings)
    let controller = ContextMemoryController(
      repository: store, history: store, settingsStore: store,
      providerSettings: { await provider.read() }, privacySettings: .init(initialSettings: .init()))
    let model = makeModel()
    controller.attach(model)
    let memory = try #require(model.contextMemory)
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while memory.isLoading && ContinuousClock.now < deadline { await Task.yield() }
    #expect(memory.isAuthorized)
    let modelSnapshot = WorkflowModelSnapshot(languageModel: await provider.read())
    await provider.block()
    let runID = UUID()
    let start = ContinuousClock.now
    let context = ContextSnapshot(
      focus: .init(
        applicationName: "Editor", bundleIdentifier: "test.editor", processIdentifier: 1,
        focusedRole: "AXTextArea", selectedText: "", secureInput: false), clipboard: .init(plainText: "", changeCount: 0))
    do {
      let preparation = try #require(
        try await BoundedOperation().run(timeout: .seconds(1)) {
          try await controller.prepare(
            runID: runID, workflow: workflow, context: context,
            recognitionOptions: .init(), audioLifetime: AudioCaptureLifetime(runID: runID),
            vocabularyCandidates: [.init(id: UUID(), term: "Rill", priority: 0)], modelSnapshot: modelSnapshot)
        })
      #expect(start.duration(to: .now) < .milliseconds(750))
      preparation.recordingStarted()
      let frozen = try preparation.freeze(transcript: "正文")
      #expect(frozen.request.referenceImage == nil)
      #expect(frozen.request.memorySummary == nil)
      #expect(frozen.receipt.memorySummary != .timedOut)
      #expect(frozen.request.vocabularyReference?.terms == ["Rill"])
      #expect(frozen.receipt.vocabulary?.status == .ready)
    } catch {
      await provider.release()
      await controller.shutdown()
      throw error
    }
    await provider.release()
    await controller.shutdown()
    #expect(try await store.memoryMaintenanceStatus(now: Date()).foregroundRequestsToday == 0)
  }

  private func makeModel(store: (any SettingsStore)? = nil, credentials: (any SecureCredentialStore)? = nil) -> AppModel {
    let bus = EventBus()
    let resolver = CandidateResolver(eventBus: bus)
    let actions = OutputActionRegistry(actions: [])
    let coordinator = makeTestSessionCoordinator(
      recognizerRegistry: SpeechRecognizerRegistry(recognizers: []),
      transformerRegistry: TextTransformerRegistry(transformers: []), actionRegistry: actions,
      candidateResolver: resolver, eventBus: bus)
    return makeAppModelForTesting(
      workflows: [], eventBus: bus, sessionCoordinator: coordinator,
      outputActionRegistry: actions, candidateResolver: resolver, settingsStore: store, credentialStore: credentials,
      privacySettingsSource: .init(), loadsPersistentSettingsOnInitialization: store != nil,
      writeClipboardTextAction: { _ in }, deliverNextRecordAction: {},
      permissionSnapshot: .init(accessibility: .granted, microphone: .granted),
      refreshPermissionsAction: {}, requestAccessibilityAction: {}, requestMicrophoneAction: {},
      openAccessibilitySettingsAction: {}, openMicrophoneSettingsAction: {}, requestGlobalInputAction: {}, retryGlobalInputAction: {},
      workflowLibraryChangedAction: {})
  }
}

private struct DeferredCredentialStore: SecureCredentialStore {
  private let gate = AsyncStream<Void>.makeStream()
  let value: String?
  func release() { gate.continuation.finish() }
  func credential(for key: SecureCredentialKey) async throws -> String? {
    for await _ in gate.stream {}
    try Task.checkCancellation()
    return value
  }
  func setCredential(_ value: String, for key: SecureCredentialKey) async throws { Issue.record("Unexpected credential write") }
  func removeCredential(for key: SecureCredentialKey) async throws { Issue.record("Unexpected credential removal") }
}

private actor StartupScreenCapture: ScreenContextCapturing {
  let image: CorrectionReferenceImage
  private(set) var calls = 0
  init() throws {
    image = try CorrectionReferenceImage(jpeg: Data([0xff, 0xd8, 0xff, 0xd9]), width: 1, height: 1)
  }

  func capture(focus: FocusSnapshot, excludingApplications: Set<String>) async throws -> CorrectionReferenceImage {
    calls += 1
    return image
  }
}

private actor ContextSettingsGate {
  private var blocked = false
  private var waiter: CheckedContinuation<Void, Never>?
  func block() { blocked = true }
  func release() {
    blocked = false
    waiter?.resume()
    waiter = nil
  }
  func read() async -> OpenAISettings {
    if blocked { await withCheckedContinuation { waiter = $0 } }
    return OpenAISettings(apiKey: "test", baseURL: LLMTextProcessing.deepSeekBaseURL, model: LLMTextProcessing.deepSeekModel)
  }
}
