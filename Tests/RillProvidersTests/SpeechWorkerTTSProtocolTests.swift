@testable import RillSpeechContracts
@testable import RillSpeech
import Foundation
import XCTest

@testable import RillCore
@testable import RillProviders

final class SpeechWorkerTTSProtocolTests: XCTestCase {
  func testTTSModelCatalogOffersOnlyPinnedInt8SizesAndDefaultsToCompact() {
    let compact = SpeechSynthesisModelCatalog.qwen3TTS06BCustomVoiceInt8
    let large = SpeechSynthesisModelCatalog.qwen3TTS17BCustomVoiceInt8
    XCTAssertEqual(SpeechSynthesisModelCatalog.supportedModels, [compact, large])
    XCTAssertEqual(SpeechSynthesisModelCatalog.defaultModel, compact)
    XCTAssertEqual(compact.repository, "mlx-community/Qwen3-TTS-12Hz-0.6B-CustomVoice-8bit")
    XCTAssertEqual(large.repository, "mlx-community/Qwen3-TTS-12Hz-1.7B-CustomVoice-8bit")
    XCTAssertEqual(compact.revision, "049ef77fe8816b536193c0c25f9a214d17921282")
    XCTAssertEqual(large.revision, "41d3337e8b7f2843a75841595fc14e4b9a7a4b96")
    XCTAssertEqual(compact.files.reduce(UInt64(0)) { $0 + $1.byteCount }, 1_973_572_801)
    XCTAssertEqual(large.files.reduce(UInt64(0)) { $0 + $1.byteCount }, 3_080_138_901)
    for model in [compact, large] {
      XCTAssertEqual(SpeechSynthesisModelCatalog.descriptor(for: model.id), model)
    }
  }

  func testTTSModelSelectionAndWorkerRejectRetiredModels() {
    let source = SpeechSynthesisModelSelectionSource()
    let compact = SpeechSynthesisModelID.qwen3TTS06BCustomVoiceInt8.rawValue
    let large = SpeechSynthesisModelID.qwen3TTS17BCustomVoiceInt8.rawValue
    XCTAssertEqual(source.currentModelIdentifier(), compact)
    XCTAssertTrue(source.selectModel(large))
    for id in ["qwen3-tts-0.6b-customvoice-mlx-4bit", "qwen3-tts-0.6b-customvoice-mlx-bf16", "unreviewed"] {
      XCTAssertEqual(SpeechSynthesisModelSelectionSource(modelIdentifier: id).currentModelIdentifier(), compact)
      XCTAssertFalse(source.selectModel(id))
      XCTAssertEqual(source.currentModelIdentifier(), large)
      let request = SpeechWorkerRequest(
        requestID: UUID(), generation: 1,
        ttsModelPreparationPayload: .init(modelID: id, downloadIfNeeded: true)
      )
      XCTAssertThrowsError(try SpeechWorkerProtocolCodec.encodeRequestLine(request)) { error in
        XCTAssertEqual(error as? SpeechWorkerProtocolError, .invalidRequest)
      }
    }
  }

  func testProtocolVersionAndTTSOperationsRoundTrip() throws {
    XCTAssertEqual(SpeechWorkerProtocol.version, 5)
    let modelID = SpeechSynthesisModelCatalog.qwen3TTS17BCustomVoiceInt8.id.rawValue
    let prepare = SpeechWorkerRequest(
      requestID: UUID(),
      generation: 1,
      ttsModelPreparationPayload: SpeechWorkerModelPreparationPayload(
        modelID: modelID,
        downloadIfNeeded: true
      )
    )
    let synthesis = SpeechWorkerRequest(
      requestID: UUID(),
      generation: 2,
      synthesisPayload: SpeechWorkerSynthesisPayload(
        runID: UUID(),
        modelID: modelID,
        text: "你好 Rill",
        voice: Qwen3TTSVoice.vivian.rawValue,
        language: "zh-CN"
      )
    )
    let release = SpeechWorkerRequest(
      requestID: UUID(),
      generation: 3,
      releaseTTSModelID: modelID
    )

    for request in [prepare, synthesis, release] {
      let encoded = try SpeechWorkerProtocolCodec.encodeRequestLine(request)
      XCTAssertEqual(
        try SpeechWorkerProtocolCodec.decodeRequestLine(encoded.dropLast()),
        request
      )
    }

    let response = SpeechWorkerResponse.synthesized(
      request: synthesis,
      result: SpeechWorkerSynthesisResult(
        audioFilePath: "/tmp/rill-speech-protocol.wav",
        sampleRate: 24_000,
        channelCount: 1,
        durationSeconds: 0.5
      )
    )
    let encodedResponse = try SpeechWorkerProtocolCodec.encodeResponseLine(response)
    XCTAssertEqual(
      try SpeechWorkerProtocolCodec.decodeResponseLine(encodedResponse.dropLast()),
      response
    )
  }

  func testSynthesisRequestRejectsUnboundedText() {
    let request = SpeechWorkerRequest(
      requestID: UUID(),
      generation: 1,
      synthesisPayload: SpeechWorkerSynthesisPayload(
        runID: UUID(),
        modelID: SpeechSynthesisModelCatalog.qwen3TTS06BCustomVoiceInt8.id.rawValue,
        text: String(
          repeating: "x",
          count: SpeechSynthesisRequest.maximumTextScalarCount + 1
        ),
        voice: Qwen3TTSVoice.ryan.rawValue,
        language: "en-US"
      )
    )

    XCTAssertThrowsError(try SpeechWorkerProtocolCodec.encodeRequestLine(request)) { error in
      XCTAssertEqual(error as? SpeechWorkerProtocolError, .invalidRequest)
    }
  }
}
