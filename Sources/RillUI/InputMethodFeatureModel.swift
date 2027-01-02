import AppKit
import Carbon
import Foundation
import Observation
import RillCore
import RillInputMethodContracts
import RillInputMethodIPC
import RillKnowledge

@MainActor
@Observable
public final class InputMethodFeatureModel {
  let appearance = InputMethodAppearanceModel()
  public private(set) var state = TypingVocabularyState() {
    didSet {
      visibleSuggestions = Self.filteredSuggestions(from: state.suggestions)
    }
  }
  private(set) var visibleSuggestions: [TypingVocabularySuggestion] = []
  public private(set) var isReady = false
  public private(set) var isInstalling = false
  private let update: (@MainActor (InputMethodUpdate) async throws -> Void)?
  private var updateTask: Task<Void, Error>?
  private(set) var updatePhase: InputMethodUpdatePhase?
  var showsUpdateCompletion = false

  func cancelUpdate() {
    guard updatePhase != .replacing else { return }
    updateTask?.cancel()
  }

  public private(set) var installationState: InputMethodInstallationState = .notInstalled
  private var deferredUpdate: InputMethodInstallationState?
  var hasComponentUpdate: Bool {
    if case .updateAvailable = installationState { return true }
    return false
  }

  var shouldPromptForUpdate: Bool {
    hasComponentUpdate && !isInstalling && !stopped && deferredUpdate != installationState
  }

  func remindOnNextLaunch() {
    if hasComponentUpdate { deferredUpdate = installationState }
  }

  var installationAction: InputMethodText {
    switch installationState {
    case .notInstalled: isInstalling ? .installing : .install
    case .updateAvailable: isInstalling ? .updating : .update
    default: isInstalling ? .installing : .repair
    }
  }
  public private(set) var status: LocalizedStringResource?
  public private(set) var error: LocalizedStringResource?
  private let settings: any SettingsStore
  private let privacy: () throws -> PrivacyPolicySettings
  private let confirmRule: (String, UUID) async throws -> (UUID, Bool)
  private let revokeRule: (UUID) async throws -> Void
  private let ownedRuleIDs: () async throws -> Set<UUID>
  private let secureInputEnabled: () -> Bool
  private let install: (URL?) async throws -> Void
  private let inspectInstallation: () -> InputMethodInstallationState
  private let writes = PersistenceWriteCoordinator()
  private var loadTask: Task<Void, Never>?
  private var maintenance: Timer?
  private var channel: LocalInputMethodChannel?
  var makeChannel: (String) throws -> LocalInputMethodChannel = {
    try LocalInputMethodChannel(host: true, directory: $0)
  }
  private var policyRevision = UUID()
  private var publishedApplications: Set<String> = []
  private var seenEvents: Set<UUID> = []
  private var eventOrder: [UUID] = []
  private var stopped = false
  private var busyIDs: Set<UUID> = []
  private var mutationWaiters: [CheckedContinuation<Void, Never>] = []
  private let bridgeDirectory: String

  public init(
    settings: any SettingsStore, privacy: @escaping () throws -> PrivacyPolicySettings,
    confirmRule: @escaping (String, UUID) async throws -> (UUID, Bool),
    revokeRule: @escaping (UUID) async throws -> Void,
    install: @escaping (URL?) async throws -> Void,
    update: (@MainActor (InputMethodUpdate) async throws -> Void)? = nil,
    inspectInstallation: @escaping () -> InputMethodInstallationState = { .notInstalled },
    ownedRuleIDs: @escaping () async throws -> Set<UUID> = { [] },
    secureInputEnabled: @escaping () -> Bool = { IsSecureEventInputEnabled() },
    bridgeDirectory: String = LocalInputMethodChannel.directory
  ) {
    self.settings = settings
    self.privacy = privacy
    self.bridgeDirectory = bridgeDirectory
    self.confirmRule = confirmRule
    self.revokeRule = revokeRule
    self.install = install
    self.update = update
    self.inspectInstallation = inspectInstallation
    self.installationState = inspectInstallation()
    self.ownedRuleIDs = ownedRuleIDs
    self.secureInputEnabled = secureInputEnabled
  }

  public func start() {
    guard loadTask == nil, !stopped else { return }
    loadTask = Task { [weak self, settings] in
      do {
        let encoded = try await settings.string(forKey: .inputMethodLearning)
        try Task.checkCancellation()
        guard let self, !self.stopped else { return }
        if let encoded {
          let loaded = try JSONDecoder().decode(
            TypingVocabularyState.self, from: Data(encoded.utf8))
          guard loaded.version == 1, loaded.suggestions.count <= 1_000 else {
            throw CocoaError(.coderReadCorrupt)
          }
          self.state = loaded
        }
        try await self.reconcileConfirmations()
        guard !self.stopped else { return }
        self.state.expire(at: Date())
        self.channel = try self.makeChannel(self.bridgeDirectory)
        self.channel?.receive = { [weak self] message, sender in
          self?.receive(message, sender: sender)
        }
        self.isReady = true
        let timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) {
          [weak self] _ in
          Task { @MainActor [weak self] in await self?.expireSuggestions() }
        }
        timer.tolerance = 300
        self.maintenance = timer
        self.persist()
      } catch is CancellationError {
      } catch { self?.error = L10n.resource("inputMethod.error.learningUnavailable") }
    }
  }

  public func setEnabled(_ enabled: Bool) {
    guard isReady, !stopped else { return }
    state.enabled = enabled
    invalidatePolicy()
    persist()
  }

  public func setApplication(_ bundleID: String, allowed: Bool) {
    guard isReady, !stopped, !bundleID.isEmpty else { return }
    if allowed {
      state.allowedApplications.insert(bundleID)
    } else {
      state.allowedApplications.remove(bundleID)
    }
    invalidatePolicy()
    persist()
  }

  public func confirm(_ suggestion: TypingVocabularySuggestion) async {
    guard isReady, !stopped,
      state.suggestions.contains(where: { $0.id == suggestion.id && $0.status == .pending }),
      busyIDs.insert(suggestion.id).inserted
    else { return }
    defer { finishMutation(suggestion.id) }
    do {
      guard let pendingIndex = state.suggestions.firstIndex(where: { $0.id == suggestion.id })
      else { return }
      // Persist the deterministic source ID before creating a vocabulary entry. Recovery can
      // finish the confirmation, and deletion can undo it even if the second write fails.
      state.suggestions[pendingIndex].confirmedRuleID = suggestion.id
      state.suggestions[pendingIndex].ownsConfirmedRule = true
      persist()
      await writes.flush()
      let saved = try await settings.string(forKey: .inputMethodLearning)
      guard let saved,
        let document = try? JSONDecoder().decode(
          TypingVocabularyState.self, from: Data(saved.utf8)),
        document.suggestions.contains(where: { $0.id == suggestion.id && $0.ownsConfirmedRule })
      else {
        throw CocoaError(.fileWriteUnknown)
      }
      let (ruleID, ownsRule) = try await confirmRule(suggestion.phrase, suggestion.id)
      guard let index = state.suggestions.firstIndex(where: { $0.id == suggestion.id }) else {
        return
      }
      state.suggestions[index].status = .confirmed
      state.suggestions[index].confirmedRuleID = ruleID
      state.suggestions[index].ownsConfirmedRule = ownsRule
      persist()
    } catch { self.error = L10n.resource("inputMethod.error.saveFailed") }
  }

  public func ignore(_ id: UUID) async {
    guard isReady, !stopped,
      let suggestion = state.suggestions.first(where: { $0.id == id && $0.status == .pending }),
      busyIDs.insert(id).inserted
    else { return }
    defer { finishMutation(id) }
    do {
      if suggestion.ownsConfirmedRule { try await revokeRule(id) }
      guard let index = state.suggestions.firstIndex(where: { $0.id == id }) else { return }
      state.suggestions[index].status = .ignored
      state.suggestions[index].confirmedRuleID = nil
      state.suggestions[index].ownsConfirmedRule = false
      persist()
    } catch { self.error = L10n.resource("inputMethod.error.revokeFailed") }
  }

  public func remove(_ suggestion: TypingVocabularySuggestion) async {
    guard isReady, !stopped, !busyIDs.contains(suggestion.id),
      let current = state.suggestions.first(where: { $0.id == suggestion.id })
    else { return }
    await removeSuggestions([current])
  }

  public func clearPending() async {
    guard isReady, !stopped else { return }
    invalidatePolicy()
    await removeSuggestions(state.suggestions.filter { $0.status != .confirmed && !busyIDs.contains($0.id) })
  }

  private func removeSuggestions(_ targets: [TypingVocabularySuggestion]) async {
    guard !targets.isEmpty else { return }
    let ids = Set(targets.map(\.id))
    busyIDs.formUnion(ids)
    defer {
      busyIDs.subtract(ids)
      resumeMutationWaiters()
    }
    // Drop ordinary suggestions before suspending. A later observation of the same phrase gets a new ID.
    let owned = targets.filter { $0.ownsConfirmedRule && $0.confirmedRuleID != nil }
    let ordinary = ids.subtracting(owned.map(\.id))
    if !ordinary.isEmpty { state.suggestions.removeAll { ordinary.contains($0.id) } }
    var revoked: Set<UUID> = []
    for suggestion in owned {
      guard let rule = suggestion.confirmedRuleID else { continue }
      do {
        try await revokeRule(rule)
        revoked.insert(suggestion.id)
      } catch { self.error = L10n.resource("inputMethod.error.revokeFailed") }
    }
    if !revoked.isEmpty { state.suggestions.removeAll { revoked.contains($0.id) } }
    if !ordinary.isEmpty || !revoked.isEmpty { persist() }
  }

  public func installInputMethod(importing directory: URL? = nil) async {
    guard !isInstalling, !stopped else { return }
    let updating = hasComponentUpdate
    if updating {
      let offered = installationState
      refreshInstallationState()
      guard installationState == offered else { return }
      remindOnNextLaunch()
    }
    showsUpdateCompletion = false
    isInstalling = true
    status = nil
    error = nil
    defer {
      updatePhase = nil
      updateTask = nil
      isInstalling = false
      installationState = inspectInstallation()
      resumeMutationWaiters()
    }
    do {
      if updating, let update {
        guard directory == nil else { throw RimeProfileImportError.alreadyImported }
        updatePhase = .preparing
        let request = InputMethodUpdate(
          offer: installationState,
          requestExit: { [weak self] pid in self?.channel?.requestExitIfIdle(processID: pid) == true },
          progress: { [weak self] phase in
            if self?.updatePhase != phase { self?.updatePhase = phase }
          })
        let task = Task { try await update(request) }
        updateTask = task
        try await withTaskCancellationHandler {
          try await task.value
        } onCancel: {
          task.cancel()
        }
        showsUpdateCompletion = !stopped
      } else {
        try await install(directory)
      }
      status = updating ? L10n.resource("inputMethod.updateCompleted") : L10n.resource("inputMethod.installationCompleted")
    } catch is CancellationError {
      return
    } catch { self.error = L10n.inputMethodInstallationError(error) }
  }

  public func refreshInstallationState() {
    guard !isInstalling, !stopped else { return }
    let current = inspectInstallation()
    if current != installationState { status = nil }
    installationState = current
  }

  private func invalidatePolicy() {
    policyRevision = UUID()
    publishedApplications = []
    seenEvents.removeAll()
    eventOrder.removeAll()
  }

  private func policy() -> InputMethodLearningPolicy {
    var allowed = state.enabled && isReady && !stopped ? state.allowedApplications : []
    if !allowed.isEmpty {
      if secureInputEnabled() {
        allowed = []
      } else if let privacy = try? privacy() {
        for rule in privacy.sensitiveAppRules
        where rule.enabled
          && (rule.blocksSelectedText || rule.blocksWorkflowCapture || rule.blocksClipboardHistory)
        {
          allowed = allowed.filter {
            $0.caseInsensitiveCompare(rule.bundleIdentifier) != .orderedSame
          }
        }
      } else {
        allowed = []
      }
    }
    if allowed != publishedApplications {
      policyRevision = UUID()
      publishedApplications = allowed
    }
    return InputMethodLearningPolicy(
      revision: policyRevision, applications: allowed, expiresAt: Date().addingTimeInterval(5))
  }

  private func receive(_ message: InputMethodMessage, sender: String) {
    let policy = policy()
    switch message.payload {
    case .hello: channel?.send(InputMethodMessage(.policy(policy)), to: sender)
    case .policy, .quitIfIdle: break
    case .commit(let commit):
      guard commit.isValid, commit.policyRevision == policy.revision,
        policy.permits(commit.application), abs(commit.timestamp.timeIntervalSinceNow) < 5,
        seenEvents.insert(commit.id).inserted
      else { return }
      eventOrder.append(commit.id)
      if eventOrder.count > 2_048 { seenEvents.remove(eventOrder.removeFirst()) }
      state.observe(commit.text, application: commit.application, now: Date())
      persist()
    }
  }

  private func persist() {
    let snapshot = state
    writes.replace(
      for: .inputMethodLearning, debounce: .milliseconds(150),
      operation: { [settings] in
        let encoded = try await Self.encodeState(snapshot)
        try await settings.setString(encoded, forKey: .inputMethodLearning)
      },
      completion: { [weak self] result in
        if case .failure(let error) = result, !(error is CancellationError) {
          self?.error = L10n.resource("inputMethod.error.settingsUnsaved")
        }
      })
  }

  @concurrent
  private static func encodeState(_ state: TypingVocabularyState) async throws -> String {
    try Task.checkCancellation()
    return String(decoding: try JSONEncoder().encode(state), as: UTF8.self)
  }

  private static func filteredSuggestions(
    from suggestions: [TypingVocabularySuggestion]
  ) -> [TypingVocabularySuggestion] {
    suggestions.filter { $0.status != .ignored }.sorted { $0.count > $1.count }
  }

  private func finishMutation(_ id: UUID) {
    busyIDs.remove(id)
    resumeMutationWaiters()
  }

  private func resumeMutationWaiters() {
    if busyIDs.isEmpty && !isInstalling {
      let waiters = mutationWaiters
      mutationWaiters.removeAll()
      for waiter in waiters { waiter.resume() }
    }
  }

  private func reconcileConfirmations() async throws {
    let persistedIDs = try await ownedRuleIDs()
    var updated = state
    for index in updated.suggestions.indices where !busyIDs.contains(updated.suggestions[index].id) {
      let id = updated.suggestions[index].id
      if updated.suggestions[index].status == .confirmed {
        if updated.suggestions[index].ownsConfirmedRule,
          let ruleID = updated.suggestions[index].confirmedRuleID, !persistedIDs.contains(ruleID)
        {
          updated.suggestions[index].status = .pending
          updated.suggestions[index].confirmedRuleID = nil
          updated.suggestions[index].ownsConfirmedRule = false
        }
        continue
      }
      guard updated.suggestions[index].status == .pending else { continue }
      if persistedIDs.contains(id) {
        updated.suggestions[index].status = .confirmed
        updated.suggestions[index].confirmedRuleID = id
        updated.suggestions[index].ownsConfirmedRule = true
      } else {
        updated.suggestions[index].confirmedRuleID = nil
        updated.suggestions[index].ownsConfirmedRule = false
      }
    }
    if updated != state { state = updated }
  }

  private func expireSuggestions() async {
    guard !stopped else { return }
    do {
      try await reconcileConfirmations()
      guard !stopped else { return }
      state.expire(at: Date())
      persist()
    } catch { self.error = L10n.resource("inputMethod.error.maintenanceFailed") }
  }

  public func shutdown() async {
    stopped = true
    cancelUpdate()
    invalidatePolicy()
    channel?.shutdown()
    channel = nil
    maintenance?.invalidate()
    maintenance = nil
    loadTask?.cancel()
    await loadTask?.value
    while !busyIDs.isEmpty || isInstalling {
      await withCheckedContinuation { mutationWaiters.append($0) }
    }
    await writes.flush()
  }
}
