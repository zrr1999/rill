import Foundation
import Observation
import RillCore
import RillKnowledge
import RillRecords
import RillWorkflows

@MainActor @Observable
public final class VocabularyLibraryModel {
  public var vocabularyRules: [VocabularyRule] {
    AppSettingsCodec.sortedVocabularyRules(
      VocabularyLegacyMigrator.project(
        vocabularyCollections, bindings: vocabularyCollectionBindings))
  }
  public internal(set) var vocabularyCollections: [VocabularyCollection] = [.personal()]
  public internal(set) var vocabularyCollectionBindings: [VocabularyCollectionBinding] = [
    .init(collectionID: VocabularyCollection.personalID)
  ]
  public internal(set) var availability: StoredSettingsDomainAvailability = .available
  public internal(set) var error: String?
  private let settings: SettingsPersistenceModel
  private let source: VocabularyRuleSource

  private struct CloudEntry: Codable {
    let entry: VocabularyEntry
    let collectionID: UUID
    let collectionName: String
    let collectionEnabled: Bool
    let bindings: [VocabularyCollectionBinding]

    // Local workflow bindings belong to the receiving Mac. Include the source
    // defaults only to initialize a collection that does not exist there yet.
    var fingerprint: String {
      get throws {
        try collectionID.uuidString + ICloudSyncEncoding.fingerprint(ICloudSyncEncoding.encode(entry))
      }
    }
  }

  private func durableLibrary() async throws {
    await settings.writes.flush()
    try Task.checkCancellation()
    guard canEdit, !settings.isRestoringSettings,
      !settings.hasUnsavedWrite(for: AppSettingsCodec.vocabularyLibrarySettingKey)
    else { throw ICloudSyncError.notReady }
  }

  private let didChange: @MainActor ([VocabularyCollectionBinding]) -> Void

  init(
    settings: SettingsPersistenceModel, source: VocabularyRuleSource,
    didChange: @escaping @MainActor ([VocabularyCollectionBinding]) -> Void
  ) {
    self.settings = settings
    self.source = source
    self.didChange = didChange
  }

  private var canEdit: Bool {
    !settings.hasBegunApplicationShutdown && !settings.isLoading && availability == .available
  }

  func restore(collections: [VocabularyCollection], bindings: [VocabularyCollectionBinding]) {
    vocabularyCollections = collections
    vocabularyCollectionBindings = bindings
    source.updateCollections(collections)
  }

  func restoreLegacyRules(_ rules: [VocabularyRule]) {
    let migrated = VocabularyLegacyMigrator.migrate(rules)
    restore(collections: migrated.collections, bindings: migrated.bindings)
    didChange(vocabularyCollectionBindings)
  }

  func commit() {
    guard availability == .available else { return }
    source.updateCollections(vocabularyCollections)
    didChange(vocabularyCollectionBindings)
    guard !settings.isRestoringSettings, !settings.hasBegunApplicationShutdown,
      availability == .available
    else { return }
    let document = VocabularyLibraryDocument(
      collections: vocabularyCollections, defaultBindings: vocabularyCollectionBindings)
    settings.submit(
      key: AppSettingsCodec.vocabularyLibrarySettingKey,
      category: .vocabulary, debounce: .zero,
      operation: { store in
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try await store.setString(
          String(decoding: encoder.encode(document), as: UTF8.self),
          forKey: AppSettingsCodec.vocabularyLibrarySettingKey)
      })
  }

  func addVocabularyRule(
    kind: VocabularyRuleKind,
    pattern: String,
    replacement: String,
    matchMode: VocabularyMatchMode,
    caseSensitive: Bool,
    scope: VocabularyRuleScope,
    priority: Int = 0
  ) {
    guard canEdit else { return }
    let trimmedPattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedPattern.isEmpty else { return }
    let rule = VocabularyRule(
      kind: kind,
      enabled: true,
      pattern: trimmedPattern,
      replacement: replacement.trimmingCharacters(in: .whitespacesAndNewlines),
      matchMode: matchMode,
      caseSensitive: caseSensitive,
      scope: scope,
      priority: priority
    )
    insertVocabularyRule(rule)
  }

  func createVocabularyCollection(named name: String) {
    guard canEdit else { return }
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { return }
    vocabularyCollections.append(VocabularyCollection(name: name))
    commit()
  }

  func setVocabularyCollectionEnabled(_ collectionID: UUID, isEnabled: Bool) {
    guard canEdit else { return }
    guard
      let index = vocabularyCollections.firstIndex(where: {
        $0.id == collectionID
      })
    else { return }
    guard vocabularyCollections[index].enabled != isEnabled else { return }
    vocabularyCollections[index].enabled = isEnabled
    vocabularyCollections[index].updatedAt = Date()
    commit()
  }

  func addVocabularyEntry(
    to collectionID: UUID,
    kind: VocabularyRuleKind,
    pattern: String,
    replacement: String = ""
  ) {
    let content: VocabularyEntryContent =
      kind == .hotword
      ? .hotword(phrase: pattern)
      : .replacement(pattern: pattern, replacement: replacement, matchMode: .exactPhrase, caseSensitive: false)
    addVocabularyEntry(VocabularyEntry(content: content), to: collectionID)
  }

  @discardableResult
  func addVocabularyEntry(_ entry: VocabularyEntry, to collectionID: UUID) -> Bool {
    guard canEdit, let entry = validatedEntry(entry),
      let index = vocabularyCollections.firstIndex(where: { $0.id == collectionID }),
      !vocabularyCollections.contains(where: { $0.entries.contains(where: { $0.id == entry.id }) })
    else { return false }
    vocabularyCollections[index].entries.append(entry)
    vocabularyCollections[index].updatedAt = Date()
    commit()
    return true
  }

  @discardableResult
  func updateVocabularyEntry(_ proposed: VocabularyEntry, in collectionID: UUID) -> Bool {
    guard canEdit, let proposed = validatedEntry(proposed),
      let index = vocabularyCollections.firstIndex(where: { $0.id == collectionID }),
      let entryIndex = vocabularyCollections[index].entries.firstIndex(where: { $0.id == proposed.id })
    else { return false }
    var updated = vocabularyCollections[index].entries[entryIndex]
    updated.content = proposed.content
    updated.priority = proposed.priority
    guard updated != vocabularyCollections[index].entries[entryIndex] else { return true }
    vocabularyCollections[index].entries[entryIndex] = updated
    vocabularyCollections[index].updatedAt = Date()
    commit()
    return true
  }

  private func validatedEntry(_ entry: VocabularyEntry) -> VocabularyEntry? {
    var rule = entry.legacyRule()
    rule.pattern = rule.pattern.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !rule.pattern.isEmpty else { return nil }
    if rule.kind == .mapping {
      rule.replacement = rule.replacement.trimmingCharacters(in: .whitespacesAndNewlines)
      var validation = rule
      validation.enabled = true
      guard VocabularyRuleApplicator.apply(text: "", rules: [validation], context: .init()).issues.isEmpty
      else { return nil }
    }
    return VocabularyEntry(rule: rule)
  }

  func deleteVocabularyEntry(_ entryID: UUID, from collectionID: UUID) {
    guard canEdit else { return }
    guard
      let index = vocabularyCollections.firstIndex(where: {
        $0.id == collectionID
      })
    else { return }
    guard vocabularyCollections[index].entries.contains(where: { $0.id == entryID }) else { return }
    vocabularyCollections[index].entries.removeAll { $0.id == entryID }
    vocabularyCollections[index].updatedAt = Date()
    commit()
  }

  @discardableResult
  public func saveVocabularyCorrectionRule(_ proposedRule: VocabularyRule)
    -> VocabularyCorrectionSaveOutcome
  {
    saveVocabularyCorrectionRule(proposedRule, to: nil)
  }

  @discardableResult
  public func saveVocabularyCorrectionRule(
    _ proposedRule: VocabularyRule,
    to targetCollectionID: UUID?
  ) -> VocabularyCorrectionSaveOutcome {
    guard canEdit else { return .notReady }
    let pattern = proposedRule.pattern.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !pattern.isEmpty else { return .invalid }

    var rule = proposedRule
    rule.pattern = pattern
    rule.replacement = proposedRule.replacement.trimmingCharacters(in: .whitespacesAndNewlines)
    if rule.kind == .hotword {
      rule.replacement = ""
      rule.matchMode = .exactPhrase
      rule.caseSensitive = false
    }

    let compatibleCollections = Set(vocabularyCollectionIDs(compatibleWith: rule.scope))
    let candidates = vocabularyCollections.filter { compatibleCollections.contains($0.id) }
      .flatMap { $0.entries.map { $0.legacyRule(scope: rule.scope) } }
    if let existing = candidates.first(where: { existing in
      existing.kind == rule.kind && existing.pattern == rule.pattern
        && existing.matchMode == rule.matchMode && existing.caseSensitive == rule.caseSensitive
        && existing.scope == rule.scope
    }) {
      guard existing.replacement == rule.replacement else {
        return .conflict(existingRuleID: existing.id)
      }
      if !existing.enabled {
        setVocabularyRuleEnabled(existing.id, isEnabled: true)
      }
      return .reused(ruleID: existing.id)
    }

    if let targetCollectionID {
      guard vocabularyCollections.contains(where: { $0.id == targetCollectionID }),
        vocabularyCollectionBindings.contains(where: {
          $0.collectionID == targetCollectionID && $0.condition == rule.scope
        })
      else {
        return .invalid
      }
    }

    insertVocabularyRule(rule, targetCollectionID: targetCollectionID)
    return .created(ruleID: rule.id)
  }

  func vocabularyCollectionIDs(compatibleWith scope: VocabularyRuleScope) -> [UUID] {
    let compatibleIDs = Set(
      vocabularyCollectionBindings.lazy
        .filter { $0.condition == scope }
        .map(\.collectionID)
    )
    return
      vocabularyCollections
      .filter { compatibleIDs.contains($0.id) }
      .map(\.id)
  }

  func setVocabularyRuleEnabled(_ ruleID: UUID, isEnabled: Bool) {
    guard canEdit else { return }
    for collectionIndex in vocabularyCollections.indices {
      guard
        let entryIndex = vocabularyCollections[collectionIndex].entries.firstIndex(
          where: { $0.id == ruleID }
        )
      else { continue }
      guard vocabularyCollections[collectionIndex].entries[entryIndex].enabled != isEnabled else {
        return
      }
      vocabularyCollections[collectionIndex].entries[entryIndex].enabled = isEnabled
      vocabularyCollections[collectionIndex].updatedAt = Date()
      commit()
      return
    }
  }

  func deleteVocabularyRule(_ ruleID: UUID) {
    guard canEdit else { return }
    for index in vocabularyCollections.indices {
      let oldCount = vocabularyCollections[index].entries.count
      vocabularyCollections[index].entries.removeAll { $0.id == ruleID }
      if vocabularyCollections[index].entries.count != oldCount {
        vocabularyCollections[index].updatedAt = Date()
        commit()
        return
      }
    }
  }

  private func insertVocabularyRule(
    _ rule: VocabularyRule,
    targetCollectionID: UUID? = nil
  ) {
    let collectionID: UUID
    if let targetCollectionID {
      collectionID = targetCollectionID
    } else if rule.scope == VocabularyRuleScope() {
      collectionID = VocabularyCollection.personalID
    } else if let binding = vocabularyCollectionBindings.first(where: {
      $0.condition == rule.scope
    }) {
      collectionID = binding.collectionID
    } else {
      let migration = VocabularyLegacyMigrator.migrate([rule])
      guard let collection = migration.collections.first,
        let binding = migration.bindings.first
      else { return }
      vocabularyCollections.append(
        VocabularyCollection(
          id: collection.id,
          name: collection.name,
          entries: []
        )
      )
      vocabularyCollectionBindings.append(binding)
      collectionID = collection.id
    }

    if let index = vocabularyCollections.firstIndex(where: {
      $0.id == collectionID
    }) {
      vocabularyCollections[index].entries.append(VocabularyEntry(rule: rule))
      vocabularyCollections[index].updatedAt = Date()
    } else {
      vocabularyCollections.append(
        .personal(entries: [VocabularyEntry(rule: rule)])
      )
    }
    commit()
  }

}

extension VocabularyLibraryModel: ICloudSyncReplica {
  public func contains(_ localID: String) async throws -> Bool {
    try await durableLibrary()
    return vocabularyCollections.contains { $0.entries.contains { $0.id.uuidString == localID } }
  }

  public func validateUpload(_ localID: String, fingerprint: String?) async throws {
    if let fingerprint {
      _ = try await read(localID, matching: fingerprint)
    } else if try await contains(localID) {
      throw ICloudSyncError.conflict
    }
  }

  public func index() async throws -> [String: String] {
    try await durableLibrary()
    var index: [String: String] = [:]
    for collection in vocabularyCollections {
      for entry in collection.entries {
        index[entry.id.uuidString] = try collection.id.uuidString + ICloudSyncEncoding.fingerprint(ICloudSyncEncoding.encode(entry))
      }
    }
    return index
  }

  public func read(_ id: String, matching fingerprint: String) async throws -> Data {
    try await durableLibrary()
    for collection in vocabularyCollections {
      if let entry = collection.entries.first(where: { $0.id.uuidString == id }) {
        let item = CloudEntry(
          entry: entry, collectionID: collection.id, collectionName: collection.name,
          collectionEnabled: collection.enabled, bindings: vocabularyCollectionBindings.filter { $0.collectionID == collection.id })
        guard try item.fingerprint == fingerprint else { throw ICloudSyncError.conflict }
        return try ICloudSyncEncoding.encode(item)
      }
    }
    throw ICloudSyncError.conflict
  }

  public func apply(_ body: Data?, id: String, localID: String?) async throws -> (id: String, fingerprint: String)? {
    try await durableLibrary()
    guard let uuid = UUID(uuidString: id) else { throw ICloudSyncError.invalidData }
    guard let body else {
      deleteVocabularyRule(uuid)
      try await durableLibrary()
      return nil
    }
    let item = try JSONDecoder().decode(CloudEntry.self, from: body)
    guard item.entry.id == uuid, validatedEntry(item.entry) == item.entry,
      !item.collectionName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      Set(item.bindings.map(\.id)).count == item.bindings.count,
      item.bindings.allSatisfy({ $0.collectionID == item.collectionID })
    else { throw ICloudSyncError.invalidData }
    if !vocabularyCollections.contains(where: { $0.id == item.collectionID }) {
      guard Set(item.bindings.map(\.id)).isDisjoint(with: vocabularyCollectionBindings.map(\.id))
      else { throw ICloudSyncError.conflict }
      vocabularyCollections.append(.init(id: item.collectionID, name: item.collectionName, enabled: item.collectionEnabled))
      vocabularyCollectionBindings.append(contentsOf: item.bindings)
    }
    guard let target = vocabularyCollections.firstIndex(where: { $0.id == item.collectionID }) else { throw ICloudSyncError.invalidData }
    if let old = vocabularyCollections.firstIndex(where: { $0.entries.contains(where: { $0.id == uuid }) }),
      let position = vocabularyCollections[old].entries.firstIndex(where: { $0.id == uuid })
    {
      if old == target {
        vocabularyCollections[target].entries[position] = item.entry
      } else {
        vocabularyCollections[old].entries.remove(at: position)
        vocabularyCollections[target].entries.append(item.entry)
      }
    } else {
      vocabularyCollections[target].entries.append(item.entry)
    }
    commit()
    try await durableLibrary()
    return (id, try item.fingerprint)
  }
}
