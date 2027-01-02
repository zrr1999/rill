import Foundation
import GRDB
import RillCore
import SQLite3

extension SQLitePersistenceSession {
  func loadRecordCatalog() throws -> RecordCatalogRead? {
    try withDeferredTransaction { try readRecordCatalog() }
  }

  private func readRecordCatalog() throws -> RecordCatalogRead? {
    guard let stored = try storedRecordGraphMetadata() else { return nil }
    let data = try localDataProtector.openBinary(
      stored.protectedGraph, context: Self.recordGraphProtectionContext)
    guard let manifest = try? decoder.decode(RecordCatalogManifest.self, from: data),
      (2...4).contains(manifest.schemaVersion)
    else {
      return nil
    }
    try validateCatalogManifest(manifest)
    let statement = try prepare(
      "SELECT key, kind, identifier, payload FROM record_catalog_nodes ORDER BY key;")
    defer { withExtendedLifetime(statement) {} }

    var nodes: [RecordCatalogNode] = []
    var byteCount = 0
    while true {
      let status = sqlite3_step(statement.sqliteStatement)
      if status == SQLITE_DONE { break }
      guard status == SQLITE_ROW else {
        throw SQLitePersistenceError.clipboardPersistenceUnavailable
      }
      guard nodes.count < RecordGraphLimits.maximumMemberships * 2 + 40_000,
        let key = textColumn(in: statement, index: 0),
        let rawKind = textColumn(in: statement, index: 1),
        let kind = RecordCatalogNode.Kind(rawValue: rawKind),
        let id = textColumn(in: statement, index: 2),
        let sealed = try dataColumn(in: statement, index: 3, maximumByteCount: 4 * 1_024 * 1_024)
      else { throw SQLitePersistenceError.clipboardPersistenceUnavailable }
      let value = try localDataProtector.openBinary(sealed, context: Self.catalogNodeContext(key))
      byteCount += value.count
      guard byteCount <= 256 * 1_024 * 1_024 else {
        throw SQLitePersistenceError.clipboardPersistenceUnavailable
      }
      let node = RecordCatalogNode(kind: kind, id: id, value: value)
      guard node.key == key else { throw SQLitePersistenceError.clipboardPersistenceUnavailable }
      nodes.append(node)
    }
    let references = try catalogPayloadReferences()
    guard Set(references.map(\.recordID)) == Set(manifest.recordOrder) else {
      throw SQLitePersistenceError.clipboardPersistenceUnavailable
    }
    return RecordCatalogRead(
      revision: stored.revision, manifest: manifest, nodes: nodes, references: references)
  }

  func loadRecordPayload(_ reference: RecordGraphPersistenceBlobReference) throws
    -> Data
  {
    try readRecordPayload(reference)
  }

  private func readRecordPayload(_ reference: RecordGraphPersistenceBlobReference) throws -> Data {
    let statement = try prepareCached(
      "SELECT record_id, payload_kind, plaintext_size, payload FROM record_payload_blobs WHERE blob_id = ?;"
    )
    defer {
      sqlite3_reset(statement.sqliteStatement)
      sqlite3_clear_bindings(statement.sqliteStatement)
    }

    try bind([.text(reference.blobID.uuidString)], to: statement)
    guard sqlite3_step(statement.sqliteStatement) == SQLITE_ROW,
      textColumn(in: statement, index: 0) == reference.recordID.rawValue.uuidString,
      textColumn(in: statement, index: 1) == reference.kind.rawValue,
      sqlite3_column_int64(statement.sqliteStatement, 2) == reference.byteCount,
      let sealed = try dataColumn(in: statement, index: 3, maximumByteCount: 128 * 1_024 * 1_024)
    else { throw SQLitePersistenceError.clipboardPersistenceUnavailable }
    let value = try localDataProtector.openBinary(
      sealed, context: Self.recordPayloadProtectionContext(reference: reference))
    guard value.count == reference.byteCount else {
      throw SQLitePersistenceError.clipboardPersistenceUnavailable
    }
    return value
  }

  func commitRecordCatalog(_ mutation: RecordCatalogMutation) throws -> Int64 {
    if !mutation.preservesManifest { try validateCatalogManifest(mutation.manifest) }
    if mutation.preservesManifest {
      guard mutation.newPayloadBlobs.isEmpty, mutation.removedPayloadBlobIDs.isEmpty,
        mutation.upserts.allSatisfy({ [.buffer, .bufferEntry, .bufferClock, .activity].contains($0.kind) }),
        mutation.removedKeys.allSatisfy({ $0.hasPrefix("bufferEntry/") })
      else { throw SQLitePersistenceError.clipboardPersistenceInvalidWriteSnapshot }
    }
    guard Set(mutation.upserts.map(\.key)).count == mutation.upserts.count,
      Set(mutation.removedKeys).isDisjoint(with: mutation.upserts.map(\.key))
    else {
      throw SQLitePersistenceError.clipboardPersistenceInvalidWriteSnapshot
    }
    return try withImmediateTransaction {
      let storedRevision = try storedRecordGraphRevision()
      guard storedRevision == mutation.expectedRevision, (storedRevision ?? 0) < Int64.max else {
        throw SQLitePersistenceError.clipboardPersistenceRevisionConflict
      }
      let wasCatalog: Bool
      if mutation.preservesManifest {
        wasCatalog = true
      } else {
        let probe = try prepareCached("SELECT 1 FROM record_catalog_nodes LIMIT 1;")
        defer { sqlite3_reset(probe.sqliteStatement) }
        let hasCatalogNodes = sqlite3_step(probe.sqliteStatement) == SQLITE_ROW
        sqlite3_reset(probe.sqliteStatement)
        if hasCatalogNodes {
          wasCatalog = true
        } else if let stored = try storedRecordGraphMetadata() {
          let data = try localDataProtector.openBinary(
            stored.protectedGraph, context: Self.recordGraphProtectionContext)
          wasCatalog =
            (2...4).contains(
              (try? decoder.decode(RecordCatalogManifest.self, from: data).schemaVersion) ?? 0)
        } else {
          wasCatalog = false
        }
      }
      let nextRevision = (storedRevision ?? 0) + 1
      let manifestData: Data?
      if mutation.preservesManifest {
        guard storedRevision != nil else {
          throw SQLitePersistenceError.clipboardPersistenceInvalidWriteSnapshot
        }
        // Authenticate the small clock node instead of decrypting and decoding the entire manifest.
        let clock = try prepareCached(
          "SELECT payload FROM record_catalog_nodes WHERE key = 'bufferClock/input-sequence';")
        defer { sqlite3_reset(clock.sqliteStatement) }

        guard sqlite3_step(clock.sqliteStatement) == SQLITE_ROW,
          let sealed = try dataColumn(in: clock, index: 0, maximumByteCount: 256),
          try decoder.decode(
            UInt64.self,
            from: localDataProtector.openBinary(
              sealed, context: Self.catalogNodeContext("bufferClock/input-sequence"))) > 0
        else { throw SQLitePersistenceError.clipboardPersistenceInvalidWriteSnapshot }
        sqlite3_reset(clock.sqliteStatement)
        let update = try prepareCached("UPDATE record_graph_metadata SET revision = ? WHERE id = 1;")
        defer {
          sqlite3_reset(update.sqliteStatement)
          sqlite3_clear_bindings(update.sqliteStatement)
        }

        try bind([.int(nextRevision)], to: update)
        try step(update, expecting: SQLITE_DONE)
        manifestData = nil
      } else {
        let data = try encoder.encode(mutation.manifest)
        manifestData = data
        let sealed = try localDataProtector.sealBinary(
          data, context: Self.recordGraphProtectionContext)
        try upsertRecordGraphMetadata(protectedGraph: sealed, revision: nextRevision)
      }
      if !mutation.removedKeys.isEmpty {
        let statement = try prepareCached("DELETE FROM record_catalog_nodes WHERE key = ?;")
        defer {
          sqlite3_reset(statement.sqliteStatement)
          sqlite3_clear_bindings(statement.sqliteStatement)
        }
        for key in mutation.removedKeys {
          sqlite3_reset(statement.sqliteStatement)
          try bind([.text(key)], to: statement)
          try step(statement, expecting: SQLITE_DONE)
        }
      }
      if !mutation.upserts.isEmpty {
        let existingStatement: Statement? =
          mutation.preservesManifest && mutation.upserts.contains(where: { $0.kind == .activity })
          ? try prepareCached(
            "SELECT 1 FROM record_catalog_nodes WHERE key = ? AND kind = ? AND identifier = ?;")
          : nil
        let statement = try prepareCached(
          """
          INSERT INTO record_catalog_nodes (key, kind, identifier, payload) VALUES (?, ?, ?, ?)
          ON CONFLICT(key) DO UPDATE SET payload = excluded.payload;
          """)
        let readback = try prepareCached(
          "SELECT payload FROM record_catalog_nodes WHERE key = ? AND kind = ? AND identifier = ?;")
        defer {
          if let existingStatement {
            sqlite3_reset(existingStatement.sqliteStatement)
            sqlite3_clear_bindings(existingStatement.sqliteStatement)
          }
          sqlite3_reset(statement.sqliteStatement)
          sqlite3_clear_bindings(statement.sqliteStatement)
          sqlite3_reset(readback.sqliteStatement)
          sqlite3_clear_bindings(readback.sqliteStatement)
        }
        for node in mutation.upserts {
          if let existingStatement, node.kind == .activity {
            sqlite3_reset(existingStatement.sqliteStatement)
            try bind(
              [.text(node.key), .text(node.kind.rawValue), .text(node.id)],
              to: existingStatement
            )
            guard sqlite3_step(existingStatement.sqliteStatement) == SQLITE_ROW else {
              throw SQLitePersistenceError.clipboardPersistenceInvalidWriteSnapshot
            }
            sqlite3_reset(existingStatement.sqliteStatement)
          }
          guard node.id.utf8.count <= 128, node.value.count <= RecordCatalogNode.maximumValueByteCount else {
            throw SQLitePersistenceError.clipboardPersistenceInvalidWriteSnapshot
          }
          let sealed = try localDataProtector.sealBinary(
            node.value, context: Self.catalogNodeContext(node.key))
          sqlite3_reset(statement.sqliteStatement)
          try bind(
            [.text(node.key), .text(node.kind.rawValue), .text(node.id), .blob(sealed)], to: statement
          )
          try step(statement, expecting: SQLITE_DONE)
          sqlite3_reset(readback.sqliteStatement)
          try bind([.text(node.key), .text(node.kind.rawValue), .text(node.id)], to: readback)
          guard sqlite3_step(readback.sqliteStatement) == SQLITE_ROW,
            let persisted = try dataColumn(
              in: readback, index: 0, maximumByteCount: 4 * 1_024 * 1_024),
            try localDataProtector.openBinary(persisted, context: Self.catalogNodeContext(node.key))
              == node.value
          else {
            throw SQLitePersistenceError.clipboardPersistenceUnavailable
          }
          sqlite3_reset(readback.sqliteStatement)
        }
      }
      for id in mutation.removedPayloadBlobIDs { try deleteRecordPayloadBlob(blobID: id) }
      for blob in mutation.newPayloadBlobs {
        guard blob.payload.count == blob.reference.byteCount else {
          throw SQLitePersistenceError.clipboardPersistenceInvalidWriteSnapshot
        }
        let sealed = try localDataProtector.sealBinary(
          blob.payload, context: Self.recordPayloadProtectionContext(reference: blob.reference))
        try insertRecordPayloadBlob(
          PreparedRecordPayloadBlob(reference: blob.reference, protectedPayload: sealed))
        guard try readRecordPayload(blob.reference) == blob.payload else {
          throw SQLitePersistenceError.clipboardPersistenceUnavailable
        }
      }
      if let utterance = mutation.catalogedUtterance {
        let recordKey = "record/\(utterance.recordID.description)"
        let bindFact = try prepareCached(
          """
          UPDATE voice_utterance_facts SET record_key = ?, cataloged = 1
          WHERE run_id = ? AND (record_key IS NULL OR record_key = ?);
          """)
        defer {
          sqlite3_reset(bindFact.sqliteStatement)
          sqlite3_clear_bindings(bindFact.sqliteStatement)
        }
        try bind([.text(recordKey), .text(utterance.runID.uuidString), .text(recordKey)], to: bindFact)
        try step(bindFact, expecting: SQLITE_DONE)
        guard sqlite3_changes(sqlite3_db_handle(bindFact.sqliteStatement)) == 1 else {
          throw SQLitePersistenceError.clipboardPersistenceInvalidWriteSnapshot
        }
      }
      if let manifestData {
        guard let persistedManifest = try storedRecordGraphMetadata(),
          persistedManifest.revision == nextRevision,
          try localDataProtector.openBinary(
            persistedManifest.protectedGraph, context: Self.recordGraphProtectionContext)
            == manifestData
        else {
          throw SQLitePersistenceError.clipboardPersistenceUnavailable
        }
      }
      if !mutation.preservesManifest {
        let references = try catalogPayloadReferences()
        guard Set(references.map(\.recordID)) == Set(mutation.manifest.recordOrder) else {
          throw SQLitePersistenceError.clipboardPersistenceInvalidWriteSnapshot
        }
        if !wasCatalog {
          // A format transition verifies every retained payload before the old graph is retired.
          for reference in references { _ = try readRecordPayload(reference) }
          guard let readback = try readRecordCatalog(), readback.manifest == mutation.manifest
          else {
            throw SQLitePersistenceError.clipboardPersistenceUnavailable
          }
          try execute("DELETE FROM clipboard_image_blobs;")
          try execute("DELETE FROM clipboard_metadata WHERE id = 1;")
          try deleteLegacyClipboardRow()
        }
      }
      return nextRevision
    }
  }

  private func catalogPayloadReferences() throws -> [RecordGraphPersistenceBlobReference] {
    let statement = try prepareCached(
      "SELECT blob_id, record_id, payload_kind, plaintext_size FROM record_payload_blobs ORDER BY blob_id;"
    )
    defer { sqlite3_reset(statement.sqliteStatement) }

    let limits = RecordStorageLimits.productDefault
    var result: [RecordGraphPersistenceBlobReference] = []
    var bytes = 0
    while true {
      switch sqlite3_step(statement.sqliteStatement) {
      case SQLITE_DONE: return result
      case SQLITE_ROW:
        guard result.count < limits.maximumRecordCount,
          let blobID = textColumn(in: statement, index: 0).flatMap(UUID.init(uuidString:)),
          let recordID = textColumn(in: statement, index: 1).flatMap(UUID.init(uuidString:)),
          let kind = textColumn(in: statement, index: 2).flatMap(RecordPayloadKind.init(rawValue:))
        else {
          throw SQLitePersistenceError.clipboardPersistenceUnavailable
        }
        let size = sqlite3_column_int64(statement.sqliteStatement, 3)
        let maximum: Int
        switch kind {
        case .text: maximum = limits.maximumTextUTF8ByteCount
        case .image: maximum = limits.maximumImageByteCount
        case .files:
          maximum = limits.maximumTotalFileURLUTF8ByteCount * 6 + limits.maximumFileURLCount * 3 + 2
        }
        guard size > 0, size <= maximum, bytes <= limits.maximumTotalPayloadByteCount - Int(size)
        else {
          throw SQLitePersistenceError.clipboardPersistenceUnavailable
        }
        bytes += Int(size)
        result.append(
          .init(blobID: blobID, recordID: RecordID(recordID), kind: kind, byteCount: Int(size)))
      default: throw SQLitePersistenceError.clipboardPersistenceUnavailable
      }
    }
  }

  func commitVoiceUtteranceFact(_ fact: VoiceUtteranceFact) throws {
    guard fact.audio.count <= VoiceUtteranceFact.maximumAudioByteCount,
      fact.recognitionText.utf8.count <= 1_048_576,
      fact.payloadText.utf8.count <= 1_048_576,
      fact.provenance.workflowRunID == fact.runID,
      Int64(exactly: (fact.createdAt.timeIntervalSince1970 * 1000).rounded()) != nil
    else { throw VoiceUtteranceFactError.tooLarge }
    let body = StoredVoiceUtterance(fact)
    let encodedBody = try encoder.encode(body)
    guard encodedBody.count <= 4 * 1_024 * 1_024 else { throw VoiceUtteranceFactError.tooLarge }
    try withImmediateTransaction {
      try checkCancellation()
      if let stored = try readVoiceUtteranceFact(runID: fact.runID) {
        guard stored.matchesSpokenContent(fact) else { throw VoiceUtteranceFactError.immutable }
        return
      }
      let usage = try prepare(
        "SELECT count(*), coalesce(sum(plaintext_audio_size + plaintext_body_size), 0) FROM voice_utterance_facts;")
      defer { withExtendedLifetime(usage) {} }
      guard sqlite3_step(usage.sqliteStatement) == SQLITE_ROW else { throw SQLitePersistenceError.clipboardPersistenceUnavailable }
      let limits = RecordStorageLimits.productDefault
      guard sqlite3_column_int64(usage.sqliteStatement, 0) < limits.maximumRecordCount,
        sqlite3_column_int64(usage.sqliteStatement, 1) <= limits.maximumTotalPayloadByteCount - fact.audio.count - encodedBody.count
      else { throw VoiceUtteranceFactError.storageFull }
      let sealedBody = try localDataProtector.sealBinary(encodedBody, context: Self.voiceFactContext(fact.runID, field: "body"))
      let sealedAudio = try localDataProtector.sealBinary(fact.audio, context: Self.voiceFactContext(fact.runID, field: "audio"))
      let insert = try prepare(
        """
        INSERT INTO voice_utterance_facts (
          run_id, body, audio, plaintext_body_size, plaintext_audio_size, record_key
        ) VALUES (?, ?, ?, ?, ?, ?);
        """)
      defer { withExtendedLifetime(insert) {} }
      try bind(
        [
          .text(fact.runID.uuidString),
          .blob(sealedBody),
          .blob(sealedAudio),
          .int(Int64(encodedBody.count)),
          .int(Int64(fact.audio.count)),
          fact.existingRecordID.map { .text("record/\($0.description)") } ?? .null,
        ],
        to: insert
      )
      try step(insert, expecting: SQLITE_DONE)
      guard let stored = try readVoiceUtteranceFact(runID: fact.runID),
        StoredVoiceUtterance(stored) == body, stored.audio == fact.audio
      else { throw SQLitePersistenceError.clipboardPersistenceUnavailable }
    }
  }

  func loadVoiceUtteranceFact(runID: UUID) throws -> VoiceUtteranceFact? {
    try readVoiceUtteranceFact(runID: runID)
  }

  func pendingVoiceUtteranceRunIDs() throws -> [UUID] {
    let statement = try prepare(
      "SELECT run_id FROM voice_utterance_facts WHERE cataloged = 0 ORDER BY rowid;")
    defer { withExtendedLifetime(statement) {} }
    var ids: [UUID] = []
    while true {
      switch sqlite3_step(statement.sqliteStatement) {
      case SQLITE_DONE:
        return ids
      case SQLITE_ROW:
        guard ids.count < 100_000,
          let runID = textColumn(in: statement, index: 0).flatMap(UUID.init(uuidString:))
        else { throw SQLitePersistenceError.clipboardPersistenceUnavailable }
        ids.append(runID)
      default:
        throw SQLitePersistenceError.clipboardPersistenceUnavailable
      }
    }
  }

  private func readVoiceUtteranceFact(runID: UUID) throws -> VoiceUtteranceFact? {
    let statement = try prepare(
      """
      SELECT body, audio, plaintext_body_size, plaintext_audio_size
      FROM voice_utterance_facts WHERE run_id = ?;
      """)
    defer { withExtendedLifetime(statement) {} }
    try bind([.text(runID.uuidString)], to: statement)
    let status = sqlite3_step(statement.sqliteStatement)
    if status == SQLITE_DONE { return nil }
    guard status == SQLITE_ROW,
      let sealedBody = try dataColumn(in: statement, index: 0, maximumByteCount: 4 * 1_024 * 1_024),
      let sealedAudio = try dataColumn(in: statement, index: 1, maximumByteCount: 33 * 1_024 * 1_024),
      sqlite3_column_int64(statement.sqliteStatement, 2) > 0,
      sqlite3_column_int64(statement.sqliteStatement, 3) > 0
    else { throw SQLitePersistenceError.clipboardPersistenceUnavailable }
    let bodyData = try localDataProtector.openBinary(
      sealedBody, context: Self.voiceFactContext(runID, field: "body"))
    let audio = try localDataProtector.openBinary(
      sealedAudio, context: Self.voiceFactContext(runID, field: "audio"))
    guard bodyData.count == sqlite3_column_int64(statement.sqliteStatement, 2),
      audio.count == sqlite3_column_int64(statement.sqliteStatement, 3)
    else { throw SQLitePersistenceError.clipboardPersistenceUnavailable }
    let stored = try decoder.decode(StoredVoiceUtterance.self, from: bodyData)
    let fact = stored.fact(runID: runID, audio: audio)
    guard fact.runID == runID, fact.provenance.workflowRunID == runID else {
      throw SQLitePersistenceError.clipboardPersistenceUnavailable
    }
    return fact
  }

  private static func voiceFactContext(_ runID: UUID, field: String) -> LocalDataProtectionContext {
    LocalDataProtectionContext(
      namespace: "voice_utterance_facts", recordID: runID.uuidString, field: field)
  }

  private func validateCatalogManifest(_ manifest: RecordCatalogManifest) throws {
    let captureRules = manifest.captureRuleOrder ?? []
    guard (2...4).contains(manifest.schemaVersion), manifest.nextMembershipOrdinal > 0,
      manifest.recordOrder.count <= RecordStorageLimits.productDefault.maximumRecordCount,
      Set(manifest.recordOrder).count == manifest.recordOrder.count,
      manifest.collectionOrder.count <= RecordStorageLimits.productDefault.maximumCollectionCount,
      Set(manifest.collectionOrder).count == manifest.collectionOrder.count,
      captureRules.count <= RecordStorageLimits.productDefault.maximumCaptureRouteCount,
      Set(captureRules).count == captureRules.count
    else {
      throw SQLitePersistenceError.clipboardPersistenceInvalidWriteSnapshot
    }
  }

  private static func catalogNodeContext(_ key: String) -> LocalDataProtectionContext {
    LocalDataProtectionContext(namespace: "record_catalog_nodes", recordID: key, field: "payload")
  }
}

private struct StoredVoiceUtterance: Codable, Equatable {
  var recognitionText: String
  var payloadText: String
  var format: AudioFormat
  var durationSeconds: Double
  var createdAtMillis: Int64
  var provenance: RecordProvenance
  var collectionIDs: [RecordCollectionID]
  var existingRecordID: RecordID?
  var draftDestination: VoiceUtteranceFact.DraftDestination?

  init(_ fact: VoiceUtteranceFact) {
    recognitionText = fact.recognitionText
    payloadText = fact.payloadText
    format = fact.format
    durationSeconds = fact.durationSeconds
    let millis = (fact.createdAt.timeIntervalSince1970 * 1000).rounded()
    createdAtMillis = Int64(exactly: millis) ?? 0
    provenance = fact.provenance
    collectionIDs = fact.collectionIDs
    existingRecordID = fact.existingRecordID
    draftDestination = fact.draftDestination
  }

  func fact(runID: UUID, audio: Data) -> VoiceUtteranceFact {
    var fact = VoiceUtteranceFact(
      runID: runID,
      recognitionText: recognitionText,
      payloadText: payloadText,
      audio: audio,
      format: format,
      durationSeconds: durationSeconds,
      createdAt: Date(timeIntervalSince1970: Double(createdAtMillis) / 1000),
      provenance: provenance,
      collectionIDs: collectionIDs
    )
    fact.existingRecordID = existingRecordID
    fact.draftDestination = draftDestination
    return fact
  }
}
