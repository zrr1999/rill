import RillWorkflows
import RillRecords
import Foundation
import Observation
import RillCore

/// UI-owned projection of the Record graph. The actor remains the only state
/// owner; this model only keeps a refreshable snapshot and user navigation.
@MainActor
@Observable
public final class RecordWorkspaceModel {
  public private(set) var snapshot = RecordCatalogSnapshot.empty
  public private(set) var hasRecords = false
  private var index = RecordWorkspaceIndex()
  @ObservationIgnored private var pendingIndex: (revision: UInt64, task: Task<RecordWorkspaceIndex, Never>)?
  @ObservationIgnored private var filteredRecords: (query: RecordQuery, records: [RecordSummary])?
  public var selectedCollectionID: RecordCollectionID?
  public var selectedRecordID: RecordID?
  public private(set) var payloadKindFilter: RecordPayloadKind?
  public private(set) var revealedRecordID: RecordID?
  public private(set) var unavailableRecordID: RecordID?
  public private(set) var navigationGeneration = 0
  public private(set) var showsPinnedOnly = false
  /// Session-only source filter shared by list and detail selection.
  public private(set) var sourceAppFilterBundleIdentifier: String?
  public private(set) var isLoading = false
  public private(set) var isMutating = false
  private var failure: Error?
  public var errorMessage: String? { failure?.localizedDescription }
  public var errorPresentation: LocalizedStringResource? { failure.map(L10n.recordStoreFailure) }
  public private(set) var pendingCollectionDeletion: RecordCollectionDeletionImpact?

  public let buffers: RecordBufferModel
  public let cleanup: RecordCleanupModel
  public private(set) var retentionSuggestionCount = 0
  private var collectionDeletionPlan: RecordCleanupPlan?
  private var pendingRecordDeletionSelection: (deleted: RecordID, neighbor: RecordID?)?
  private let store: RecordStore
  private let semanticSearch: RecordSemanticSearch?
  public let jevSettings: JevAPISettingsModel?
  private var observationTask: Task<Void, Never>?
  private var mutationTask: Task<Void, Never>?
  private var isClosed = false

  public init(
    store: RecordStore, semanticSearch: RecordSemanticSearch? = nil, cloudRanking: RecordCloudRanking? = nil,
    hotwordSelection: HotwordSelection? = nil
  ) {
    self.store = store
    buffers = RecordBufferModel(store: store)
    self.semanticSearch = semanticSearch
    jevSettings = cloudRanking.map { JevAPISettingsModel(service: $0, hotwordSelection: hotwordSelection) }
    cleanup = RecordCleanupModel(store: store)
  }

  isolated deinit { observationTask?.cancel() }

  public func setPayloadKindFilter(_ value: RecordPayloadKind?) {
    guard !isClosed, payloadKindFilter != value else { return }
    payloadKindFilter = value
    repairRecordSelection()
  }

  public func setShowsPinnedOnly(_ value: Bool) {
    guard !isClosed, showsPinnedOnly != value else { return }
    showsPinnedOnly = value
    repairRecordSelection()
  }

  public func setSourceAppFilter(_ value: String?) {
    guard !isClosed, sourceAppFilterBundleIdentifier != value else { return }
    sourceAppFilterBundleIdentifier = value
    repairRecordSelection()
  }

  public func clearFilters() {
    guard !isClosed else { return }
    showsPinnedOnly = false
    sourceAppFilterBundleIdentifier = nil
    payloadKindFilter = nil
    repairRecordSelection()
  }

  public func sealMutations() {
    isClosed = true
    cleanup.seal()
  }

  public func shutdown() async {
    sealMutations()
    observationTask?.cancel()
    await mutationTask?.value
    await cleanup.shutdown()
    await buffers.shutdown()
    await semanticSearch?.shutdown()
    await jevSettings?.shutdown()
  }

  var selectedVisibleRecord: RecordSummary? {
    guard let record = selectedRecordInScope, currentQuery.matchesFilters(record) else { return nil }
    return record
  }

  private var selectedRecordInScope: RecordSummary? {
    guard let selectedRecordID, let record = summary(for: selectedRecordID) else { return nil }
    if let selectedCollectionID, !record.memberships.contains(where: { $0.collectionID == selectedCollectionID }) {
      return nil
    }
    return record
  }

  func summary(for id: RecordID) -> RecordSummary? {
    index.positions[id].map { snapshot.records[$0] }
  }

  func visibleIndex(of id: RecordID) -> Int? {
    if currentQuery == RecordQuery() { return index.positions[id] }
    return visibleRecords.firstIndex { $0.id == id }
  }

  func recordCount(in collection: RecordCollectionID) -> Int {
    index.collections[collection]?.count ?? 0
  }

  var recordSources: [(id: String, name: String)] {
    index.sources
  }

  public var selectedCollection: RecordCollection? {
    selectedCollectionID.flatMap { id in snapshot.collections.first { $0.id == id } }
  }

  /// Freezes the exact immutable Record and active membership selected in a
  /// reusable List. Automatic Stack/Queue selection and custom collection
  /// policies remain owned by runtime routing rather than being overridden
  /// by UI state.
  public var selectedListDeliverySubject: RecordDeliverySubject? {
    guard let selectedCollection,
      selectedCollection.matchingPreset == .list,
      let projection = selectedRecordInScope,
      let membership = projection.memberships.first(where: {
        $0.collectionID == selectedCollection.id && $0.state == .active
      })
    else {
      return nil
    }
    return RecordDeliverySubject(
      recordID: projection.id,
      membershipID: membership.id,
      membershipRevision: membership.revision,
      collectionID: membership.collectionID,
      payloadKind: projection.header.kind,
      captureTags: projection.header.provenance.captureTags
    )
  }

  /// Freezes the exact immutable Record and an active membership for the
  /// record currently visible at `index`. Membership selection mirrors the
  /// inspector's preferred-membership rule, but unlike
  /// `selectedListDeliverySubject` it is not restricted to List presets.
  /// Records without an active membership cannot be delivered and return nil.
  public func deliverySubject(forVisibleRecordAt index: Int) -> RecordDeliverySubject? {
    let records = visibleRecords
    guard records.indices.contains(index) else { return nil }
    let projection = records[index]
    let membership: RecordMembership?
    if let selectedCollectionID,
      let selected = projection.memberships.first(where: { $0.collectionID == selectedCollectionID })
    {
      membership = selected
    } else {
      membership = projection.memberships.first
    }
    guard let membership, membership.state == .active else { return nil }
    return RecordDeliverySubject(
      recordID: projection.id,
      membershipID: membership.id,
      membershipRevision: membership.revision,
      collectionID: membership.collectionID,
      payloadKind: projection.header.kind,
      captureTags: projection.header.provenance.captureTags
    )
  }

  private var currentQuery: RecordQuery {
    RecordQuery(
      collectionID: selectedCollectionID, sourceBundleIdentifier: sourceAppFilterBundleIdentifier,
      kind: payloadKindFilter, pinnedOnly: showsPinnedOnly)
  }

  public var visibleRecords: [RecordSummary] {
    let query = currentQuery
    let records = snapshot.records
    if query == RecordQuery() { return records }
    if let filteredRecords, filteredRecords.query == query { return filteredRecords.records }
    let result: [RecordSummary]
    if let collection = query.collectionID {
      result = (index.collections[collection] ?? []).compactMap { offset in
        let record = records[offset]
        return query.matchesFilters(record) ? record : nil
      }
    } else {
      result = records.filter { query.matchesFilters($0) }
    }
    filteredRecords = (query, result)
    return result
  }

  public func collectionName(_ id: RecordCollectionID) -> String {
    snapshot.collections.first(where: { $0.id == id })?.name ?? id.description
  }

  public func refresh() async {
    startObservingIfNeeded()
    isLoading = true
    defer { isLoading = false }
    do {
      await applySnapshot(try await store.catalogSnapshot())
      failure = nil
    } catch {
      failure = error
    }
  }

  private func startObservingIfNeeded() {
    guard observationTask == nil else { return }
    observationTask = Task { [weak self, store] in
      do {
        let stream = try await store.catalogStream()
        for await snapshot in stream {
          guard !Task.isCancelled else { return }
          await self?.applySnapshot(snapshot)
        }
      } catch {
        self?.failure = error
      }
    }
  }

  private func applySnapshot(_ snapshot: RecordCatalogSnapshot) async {
    guard snapshot.revision >= self.snapshot.revision else { return }
    if snapshot.revision > self.snapshot.revision || self.snapshot.collections.isEmpty {
      // A refresh and the catalog stream can request the same revision together.
      let task: Task<RecordWorkspaceIndex, Never>
      if let pendingIndex, pendingIndex.revision == snapshot.revision {
        task = pendingIndex.task
      } else {
        task = Task { await RecordWorkspaceIndex.prepare(snapshot.records) }
        pendingIndex = (snapshot.revision, task)
      }
      let prepared = await task.value
      if pendingIndex?.revision == snapshot.revision { pendingIndex = nil }
      guard snapshot.revision >= self.snapshot.revision else { return }
      if snapshot.revision > self.snapshot.revision || self.snapshot.collections.isEmpty {
        index = prepared
        filteredRecords = nil
        updateSnapshot(snapshot)
      }
    }
    // A failed admission can set this flag without a new graph revision.
    if snapshot.capacity.admissionWasLimited, !self.snapshot.capacity.admissionWasLimited {
      updateSnapshot(snapshot)
    }
    repairSelection()
  }

  private func updateSnapshot(_ snapshot: RecordCatalogSnapshot) {
    self.snapshot = snapshot
    let nonEmpty = !snapshot.records.isEmpty
    if hasRecords != nonEmpty {
      hasRecords = nonEmpty
    }
  }

  public func cancelNavigation() {
    navigationGeneration &+= 1
    revealedRecordID = nil
    unavailableRecordID = nil
  }

  public func selectCollection(_ id: RecordCollectionID?) {
    cancelNavigation()
    selectedCollectionID = id
    repairRecordSelection()
  }

  public func searchRecords(_ text: String, after cursor: RecordSearchCursor? = nil, limit: Int = 20) async throws -> RecordSearchPage {
    try await RecordSearch.page(in: store, query: .init(text: text), after: cursor, limit: limit)
  }

  public func revealRecord(_ id: RecordID) async {
    navigationGeneration &+= 1
    let generation = navigationGeneration
    revealedRecordID = id
    unavailableRecordID = nil
    selectedCollectionID = nil
    clearFilters()
    await refresh()
    guard generation == navigationGeneration, !Task.isCancelled else { return }
    if index.positions[id] != nil {
      selectedRecordID = id
    } else {
      selectedRecordID = nil
      unavailableRecordID = id
    }
  }

  public func createCollection(name: String, preset: RecordCollectionPreset) async {
    await mutate {
      let collection = try await self.store.createCollection(name: name, preset: preset)
      self.selectedCollectionID = collection.id
    }
  }

  public func updateCollection(
    _ id: RecordCollectionID,
    name: String? = nil,
    selectionPolicy: RecordSelectionPolicy? = nil,
    consumptionPolicy: RecordConsumptionPolicy? = nil,
    preset: RecordCollectionPreset? = nil
  ) async {
    await mutate {
      _ = try await self.store.updateCollection(
        id,
        name: name,
        selectionPolicy: selectionPolicy,
        consumptionPolicy: consumptionPolicy,
        preset: preset
      )
    }
  }

  public func addRecord(
    _ recordID: RecordID,
    to collectionIDs: [RecordCollectionID]
  ) async {
    await mutate {
      for collectionID in Self.stableUnique(collectionIDs) {
        _ = try await self.store.addMembership(recordID: recordID, to: collectionID)
      }
    }
  }

  public func removeMembership(_ membership: RecordMembership) async {
    await cleanup.request(scope: .membership(membership.id))
  }

  public func deleteRecord(_ id: RecordID) async {
    let records = visibleRecords
    if selectedRecordID == id, let position = visibleIndex(of: id) {
      let neighbor = position + 1 < records.count ? records[position + 1].id : (position > 0 ? records[position - 1].id : nil)
      pendingRecordDeletionSelection = (id, neighbor)
    }
    await cleanup.request(scope: .record(id))
  }

  public func refreshRetentionSuggestion(olderThan cutoff: Date?) async {
    guard let cutoff else {
      retentionSuggestionCount = 0
      return
    }
    do { retentionSuggestionCount = try await store.prepareCleanup(olderThan: cutoff).recordIDs.count } catch { failure = error }
  }

  public func updateMetadata(
    for record: RecordSummary,
    tags: [String]? = nil,
    isPinned: Bool? = nil
  ) async {
    await mutate {
      _ = try await self.store.updateMetadata(
        recordID: record.id,
        tags: tags,
        isPinned: isPinned,
        expectedRevision: record.metadata.revision
      )
    }
  }

  public func updateMetadata(for record: RecordProjection, tags: [String]? = nil, isPinned: Bool? = nil) async {
    await mutate {
      _ = try await self.store.updateMetadata(
        recordID: record.id, tags: tags, isPinned: isPinned,
        expectedRevision: record.metadata.revision)
    }
  }

  public func loadRecord(_ id: RecordID) async -> RecordProjection? {
    do { return try await store.record(id: id) } catch {
      failure = error
      return nil
    }
  }

  public func makeQuickPanelModel() -> RecordQuickPanelModel {
    RecordQuickPanelModel(
      store: store,
      semanticSearch: semanticSearch,
      jevSettings: jevSettings,
      buffers: buffers
    )
  }

  public func saveTextCorrection(
    subject: RecordTextCorrectionSubject, text: String, operationID: UUID
  ) async -> Bool {
    var saved = false
    await mutate {
      let correction = try await self.store.saveTextCorrection(
        subject: subject, text: text, operationID: operationID)
      self.selectedCollectionID = nil
      self.selectedRecordID = correction.id
      saved = true
    }
    return saved
  }

  public func replaceText(
    membership: RecordMembership,
    text: String,
    inAllCollections: Bool
  ) async {
    await mutate {
      let replacement = try await self.store.replace(
        membershipID: membership.id,
        expectedRevision: membership.revision,
        with: .text(text),
        inAllCollections: inAllCollections
      )
      self.selectedRecordID = replacement.id
    }
  }

  public func requestCollectionDeletion(_ id: RecordCollectionID) async {
    do {
      collectionDeletionPlan = try await store.prepareCleanup(scope: .collection(id))
      let impact = try await store.deletionImpact(for: id)
      pendingCollectionDeletion = impact
    } catch {
      failure = error
    }
  }

  public func cancelCollectionDeletion() {
    collectionDeletionPlan = nil
    pendingCollectionDeletion = nil
  }

  public func confirmCollectionDeletion(
    _ id: RecordCollectionID,
    resolution: RecordCollectionReferenceResolution?
  ) async {
    guard let plan = collectionDeletionPlan, plan.scope == .collection(id) else { return }
    await mutate {
      do {
        _ = try await self.store.confirmCleanup(plan, resolvingReferences: resolution)
        self.cancelCollectionDeletion()
        if self.selectedCollectionID == id { self.selectedCollectionID = nil }
      } catch RecordStoreError.membershipChanged {
        await self.requestCollectionDeletion(id)
        throw RecordStoreError.membershipChanged
      }
    }
  }

  public func replaceCaptureRules(_ rules: [CaptureRouteRule]) async {
    await mutate { try await self.store.replaceCaptureRules(rules) }
  }

  public func replaceDeliveryRules(_ rules: [DeliveryRouteRule]) async {
    await mutate { try await self.store.replaceDeliveryRules(rules) }
  }

  public func dismissError() {
    failure = nil
  }

  private func mutate(_ operation: @escaping @MainActor () async throws -> Void) async {
    guard !isClosed, !isMutating else { return }
    isMutating = true
    defer { isMutating = false }
    let task = Task {
      do {
        try await operation()
        await applySnapshot(try await store.catalogSnapshot())
        failure = nil
      } catch {
        failure = error
      }
    }
    mutationTask = task
    await task.value
    mutationTask = nil
  }

  private func repairSelection() {
    if let pending = pendingRecordDeletionSelection, index.positions[pending.deleted] == nil {
      if selectedRecordID == pending.deleted { selectedRecordID = pending.neighbor }
      pendingRecordDeletionSelection = nil
    }
    if let selectedCollectionID,
      !snapshot.collections.contains(where: { $0.id == selectedCollectionID })
    {
      self.selectedCollectionID = nil
    }
    repairRecordSelection()
  }

  private func repairRecordSelection() {
    // A hidden selection returns when the user clears the filters.
    if selectedRecordInScope != nil { return }
    self.selectedRecordID = visibleRecords.first?.id
  }

  private static func stableUnique<T: Hashable>(_ values: [T]) -> [T] {
    var seen: Set<T> = []
    return values.filter { seen.insert($0).inserted }
  }
}

private extension RecordQuery {
  func matchesFilters(_ record: RecordSummary) -> Bool {
    if let sourceBundleIdentifier, record.header.provenance.sourceBundleIdentifier != sourceBundleIdentifier { return false }
    if let kind, record.header.kind != kind { return false }
    return !pinnedOnly || record.metadata.isPinned
  }
}

// Only offsets point into the immutable snapshot. Membership fan-out must not
// duplicate an entire RecordSummary for every collection a record belongs to.
private struct RecordWorkspaceIndex: Sendable {
  var positions: [RecordID: Int] = [:]
  var collections: [RecordCollectionID: [Int]] = [:]
  var sources: [(id: String, name: String)] = []

  @concurrent
  static func prepare(_ records: [RecordSummary]) async -> Self {
    var result = Self()
    result.positions.reserveCapacity(records.count)
    var names: [String: String] = [:]
    var memberships: [RecordCollectionID: [(ordinal: UInt64, offset: Int)]] = [:]
    for (offset, record) in records.enumerated() {
      result.positions[record.id] = offset
      if let id = record.header.provenance.sourceBundleIdentifier {
        names[id] = record.header.provenance.sourceApplicationName ?? id
      }
      for membership in record.memberships {
        memberships[membership.collectionID, default: []].append((membership.ordinal, offset))
      }
    }
    result.collections = memberships.mapValues { $0.sorted { $0.ordinal > $1.ordinal }.map(\.offset) }
    result.sources = names.map { (id: $0.key, name: $0.value) }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    return result
  }
}
