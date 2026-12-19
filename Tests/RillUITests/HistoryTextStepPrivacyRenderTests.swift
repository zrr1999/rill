import AppKit
import ApplicationServices
import RillTestSupport
import SwiftUI
import XCTest
@testable import RillCore
@testable import RillUI

@MainActor
final class HistoryTextStepPrivacyRenderTests: NativeAccessibilityTestCase {
  func testDesktopTextStepUsesTheSamePrivacyPolicyForRenderedAndAccessibleText() async throws {
    guard try await requireAccessibilityDesktop() else { return }

    let privateBody = String(repeating: "recognized words ", count: 45) + "PRIVATE-TAIL-SENTINEL"
    let step = WorkflowTextStep(
      kind: .llmRewrite,
      outputText: privateBody,
      tokenUsage: .init(inputTokens: 1, outputTokens: 2),
      durationMilliseconds: 300
    )

    for language in AppLanguage.allCases {
      for mode in PrivacyHistoryPreviewMode.allCases {
        let window = desktopTestPanel(size: NSSize(width: 620, height: 480))
        window.title = "History text privacy " + UUID().uuidString
        window.contentView = NSHostingView(
          rootView: HistoryTextStepsView(steps: [step], previewMode: mode, language: language)
            .padding(20)
        )
        await present(window)
        let accessible = accessibilityText(window)
        switch mode {
        case .disabled:
          XCTAssertFalse(accessible.contains("recognized words"))
          XCTAssertFalse(accessible.contains("PRIVATE-TAIL-SENTINEL"))
        case .restricted:
          XCTAssertFalse(accessible.contains("PRIVATE-TAIL-SENTINEL"))
        case .full:
          XCTAssertTrue(accessible.contains("PRIVATE-TAIL-SENTINEL"))
        }
        window.close()
      }
    }
  }
}
