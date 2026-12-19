import Foundation
import XCTest

@testable import RillCore

final class RecordModelsTests: XCTestCase {
  func testHeaderPreviewsKeepWholeCharactersWithinTheUTF8Budget() {
    let provenance = RecordProvenance(source: .init(kind: .user))
    let prefix = String(repeating: "😀", count: 255) + "ab"
    for suffix in ["😀", "e\u{301}", "👩‍💻"] {
      let name = prefix + suffix
      for payload in [RecordPayload.text(name), .files([URL(fileURLWithPath: "/tmp/" + name)])] {
        let header = RecordHeader(record: Record(payload: payload, provenance: provenance), byteCount: name.utf8.count)
        XCTAssertEqual(header.preview, prefix)
      }
    }
    let exact = prefix + "é"
    let header = RecordHeader(record: Record(payload: .text(exact), provenance: provenance), byteCount: exact.utf8.count)
    XCTAssertEqual(header.preview, exact)
    XCTAssertEqual(header.preview.utf8.count, 1_024)
  }

  func testLegacyByteSlicedPreviewsExposeAnIntactPrefixWithoutOpeningThePayload() throws {
    let prefix = String(repeating: "😀", count: 255)
    for tail in ["a😀", "ab😀", "abc😀", "abce\u{301}"] {
      let text = prefix + tail
      let header = RecordHeader(
        record: Record(payload: .text(text), provenance: .init(source: .init(kind: .user))), byteCount: text.utf8.count)
      var old = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(header)) as? [String: Any])
      old.removeValue(forKey: "previewEndsAtCharacterBoundary")
      old["preview"] = String(decoding: text.utf8.prefix(1_024), as: UTF8.self)
      let decoded = try JSONDecoder().decode(RecordHeader.self, from: JSONSerialization.data(withJSONObject: old))
      XCTAssertTrue(text.hasPrefix(decoded.preview))
      XCTAssertTrue(decoded.preview.hasPrefix(prefix))
      XCTAssertLessThanOrEqual(decoded.preview.utf8.count, 1_024)
      XCTAssertFalse(decoded.preview.contains("\u{FFFD}"))
    }
    let literal = prefix + "a\u{FFFD}"
    let header = RecordHeader(
      record: Record(payload: .text(literal), provenance: .init(source: .init(kind: .user))), byteCount: literal.utf8.count)
    let reopened = try JSONDecoder().decode(RecordHeader.self, from: JSONEncoder().encode(header))
    XCTAssertEqual(reopened.preview, literal)
  }

  func testCollectionPresetsMapToOrthogonalPolicies() {
    XCTAssertEqual(RecordCollectionPreset.stack.selectionPolicy, .newestFirst)
    XCTAssertEqual(
      RecordCollectionPreset.stack.consumptionPolicy,
      .consumeAfterSuccessfulDelivery
    )
    XCTAssertEqual(RecordCollectionPreset.queue.selectionPolicy, .oldestFirst)
    XCTAssertEqual(
      RecordCollectionPreset.queue.consumptionPolicy,
      .consumeAfterSuccessfulDelivery
    )
    XCTAssertEqual(RecordCollectionPreset.list.selectionPolicy, .manual)
    XCTAssertEqual(RecordCollectionPreset.list.consumptionPolicy, .retain)
  }

  func testCollectionCanUseNonPresetPolicyCombination() {
    let collection = RecordCollection(
      name: "Review",
      selectionPolicy: .oldestFirst,
      consumptionPolicy: .retain
    )

    XCTAssertNil(collection.matchingPreset)
  }

  func testRecordPayloadAndIdentityRoundTrip() throws {
    let record = Record(
      payload: .files([
        URL(fileURLWithPath: "/tmp/one"),
        URL(fileURLWithPath: "/tmp/two"),
      ]),
      provenance: RecordProvenance(
        source: RecordSourceIdentity(kind: .systemClipboard),
        sourceBundleIdentifier: "com.example.Source"
      )
    )

    let decoded = try JSONDecoder().decode(
      Record.self,
      from: JSONEncoder().encode(record)
    )

    XCTAssertEqual(decoded, record)
    XCTAssertEqual(decoded.payload.kind, .files)
  }
}
