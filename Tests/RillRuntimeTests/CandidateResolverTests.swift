@testable import RillRecords

@testable import RillCore
@testable import RillWorkflows
import XCTest

final class CandidateResolverTests: XCTestCase {
  func testAcceptsSelectionWhileRequestDeliveryIsBlocked() async {
    for selected in 0..<2 {
      let eventBus = EventBus(maxBufferedEvents: 1)
      let resolver = CandidateResolver(eventBus: eventBus)
      let caseData = makeCase(timeoutSeconds: 5)
      let candidateSet = caseData.recognitionResult.candidateSets[0]
      let barrier = UUID()
      await eventBus.publishBarrier(barrier)

      let task = await startResolution(caseData, resolver: resolver, eventBus: eventBus)
      let waiting = await eventBus.pendingLifecycleEventCount
      XCTAssertEqual(waiting, 1)
      let accepted = await resolver.accept(
        caseID: caseData.id, selections: [candidateSet.id: candidateSet.candidates[selected].id])
      XCTAssertTrue(accepted)

      var deliveries = eventBus.lifecycleDeliveryStream.makeAsyncIterator()
      let firstDelivery = await deliveries.next()
      XCTAssertEqual(firstDelivery, .barrier(barrier))
      let outcome = await task.value
      XCTAssertTrue(outcome.resolvedByUser)
      XCTAssertEqual(outcome.result.bestText, candidateSet.candidates[selected].text)
      let pendingCount = await resolver.pendingCountForTesting
      XCTAssertEqual(pendingCount, 0)
    }
  }

  func testUnknownAndCompletedCasesCannotCreateBufferedDecisions() async {
    let eventBus = EventBus()
    let resolver = CandidateResolver(eventBus: eventBus)
    let unknownID = UUID()

    let acceptedUnknown = await resolver.accept(caseID: unknownID, selections: [:])
    let dismissedUnknown = await resolver.dismiss(caseID: unknownID)
    let unknownPendingCount = await resolver.pendingCountForTesting
    XCTAssertFalse(acceptedUnknown)
    XCTAssertFalse(dismissedUnknown)
    XCTAssertEqual(unknownPendingCount, 0)

    let caseData = makeCase(timeoutSeconds: 5)
    let task = await startResolution(caseData, resolver: resolver, eventBus: eventBus)
    let dismissedPending = await resolver.dismiss(caseID: caseData.id)
    XCTAssertTrue(dismissedPending)
    _ = await task.value

    let dismissedCompleted = await resolver.dismiss(caseID: caseData.id)
    let acceptedCompleted = await resolver.accept(caseID: caseData.id, selections: [:])
    let completedPendingCount = await resolver.pendingCountForTesting
    XCTAssertFalse(dismissedCompleted)
    XCTAssertFalse(acceptedCompleted)
    XCTAssertEqual(completedPendingCount, 0)
  }

  func testTimeoutUsesDefaultsAndRemovesPendingState() async {
    let resolver = CandidateResolver(eventBus: EventBus())
    let caseData = makeCase(timeoutSeconds: 0.01)

    let outcome = await resolver.resolve(caseData)

    XCTAssertFalse(outcome.resolvedByUser)
    XCTAssertEqual(outcome.result.bestText, "Jon")
    let pendingCount = await resolver.pendingCountForTesting
    XCTAssertEqual(pendingCount, 0)
  }

  func testParentCancellationFinishesWithoutWaitingForConfiguredTimeout() async {
    let eventBus = EventBus()
    let resolver = CandidateResolver(eventBus: eventBus)
    let caseData = makeCase(timeoutSeconds: 300)
    let clock = ContinuousClock()
    let task = await startResolution(caseData, resolver: resolver, eventBus: eventBus)

    let startedAt = clock.now
    task.cancel()
    let outcome = await task.value

    XCTAssertLessThan(startedAt.duration(to: clock.now), .seconds(1))
    XCTAssertFalse(outcome.resolvedByUser)
    XCTAssertEqual(outcome.result.bestText, "Jon")
    let pendingCount = await resolver.pendingCountForTesting
    XCTAssertEqual(pendingCount, 0)
  }

  // The ordinary stream sees the request without draining the lifecycle barrier.
  private func startResolution(
    _ caseData: CandidateResolutionCase,
    resolver: CandidateResolver,
    eventBus: EventBus
  ) async -> Task<CandidateResolver.ResolutionOutcome, Never> {
    let events = await eventBus.stream()
    let requested = expectation(description: "Candidate resolution requested")
    let observer = Task {
      var iterator = events.makeAsyncIterator()
      let event = await iterator.next()
      XCTAssertEqual(event, .candidateResolutionRequested(caseData))
      requested.fulfill()
    }
    let task = Task { await resolver.resolve(caseData) }
    await fulfillment(of: [requested], timeout: 2)
    observer.cancel()
    return task
  }

  private func makeCase(timeoutSeconds: Double) -> CandidateResolutionCase {
    let candidateSet = CandidateSet(
      surfaceText: "Jon",
      range: TextRange(lowerBound: 0, upperBound: 3),
      candidates: [
        Candidate(text: "Jon", confidence: 0.45, source: .asr),
        Candidate(text: "John", confidence: 0.43, source: .asr),
      ]
    )
    return CandidateResolutionCase(
      runID: UUID(),
      recognitionResult: RecognitionResult(
        rawText: "Jon",
        bestText: "Jon",
        candidateSets: [candidateSet]
      ),
      policy: UncertaintyPolicy(
        mode: .blocking,
        confidenceThreshold: 0.7,
        timeoutSeconds: timeoutSeconds
      )
    )
  }
}
