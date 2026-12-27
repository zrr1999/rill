import Foundation
import RillSpeechContracts

private struct MLXAudioSwiftModelReceipt: Codable, Equatable {
  let schemaVersion: Int
  let modelID: String
  let repository: String
  let revision: String
  let files: [MLXAudioModelFile]
}

struct MLXAudioSwiftModelStore: Sendable {
  static let receiptFileName = ".rill-mlx-audio-swift-model.json"
  static let generatedFileNames = ["tokenizer.json"]

  let modelRootURL: URL
  let hubCacheRootURL: URL

  init(
    modelRootURL: URL = LocalSpeechModelCatalog.defaultModelRootURL(),
    hubCacheRootURL: URL = ModelFiles.defaultHubCacheRootURL()
  ) {
    self.modelRootURL = modelRootURL
    self.hubCacheRootURL = hubCacheRootURL
  }

  func modelDirectory(
    descriptor: MLXAudioModelDescriptor,
    downloadIfNeeded: Bool,
    progress: @escaping @Sendable (SpeechWorkerProgress) -> Void = { _ in }
  ) async throws -> URL {
    // Keep a Rill-owned, exact-revision publication directory. The
    // mlx-audio-swift 0.1.3 loader consumes it directly without re-resolving the
    // repository name or contacting a moving branch.
    let publicationParentURL =
      modelRootURL.appendingPathComponent("mlx-audio", isDirectory: true)
    let publicationURL = publicationParentURL.appendingPathComponent(
      descriptor.repository.replacingOccurrences(of: "/", with: "_"),
      isDirectory: true
    )
    return try await ModelFiles.resolve(
      publicationURL, modelID: descriptor.id.rawValue, downloadIfNeeded: downloadIfNeeded,
      legacyStagingExtensions: ["partial", "replaced"]
    ) { existing in
      guard ModelFiles.isRegularDirectory(existing) else { return false }
      try Self.removeGeneratedFiles(at: existing)
      return try Self.validatePublishedModel(at: existing, descriptor: descriptor)
        || Self.repairReceiptForAuthenticatedFiles(at: existing, descriptor: descriptor)
    } prepare: { staging in
      try ModelFiles.preparePrivateDirectory(modelRootURL)
      try await ModelFiles.downloadSpeechModel(
        modelID: descriptor.id.rawValue, repository: descriptor.repository, revision: descriptor.revision,
        files: descriptor.files.map(\.path), to: staging, cache: hubCacheRootURL,
        estimatedBytes: descriptor.approximateDownloadByteCount, progress: progress)
      try Self.receiptData(for: descriptor).write(
        to: staging.appendingPathComponent(Self.receiptFileName), options: .atomic)
      guard try Self.validatePublishedModel(at: staging, descriptor: descriptor) else {
        throw MLXAudioSwiftRuntimeError.invalidModelStore
      }
    }
  }

  static func validatePublishedModel(
    at directory: URL,
    descriptor: MLXAudioModelDescriptor,
    verifyDigests: Bool = true
  ) throws -> Bool {
    guard ModelFiles.isRegularDirectory(directory) else {
      return false
    }
    let receiptURL = directory.appendingPathComponent(receiptFileName)
    let receiptValues = try? receiptURL.resourceValues(
      forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
    )
    guard receiptValues?.isRegularFile == true,
      receiptValues?.isSymbolicLink != true,
      let receiptSize = receiptValues?.fileSize,
      receiptSize > 0,
      receiptSize <= 32 * 1_024
    else {
      return false
    }
    guard
      let receipt = try? JSONDecoder().decode(
        MLXAudioSwiftModelReceipt.self,
        from: Data(contentsOf: receiptURL)
      ), receipt == Self.receipt(for: descriptor)
    else {
      return false
    }
    return try validateFileInventory(
      at: directory,
      descriptor: descriptor,
      verifyDigests: verifyDigests
    )
  }

  static func receiptData(
    for descriptor: MLXAudioModelDescriptor
  ) throws -> Data {
    try JSONEncoder().encode(receipt(for: descriptor))
  }

  static func repairReceiptForAuthenticatedFiles(
    at directory: URL,
    descriptor: MLXAudioModelDescriptor
  ) throws -> Bool {
    guard
      try validateFileInventory(
        at: directory,
        descriptor: descriptor,
        verifyDigests: true
      )
    else {
      return false
    }
    try receiptData(for: descriptor).write(
      to: directory.appendingPathComponent(receiptFileName),
      options: .atomic
    )
    return try validatePublishedModel(
      at: directory,
      descriptor: descriptor,
      verifyDigests: false
    )
  }

  static func removeGeneratedFiles(at directory: URL) throws {
    guard ModelFiles.isRegularDirectory(directory) else { return }
    let generatedNames = Set(generatedFileNames)
    let entries = try FileManager.default.contentsOfDirectory(
      at: directory,
      includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
      options: []
    )
    for entry in entries where generatedNames.contains(entry.lastPathComponent) {
      let values = try entry.resourceValues(
        forKeys: [.isRegularFileKey, .isSymbolicLinkKey]
      )
      guard values.isRegularFile == true || values.isSymbolicLink == true else {
        continue
      }
      try FileManager.default.removeItem(at: entry)
    }
  }

  private static func receipt(
    for descriptor: MLXAudioModelDescriptor
  ) -> MLXAudioSwiftModelReceipt {
    MLXAudioSwiftModelReceipt(
      schemaVersion: 2,
      modelID: descriptor.id.rawValue,
      repository: descriptor.repository,
      revision: descriptor.revision,
      files: descriptor.files
    )
  }

  private static func validateFileInventory(
    at directory: URL,
    descriptor: MLXAudioModelDescriptor,
    verifyDigests: Bool
  ) throws -> Bool {
    guard ModelFiles.isRegularDirectory(directory) else { return false }
    let fileNames = descriptor.files.map(\.path)
    guard
      !fileNames.isEmpty,
      Set(fileNames).count == fileNames.count,
      fileNames.allSatisfy({
        !$0.isEmpty
          && !$0.contains("/")
          && !$0.contains("\\")
          && $0 != receiptFileName
          && !generatedFileNames.contains($0)
      })
    else {
      return false
    }

    let entries = try FileManager.default.contentsOfDirectory(
      at: directory,
      includingPropertiesForKeys: nil,
      options: []
    )
    let expectedNames = Set(fileNames + [receiptFileName])
    guard entries.count == expectedNames.count,
      Set(entries.map(\.lastPathComponent)) == expectedNames
    else {
      return false
    }

    for file in descriptor.files {
      let fileURL = directory.appendingPathComponent(file.path)
      let values = try fileURL.resourceValues(
        forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
      )
      guard
        values.isRegularFile == true,
        values.isSymbolicLink != true,
        let fileSize = values.fileSize,
        fileSize >= 0,
        UInt64(fileSize) == file.byteCount
      else {
        return false
      }
      if verifyDigests,
        try ModelFiles.sha256(fileURL) != file.sha256.lowercased()
      {
        return false
      }
    }

    let receiptValues = try directory.appendingPathComponent(receiptFileName)
      .resourceValues(
        forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
      )
    return receiptValues.isRegularFile == true
      && receiptValues.isSymbolicLink != true
      && (receiptValues.fileSize ?? 0) > 0
      && (receiptValues.fileSize ?? 0) <= 32 * 1_024
  }
}
