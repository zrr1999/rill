import RillDomainTestSupport
import XCTest

@testable import RillCore
@testable import RillUI

@MainActor
final class AppModelScalarSettingsAvailabilityTests: XCTestCase {
  func testInvalidClosedScalarValuesRemainUnavailableWithoutMutation() async {
    let invalidValues: [AppSettingKey: String] = [
      .interfaceLanguage: "klingon",
      .systemClipboardCaptureEnabled: "maybe",
      .recordHistoryVisibility: "everything",
      .recordPanelHotkey: "unknown",
      .preferredSpeechEngine: "hybrid",
      .localSpeechPrewarm: "later",
      .launcherCursorProjectsEnabled: "unknown",
      .launcherVSCodeProjectsEnabled: "unknown",
      .launcherCodexProjectsEnabled: "unknown",
      .launcherShortcutEnabled: "unknown",
      .longRecordingModeEnabled: "occasionally",
    ]
    let initialStorage = invalidValues.merging([.languageModelRolesMigrated: "true"]) { _, new in new }
    let store = UITestSettingsStore(storage: initialStorage)
    let harness = makeHarness(settingsStore: store)

    await waitUntil { !harness.model.settings.isLoading }

    XCTAssertEqual(
      harness.model.settings.unavailableScalarSettingKeys,
      Set(invalidValues.keys)
    )
    XCTAssertTrue(harness.model.settings.hasUnavailableScalarSettings(in: .interface))
    XCTAssertTrue(harness.model.settings.hasUnavailableScalarSettings(in: .systemClipboard))
    XCTAssertTrue(harness.model.settings.hasUnavailableScalarSettings(in: .speechRoute))
    XCTAssertTrue(harness.model.settings.hasUnavailableScalarSettings(in: .localSpeech))
    XCTAssertTrue(harness.model.settings.hasUnavailableScalarSettings(in: .input))
    XCTAssertTrue(harness.model.settings.hasUnavailableScalarSettings(in: .launcher))
    let activity = await store.activitySnapshot()
    XCTAssertEqual(activity.storage, initialStorage)
    XCTAssertTrue(activity.setCounts.isEmpty)
    XCTAssertTrue(activity.removeCounts.isEmpty)
  }

  func testUnavailableScalarApplyCannotOverwriteOriginalRow() async {
    let storedLanguage = AppLanguage.simplifiedChinese.rawValue
    let store = UITestSettingsStore(
      storage: [.interfaceLanguage: storedLanguage],
      unavailableKeys: [.interfaceLanguage]
    )
    let harness = makeHarness(
      settingsStore: store,
      settingsWriteDebounceDuration: .zero
    )
    await waitUntil { !harness.model.settings.isLoading }

    harness.model.applyLanguage(
      harness.model.settings.language == .english
        ? .simplifiedChinese
        : .english)
    await harness.model.flushPendingPersistenceWrites()

    let activity = await store.activitySnapshot()
    XCTAssertEqual(activity.storage[.interfaceLanguage], storedLanguage)
    XCTAssertNil(activity.setCounts[.interfaceLanguage])
    XCTAssertTrue(harness.model.settings.hasUnavailableScalarSettings(in: .interface))
  }

  func testUnavailableProductionScalarCommandsRejectMemoryAndStorageMutation() async {
    let storedValues: [AppSettingKey: String] = [
      .interfaceLanguage: AppLanguage.english.rawValue,
      .systemClipboardCaptureEnabled: "true",
      .preferredSpeechEngine: PreferredSpeechEngine.local.rawValue,
      .longRecordingModeEnabled: "false",
    ]
    let initialStorage = storedValues.merging([.languageModelRolesMigrated: "true"]) { _, new in new }
    let store = UITestSettingsStore(
      storage: initialStorage,
      unavailableKeys: Set(storedValues.keys)
    )
    let harness = makeHarness(
      settingsStore: store,
      settingsWriteDebounceDuration: .zero
    )
    await waitUntil { !harness.model.settings.isLoading }

    let initialLanguage = harness.model.settings.language
    let initialClipboardCaptureEnabled = harness.model.settings.systemClipboardCaptureEnabled
    let initialEngine = harness.model.settings.preferredSpeechEngine
    let initialLongRecordingMode = harness.model.settings.longRecordingModeEnabled

    XCTAssertFalse(harness.model.setInterfaceLanguage(.simplifiedChinese))
    XCTAssertFalse(harness.model.setSystemClipboardCaptureEnabled(!initialClipboardCaptureEnabled))
    XCTAssertFalse(harness.model.setPreferredSpeechEngine(.local))
    XCTAssertFalse(harness.model.setLongRecordingModeEnabled(true))
    await harness.model.flushPendingPersistenceWrites()

    XCTAssertEqual(harness.model.settings.language, initialLanguage)
    XCTAssertEqual(harness.model.settings.systemClipboardCaptureEnabled, initialClipboardCaptureEnabled)
    XCTAssertEqual(harness.model.settings.preferredSpeechEngine, initialEngine)
    XCTAssertEqual(harness.model.settings.longRecordingModeEnabled, initialLongRecordingMode)
    let activity = await store.activitySnapshot()
    XCTAssertEqual(activity.storage, initialStorage)
    XCTAssertTrue(activity.setCounts.isEmpty)
    XCTAssertTrue(activity.removeCounts.isEmpty)
  }

  func testAnUnreadableLauncherPreferenceDoesNotLockRecordingAndViceVersa() async {
    for unavailable: AppSettingKey in [.launcherShortcutEnabled, .longRecordingModeEnabled] {
      let store = UITestSettingsStore(
        storage: [.launcherShortcutEnabled: "false", .longRecordingModeEnabled: "false"],
        unavailableKeys: [unavailable])
      let model = makeHarness(settingsStore: store).model
      await waitUntil { !model.settings.isLoading }
      model.setLauncherShortcutEnabled(true)
      XCTAssertEqual(model.launcher.shortcutEnabled, unavailable != .launcherShortcutEnabled)
      XCTAssertEqual(model.setLongRecordingModeEnabled(true), unavailable != .longRecordingModeEnabled)
      await model.flushPendingPersistenceWrites()
      let activity = await store.activitySnapshot()
      XCTAssertNil(activity.setCounts[unavailable])
      let writable: AppSettingKey = unavailable == .launcherShortcutEnabled ? .longRecordingModeEnabled : .launcherShortcutEnabled
      XCTAssertEqual(activity.storage[writable], "true")
      model.beginApplicationShutdown()
      await model.recordWorkspace.shutdown()
    }
  }

  func testLauncherWaitsForReadablePreferencesBeforeEnablingHistory() async {
    let store = UITestSettingsStore(
      storage: [.launcherCursorProjectsEnabled: "true", .launcherVSCodeProjectsEnabled: "false", .launcherCodexProjectsEnabled: "true"],
      unavailableKeys: [.launcherVSCodeProjectsEnabled])
    let model = makeHarness(settingsStore: store).model
    await waitUntil { !model.settings.isLoading }
    XCTAssertTrue(model.launcher.projectEditors.isEmpty)
    XCTAssertTrue(model.setLongRecordingModeEnabled(true))
    await store.setUnavailableKeys([])
    model.retryUnavailableScalarSettings(in: .launcher)
    await waitUntil { model.settings.canMutateScalarSettings(in: .launcher) }
    XCTAssertEqual(model.launcher.projectEditors, [.cursor, .codex])
    model.beginApplicationShutdown()
    await model.recordWorkspace.shutdown()
  }

  func testRecoveredScalarDomainsAcceptProductionCommandsAndPersist() async {
    let storedValues: [AppSettingKey: String] = [
      .launcherShortcutEnabled: "true",
      .interfaceLanguage: AppLanguage.english.rawValue,
      .systemClipboardCaptureEnabled: "false",
      .preferredSpeechEngine: PreferredSpeechEngine.local.rawValue,
      .longRecordingModeEnabled: "false",
    ]
    let store = UITestSettingsStore(
      storage: storedValues,
      unavailableKeys: Set(storedValues.keys)
    )
    let harness = makeHarness(
      settingsStore: store,
      settingsWriteDebounceDuration: .zero
    )
    await waitUntil { !harness.model.settings.isLoading }

    XCTAssertFalse(harness.model.launcher.shortcutEnabled)
    await store.setUnavailableKeys([])
    for domain in [
      ScalarSettingsDomain.interface,
      .systemClipboard,
      .speechRoute,
      .input,
      .launcher,
    ] {
      harness.model.retryUnavailableScalarSettings(in: domain)
      await waitUntil {
        !harness.model.settings.isRetryingUnavailableScalarSettings(in: domain)
      }
      XCTAssertFalse(harness.model.settings.hasUnavailableScalarSettings(in: domain))
    }

    XCTAssertTrue(harness.model.launcher.shortcutEnabled)
    XCTAssertTrue(harness.model.setInterfaceLanguage(.simplifiedChinese))
    XCTAssertTrue(harness.model.setSystemClipboardCaptureEnabled(true))
    XCTAssertTrue(harness.model.setLongRecordingModeEnabled(true))
    await harness.model.flushPendingPersistenceWrites()

    XCTAssertEqual(harness.model.settings.language, .simplifiedChinese)
    XCTAssertTrue(harness.model.settings.systemClipboardCaptureEnabled)
    XCTAssertEqual(harness.model.settings.preferredSpeechEngine, .local)
    XCTAssertTrue(harness.model.settings.longRecordingModeEnabled)
    let activity = await store.activitySnapshot()
    XCTAssertEqual(activity.storage[.interfaceLanguage], AppLanguage.simplifiedChinese.rawValue)
    XCTAssertEqual(activity.storage[.systemClipboardCaptureEnabled], "true")
    XCTAssertEqual(activity.storage[.longRecordingModeEnabled], "true")
    XCTAssertEqual(activity.setCounts[.interfaceLanguage], 1)
    XCTAssertEqual(activity.setCounts[.systemClipboardCaptureEnabled], 1)
    XCTAssertEqual(activity.setCounts[.longRecordingModeEnabled], 1)
  }

  func testProductionScalarCommandsRejectAfterApplicationShutdown() async {
    let store = UITestSettingsStore(storage: [.languageModelRolesMigrated: "true"])
    let harness = makeHarness(
      settingsStore: store,
      settingsWriteDebounceDuration: .zero
    )
    await waitUntil { !harness.model.settings.isLoading }
    let initialLanguage = harness.model.settings.language
    let initialClipboardCaptureEnabled = harness.model.settings.systemClipboardCaptureEnabled
    let initialEngine = harness.model.settings.preferredSpeechEngine
    let initialLongRecordingMode = harness.model.settings.longRecordingModeEnabled

    await harness.model.stopSettingsReadTasksForApplicationShutdown()

    XCTAssertFalse(
      harness.model.setInterfaceLanguage(
        initialLanguage == .english ? .simplifiedChinese : .english
      )
    )
    XCTAssertFalse(
      harness.model.setSystemClipboardCaptureEnabled(!initialClipboardCaptureEnabled)
    )
    XCTAssertFalse(
      harness.model.setPreferredSpeechEngine(.local)
    )
    XCTAssertFalse(
      harness.model.setLongRecordingModeEnabled(!initialLongRecordingMode)
    )
    await harness.model.flushPendingPersistenceWrites()

    XCTAssertEqual(harness.model.settings.language, initialLanguage)
    XCTAssertEqual(harness.model.settings.systemClipboardCaptureEnabled, initialClipboardCaptureEnabled)
    XCTAssertEqual(harness.model.settings.preferredSpeechEngine, initialEngine)
    XCTAssertEqual(harness.model.settings.longRecordingModeEnabled, initialLongRecordingMode)
    let activity = await store.activitySnapshot()
    XCTAssertTrue(activity.setCounts.isEmpty)
    XCTAssertTrue(activity.removeCounts.isEmpty)
  }

  func testLocalSpeechSettingsSourceFailsClosedAndRecoversWithScalarDomain() async throws {
    let store = UITestSettingsStore(
      storage: [.localSpeechModel: "qwen3-asr-1.7b-mlx-8bit"],
      unavailableKeys: [.localSpeechModel]
    )
    let source = LocalSpeechSettingsSource()
    let harness = makeHarness(
      settingsStore: store,
      localSpeechSettingsSource: source
    )
    await waitUntil { !harness.model.settings.isLoading }

    XCTAssertThrowsError(try source.currentSettings()) { error in
      XCTAssertEqual(error as? LocalSpeechSettingsSourceError, .unavailable)
    }

    await store.setUnavailableKeys([])
    harness.model.retryUnavailableScalarSettings(in: .localSpeech)
    await waitUntil {
      !harness.model.settings.isRetryingUnavailableScalarSettings(in: .localSpeech)
    }

    XCTAssertFalse(harness.model.settings.hasUnavailableScalarSettings(in: .localSpeech))
    XCTAssertEqual(try source.currentSettings().model, "qwen3-asr-1.7b-mlx-8bit")
  }

  func testLocalSpeechNewNamespaceWinsLegacyConflictWithoutMigrationWrite() async {
    let store = UITestSettingsStore(
      storage: [
        .languageModelRolesMigrated: "true",
        .localSpeechModel: "qwen3-asr-1.7b-mlx-8bit",
        .legacyWhisperKitModel: "legacy-model",
        .localSpeechPrewarm: "false",
        .legacyWhisperKitPrewarm: "true",
      ]
    )
    let harness = makeHarness(settingsStore: store)

    await waitUntil { !harness.model.settings.isLoading }

    XCTAssertEqual(harness.model.settings.localSpeechModel, "qwen3-asr-1.7b-mlx-8bit")
    XCTAssertFalse(harness.model.settings.localSpeechPrewarm)
    let activity = await store.activitySnapshot()
    XCTAssertTrue(activity.atomicSnapshots.isEmpty)
    XCTAssertNil(activity.setCounts[.legacyWhisperKitModel])
    XCTAssertNil(activity.setCounts[.legacyWhisperKitPrewarm])
  }

  func testLocalSpeechLegacyNamespaceFallsBackAndMigratesThroughNewKeyWriteOwners() async throws {
    let downloadedModels = "[\"legacy-model\"]"
    let store = UITestSettingsStore(
      storage: [
        .languageModelRolesMigrated: "true",
        .legacyWhisperKitModel: "legacy-model",
        .legacyWhisperKitDownloadedModels: downloadedModels,
        .legacyWhisperKitPrewarm: "true",
      ]
    )
    let harness = makeHarness(settingsStore: store)

    await waitUntil { !harness.model.settings.isLoading }
    await harness.model.flushPendingPersistenceWrites()

    XCTAssertEqual(harness.model.settings.localSpeechModel, "qwen3-asr-0.6b-mlx-8bit")
    XCTAssertTrue(harness.model.voice.downloadedLocalSpeechModels.isEmpty)
    XCTAssertTrue(harness.model.settings.localSpeechPrewarm)
    let activity = await store.activitySnapshot()
    XCTAssertEqual(activity.atomicWriteCount, 0)
    XCTAssertEqual(activity.storage[.localSpeechModel], "qwen3-asr-0.6b-mlx-8bit")
    XCTAssertEqual(activity.storage[.localSpeechDownloadedModels], downloadedModels)
    XCTAssertEqual(activity.storage[.localSpeechPrewarm], "true")
    XCTAssertEqual(activity.setCounts[.localSpeechModel], 1)
    XCTAssertEqual(activity.setCounts[.localSpeechDownloadedModels], 1)
    XCTAssertEqual(activity.setCounts[.localSpeechPrewarm], 1)
    XCTAssertNil(activity.setCounts[.legacyWhisperKitModel])
    XCTAssertNil(activity.setCounts[.legacyWhisperKitDownloadedModels])
    XCTAssertNil(activity.setCounts[.legacyWhisperKitPrewarm])
  }

  func testPrewarmChangedDuringInitialReadWinsOverLegacyNamespaceMigration() async {
    let store = UITestSettingsStore(
      storage: [.legacyWhisperKitPrewarm: "false"],
      suspendBatchReads: true
    )
    let harness = makeHarness(
      settingsStore: store,
      settingsWriteDebounceDuration: .zero
    )
    await store.waitUntilBatchReadIsSuspended()

    harness.model.applyLocalSpeechPrewarm(true)
    await harness.model.flushPendingPersistenceWrites()
    await store.resumeBatchRead()
    await waitUntil { !harness.model.settings.isLoading }
    await harness.model.flushPendingPersistenceWrites()

    XCTAssertTrue(harness.model.settings.localSpeechPrewarm)
    let activity = await store.activitySnapshot()
    XCTAssertEqual(activity.storage[.localSpeechPrewarm], "true")
    XCTAssertEqual(activity.setCounts[.localSpeechPrewarm], 1)
    XCTAssertNil(activity.setCounts[.legacyWhisperKitPrewarm])
  }

  func testUnreadableNewLocalSpeechSettingDoesNotFallBackToLegacyValue() async {
    let store = UITestSettingsStore(
      storage: [
        .languageModelRolesMigrated: "true",
        .localSpeechModel: "protected-new-model",
        .legacyWhisperKitModel: "legacy-model",
      ],
      unavailableKeys: [.localSpeechModel]
    )
    let harness = makeHarness(settingsStore: store)

    await waitUntil { !harness.model.settings.isLoading }

    XCTAssertTrue(harness.model.settings.hasUnavailableScalarSettings(in: .localSpeech))
    let activity = await store.activitySnapshot()
    XCTAssertTrue(activity.atomicSnapshots.isEmpty)
    XCTAssertEqual(activity.storage[.localSpeechModel], "protected-new-model")
  }

  func testReadableNewLocalSpeechSettingIgnoresUnreadableLegacyValue() async {
    let store = UITestSettingsStore(
      storage: [.languageModelRolesMigrated: "true", .localSpeechModel: "qwen3-asr-1.7b-mlx-8bit"],
      unavailableKeys: [.legacyWhisperKitModel]
    )
    let harness = makeHarness(settingsStore: store)

    await waitUntil { !harness.model.settings.isLoading }

    XCTAssertFalse(harness.model.settings.hasUnavailableScalarSettings(in: .localSpeech))
    XCTAssertEqual(harness.model.settings.localSpeechModel, "qwen3-asr-1.7b-mlx-8bit")
    let activity = await store.activitySnapshot()
    XCTAssertTrue(activity.atomicSnapshots.isEmpty)
  }

  func testRetiredCloudSpeechPreferenceMigratesToLocalOnInitialLoadAndRecovery() async {
    for initiallyUnavailable in [false, true] {
      let store = UITestSettingsStore(
        storage: [.preferredSpeechEngine: "cloud"],
        unavailableKeys: initiallyUnavailable ? [.preferredSpeechEngine] : []
      )
      let harness = makeHarness(settingsStore: store, settingsWriteDebounceDuration: .zero)
      await harness.model.waitForInitialVoiceConfiguration()

      if initiallyUnavailable {
        XCTAssertTrue(harness.model.settings.hasUnavailableScalarSettings(in: .speechRoute))
        await store.setUnavailableKeys([])
        harness.model.retryUnavailableScalarSettings(in: .speechRoute)
        await waitUntil { !harness.model.settings.isRetryingUnavailableScalarSettings(in: .speechRoute) }
      }
      await harness.model.flushPendingPersistenceWrites()

      XCTAssertFalse(harness.model.settings.hasUnavailableScalarSettings(in: .speechRoute))
      XCTAssertEqual(harness.model.settings.preferredSpeechEngine, .local)
      XCTAssertEqual(harness.model.defaultWorkflowDraft().recognizer, .localSpeech)
      let activity = await store.activitySnapshot()
      XCTAssertEqual(activity.storage[.preferredSpeechEngine], PreferredSpeechEngine.local.rawValue)
      XCTAssertEqual(activity.setCounts[.preferredSpeechEngine], 1)
    }
  }

  func testLocalSpeechRecoveryMigratesRetiredModelToTrustedDefault() async throws {
    let defaultModel = "qwen3-asr-0.6b-int8"
    let store = UITestSettingsStore(
      storage: [.localSpeechModel: "breeze-asr-25"],
      unavailableKeys: [.localSpeechModel]
    )
    let source = LocalSpeechSettingsSource()
    let models = trustedLocalSpeechModels(defaultModel: defaultModel)
    let harness = makeHarness(
      settingsStore: store,
      localSpeechSettingsSource: source,
      settingsWriteDebounceDuration: .zero,
      trustedLocalSpeechModels: models,
      defaultLocalSpeechModelIdentifier: defaultModel
    )
    await waitUntil { !harness.model.settings.isLoading }

    await store.setUnavailableKeys([])
    harness.model.retryUnavailableScalarSettings(in: .localSpeech)
    await waitUntil {
      !harness.model.settings.isRetryingUnavailableScalarSettings(in: .localSpeech)
        && !harness.model.settings.hasUnavailableScalarSettings(in: .localSpeech)
    }
    await harness.model.flushPendingPersistenceWrites()

    XCTAssertEqual(harness.model.settings.localSpeechModel, defaultModel)
    XCTAssertEqual(try source.currentSettings().model, defaultModel)
    let activity = await store.activitySnapshot()
    XCTAssertEqual(activity.storage[.localSpeechModel], defaultModel)
    XCTAssertEqual(activity.setCounts[.localSpeechModel], 1)
  }

  func testLocalSpeechRecoveryPreservesSelectionChangedDuringRead() async throws {
    let defaultModel = "qwen3-asr-0.6b-int8"
    let selectedModel = "sense-voice-small-int8"
    let store = UITestSettingsStore(
      storage: [.legacyWhisperKitModel: "breeze-asr-25"],
      unavailableKeys: [.localSpeechModel]
    )
    let source = LocalSpeechSettingsSource()
    let models = trustedLocalSpeechModels(defaultModel: defaultModel)
    let harness = makeHarness(
      settingsStore: store,
      localSpeechSettingsSource: source,
      settingsWriteDebounceDuration: .zero,
      trustedLocalSpeechModels: models,
      defaultLocalSpeechModelIdentifier: defaultModel
    )
    await waitUntil { !harness.model.settings.isLoading }

    await store.setUnavailableKeys([])
    await store.suspendNextBatchRead()
    harness.model.retryUnavailableScalarSettings(in: .localSpeech)
    await store.waitUntilBatchReadIsSuspended()
    harness.model.applyLocalSpeechModel(selectedModel)
    await store.resumeBatchRead()
    await waitUntil {
      !harness.model.settings.isRetryingUnavailableScalarSettings(in: .localSpeech)
        && !harness.model.settings.hasUnavailableScalarSettings(in: .localSpeech)
    }
    await harness.model.flushPendingPersistenceWrites()

    XCTAssertEqual(harness.model.settings.localSpeechModel, selectedModel)
    XCTAssertEqual(try source.currentSettings().model, selectedModel)
    let activity = await store.activitySnapshot()
    XCTAssertEqual(activity.storage[.localSpeechModel], selectedModel)
    XCTAssertEqual(activity.setCounts[.localSpeechModel], 1)
  }

  func testOpenAISettingsPersistCustomEndpointModelAndCredentialInCorrectStores() async {
    let store = UITestSettingsStore(
      storage: [
        .openAIBaseURL: "https://gateway.example.com/openai/v1",
        .openAIModel: "vendor/custom-model",
      ]
    )
    let credentials = UITestSecureCredentialStore(
      storage: [.openAIAPIKey: "stored-openai-key"]
    )
    let harness = makeHarness(
      settingsStore: store,
      credentialStore: credentials,
      settingsWriteDebounceDuration: .zero
    )
    await waitUntil { !harness.model.settings.isLoading }

    XCTAssertEqual(harness.model.settings.openAIAPIKey, "stored-openai-key")
    XCTAssertEqual(harness.model.settings.openAIBaseURL, "https://gateway.example.com/openai/v1")
    XCTAssertEqual(harness.model.settings.openAIModel, "vendor/custom-model")
    XCTAssertEqual(harness.model.settings.openAICredentialAvailability, .available)

    harness.model.applyOpenAIAPIKey("replacement-openai-key")
    harness.model.applyOpenAIBaseURL("http://localhost:11434/v1")
    harness.model.applyOpenAIModel("local-model")
    await harness.model.flushPendingPersistenceWrites()
    await waitUntil { harness.model.settings.openAICredentialAvailability == .available }

    let settingsActivity = await store.activitySnapshot()
    XCTAssertEqual(settingsActivity.storage[.openAIBaseURL], "http://localhost:11434/v1")
    XCTAssertEqual(settingsActivity.storage[.openAIModel], "local-model")
    XCTAssertNil(settingsActivity.storage[.openAIAPIKey])
    let credentialActivity = await credentials.activitySnapshot()
    XCTAssertEqual(credentialActivity.storage[.openAIAPIKey], "replacement-openai-key")
  }

  func testOpenAIVerificationUsesCurrentVerifiedSettingsAndRejectsInvalidURL() async {
    let probe = OpenAIVerificationProbe()
    let store = UITestSettingsStore(
      storage: [
        .openAIBaseURL: "https://api.openai.com/v1",
        .openAIModel: "gpt-5.6-luna",
      ]
    )
    let credentials = UITestSecureCredentialStore(
      storage: [.openAIAPIKey: "verification-key"]
    )
    let harness = makeHarness(
      settingsStore: store,
      credentialStore: credentials,
      verifyOpenAIConfigurationAction: { settings in
        await probe.record(settings)
      }
    )
    await waitUntil {
      !harness.model.settings.isLoading
        && harness.model.settings.openAICredentialAvailability == .available
    }

    harness.model.settings.verifyOpenAIConfiguration()
    await waitUntil {
      harness.model.settings.openAIConfigurationVerificationState == .verified
    }

    let settings = await probe.lastSettings()
    XCTAssertEqual(
      settings,
      OpenAISettings(
        apiKey: "verification-key",
        baseURL: "https://api.openai.com/v1",
        model: "gpt-5.6-luna"
      )
    )

    harness.model.applyOpenAIBaseURL("http://public.example.com/v1")
    XCTAssertFalse(harness.model.settings.canVerifyOpenAIConfiguration)
  }

  func testOpenAIVerificationPreservesSafeFailureCategoryUntilSettingsChange() async {
    let store = UITestSettingsStore(
      storage: [
        .openAIBaseURL: "https://api.openai.com/v1",
        .openAIModel: "gpt-5.6-luna",
      ]
    )
    let credentials = UITestSecureCredentialStore(
      storage: [.openAIAPIKey: "verification-key"]
    )
    let harness = makeHarness(
      settingsStore: store,
      credentialStore: credentials,
      verifyOpenAIConfigurationAction: { _ in
        throw UITestOpenAIVerificationError(failure: .configurationInvalid)
      }
    )
    await waitUntil {
      !harness.model.settings.isLoading
        && harness.model.settings.openAICredentialAvailability == .available
    }

    harness.model.settings.verifyOpenAIConfiguration()
    await waitUntil {
      harness.model.settings.openAIConfigurationVerificationState == .failed
    }

    XCTAssertEqual(harness.model.settings.openAIVerificationFailure, .configurationInvalid)

    harness.model.applyOpenAIModel("available-model")

    XCTAssertEqual(harness.model.settings.openAIConfigurationVerificationState, .idle)
    XCTAssertNil(harness.model.settings.openAIVerificationFailure)
  }

  private func trustedLocalSpeechModels(
    defaultModel: String
  ) -> [LocalSpeechModelDescriptor] {
    [
      LocalSpeechModelDescriptor(
        id: defaultModel,
        englishName: "Qwen3-ASR 0.6B INT8",
        simplifiedChineseName: "Qwen3-ASR 0.6B INT8"
      ),
      LocalSpeechModelDescriptor(
        id: "sense-voice-small-int8",
        englishName: "SenseVoiceSmall INT8",
        simplifiedChineseName: "SenseVoiceSmall INT8"
      ),
    ]
  }

  func testSecureStoreWithoutSettingsStoreKeepsAllStoredDomainsUnavailable() async {
    let credentials = UITestSecureCredentialStore(
      storage: [.openAIAPIKey: "keychain-only-key"]
    )
    let whisperWorkflow = providerWorkflow(
      name: "Local",
      recognizerID: AppModel.localSpeechRecognizerID
    )
    let harness = makeHarness(
      workflow: whisperWorkflow,
      settingsStore: nil,
      usesEphemeralSettingsStoreWhenNil: false,
      credentialStore: credentials
    )
    await waitUntil { !harness.model.settings.isLoading }

    XCTAssertEqual(harness.model.settings.unavailableScalarSettingKeys, AppModel.scalarSettingsKeys)
    XCTAssertEqual(harness.model.workflowLibrary.workflowLibraryAvailability, .unavailable)
    XCTAssertEqual(harness.model.voice.downloadedLocalSpeechModelsAvailability, .unavailable)
    XCTAssertEqual(harness.model.vocabulary.availability, .unavailable)
    XCTAssertEqual(harness.model.settings.openAIAPIKey, "keychain-only-key")
    XCTAssertEqual(harness.model.settings.openAICredentialAvailability, .inaccessible)

    // Local speech uses the process-wide session source rather than
    // forcing a durable write before every run. The source remains typed
    // unavailable, so shared runtime preflight still blocks capture.
    XCTAssertThrowsError(try harness.model.localSpeechSettingsSource.currentSettings()) {
      XCTAssertEqual($0 as? LocalSpeechSettingsSourceError, .unavailable)
    }
  }

  func testUnavailableWarningsAreFixedAndBilingual() {
    XCTAssertEqual(
      ScalarSettingsDomain.interface.unavailableWarning(language: .english),
      "Some saved interface settings could not be read. These controls are locked to preserve the original stored values."
    )
    XCTAssertEqual(
      ScalarSettingsDomain.speechRoute.unavailableWarning(language: .simplifiedChinese),
      "部分已保存的语音路由设置无法读取。相关控件已锁定，以保留原始存储值。"
    )
    XCTAssertEqual(
      ScalarSettingsDomain.input.unavailableWarning(language: .simplifiedChinese),
      "部分已保存的输入设置无法读取。相关控件已锁定，以保留原始存储值。"
    )
    XCTAssertEqual(
      ScalarSettingsDomain.launcher.unavailableWarning(language: .simplifiedChinese),
      "部分已保存的启动器设置无法读取。相关控件已锁定，以保留原始存储值。"
    )
  }

  private func providerWorkflow(
    name: String,
    recognizerID: String
  ) -> WorkflowDefinition {
    WorkflowDefinition(
      name: name,
      trigger: .manual,
      plan: makeTestAudioPlan(recognizerID: recognizerID, actions: [OutputActionReference(id: "system-clipboard.copy")]),
      ui: WorkflowUIConfig(symbolName: "waveform", accentColorName: "blue")
    )
  }

  private func waitUntil(
    _ condition: @escaping @MainActor () -> Bool,
    file: StaticString = #filePath,
    line: UInt = #line
  ) async {
    for _ in 0..<200 {
      if condition() { return }
      try? await Task.sleep(for: .milliseconds(5))
    }
    XCTFail("Timed out waiting for scalar settings state.", file: file, line: line)
  }
}

private struct UITestOpenAIVerificationError: OpenAIVerificationFailureProviding {
  let failure: OpenAIVerificationFailure

  var openAIVerificationFailure: OpenAIVerificationFailure { failure }
}

private actor OpenAIVerificationProbe {
  private var settings: OpenAISettings?

  func record(_ settings: OpenAISettings) {
    self.settings = settings
  }

  func lastSettings() -> OpenAISettings? {
    settings
  }
}
