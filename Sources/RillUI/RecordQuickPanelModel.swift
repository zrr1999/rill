import RillRecords
import Foundation
import Observation
import RillCore

@MainActor @Observable
public final class RecordCleanupModel {
  public private(set) var plan: RecordCleanupPlan?
  public private(set) var isWorking = false
  public private(set) var message: QuickRecordText?
  private let store: RecordStore
  private var pendingCommit: Task<RecordCleanupResult, Error>?
  private var isClosed = false

  public init(store: RecordStore) { self.store = store }

  public func request(olderThan cutoff: Date = .distantFuture) async {
    await request(scope: .history(olderThan: cutoff))
  }

  public func request(scope: RecordCleanupScope) async {
    guard !isWorking, !isClosed else { return }
    plan = nil
    isWorking = true
    defer { isWorking = false }
    do {
      plan = try await store.prepareCleanup(scope: scope)
      message = nil
    } catch RecordStoreError.membershipAlreadyInUse {
      message = .recordInUse
    } catch { message = .failed }
  }

  public func confirm() async {
    guard !isWorking, !isClosed, let plan else { return }
    isWorking = true
    let task = Task { [store] in try await store.confirmCleanup(plan) }
    pendingCommit = task
    defer {
      isWorking = false
      pendingCommit = nil
    }
    do {
      _ = try await task.value
      self.plan = nil
      message = nil
    } catch RecordStoreError.membershipChanged {
      do {
        self.plan = try await store.refreshCleanupPlan(plan)
        message = .cleanupChanged
      } catch {
        self.plan = nil
        message = .cleanupChanged
      }
    } catch { message = .failed }
  }

  public func seal() {
    isClosed = true
  }

  public func shutdown() async {
    seal()
    _ = await pendingCommit?.result
  }

  public func cancel() {
    guard !isWorking else { return }
    plan = nil
    message = nil
  }
}

public enum RecordSemanticPanelState: Equatable {
  case idle, working, needsModel, ready, failed, changed, invalidQuery
}

@MainActor @Observable
public final class RecordQuickPanelModel {
  public var pasteTargetName: String?
  public private(set) var collections: [RecordCollection] = []
  public private(set) var collectionID: RecordCollectionID? {
    didSet { refreshSelectableResults() }
  }

  public private(set) var searchText = "" {
    didSet { refreshSelectableResults() }
  }
  public private(set) var pinnedOnly = false {
    didSet { refreshSelectableResults() }
  }
  public private(set) var currentAppOnly = false {
    didSet { refreshSelectableResults() }
  }
  public private(set) var kind: RecordPayloadKind? {
    didSet { refreshSelectableResults() }
  }
  public private(set) var selectedID: RecordID? {
    didSet { refreshSelectedRecord() }
  }
  public private(set) var results: [RecordSummary] = [] {
    didSet { refreshAdditionalSemanticResults() }
  }
  public private(set) var additionalSemanticResults: [RecordSummary] = []
  public private(set) var selectableResults: [RecordSummary] = []
  public private(set) var selectedRecord: RecordSummary?
  public private(set) var capacity = RecordCapacity(count: 0, byteCount: 0)
  public private(set) var isSearching = false
  public private(set) var isPreviewVisible = false
  public private(set) var isLoadingPreview = false
  public private(set) var preview: RecordProjection?
  public private(set) var message: QuickRecordText?
  public private(set) var nextOffset: Int?
  public let buffers: RecordBufferModel
  public let cleanup: RecordCleanupModel
  public let jev: RecordJevPanelModel?
  public private(set) var semanticResults: [RecordSummary] = [] {
    didSet { refreshAdditionalSemanticResults() }
  }
  public private(set) var semanticState: RecordSemanticPanelState = .idle
  public private(set) var semanticProgress: RecordSemanticSearchProgress?
  public private(set) var semanticLimitedRecordCount = 0
  private let semanticSearch: RecordSemanticSearch?
  private var semanticRequestID: UUID?
  private var semanticTasks: [UUID: Task<Void, Never>] = [:]
  private let store: RecordStore
  private var sourceBundleIdentifier: String? {
    didSet {
      if currentAppOnly {
        refreshSelectableResults()
      }
    }
  }
  private var observationTask: Task<Void, Never>?
  private var searchTask: Task<Void, Never>?
  private var previewTask: Task<Void, Never>?
  private var pinTask: Task<RecordMetadata, Error>?
  private var isClosed = false
  private var searchGeneration: UInt64 = 0
  private var pendingComparison: RecordComparisonReturn?
  private var searchRevision: UInt64?
  private var catalogRevision: UInt64?
  private var searchCursor: RecordSearchCursor?
  private var resultsQuery: RecordQuery? {
    didSet { refreshSelectableResults() }
  }

  public init(
    store: RecordStore,
    semanticSearch: RecordSemanticSearch? = nil,
    jevSettings: JevAPISettingsModel? = nil,
    buffers: RecordBufferModel? = nil
  ) {
    self.buffers = buffers ?? RecordBufferModel(store: store)
    self.store = store
    self.semanticSearch = semanticSearch
    jev = jevSettings.map { RecordJevPanelModel(settings: $0) }
    cleanup = RecordCleanupModel(store: store)
  }
  isolated deinit {
    observationTask?.cancel()
    searchTask?.cancel()
    previewTask?.cancel()
    for task in semanticTasks.values { task.cancel() }
  }

  public func setSearchText(_ value: String) {
    guard !isClosed, searchText != value else { return }
    searchText = value
    scheduleSearch()
  }

  public func setPinnedOnly(_ value: Bool) {
    guard !isClosed, pinnedOnly != value else { return }
    pinnedOnly = value
    scheduleSearch()
  }

  public func setCurrentAppOnly(_ value: Bool) {
    guard !isClosed, currentAppOnly != value else { return }
    currentAppOnly = value
    scheduleSearch()
  }

  public func updateSourceApplication(_ identifier: String?) {
    guard !isClosed, pendingComparison == nil, sourceBundleIdentifier != identifier else { return }
    sourceBundleIdentifier = identifier
    if currentAppOnly {
      currentAppOnly = identifier != nil
      scheduleSearch()
    }
  }

  public func setCollection(_ id: RecordCollectionID?) {
    guard !isClosed, collectionID != id else { return }
    collectionID = id
    scheduleSearch()
  }

  public func setKind(_ value: RecordPayloadKind?) {
    guard !isClosed, kind != value else { return }
    kind = value
    scheduleSearch()
  }

  public func select(_ id: RecordID?) {
    guard !isClosed, selectedID != id else { return }
    selectedID = id
    loadPreview()
  }

  func waitForSearch() async {
    repeat {
      let generation = searchGeneration
      await searchTask?.value
      if generation == searchGeneration { return }
    } while true
  }

  public func start(sourceBundleIdentifier: String?) {
    buffers.start()
    stop()
    self.sourceBundleIdentifier = sourceBundleIdentifier
    searchText = ""
    collectionID = nil
    pinnedOnly = false
    currentAppOnly = false
    kind = nil
    selectedID = nil
    results = []
    searchRevision = nil
    catalogRevision = nil
    preview = nil
    message = nil
    resume()
  }

  public func resume() {
    scheduleSearch()
    observationTask?.cancel()
    observationTask = Task { [weak self, store] in
      do {
        let stream = try await store.catalogStream()
        for await snapshot in stream {
          guard !Task.isCancelled, let self else { return }
          self.receiveCatalogSnapshot(snapshot)
        }
      } catch { self?.message = .failed }
    }
  }

  func receiveCatalogSnapshot(_ snapshot: RecordCatalogSnapshot) {
    guard !isClosed, catalogRevision.map({ snapshot.revision >= $0 }) ?? true else { return }
    catalogRevision = snapshot.revision
    capacity = snapshot.capacity
    collections = snapshot.collections
    if let collectionID, !collections.contains(where: { $0.id == collectionID }) {
      self.collectionID = nil
      scheduleSearch()
      return
    }
    // An in-flight query checks this revision before publishing its page.
    // The initial snapshot therefore need not cancel and restart that query.
    if !isSearching, searchRevision.map({ snapshot.revision > $0 }) ?? true { scheduleSearch() }
  }

  public func stop() {
    pendingComparison = nil
    cancelSemanticSearch()
    observationTask?.cancel()
    observationTask = nil
    searchTask?.cancel()
    searchTask = nil
    previewTask?.cancel()
    previewTask = nil
    searchGeneration &+= 1
    resultsQuery = nil
    preview = nil
    isLoadingPreview = false
    isPreviewVisible = false
    isSearching = false
  }

  public func shutdown() async {
    isClosed = true
    stop()
    await jev?.shutdown()
    cleanup.seal()
    let pendingSemanticTasks = Array(semanticTasks.values)
    for task in pendingSemanticTasks { await task.value }
    _ = await pinTask?.result
    await cleanup.shutdown()
  }

  public var canFilterCurrentApp: Bool { sourceBundleIdentifier != nil }
  public var canSearchByMeaning: Bool {
    semanticSearch != nil && kind != .image && !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
  }
  private var currentQuery: RecordQuery {
    RecordQuery(
      text: searchText, collectionID: collectionID, sourceBundleIdentifier: currentAppOnly ? sourceBundleIdentifier : nil,
      kind: kind, pinnedOnly: pinnedOnly)
  }

  // Keep the previous page visible while typing, but never submit it for a different query.
  var resultsMatchQuery: Bool { resultsQuery == currentQuery }

  private func refreshAdditionalSemanticResults() {
    let existing = Set(results.map(\.id))
    let updated = semanticResults.filter { !existing.contains($0.id) }
    if additionalSemanticResults != updated {
      additionalSemanticResults = updated
    }
    refreshSelectableResults()
  }

  private func refreshSelectableResults() {
    let updated = resultsMatchQuery ? results + additionalSemanticResults : []
    if selectableResults != updated {
      selectableResults = updated
    }
    refreshSelectedRecord()
  }

  private func refreshSelectedRecord() {
    let updated = selectableResults.first { $0.id == selectedID }
    if selectedRecord != updated {
      selectedRecord = updated
    }
  }

  public func cancelSemanticSearch() {
    jev?.invalidate()
    semanticRequestID = nil
    for task in semanticTasks.values { task.cancel() }
    semanticResults = []
    semanticState = .idle
    semanticProgress = nil
    semanticLimitedRecordCount = 0
    if !results.contains(where: { $0.id == selectedID }) { select(results.first?.id) }
  }

  public func searchByMeaning(downloadIfNeeded: Bool = false) {
    guard !isClosed, !isSearching, semanticState != .working, canSearchByMeaning,
      let semanticSearch
    else { return }
    cancelSemanticSearch()
    let requestID = UUID()
    semanticRequestID = requestID
    semanticState = .working
    semanticProgress = .preparing(0)
    let query = currentQuery
    semanticTasks[requestID] = Task { [weak self] in
      defer { self?.semanticTasks.removeValue(forKey: requestID) }
      do {
        let result = try await semanticSearch.search(query, downloadIfNeeded: downloadIfNeeded) { [weak self] progress in
          Task { @MainActor [weak self] in
            guard let self, self.semanticRequestID == requestID, self.semanticState == .working else { return }
            self.semanticProgress = progress
          }
        }
        guard !Task.isCancelled, let self, self.semanticRequestID == requestID else { return }
        self.semanticResults = result.records
        self.semanticLimitedRecordCount = result.limitedRecordCount
        self.semanticState = .ready
        self.semanticProgress = nil
        if self.selectedID == nil { self.select(self.selectableResults.first?.id) }
      } catch {
        guard !Task.isCancelled, let self, self.semanticRequestID == requestID else { return }
        switch error {
        case RecordEmbeddingError.modelUnavailable: self.semanticState = .needsModel
        case RecordEmbeddingError.invalidInput: self.semanticState = .invalidQuery
        case RecordStoreError.membershipChanged: self.semanticState = .changed
        default: self.semanticState = .failed
        }
        self.semanticProgress = nil
      }
    }
  }
  public func subject(at index: Int) -> RecordReuseSubject? {
    let items = selectableResults
    guard items.indices.contains(index) else { return nil }
    return items[index].reuseSubject
  }

  public func moveSelection(_ offset: Int) {
    let results = selectableResults
    guard !results.isEmpty else {
      select(nil)
      return
    }
    let index =
      selectedID.flatMap { id in results.firstIndex { $0.id == id } } ?? (offset > 0 ? -1 : 0)
    select(results[min(max(index + offset, 0), results.count - 1)].id)
  }

  public func togglePreview() {
    if isPreviewVisible {
      closePreview()
    } else {
      isPreviewVisible = true
      loadPreview()
    }
  }

  private func loadPreview() {
    previewTask?.cancel()
    previewTask = nil
    isLoadingPreview = false
    guard !isClosed, isPreviewVisible, let subject = selectedRecord?.reuseSubject else {
      preview = nil
      return
    }
    if preview?.id == subject.recordID, preview?.metadata.revision == subject.metadataRevision { return }
    preview = nil
    isLoadingPreview = true
    previewTask = Task { [weak self, store] in
      defer { if !Task.isCancelled { self?.isLoadingPreview = false } }
      do {
        let record = try await store.record(id: subject.recordID)
        guard !Task.isCancelled, self?.selectedRecord?.reuseSubject == subject else { return }
        self?.preview = record
      } catch {
        guard !Task.isCancelled, self?.selectedRecord?.reuseSubject == subject else { return }
        self?.message = .recordUnavailable
      }
    }
  }

  public func closePreview() {
    isPreviewVisible = false
    isLoadingPreview = false
    previewTask?.cancel()
    previewTask = nil
    preview = nil
  }

  public func togglePin(_ item: RecordSummary) async {
    guard !isClosed, pinTask == nil else { return }
    let task = Task { [store] in
      try await store.updateMetadata(
        recordID: item.id, isPinned: !item.metadata.isPinned,
        expectedRevision: item.metadata.revision)
    }
    pinTask = task
    defer { pinTask = nil }
    do {
      _ = try await task.value
    } catch { message = .failed }
  }

  public func report(_ result: RecordReuseOutcome) {
    message = result.feedback
  }

  public func loadMore() {
    guard let nextOffset, !isSearching else { return }
    scheduleSearch(offset: nextOffset)
  }

  public var canCompareWithJev: Bool {
    jev != nil && !isSearching && semanticState != .working && !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      && selectableResults.contains { $0.header.kind != .image }
  }

  public func compareWithJev() {
    guard !isClosed, canCompareWithJev else { return }
    var ids: [RecordID] = []
    for index in 0..<max(results.count, semanticResults.count) {
      for list in [results, semanticResults] where list.indices.contains(index) {
        let item = list[index]
        if item.header.kind != .image && !ids.contains(item.id) { ids.append(item.id) }
      }
      if ids.count >= 10 { break }
    }
    jev?.prepare(query: searchText, recordIDs: Array(ids.prefix(10)))
  }

  public func comparisonReturnContext() -> RecordComparisonReturn? {
    guard let jev, !jev.candidateIDs.isEmpty, !jev.isWorking else { return nil }
    return RecordComparisonReturn(
      query: jev.query, resultLimit: results.count, candidateIDs: jev.candidateIDs,
      semanticIDs: semanticResults.map(\.id), selectedID: selectedID,
      sourceBundleIdentifier: sourceBundleIdentifier, currentAppOnly: currentAppOnly,
      kind: kind, pinnedOnly: pinnedOnly, collectionID: collectionID)
  }

  public func restoreComparison(_ context: RecordComparisonReturn) {
    collectionID = context.collectionID
    sourceBundleIdentifier = context.sourceBundleIdentifier
    currentAppOnly = context.currentAppOnly
    kind = context.kind
    pinnedOnly = context.pinnedOnly
    searchText = context.query
    selectedID = context.selectedID
    pendingComparison = context
    scheduleSearch()
  }

  public func selectJevCandidate(_ id: RecordID) {
    guard !isClosed, selectableResults.contains(where: { $0.id == id }) else { return }
    select(id)
  }

  private func scheduleSearch(offset: Int = 0) {
    guard !isClosed else { return }
    if let context = pendingComparison,
      context.query != searchText || context.kind != kind || context.pinnedOnly != pinnedOnly
        || context.currentAppOnly != currentAppOnly || context.collectionID != collectionID
    {
      pendingComparison = nil
    }
    if offset == 0 {
      cancelSemanticSearch()
      previewTask?.cancel()
      isLoadingPreview = false
    }
    if message == .copied { message = nil }
    searchTask?.cancel()
    searchGeneration &+= 1
    let generation = searchGeneration
    let query = currentQuery
    let cursor = offset == 0 ? nil : searchCursor
    let pageLimit = max(50, pendingComparison?.resultLimit ?? 50)
    isSearching = true
    // Start the store read while AppKit prepares the panel on the main actor.
    let pageTask = Task.detached(priority: .userInitiated) { [store] in
      try await RecordSearch.page(in: store, query: query, after: cursor, limit: pageLimit)
    }
    searchTask = Task { [weak self, store] in
      do {
        let page = try await withTaskCancellationHandler {
          try await pageTask.value
        } onCancel: {
          pageTask.cancel()
        }
        guard !Task.isCancelled, let self, self.searchGeneration == generation else { return }
        var comparisonSnapshot: RecordCatalogSnapshot?
        if self.pendingComparison != nil {
          comparisonSnapshot = try await store.catalogSnapshot()
          guard !Task.isCancelled, self.searchGeneration == generation else { return }
        }
        if let revision = self.catalogRevision, page.revision < revision {
          self.scheduleSearch()
          return
        }
        if let snapshot = comparisonSnapshot, snapshot.revision != page.revision {
          self.scheduleSearch()
          return
        }
        self.resultsQuery = query
        if offset == 0 { self.results = page.records } else { self.results += page.records }
        self.nextOffset = page.nextOffset
        self.searchCursor = page.cursor
        self.searchRevision = page.revision
        if !self.selectableResults.contains(where: { $0.id == self.selectedID }) {
          self.selectedID = self.selectableResults.first?.id
        }
        if let context = self.pendingComparison, let snapshot = comparisonSnapshot {
          self.pendingComparison = nil
          let available = snapshot.records.filter { record in
            (context.candidateIDs.contains(record.id) || context.semanticIDs.contains(record.id))
              && (!context.currentAppOnly || record.header.provenance.sourceBundleIdentifier == context.sourceBundleIdentifier)
              && (context.kind == nil || record.header.kind == context.kind)
              && (!context.pinnedOnly || record.metadata.isPinned)
              && (context.collectionID == nil || record.memberships.contains { $0.collectionID == context.collectionID })
          }
          let byID = Dictionary(uniqueKeysWithValues: available.map { ($0.id, $0) })
          let candidates = context.candidateIDs.compactMap { byID[$0] }
          self.semanticResults = context.semanticIDs.compactMap { byID[$0] }
          self.semanticState = self.semanticResults.isEmpty ? .idle : .ready
          if self.selectableResults.contains(where: { $0.id == context.selectedID }) { self.selectedID = context.selectedID }
          if candidates.count == context.candidateIDs.count {
            self.jev?.prepare(query: context.query, recordIDs: context.candidateIDs)
          } else {
            self.jev?.showChangedCandidates(query: context.query, recordIDs: candidates.map(\.id))
          }
        }
        self.isSearching = false
        self.loadPreview()
      } catch is CancellationError {
      } catch RecordStoreError.membershipChanged {
        guard !Task.isCancelled, let self, self.searchGeneration == generation else { return }
        self.scheduleSearch()
      } catch {
        guard let self, self.searchGeneration == generation else { return }
        self.isSearching = false
        self.message = .failed
      }
    }
  }
}
