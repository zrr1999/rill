import Foundation
import RillCore
import RillWorkflows
import RillRecords
import RillKnowledge

private enum WorkflowExecutionSupportIssue: Equatable {
  case wrongExecutionSurface
  case invalidConfiguration
  case plannedCapabilityUnavailable
  case missingProductionTransformer
  case unregisteredOutputAction(String)
  case openAIUnavailable(OpenAICredentialAvailability)
  case openAIConfigurationInvalid
  case openAIVerificationFailed(OpenAIVerificationFailure?)
  case microphonePermissionRequired
  case wakeWordModelNotReady
  case privacySettingsUnavailable
  case localSpeechUnavailable(LocalSpeechAvailability)
}

private enum WorkflowOperationFailureStage {
  case workflowStart
  case audioCaptureStart
  case audioTranscription
  case recordReplay

  var presentation: LocalizedStringResource {
    switch self {
    case .workflowStart:
      L10n.resource("AppModel.WorkflowActions.Workflow.could.not.start.Review.Privacy.and.provider.settings.then.retry")
    case .audioCaptureStart:
      L10n.resource("AppModel.WorkflowActions.Workflow.recording.could.not.start.Check.microphone.access.and.provider.settings.then")
    case .audioTranscription:
      L10n.resource("AppModel.WorkflowActions.The.recorded.workflow.could.not.be.transcribed.Check.provider.settings.then.retry")
    case .recordReplay:
      L10n.resource("AppModel.WorkflowActions.The.record.could.not.be.replayed.Review.Privacy.and.workflow.settings.then")
    }
  }
}

extension AppModel {
  public func stopInteractiveWorkflowRunsForApplicationShutdown() async {
    beginApplicationShutdown()
    let task = self.voice.pendingInteractiveWorkflowTask
    task?.cancel()
    await task?.value
    self.voice.pendingInteractiveWorkflowTask = nil
    let audioTasks = Array(self.voice.workflowAudioActionTasks.values)
    for audioTask in audioTasks {
      audioTask.cancel()
    }
    for audioTask in audioTasks {
      await audioTask.value
    }
    self.voice.workflowAudioActionTasks.removeAll()
    self.voice.isRunning = false
    self.voice.workflowAudioRunState = .idle
    voice.workflowAudioCaptureRunID = nil
  }

  /// Waits for the interactive workflow accepted before this call to finish.
  ///
  /// Unlike the application-shutdown drain, this does not cancel the run or
  /// mutate presentation state. It is a deterministic completion boundary for
  /// callers that need to observe the result of an explicitly launched run.
  public func waitForInteractiveWorkflowRun() async {
    while let task = self.voice.pendingInteractiveWorkflowTask {
      await task.value
    }
  }

  /// Waits for accepted start/finish actions for an interactive captured-audio
  /// workflow without changing the run state.
  public func waitForWorkflowAudioActions() async {
    while !self.voice.workflowAudioActionTasks.isEmpty {
      let tasks = Array(self.voice.workflowAudioActionTasks.values)
      for task in tasks {
        await task.value
      }
    }
  }

  private func workflowLibraryIsReadyForMutation(reportingToEditor: Bool) -> Bool {
    guard !self.settings.isLoading else {
      let message: (AppLanguage) -> String? = { L10n.runText(.workflowLibraryLoading, language: $0) }
      if reportingToEditor {
        self.workflowLibrary.workflowEditorErrorPresentation = message
      } else {
        self.workflowLibrary.workflowLibraryErrorPresentation = message
      }
      return false
    }
    guard isWorkflowLibraryAvailable else {
      refreshUnavailableStoredSettingsDomainErrors()
      let message =
        self.workflowLibrary.workflowLibraryErrorPresentation
        ?? { L10n.runText(.workflowLibraryUnavailable, language: $0) }
      if reportingToEditor {
        self.workflowLibrary.workflowEditorErrorPresentation = message
      } else {
        self.workflowLibrary.workflowLibraryErrorPresentation = message
      }
      return false
    }
    return true
  }

  public func isWorkflowEnabled(_ workflow: WorkflowDefinition) -> Bool {
    workflowLibrary.isWorkflowEnabled(workflow)
  }

  public func setWorkflowEnabled(_ isEnabled: Bool, for workflowID: UUID) {
    guard !hasBegunApplicationShutdown, !self.workflowLibrary.isUpdatingWorkflowEnabledStates else { return }
    guard workflowLibraryIsReadyForMutation(reportingToEditor: false) else { return }
    guard let workflow = self.workflowLibrary.workflows.first(where: { $0.id == workflowID }) else { return }

    if isEnabled, let activationIssue = workflowExecutionSupportIssue(for: workflow) {
      self.workflowLibrary.workflowLibraryErrorPresentation = { [weak self] language in
        guard let self else { return nil }
        return self.workflowEnableError(for: activationIssue).string(for: language)
      }
      return
    }

    if isEnabled {
      let conflicts = conflictingEnabledWorkflowsForActivation(of: workflow)
      guard conflicts.isEmpty else {
        self.workflowLibrary.workflowLibraryErrorPresentation = { language in
          return L10n.workflowEnableConflict(
            trigger: workflow.trigger,
            names: conflicts.map { L10n.workflowName($0.presentation, language: language) },
            language: language
          )
        }
        return
      }
    }

    self.workflowLibrary.hasModifiedWorkflowLibrary = true
    var changes = [workflowID: isEnabled]
    if isEnabled, let exclusiveGroup = workflow.exclusiveGroupIdentifier {
      for candidate in self.workflowLibrary.workflows
      where
        candidate.id != workflowID && candidate.exclusiveGroupIdentifier == exclusiveGroup
      {
        changes[candidate.id] = false
      }
    }
    self.workflowLibrary.workflowLibraryErrorPresentation = nil
    if persistWorkflowFileEnabledStates(changes) { return }
    self.workflowLibrary.workflowLibraryErrorPresentation = { language in L10n.resource("run.workflowLibraryUnavailable").string(for: language) }
  }

  func persistWorkflowFileEnabledStates(_ changes: [UUID: Bool]) -> Bool {
    guard let workflowFileStore else { return false }
    let records = self.workflowLibrary.workflows.compactMap { workflow -> (WorkflowDefinition, Bool, URL?, String?)? in
      guard let enabled = changes[workflow.id] else { return nil }
      var declaration = workflow
      declaration.name = localizedWorkflowName(for: workflow)
      declaration.titleKey = nil
      declaration.properties.isBuiltin = false
      return (
        declaration,
        enabled,
        self.workflowLibrary.workflowFileURLsByID[workflow.id],
        self.workflowLibrary.workflowFileSourcesByID[workflow.id]
      )
    }
    guard !records.isEmpty else { return false }

    self.workflowLibrary.isUpdatingWorkflowEnabledStates = true
    let task = Task { @MainActor [weak self] in
      guard let self else { return }
      defer { self.workflowLibrary.isUpdatingWorkflowEnabledStates = false }
      // Persist deactivations first so a reload cannot enable both Fn workflows.
      for (workflow, isEnabled, existingURL, source) in records.sorted(by: { !$0.1 && $1.1 }) {
        do {
          let record = try await workflowFileStore.saveDocument(
            WorkflowDocument(workflow: workflow, isEnabled: isEnabled),
            replacing: existingURL,
            expected: source.map(WorkflowFileExpectation.source) ?? .missing
          )
          self.workflowLibrary.workflowFileURLsByID[workflow.id] = record.fileURL
          self.workflowLibrary.workflowFileSourcesByID[workflow.id] = record.source
        } catch {
          await self.reloadWorkflowFiles()
          self.workflowLibrary.workflowLibraryErrorPresentation = { language in
            return String(
              format: L10n.runText(.workflowTOMLStateSaveFailedFormat, language: language),
              L10n.workflowFileFailureDetail(error, language: language)
            )
          }
          return
        }
      }
      // Commit built-in selection only after every file change has succeeded.
      self.workflowLibrary.workflowEnabledStates.merge(changes) { _, new in new }
      await self.reloadWorkflowFiles()
    }
    persistenceWrites.track(task)
    return true
  }

  public func enabledWorkflows(for trigger: TriggerBinding) -> [WorkflowDefinition] {
    self.workflowLibrary.workflows
      .filter { workflow in
        workflow.trigger == trigger
          && isWorkflowEnabled(workflow)
          && isWorkflowExecutionSupported(workflow)
          && (self.workflowLibrary.workflowConflictIDsByWorkflowID[workflow.id]?.isEmpty ?? true)
      }
  }

  public func executionWorkflows(for trigger: TriggerBinding) -> [WorkflowDefinition] {
    enabledWorkflows(for: trigger).compactMap { resolvedWorkflowForExecution($0, trigger: trigger) }
  }

  /// Keep passive workflow queries silent. Only a recording request needs
  /// the reason the configured shortcut could not yield an execution plan.
  public func recordingWorkflows(microphone: PermissionState) throws(RecordingStartFailure) -> [WorkflowDefinition] {
    let resolved = executionWorkflows(for: .hotkey)
    if !resolved.isEmpty {
      guard microphone == .granted else { throw .microphonePermissionRequired }
      return resolved
    }

    let bindings = workflowLibrary.workflows.filter { $0.trigger == .hotkey }
    guard let workflow = bindings.first(where: { isWorkflowEnabled($0) }) else {
      if bindings.contains(where: { workflowLibrary.invalidWorkflowFileIDs.contains($0.id) }) {
        throw .workflowUnavailable
      }
      throw .noWorkflow
    }
    guard conflictingWorkflows(for: workflow).isEmpty else { throw .conflictingWorkflows }
    switch workflowExecutionSupportIssue(for: workflow, includeRuntimeAvailability: true) {
    case .openAIUnavailable(.missing): throw .missingAPIKey
    case .openAIUnavailable(.loading), .openAIUnavailable(.saving): throw .pendingAPIKey
    case .openAIUnavailable(.inaccessible): throw .inaccessibleAPIKey
    case .openAIUnavailable(.available), .openAIConfigurationInvalid: throw .invalidLanguageModel
    case .openAIVerificationFailed: throw .verificationFailed
    case .privacySettingsUnavailable: throw .privacySettingsUnavailable
    case .localSpeechUnavailable: throw .localSpeechUnavailable
    default: throw .workflowUnavailable
    }
  }

  public func conflictingWorkflows(for workflow: WorkflowDefinition) -> [WorkflowDefinition] {
    guard
      triggerRequiresExclusiveBinding(workflow.trigger),
      isWorkflowEnabled(workflow),
      let conflictWorkflowIDs = self.workflowLibrary.workflowConflictIDsByWorkflowID[workflow.id]
    else {
      return []
    }

    return self.workflowLibrary.workflows.filter { candidate in
      candidate.id != workflow.id && conflictWorkflowIDs.contains(candidate.id)
    }
  }

  public var workflowSelectableLocalSpeechModels: [String] {
    trustedLocalSpeechModels.map(\.id).filter(self.settings.enabledSpeechModelIDs.contains)
  }

  public func isLocalSpeechModelDownloaded(_ modelIdentifier: String) -> Bool {
    self.voice.downloadedLocalSpeechModels.contains(modelIdentifier)
  }

  public func localSpeechModelDisplayName(
    _ modelIdentifier: String,
    includeStatus: Bool = false
  ) -> String {
    let baseName: String
    if let descriptor = trustedLocalSpeechModels.first(where: { $0.id == modelIdentifier }) {
      baseName =
        self.settings.language == .english
        ? descriptor.englishName
        : descriptor.simplifiedChineseName
    } else {
      baseName = modelIdentifier
    }
    guard includeStatus, trustedLocalSpeechModels.isEmpty else { return baseName }
    let status =
      isLocalSpeechModelDownloaded(modelIdentifier)
      ? L10n.text(.localSpeechDownloaded, language: self.settings.language)
      : L10n.text(.localSpeechNotDownloaded, language: self.settings.language)
    return "\(baseName) · \(status)"
  }

  public func useDownloadedLocalSpeechModel(_ modelIdentifier: String) {
    guard areDownloadedLocalSpeechModelsAvailable else {
      refreshUnavailableStoredSettingsDomainErrors()
      return
    }
    self.workflowLibrary.workflowLibraryErrorPresentation = nil
    selectTrustedLocalSpeechModel(modelIdentifier)
  }

  public var selectedTrustedLocalSpeechModelIdentifier: String {
    if trustedLocalSpeechModels.contains(where: { $0.id == self.settings.localSpeechModel }) {
      return self.settings.localSpeechModel
    }
    return defaultLocalSpeechModelIdentifier ?? ""
  }

  public var recommendedLocalSpeechModelIdentifier: String? {
    let fittingModels = trustedLocalSpeechModels.filter {
      $0.recommendedSystemMemoryGiB <= localSpeechPhysicalMemoryGiB
    }
    if let recommended = fittingModels.max(by: {
      if $0.hardwareRecommendationPriority == $1.hardwareRecommendationPriority {
        return $0.recommendedSystemMemoryGiB < $1.recommendedSystemMemoryGiB
      }
      return $0.hardwareRecommendationPriority < $1.hardwareRecommendationPriority
    }) {
      return recommended.id
    }
    return nil
  }

  public func localSpeechModelHardwareDescription(
    _ descriptor: LocalSpeechModelDescriptor
  ) -> String {
    let category: String =
      switch descriptor.category {
      case .intelligent: L10n.resource("AppModel.WorkflowActions.Intelligent").string(for: self.settings.language)
      case .performance: L10n.resource("AppModel.WorkflowActions.Performance").string(for: self.settings.language)

      case .multilingual: L10n.resource("AppModel.WorkflowActions.Multilingual").string(for: self.settings.language)
      }
    let capacity: String
    if descriptor.parameterCountMillions >= 1_000 {
      let billions = Double(descriptor.parameterCountMillions) / 1_000
      capacity = billions.rounded() == billions ? "\(Int(billions))B" : "\(billions)B"
    } else {
      capacity = "\(descriptor.parameterCountMillions)M"
    }
    let profile = "\(category) · \(capacity) · \(descriptor.quantization.rawValue)"
    if descriptor.id == recommendedLocalSpeechModelIdentifier {
      return String(
        format: L10n.runText(.localSpeechHardwareRecommendedFormat, language: self.settings.language),
        localSpeechPhysicalMemoryGiB,
        profile
      )
    }
    if localSpeechPhysicalMemoryGiB < descriptor.minimumSystemMemoryGiB {
      return String(
        format: L10n.runText(.localSpeechHardwareMemoryRequiredFormat, language: self.settings.language),
        profile,
        descriptor.minimumSystemMemoryGiB
      )
    }
    return String(
      format: L10n.runText(.localSpeechHardwareMemoryRecommendedFormat, language: self.settings.language),
      profile,
      descriptor.recommendedSystemMemoryGiB
    )
  }

  public func selectRecommendedLocalSpeechModel() {
    guard let recommendedLocalSpeechModelIdentifier else { return }
    selectTrustedLocalSpeechModel(recommendedLocalSpeechModelIdentifier)
  }

  public func selectTrustedLocalSpeechModel(_ modelIdentifier: String) {
    guard trustedLocalSpeechModels.contains(where: { $0.id == modelIdentifier }) else {
      return
    }
    if self.settings.localSpeechModel != modelIdentifier {
      applyLocalSpeechModel(modelIdentifier)
    }
    guard !self.settings.isRestoringSettings else { return }
    if self.settings.isLoading {
      self.voice.shouldPrepareLocalSpeechModelAfterInitialSettingsLoad = true
      return
    }
    prepareLocalSpeechModel()
  }

  public func copyTextToClipboard(_ text: String) {
    writeClipboardTextAction(text)
  }

  public func copyHistoryFailure(_ record: WorkflowResultRecord) {
    guard let failureMessage = record.failureMessage else { return }
    let payload = [
      "workflow: \(L10n.workflowName(record.workflow, language: self.settings.language))",
      "timestamp: \(record.timestamp.formatted(date: .numeric, time: .standard))",
      "failure: \(failureMessage)",
    ].joined(separator: "\n")
    copyTextToClipboard(payload)
  }

  public func copyDiagnosticEvent(_ event: DiagnosticEvent) {
    let metadata = event.metadata
      .sorted { $0.key < $1.key }
      .map { "\($0.key)=\($0.value)" }
      .joined(separator: "\n")
    let payload = [
      "level: \(L10n.diagnosticLevel(event.level, language: .english))",
      "subsystem: \(L10n.subsystem(event.subsystem, language: .english))",
      "time: \(event.timestamp.formatted(date: .numeric, time: .standard))",
      "event: \(event.event)",
      "message: \(event.message)",
      metadata.isEmpty ? nil : "metadata:\n\(metadata)",
    ]
    .compactMap { $0 }
    .joined(separator: "\n")
    copyTextToClipboard(payload)
  }

  public func dictateToBuffer(_ input: BufferSpeechInput) {
    let title: WorkflowTitleKey = input.draftIntent == nil ? .bufferDictation : .bufferDraftDictation
    guard let id = workflowLibrary.builtInWorkflows.first(where: { $0.titleKey == title })?.id,
      let workflow = workflowLibrary.workflows.first(where: { $0.id == id && isWorkflowEnabled($0) })
    else {
      recordWorkspace.buffers.editor.reportRecordingFailure()
      return
    }
    runWorkflow(workflow, initiatedBy: .manual, bufferInput: input)
    if lastFailure != nil { recordWorkspace.buffers.editor.reportRecordingFailure() }
  }

  @discardableResult
  public func runWorkflow(_ workflow: WorkflowDefinition) -> Bool {
    runWorkflow(workflow, initiatedBy: .manual)
  }

  /// Reports admission; authorization and execution complete asynchronously.
  @discardableResult
  public func runWorkflow(_ workflow: WorkflowDefinition, initiatedBy binding: TriggerBinding, bufferInput: BufferSpeechInput? = nil) -> Bool {
    guard !hasBegunApplicationShutdown, !self.settings.isLoading else { return false }
    guard workflow.inputKind != .record else {
      lastFailureResource = L10n.resource("workflow.record-input.required")
      return false
    }
    if isRecordingWorkflowAudioRun(for: workflow) {
      finishCapturedAudioWorkflowRun(for: workflow)
      return true
    }

    guard !self.voice.isRunning else { return false }
    if let issue = workflowExecutionSupportIssue(
      for: workflow,
      includeRuntimeAvailability: true
    ) {
      lastFailureResource = workflowRunError(for: issue)
      return false
    }
    guard isWorkflowEnabled(workflow) else {
      lastFailureResource = L10n.resource("run.runWorkflowDisabledNotice")
      return false
    }
    if workflow.prefersAutomaticRecognizerSelection,
      settings.hasUnavailableScalarSettings(in: .speechRoute)
    {
      lastFailureResource = L10n.resource("run.speechRoutingSettingsUnavailable")
      return false
    }

    guard
      let workflowForExecution = resolvedWorkflowForExecution(
        workflow,
        trigger: binding
      )
    else {
      lastFailureResource = L10n.resource("run.workflowRoutingUnresolvable")
      return false
    }
    if requiresCapturedAudioForInteractiveRun(workflowForExecution) {
      startCapturedAudioWorkflowRun(for: workflowForExecution, initiatedBy: binding, draftInput: bufferInput?.draftIntent)
      return true
    }

    launchWorkflowRun(workflowForExecution, initiatedBy: binding)
    return true
  }

  func canTriggerWorkflow(_ workflow: WorkflowDefinition?) -> Bool {
    guard !hasBegunApplicationShutdown, !self.settings.isLoading else { return false }
    guard let workflow else { return false }
    guard workflow.inputKind != .record else { return false }
    guard isWorkflowEnabled(workflow) else { return false }
    guard
      !workflow.prefersAutomaticRecognizerSelection
        || !settings.hasUnavailableScalarSettings(in: .speechRoute)
    else {
      return false
    }
    guard isWorkflowExecutionSupported(workflow) else { return false }

    if isRecordingWorkflowAudioRun(for: workflow) {
      return true
    }

    return !self.voice.isRunning
  }

  func isWorkflowExecutionSupported(_ workflow: WorkflowDefinition) -> Bool {
    workflowExecutionSupportIssue(
      for: workflow,
      includeRuntimeAvailability: true
    ) == nil
  }

  private func workflowExecutionSupportIssue(
    for workflow: WorkflowDefinition,
    includeRuntimeAvailability: Bool = false
  ) -> WorkflowExecutionSupportIssue? {
    guard let workflow = try? workflowApplyingOutputState(workflow) else { return .invalidConfiguration }
    switch WorkflowExecutionPolicy.issue(for: workflow) {
    case .wrongExecutionSurface:
      return .wrongExecutionSurface
    case .invalidConfiguration:
      return .invalidConfiguration
    case .plannedCapabilityUnavailable:
      return .plannedCapabilityUnavailable
    case nil:
      break
    }
    if workflow.plan.process.allSteps.compactMap(\.postProcessStep).contains(where: {
      !Self.productionPostProcessStepKinds.contains($0.kind)
    }) {
      return .missingProductionTransformer
    }
    if let actionID = workflow.plan.output.actions.lazy
      .map(\.id)
      .first(where: { outputActionRegistry.action(for: $0) == nil })
    {
      return .unregisteredOutputAction(actionID)
    }
    if workflow.trigger == .wakeWord {
      guard permissionSnapshot.microphone == .granted else {
        return .microphonePermissionRequired
      }
      guard case .ready = self.voice.wakeWordResourceState else {
        return .wakeWordModelNotReady
      }
    }
    if workflow.plan.process.allSteps.contains(where: { !$0.optional && ($0.kind == .llmRewrite || $0.kind == .llmAnswer) }) {
      let availability = settings.credentialAvailability()
      guard availability == .available,
        !settings.hasUnavailableScalarSettings(in: .openAI)
      else {
        return .openAIUnavailable(availability)
      }
      guard (try? LanguageModelConfiguration(migrating: settings.languageModelSettings()).validate()) != nil else {
        return .openAIConfigurationInvalid
      }
      if settings.verificationState() == .failed {
        return .openAIVerificationFailed(settings.verificationFailure())
      }
      guard !settings.isLoadingPrivacySettings, settings.privacySettingsLoadError == nil else {
        return .privacySettingsUnavailable
      }
    }
    if includeRuntimeAvailability,
      !localSpeechTrustMaterialAvailable,
      workflowUsesCurrentLocalSpeechRoute(workflow)
    {
      return .localSpeechUnavailable(localSpeechAvailability)
    }
    return nil
  }

  func workflowEnablementError(for workflow: WorkflowDefinition) -> String? {
    workflowEnablementFailure(for: workflow)?.string(for: settings.language)
  }

  func workflowEnablementFailure(for workflow: WorkflowDefinition) -> LocalizedStringResource? {
    guard let issue = workflowExecutionSupportIssue(for: workflow) else { return nil }
    return workflowEnableError(for: issue)
  }

  private func workflowUsesCurrentLocalSpeechRoute(_ workflow: WorkflowDefinition) -> Bool {
    if workflow.prefersAutomaticRecognizerSelection {
      return self.settings.preferredSpeechEngine == .local
    }
    return workflow.plan.setup.speechRoute?.recognizerID == Self.localSpeechRecognizerID
      || workflow.plan.setup.speechRoute?.recognizerID == Self.sherpaOnnxRecognizerID
      || workflow.plan.setup.speechRoute?.recognizerID == Self.sherpaStreamingRecognizerID
  }

  private func workflowEnableError(
    for issue: WorkflowExecutionSupportIssue
  ) -> LocalizedStringResource {
    return switch issue {
    case .wrongExecutionSurface:
      L10n.resource("AppModel.WorkflowActions.Legacy.collection.event.workflows.remain.disabled.use.record.routes.for.production.delivery")
    case .invalidConfiguration:
      L10n.resource("AppModel.WorkflowActions.This.workflow.declares.an.invalid.event.type.and.remains.disabled")
    case .plannedCapabilityUnavailable:
      L10n.resource("AppModel.WorkflowActions.This.preset.is.planned.but.is.not.available.in.the.current.build")
    case .missingProductionTransformer:
      L10n.resource("AppModel.WorkflowActions.This.workflow.uses.a.text.step.that.has.no.production.transformer")
    case .unregisteredOutputAction(let actionID):
      L10n.resource(
        "AppModel.WorkflowActions.This.workflow.uses.an.output.action.that.is.unavailable.in.this.build",
        defaultValue: "This workflow uses an output action that is unavailable in this build: \(String(describing: actionID))."
      )
    case .openAIUnavailable(_):
      L10n.resource("AppModel.WorkflowActions.Add.an.LLM.Provider.API.key.in.Settings.before.enabling.this.workflow")
    case .openAIConfigurationInvalid:
      L10n.resource("AppModel.WorkflowActions.Enter.a.valid.OpenAI.compatible.endpoint.and.model.ID.before.enabling.this.workflow")
    case .openAIVerificationFailed:
      L10n.resource("AppModel.WorkflowActions.The.current.LLM.configuration.failed.verification.Fix.it.or.verify.it.again.before.enabling")
    case .microphonePermissionRequired:
      L10n.resource("AppModel.WorkflowActions.Grant.microphone.access.before.enabling.wake.word.listening")
    case .wakeWordModelNotReady:
      L10n.resource("AppModel.WorkflowActions.Prepare.the.selected.local.ASR.model.before.enabling.wake.word.listening")
    case .privacySettingsUnavailable:
      L10n.resource("AppModel.WorkflowActions.Cloud.privacy.settings.are.unavailable.Repair.them.before.enabling.this.assistant.workflow")
    case .localSpeechUnavailable(let availability): localSpeechWorkflowEnableError(availability)
    }
  }

  private func workflowRunError(
    for issue: WorkflowExecutionSupportIssue
  ) -> LocalizedStringResource {
    return switch issue {
    case .wrongExecutionSurface:
      L10n.resource("AppModel.WorkflowActions.This.legacy.clipboard.event.workflow.is.disabled.and.cannot.run")
    case .invalidConfiguration:
      L10n.resource("AppModel.WorkflowActions.This.workflow.cannot.run.because.its.event.type.is.invalid")
    case .plannedCapabilityUnavailable:
      L10n.resource("AppModel.WorkflowActions.This.planned.preset.cannot.run.in.the.current.build")
    case .missingProductionTransformer:
      L10n.resource("AppModel.WorkflowActions.This.workflow.cannot.run.because.a.production.text.transformer.is.missing")
    case .unregisteredOutputAction(let actionID):
      L10n.resource(
        "AppModel.WorkflowActions.This.workflow.cannot.run.because.no.production.output.action.is.registered.for",
        defaultValue: "This workflow cannot run because no production output action is registered for \(String(describing: actionID))."
      )
    case .openAIUnavailable(_):
      L10n.resource("AppModel.WorkflowActions.LLM.Provider.is.unavailable.Open.Settings.and.save.an.API.key")
    case .openAIConfigurationInvalid:
      L10n.resource("AppModel.WorkflowActions.The.OpenAI.compatible.endpoint.or.model.ID.is.invalid.Review.Speech.settings.and.retry")
    case .openAIVerificationFailed:
      L10n.resource("AppModel.WorkflowActions.The.current.LLM.configuration.failed.verification.Review.Speech.settings.and.retry")
    case .microphonePermissionRequired:
      L10n.resource("AppModel.WorkflowActions.Wake.word.listening.requires.microphone.access")
    case .wakeWordModelNotReady:
      L10n.resource("AppModel.WorkflowActions.Wake.word.listening.requires.the.selected.local.ASR.model.to.be.ready")
    case .privacySettingsUnavailable:
      L10n.resource("AppModel.WorkflowActions.Cloud.privacy.settings.are.unavailable.so.this.assistant.workflow.cannot.run")
    case .localSpeechUnavailable(let availability): localSpeechWorkflowRunError(availability)
    }
  }

  private func localSpeechWorkflowEnableError(
    _ availability: LocalSpeechAvailability
  ) -> LocalizedStringResource {
    return switch availability {
    case .architectureUnsupported:
      L10n.resource("AppModel.WorkflowActions.This.build.does.not.include.a.compatible.local.speech.worker.Enable.a.supported.local")
    case .trustMaterialUnavailable:
      L10n.resource("AppModel.WorkflowActions.This.build.has.no.reviewed.local.speech.model.Choose.Cloud.speech.before.enabling.this")
    case .available: L10n.resource("AppModel.WorkflowActions.Local.speech.is.currently.unavailable.for.this.workflow")
    }
  }

  private func localSpeechWorkflowRunError(
    _ availability: LocalSpeechAvailability
  ) -> LocalizedStringResource {
    return switch availability {
    case .architectureUnsupported:
      L10n.resource("AppModel.WorkflowActions.This.workflow.cannot.run.because.the.compatible.local.speech.worker.is.unavailable.Enable.a")
    case .trustMaterialUnavailable:
      L10n.resource("AppModel.WorkflowActions.This.workflow.cannot.run.because.this.build.has.no.reviewed.local.speech.model.Choose")
    case .available:
      L10n.resource("AppModel.WorkflowActions.This.workflow.cannot.run.because.local.speech.is.currently.unavailable")
    }
  }

  func workflowRunButtonTitle(for workflow: WorkflowDefinition?) -> String {
    guard let workflow else {
      return L10n.text(.runSelectedWorkflow, language: self.settings.language)
    }

    if let audioRunTitle = workflowAudioRunTitle(for: workflow) {
      return audioRunTitle
    }

    if self.voice.isRunning {
      return L10n.text(.running, language: self.settings.language)
    }

    if requiresCapturedAudioForInteractiveRun(workflow) {
      return L10n.text(.workflowRecordAndRun, language: self.settings.language)
    }

    return L10n.text(.runSelectedWorkflow, language: self.settings.language)
  }

  func workflowMenuButtonTitle(for workflow: WorkflowDefinition) -> String {
    let name = localizedWorkflowName(for: workflow)

    if let audioRunTitle = workflowAudioRunTitle(for: workflow) {
      return "\(name) · \(audioRunTitle)"
    }

    return name
  }

  private func workflowAudioRunTitle(for workflow: WorkflowDefinition) -> String? {
    if isPreparingWorkflowAudioRun(for: workflow) {
      return L10n.text(.workflowPreparingAudio, language: self.settings.language)
    }

    if isRecordingWorkflowAudioRun(for: workflow) {
      return L10n.text(.workflowStopAndTranscribe, language: self.settings.language)
    }

    if isTranscribingWorkflowAudioRun(for: workflow) {
      return L10n.text(.workflowTranscribing, language: self.settings.language)
    }

    return nil
  }

  func launchWorkflowRun(_ workflow: WorkflowDefinition, initiatedBy binding: TriggerBinding) {
    guard !hasBegunApplicationShutdown else { return }
    self.voice.isRunning = true
    lastFailureResource = nil

    self.voice.interactiveWorkflowTaskGeneration &+= 1
    let generation = self.voice.interactiveWorkflowTaskGeneration
    let task = Task { [weak self, sessionCoordinator, authorizeWorkflowRunAction] in
      guard let self else { return }
      defer { self.finishInteractiveWorkflowTask(generation: generation) }
      do {
        try Task.checkCancellation()
        let authorized = try await authorizeWorkflowRunAction(workflow)
        try Task.checkCancellation()
        await sessionCoordinator.run(
          triggerEvent: Self.makeInteractiveTriggerEvent(for: workflow, binding: binding),
          authorizedContext: authorized
        )
      } catch is CancellationError {
        self.voice.isRunning = false
      } catch {
        self.voice.isRunning = false
        let failure = L10n.modelServiceFailure(error) ?? WorkflowOperationFailureStage.workflowStart.presentation
        self.lastFailureResource = failure
      }
    }
    self.voice.pendingInteractiveWorkflowTask = task
  }

  func startCapturedAudioWorkflowRun(
    for workflow: WorkflowDefinition, initiatedBy binding: TriggerBinding, draftInput: BufferDraftInputIntent? = nil
  ) {
    self.voice.isRunning = true
    lastFailureResource = nil
    self.voice.workflowAudioRunState = .preparing(workflowID: workflow.id)

    let taskID = UUID()
    let task = Task { [weak self, startWorkflowAudioRunAction] in
      guard let self else { return }
      defer { self.finishWorkflowAudioActionTask(id: taskID) }
      do {
        try await startWorkflowAudioRunAction(workflow, binding, draftInput)
        await MainActor.run {
          guard self.isPreparingWorkflowAudioRun(for: workflow) else { return }
          self.voice.workflowAudioRunState = .recording(workflowID: workflow.id)
        }
      } catch is CancellationError {
        await MainActor.run {
          guard self.isPreparingWorkflowAudioRun(for: workflow) else { return }
          self.voice.isRunning = false
          self.voice.workflowAudioRunState = .idle
          self.voice.workflowAudioCaptureRunID = nil
        }
      } catch {
        await MainActor.run {
          guard self.isPreparingWorkflowAudioRun(for: workflow) else { return }
          self.voice.isRunning = false
          self.voice.workflowAudioRunState = .idle
          self.voice.workflowAudioCaptureRunID = nil
          let failure = L10n.modelServiceFailure(error) ?? WorkflowOperationFailureStage.audioCaptureStart.presentation
          self.lastFailureResource = failure
          if draftInput != nil || workflow.collectsSpeech {
            self.recordWorkspace.buffers.editor.reportRecordingFailure()
          }
        }
      }
    }
    self.voice.workflowAudioActionTasks[taskID] = task
  }

  func finishCapturedAudioWorkflowRun(for workflow: WorkflowDefinition) {
    guard isRecordingWorkflowAudioRun(for: workflow) else { return }
    self.voice.workflowAudioRunState = .transcribing(workflowID: workflow.id)

    let taskID = UUID()
    let task = Task { [weak self, finishWorkflowAudioRunAction] in
      guard let self else { return }
      defer { self.finishWorkflowAudioActionTask(id: taskID) }
      do {
        try await finishWorkflowAudioRunAction()
        await MainActor.run {
          self.voice.workflowAudioRunState = .idle
        }
      } catch {
        await MainActor.run {
          self.voice.isRunning = false
          self.voice.workflowAudioRunState = .idle
          self.voice.workflowAudioCaptureRunID = nil
          let failure = WorkflowOperationFailureStage.audioTranscription.presentation
          self.lastFailureResource = failure
        }
      }
    }
    self.voice.workflowAudioActionTasks[taskID] = task
  }

  func finishWorkflowAudioActionTask(id: UUID) {
    self.voice.workflowAudioActionTasks.removeValue(forKey: id)
  }

  func requiresCapturedAudioForInteractiveRun(_ workflow: WorkflowDefinition) -> Bool {
    workflow.inputKind == .audio
  }

  func isPreparingWorkflowAudioRun(for workflow: WorkflowDefinition) -> Bool {
    guard case .preparing(let workflowID) = self.voice.workflowAudioRunState else { return false }
    return workflowID == workflow.id
  }

  func isRecordingWorkflowAudioRun(for workflow: WorkflowDefinition) -> Bool {
    guard case .recording(let workflowID) = self.voice.workflowAudioRunState else { return false }
    return workflowID == workflow.id
  }

  func isTranscribingWorkflowAudioRun(for workflow: WorkflowDefinition) -> Bool {
    guard case .transcribing(let workflowID) = self.voice.workflowAudioRunState else { return false }
    return workflowID == workflow.id
  }

  static func makeInteractiveTriggerEvent(
    for workflow: WorkflowDefinition,
    binding: TriggerBinding
  ) -> WorkflowTriggerEvent {
    WorkflowTriggerEvent(
      binding: binding,
      workflowID: workflow.id,
      sourceID: interactiveTriggerSourceID(for: binding),
      metadata: ["requestedTrigger": workflow.trigger.rawValue]
    )
  }

  static func interactiveTriggerSourceID(for binding: TriggerBinding) -> String {
    switch binding {
    case .manual:
      return "dashboard.run"
    case .menuBar:
      return "menu-bar.run"
    case .hotkey:
      return "hotkey.run"
    case .wakeWord:
      return "wake-word.run"
    }
  }

  public func deliverNextRecord() {
    deliverNextRecordAction()
  }

  public func refreshPermissions() {
    refreshPermissionsAction()
  }

  public func requestAccessibilityPermission() {
    requestAccessibilityAction()
  }

  public func requestMicrophonePermission() {
    requestMicrophoneAction()
  }

  public func openAccessibilitySettings() {
    openAccessibilitySettingsAction()
  }

  public func openMicrophoneSettings() {
    openMicrophoneSettingsAction()
  }

  public func installRecordPanelAction(_ action: @escaping () -> Void) {
    showRecordPanelAction = action
  }

  public func toggleClipboardCaptureEnabled() {
    _ = setSystemClipboardCaptureEnabled(!self.settings.systemClipboardCaptureEnabled)
  }

  public func ignoreNextExternalClipboardChange() {
    guard self.settings.systemClipboardCaptureEnabled,
      systemClipboardCaptureControlSnapshot.state == .active
    else { return }
    recordInteractions.ignoreNextExternalChange()
  }

  public func updateSystemClipboardCaptureControlState(_ snapshot: SystemClipboardCaptureControlSnapshot) {
    guard
      snapshot.revision > systemClipboardCaptureControlSnapshot.revision
        || snapshot == systemClipboardCaptureControlSnapshot
    else { return }
    systemClipboardCaptureControlSnapshot = snapshot
  }

  public func showRecordPanel() {
    showRecordPanelAction?()
  }

  public func selectSidebarSection(_ section: SidebarSection) {
    // A plain sidebar selection is a fresh user navigation, not a request
    // to resume an older search/CTA deep link that may still be waiting
    // for its destination view to appear.
    if section == .diagnostics {
      showSettings(.diagnostics)
      return
    }
    leaveSettingsForNavigation()
    self.history.historyNavigationRequest = nil
    recordWorkspace.cancelNavigation()
    selectedSidebarSection = section
    if section == .records {
      recordWorkspace.selectCollection(nil)
    }
    if section == .stream {
      self.history.setRunHistoryScope(.recentRuns)
    }
  }

  public func showRecordCollection(_ collectionID: RecordCollectionID) {
    leaveSettingsForNavigation()
    self.history.historyNavigationRequest = nil
    selectedSidebarSection = .records
    recordWorkspace.selectCollection(collectionID)
  }

  public func showWorkflow(_ workflowID: UUID) {
    guard self.workflowLibrary.workflows.contains(where: { $0.id == workflowID }) else { return }
    leaveSettingsForNavigation()
    self.history.historyNavigationRequest = nil
    recordWorkspace.cancelNavigation()
    selectedSidebarSection = .workflows
    workflowEditorNavigationRequest = WorkflowEditorNavigationRequest(
      workflowID: workflowID
    )
  }

  public func showRunHistory() {
    selectSidebarSection(.stream)
  }

  public func presentSettings() {
    isShowingSettings = true
  }

  public func dismissSettings() {
    guard isShowingSettings else { return }
    isShowingSettings = false
    settingsNavigationRequest = nil
    discardComparisonReturn()
    settingsSidebarFocusRestoreGeneration &+= 1
  }

  /// Content navigation replaces settings, but keeps the last settings pane.
  private func leaveSettingsForNavigation() {
    guard isShowingSettings else { return }
    isShowingSettings = false
    settingsNavigationRequest = nil
    discardComparisonReturn()
  }

  public func showSettings(_ section: SettingsSection, item: SettingsItem? = nil) {
    let request = SettingsNavigationRequest(section: section, item: item)
    selectedSettingsPane = request.section.pane
    settingsNavigationRequest = request
    presentSettings()
  }

  public func showRecord(_ id: RecordID) async {
    selectSidebarSection(.records)
    await recordWorkspace.revealRecord(id)
  }

  public func copyRecord(_ subject: RecordReuseSubject) async -> RecordReuseOutcome {
    await recordInteractions.copy(subject)
  }

  public func showHistoryEntry(_ entryID: UUID) {
    leaveSettingsForNavigation()
    recordWorkspace.cancelNavigation()
    selectedSidebarSection = .stream
    self.history.setRunHistoryScope(.recentRuns)
    self.history.runHistoryDeepLinkState = .idle
    self.history.historyNavigationRequest = HistoryNavigationRequest(
      entryID: entryID,
      scope: .recentRuns
    )
  }

  public func openWorkflowEditor() {
    leaveSettingsForNavigation()
    self.history.historyNavigationRequest = nil
    recordWorkspace.cancelNavigation()
    selectedSidebarSection = .workflows
    workflowEditorNavigationRequest = nil
  }

  public func openWorkflowEditor(workflowID: UUID) {
    showWorkflow(workflowID)
  }

  public func setRecordPanelHotkeyShortcut(_ shortcut: KeyboardShortcut) {
    guard shortcut != settings.screenshotShortcut else {
      lastFailureResource = L10n.resource("interface.screenshotConflict")
      return
    }
    guard GlobalHotkeyPolicy.accepts(shortcut), .keyboardShortcut(shortcut) != settings.bufferOutputHotkeyBinding else {
      lastFailureResource = L10n.resource("surface.shortcutConflictsWithOutputNext")
      return
    }
    applyRecordPanelHotkeyBinding(.keyboardShortcut(shortcut))
  }

  public func resetRecordPanelHotkeyBinding() {
    applyRecordPanelHotkeyBinding(.doubleCommand)
  }

  public func updatePermissionSnapshot(_ snapshot: PermissionSnapshot) {
    let microphoneChanged = permissionSnapshot.microphone != snapshot.microphone
    permissionSnapshot = snapshot
    if microphoneChanged {
      workflowLibraryChangedAction()
    }
  }

  public func localizedWorkflowName(for workflow: WorkflowDefinition) -> String {
    L10n.workflowName(workflow.presentation, language: self.settings.language)
  }

  public func defaultWorkflowDraft() -> WorkflowEditorDraft {
    WorkflowEditorDraft(recognizer: .localSpeech)
  }

  public func isBuiltInWorkflow(_ workflow: WorkflowDefinition) -> Bool {
    self.workflowLibrary.builtInWorkflows.contains { $0.id == workflow.id }
  }

  public var userCreatedWorkflows: [WorkflowDefinition] {
    let builtInIDs = Set(self.workflowLibrary.builtInWorkflows.map(\.id))
    return self.workflowLibrary.customWorkflows.filter { !builtInIDs.contains($0.id) }
  }

  public var editableBuiltInWorkflows: [WorkflowDefinition] {
    // Shadowed built-ins (replaced by a same-named custom) stay hidden until
    // the custom is deleted; only built-ins present in the effective library
    // are editable surfaces.
    self.workflowLibrary.builtInWorkflows.compactMap { builtInWorkflow in
      self.workflowLibrary.workflows.first(where: { $0.id == builtInWorkflow.id })
    }
  }

  public func canRestoreBuiltInWorkflow(_ workflow: WorkflowDefinition) -> Bool {
    guard let defaultWorkflow = self.workflowLibrary.builtInWorkflows.first(where: { $0.id == workflow.id }) else {
      return false
    }
    return self.workflowLibrary.customWorkflows.contains(where: { $0.id == workflow.id })
      || self.workflowLibrary.workflowEnabledStates[workflow.id] != defaultWorkflow.isEnabledByDefault
  }

  public func saveWorkflowDraft(
    _ draft: WorkflowEditorDraft,
    editing workflowID: UUID? = nil
  ) async {
    guard workflowLibraryIsReadyForMutation(reportingToEditor: true) else { return }
    let trimmedName = draft.name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedName.isEmpty else {
      self.workflowLibrary.workflowEditorErrorPresentation = { language in
        return L10n.runText(.workflowNameRequired, language: language)
      }
      return
    }

    let resolvedName: String
    if let workflowID {
      resolvedName = trimmedName
      // Renaming onto another workflow's name is an explicit error; edits
      // that keep the current name (even a duplicated one) save as-is.
      let isRename =
        self.workflowLibrary.workflows.first(where: { $0.id == workflowID }).map {
          WorkflowNameDuplicationPolicy.normalizedName(localizedWorkflowName(for: $0))
            != WorkflowNameDuplicationPolicy.normalizedName(trimmedName)
        } ?? true
      if isRename, workflowNameIsTaken(trimmedName, excluding: workflowID) {
        self.workflowLibrary.workflowEditorErrorPresentation = { language in
          return L10n.workflowText(.workflowNameTakenError, language: language)
        }
        return
      }
    } else {
      resolvedName = uniqueWorkflowName(for: trimmedName)
    }

    let existingProperties =
      workflowID.flatMap { id in
        self.workflowLibrary.customWorkflows.first(where: { $0.id == id })?.properties
          ?? self.workflowLibrary.builtInWorkflows.first(where: { $0.id == id })?.properties
      } ?? WorkflowProperties()
    var sanitizedDraft = draft
    sanitizedDraft.name = resolvedName
    if sanitizedDraft.outputValidationError(language: self.settings.language) != nil {
      self.workflowLibrary.workflowEditorErrorPresentation = { language in
        return sanitizedDraft.outputValidationError(language: language)
      }
      return
    }
    if sanitizedDraft.eventType == .wakeWord {
      do {
        try await voice.validateWakeWordConfiguration(
          WakeWordConfiguration(phrases: sanitizedDraft.wakePhrases)
        )
      } catch {
        self.workflowLibrary.workflowEditorErrorPresentation = { language in
          return L10n.runWakeWordWorkflowSaveFailed(
            detail: error.localizedDescription,
            language: language
          )
        }
        return
      }
    }

    let workflow = sanitizedDraft.makeWorkflow(
      id: workflowID ?? UUID(),
      existingProperties: existingProperties,
      hotkeyGesture: Self.defaultHotkeyGesture
    )

    let enableConflicts = conflictingEnabledWorkflowsForActivation(of: workflow)
    let desiredEnabledState =
      self.workflowLibrary.workflowEnabledStates[workflow.id]
      ?? self.workflowLibrary.builtInWorkflows.first(where: { $0.id == workflow.id })?.isEnabledByDefault
      ?? true
    let supportIssue =
      desiredEnabledState
      ? workflowExecutionSupportIssue(for: workflow)
      : nil
    let savedEnabledState =
      desiredEnabledState
      && supportIssue == nil
      && enableConflicts.isEmpty

    if let workflowFileStore {
      do {
        let fileURL = self.workflowLibrary.workflowFileURLsByID[workflow.id]
        let expected: WorkflowFileExpectation
        if fileURL != nil {
          guard let source = self.workflowLibrary.workflowFileSourcesByID[workflow.id] else { throw WorkflowFileConflict.changed }
          expected = .source(source)
        } else {
          expected = .missing
        }
        let record = try await workflowFileStore.saveDocument(
          WorkflowDocument(workflow: workflow, isEnabled: savedEnabledState), replacing: fileURL, expected: expected)
        self.workflowLibrary.workflowFileURLsByID[workflow.id] = record.fileURL
        self.workflowLibrary.workflowFileSourcesByID[workflow.id] = record.source
      } catch {
        self.workflowLibrary.workflowEditorErrorPresentation = { language in
          return String(
            format: L10n.runText(.workflowTOMLFileSaveFailedFormat, language: language),
            L10n.workflowFileFailureDetail(error, language: language)
          )
        }
        return
      }
    }

    self.workflowLibrary.hasModifiedWorkflowLibrary = true
    if let workflowID, let index = self.workflowLibrary.customWorkflows.firstIndex(where: { $0.id == workflowID }) {
      self.workflowLibrary.customWorkflows[index] = workflow
    } else {
      self.workflowLibrary.customWorkflows.insert(workflow, at: 0)
    }

    if desiredEnabledState, let supportIssue {
      self.workflowLibrary.workflowEnabledStates[workflow.id] = false
      self.workflowLibrary.workflowLibraryErrorPresentation = { [weak self] language in
        guard let self else { return nil }
        return self.workflowEnableError(for: supportIssue).string(for: language)
      }
    } else if desiredEnabledState && !enableConflicts.isEmpty {
      self.workflowLibrary.workflowEnabledStates[workflow.id] = false
      self.workflowLibrary.workflowLibraryErrorPresentation = { language in
        return L10n.workflowEnableConflict(
          trigger: workflow.trigger,
          names: enableConflicts.map { L10n.workflowName($0.presentation, language: language) },
          language: language
        )
      }
    } else {
      if self.workflowLibrary.workflowEnabledStates[workflow.id] == nil {
        self.workflowLibrary.workflowEnabledStates[workflow.id] = true
      }
      self.workflowLibrary.workflowLibraryErrorPresentation = nil
    }

    self.workflowLibrary.workflowEditorErrorPresentation = nil
    rebuildWorkflowLibrary()
    persistCustomWorkflows()
  }

  // Only custom names are reserved for true customs: naming a custom
  // workflow after a built-in shadows that built-in (see
  // rebuildWorkflowLibrary), so a built-in name must not trigger a suffix or
  // an error. Editing a built-in (an ID-override) cannot shadow anything, so
  // every other visible name stays reserved for it.
  private func workflowNameIsTaken(_ name: String, excluding workflowID: UUID) -> Bool {
    let normalized = WorkflowNameDuplicationPolicy.normalizedName(name)
    let candidates =
      self.workflowLibrary.builtInWorkflows.contains(where: { $0.id == workflowID }) ? self.workflowLibrary.workflows : self.workflowLibrary.customWorkflows
    return candidates.contains { candidate in
      candidate.id != workflowID
        && workflowLibrary.workflowShadowNameKeys(candidate).contains(normalized)
    }
  }

  private func uniqueWorkflowName(for baseName: String) -> String {
    let takenNames = Set(self.workflowLibrary.customWorkflows.flatMap(workflowLibrary.workflowShadowNameKeys))
    guard takenNames.contains(WorkflowNameDuplicationPolicy.normalizedName(baseName)) else {
      return baseName
    }
    var suffix = 2
    while takenNames.contains(WorkflowNameDuplicationPolicy.normalizedName("\(baseName) \(suffix)")) {
      suffix += 1
    }
    return "\(baseName) \(suffix)"
  }

  public func deleteCustomWorkflow(_ workflow: WorkflowDefinition) async {
    guard workflowLibraryIsReadyForMutation(reportingToEditor: false) else { return }
    guard !isBuiltInWorkflow(workflow) else { return }
    guard self.workflowLibrary.customWorkflows.contains(where: { $0.id == workflow.id }) else { return }
    if let workflowFileStore, let fileURL = self.workflowLibrary.workflowFileURLsByID[workflow.id] {
      do {
        guard let source = self.workflowLibrary.workflowFileSourcesByID[workflow.id] else { throw WorkflowFileConflict.changed }
        try await workflowFileStore.delete(fileURL: fileURL, expected: .source(source))
        if let currentURL = self.workflowLibrary.workflowFileURLsByID[workflow.id],
          currentURL != fileURL || self.workflowLibrary.workflowFileSourcesByID[workflow.id] != source
        {
          return
        }
      } catch {
        self.workflowLibrary.workflowLibraryErrorPresentation = { language in
          return String(
            format: L10n.runText(.workflowTOMLFileRemoveFailedFormat, language: language),
            L10n.workflowFileFailureDetail(error, language: language)
          )
        }
        return
      }
    }
    self.workflowLibrary.hasModifiedWorkflowLibrary = true
    self.workflowLibrary.customWorkflows.removeAll { $0.id == workflow.id }
    self.workflowLibrary.workflowFileURLsByID.removeValue(forKey: workflow.id)
    self.workflowLibrary.workflowFileSourcesByID.removeValue(forKey: workflow.id)
    self.workflowLibrary.outputStatesByID.removeValue(forKey: workflow.id)
    self.workflowLibrary.outputStateSourcesByID.removeValue(forKey: workflow.id)
    self.workflowLibrary.workflowEnabledStates.removeValue(forKey: workflow.id)
    self.workflowLibrary.workflowEditorErrorPresentation = nil
    self.workflowLibrary.workflowLibraryErrorPresentation = nil
    rebuildWorkflowLibrary()
    persistCustomWorkflows()
  }

  public func restoreBuiltInWorkflowToDefault(_ workflow: WorkflowDefinition) async {
    guard workflowLibraryIsReadyForMutation(reportingToEditor: true) else { return }
    guard let defaultWorkflow = self.workflowLibrary.builtInWorkflows.first(where: { $0.id == workflow.id }) else {
      return
    }

    if let workflowFileStore, let fileURL = self.workflowLibrary.workflowFileURLsByID[workflow.id] {
      do {
        guard let source = self.workflowLibrary.workflowFileSourcesByID[workflow.id] else { throw WorkflowFileConflict.changed }
        try await workflowFileStore.delete(fileURL: fileURL, expected: .source(source))
      } catch {
        self.workflowLibrary.workflowEditorErrorPresentation = { language in
          return String(
            format: L10n.runText(.builtInWorkflowOverrideRemoveFailedFormat, language: language),
            L10n.workflowFileFailureDetail(error, language: language)
          )
        }
        return
      }
    }

    self.workflowLibrary.hasModifiedWorkflowLibrary = true
    self.workflowLibrary.customWorkflows.removeAll { $0.id == workflow.id }
    self.workflowLibrary.workflowFileURLsByID.removeValue(forKey: workflow.id)
    self.workflowLibrary.workflowFileSourcesByID.removeValue(forKey: workflow.id)
    self.workflowLibrary.outputStatesByID.removeValue(forKey: workflow.id)
    self.workflowLibrary.outputStateSourcesByID.removeValue(forKey: workflow.id)
    self.workflowLibrary.workflowEnabledStates[workflow.id] = defaultWorkflow.isEnabledByDefault
    self.workflowLibrary.workflowEditorErrorPresentation = nil
    self.workflowLibrary.workflowLibraryErrorPresentation = nil
    rebuildWorkflowLibrary()
    persistCustomWorkflows()
  }

  public func acceptResolution(selections: [UUID: UUID]) {
    guard let resolution = self.voice.pendingResolution else { return }
    Task {
      _ = await candidateResolver.accept(caseID: resolution.id, selections: selections)
    }
  }

  public func dismissResolution() {
    guard let resolution = self.voice.pendingResolution else { return }
    Task {
      _ = await candidateResolver.dismiss(caseID: resolution.id)
    }
  }

  func finishInteractiveWorkflowTask(generation: Int) {
    guard self.voice.interactiveWorkflowTaskGeneration == generation else { return }
    self.voice.pendingInteractiveWorkflowTask = nil
  }

}

extension AppModel {
  public func setBufferOutputHotkeyShortcut(_ shortcut: KeyboardShortcut) {
    guard shortcut != settings.screenshotShortcut else {
      lastFailureResource = L10n.resource("interface.screenshotConflict")
      return
    }
    guard GlobalHotkeyPolicy.accepts(shortcut), .keyboardShortcut(shortcut) != settings.recordPanelHotkeyBinding else {
      lastFailureResource = L10n.resource("surface.shortcutConflictsWithTheClipboard")
      return
    }
    applyBufferOutputHotkeyBinding(.keyboardShortcut(shortcut))
  }
}
