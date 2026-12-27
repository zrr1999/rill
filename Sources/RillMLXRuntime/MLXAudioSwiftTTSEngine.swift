import RillSpeechContracts
import Foundation
import MLX
import MLXAudioCore
import MLXAudioTTS
import RillCore

struct MLXAudioSwiftTTSOutput: Sendable, Equatable {
  let audioFileURL: URL
  let sampleRate: Double
  let channelCount: Int
  let durationSeconds: Double
}

protocol MLXAudioSwiftTTSInferenceEngine: Sendable {
  func prepareTTS(
    modelID: String,
    downloadIfNeeded: Bool,
    progress: @escaping @Sendable (SpeechWorkerProgress) -> Void
  ) async throws -> String

  func synthesize(
    payload: SpeechWorkerSynthesisPayload
  ) async throws -> MLXAudioSwiftTTSOutput

  func releaseTTS(modelID: String) async throws
}

actor MLXAudioSwiftQwenTTSEngine: MLXAudioSwiftTTSInferenceEngine {
  private struct LoadedModel {
    let id: SpeechSynthesisModelID
    let model: Qwen3TTSModel
  }

  private let store: MLXAudioSwiftTTSModelStore
  private var loadedModels: [SpeechSynthesisModelID: LoadedModel] = [:]

  init(store: MLXAudioSwiftTTSModelStore = .init()) {
    self.store = store
  }

  func prepareTTS(
    modelID: String,
    downloadIfNeeded: Bool,
    progress: @escaping @Sendable (SpeechWorkerProgress) -> Void
  ) async throws -> String {
    #if !arch(arm64)
      throw MLXAudioSwiftRuntimeError.architectureUnsupported
    #else
      guard
        let id = SpeechSynthesisModelID(rawValue: modelID),
        SpeechSynthesisModelCatalog.supportedModelIdentifiers.contains(id.rawValue)
      else {
        throw MLXAudioSwiftRuntimeError.unsupportedModel(modelID)
      }
      if loadedModels[id] != nil {
        return id.rawValue
      }
      let descriptor = SpeechSynthesisModelCatalog.descriptor(for: id)
      let modelDirectory = try await store.modelDirectory(
        descriptor: descriptor,
        downloadIfNeeded: downloadIfNeeded,
        progress: progress
      )
      progress(.init(phase: .loading, completedUnitCount: 0, totalUnitCount: 1))
      let model: Qwen3TTSModel
      do {
        model = try await Qwen3TTSModel.fromModelDirectory(modelDirectory)
      } catch {
        throw MLXAudioSwiftRuntimeError.modelLoadFailed
      }
      loadedModels[id] = LoadedModel(id: id, model: model)
      progress(.init(phase: .loading, completedUnitCount: 1, totalUnitCount: 1))
      return id.rawValue
    #endif
  }

  func synthesize(
    payload: SpeechWorkerSynthesisPayload
  ) async throws -> MLXAudioSwiftTTSOutput {
    _ = try await prepareTTS(
      modelID: payload.modelID,
      downloadIfNeeded: payload.downloadIfNeeded,
      progress: { _ in }
    )
    guard let modelID = SpeechSynthesisModelID(rawValue: payload.modelID),
      let loadedModel = loadedModels[modelID]
    else {
      throw MLXAudioSwiftRuntimeError.modelLoadFailed
    }
    guard
      let voice = Qwen3TTSVoice(rawValue: payload.voice),
      SpeechSynthesisRequest(
        runID: payload.runID,
        text: payload.text,
        provider: .qwen3,
        voice: voice.rawValue,
        language: payload.language
      ).isValid
    else {
      throw MLXAudioSwiftRuntimeError.invalidText
    }
    let language = Self.resolvedLanguage(payload.language, text: payload.text)
    let outputURL = FileManager.default.temporaryDirectory.appendingPathComponent(
      "rill-speech-\(payload.runID.uuidString.lowercased())-\(UUID().uuidString.lowercased()).wav"
    )
    do {
      let audio = try await loadedModel.model.generate(
        text: payload.text,
        voice: voice.rawValue,
        refAudio: nil,
        refText: nil,
        language: language,
        generationParameters: loadedModel.model.defaultGenerationParameters
      )
      try Task.checkCancellation()
      let samples = audio.asArray(Float.self)
      guard !samples.isEmpty, samples.allSatisfy(\.isFinite) else {
        throw MLXAudioSwiftRuntimeError.synthesisFailed
      }
      try AudioUtils.writeWavFile(
        samples: samples,
        sampleRate: loadedModel.model.sampleRate,
        fileURL: outputURL
      )
      let output = MLXAudioSwiftTTSOutput(
        audioFileURL: outputURL,
        sampleRate: Double(loadedModel.model.sampleRate),
        channelCount: 1,
        durationSeconds: Double(samples.count) / Double(loadedModel.model.sampleRate)
      )
      // The WAV and scalar metadata are independent of MLX generation buffers.
      Memory.clearCache()
      return output
    } catch is CancellationError {
      try? FileManager.default.removeItem(at: outputURL)
      throw CancellationError()
    } catch {
      try? FileManager.default.removeItem(at: outputURL)
      if let runtimeError = error as? MLXAudioSwiftRuntimeError {
        throw runtimeError
      }
      throw MLXAudioSwiftRuntimeError.synthesisFailed
    }
  }

  func releaseTTS(modelID: String) async throws {
    guard let id = SpeechSynthesisModelID(rawValue: modelID),
      SpeechSynthesisModelCatalog.supportedModelIdentifiers.contains(modelID)
    else {
      throw MLXAudioSwiftRuntimeError.unsupportedModel(modelID)
    }
    loadedModels.removeValue(forKey: id)
    Memory.clearCache()
  }

  private static func resolvedLanguage(_ language: String?, text: String) -> String {
    switch language?.lowercased() {
    case "zh", "zh-cn", "zh-hans", "cmn":
      return "Chinese"
    case "en", "en-us", "en-gb":
      return "English"
    case "ja", "ja-jp":
      return "Japanese"
    case "ko", "ko-kr":
      return "Korean"
    case let value? where !value.isEmpty && value != "auto":
      return value
    default:
      return text.unicodeScalars.contains(where: {
        (0x3400...0x4DBF).contains($0.value)
          || (0x4E00...0x9FFF).contains($0.value)
      }) ? "Chinese" : "English"
    }
  }
}

struct MLXAudioSwiftTTSModelStore: Sendable {
  let modelRootURL: URL
  let hubCacheRootURL: URL

  init(
    modelRootURL: URL = SpeechSynthesisModelInventory.defaultModelRootURL(),
    hubCacheRootURL: URL = ModelFiles.defaultHubCacheRootURL()
  ) {
    self.modelRootURL = modelRootURL
    self.hubCacheRootURL = hubCacheRootURL
  }

  func installedModelIdentifiers(
    descriptors: [SpeechSynthesisModelDescriptor]
  ) -> Set<String> {
    SpeechSynthesisModelInventory.installedModelIdentifiers(
      descriptors: descriptors,
      modelRootURL: modelRootURL
    )
  }

  func modelDirectory(
    descriptor: SpeechSynthesisModelDescriptor,
    downloadIfNeeded: Bool,
    progress: @escaping @Sendable (SpeechWorkerProgress) -> Void
  ) async throws -> URL {
    let publication = SpeechSynthesisModelInventory.publicationURL(for: descriptor, modelRootURL: modelRootURL)
    return try await ModelFiles.resolve(
      publication, modelID: descriptor.id.rawValue, downloadIfNeeded: downloadIfNeeded,
      legacyStagingExtensions: ["partial"]
    ) { existing in
      try SpeechSynthesisModelInventory.validatePublication(existing, descriptor: descriptor, verifyDigests: false)
    } prepare: { staging in
      try await ModelFiles.downloadSpeechModel(
        modelID: descriptor.id.rawValue, repository: descriptor.repository, revision: descriptor.revision,
        files: descriptor.files.map(\.path), to: staging, cache: hubCacheRootURL, attempts: 3,
        estimatedBytes: descriptor.approximateDownloadByteCount, progress: progress)
      try SpeechSynthesisModelInventory.receiptData(for: descriptor).write(
        to: staging.appendingPathComponent(SpeechSynthesisModelInventory.receiptFileName), options: .atomic)
      guard try SpeechSynthesisModelInventory.validatePublication(staging, descriptor: descriptor, verifyDigests: true) else {
        throw MLXAudioSwiftRuntimeError.invalidModelStore
      }
    }
  }
}
