import Foundation
import Testing
@testable import RillCore
@testable import RillWorkflows
@testable import RillRecords
@testable import RillKnowledge

struct MemoryMaintenanceRunnerTests {
  @Test func retiredEligibilityCheckCannotCancelTheNextSession() async throws {
    let repository = MaintenanceRepositoryProbe()
    let first = MaintenanceProviderProbe(), second = MaintenanceProviderProbe()
    let firstToken = ContextReferenceAuthorization(providerFingerprint: "first")
    let secondToken = ContextReferenceAuthorization(providerFingerprint: "second")
    let poll = PausedMaintenancePoll()
    let retired = AsyncStream<Void>.makeStream()
    let runner = MemoryMaintenanceRunner(repository: repository, eligible: { await poll.check() }) {
      if MonitorLifetime.current != nil {
        return .init(authorization: firstToken, workflowIDs: [], consolidator: first)
      }
      return .init(authorization: secondToken, workflowIDs: [], consolidator: second)
    }
    let runA = Task {
      await MonitorLifetime.$current.withValue(MonitorLifetime(retired.continuation)) { await runner.runIfEligible() }
    }
    await first.waitUntilEntered()
    let entered = await poll.pauseNext()
    for await _ in entered {}
    await first.release()
    await runA.value
    #expect(await repository.commits == 1)
    firstToken.revoke()

    let runB = Task { await runner.runIfEligible() }
    await second.waitUntilEntered()
    await poll.resume()
    // The suspended monitor is the last task retaining A's task-local value.
    for await _ in retired.stream {}
    await second.release()
    await runB.value
    #expect(secondToken.isValid)
    #expect(await repository.commits == 2)
    await runner.shutdown()
  }

  @Test func interruptedRequestDoesNotConsumeAnotherBudgetWhileItsSlotIsOccupied() async throws {
    let repository = MaintenanceRepositoryProbe()
    let provider = MaintenanceProviderProbe()
    let token = ContextReferenceAuthorization(providerFingerprint: "fixture")
    let runner = MemoryMaintenanceRunner(
      repository: repository, eligible: { true },
      session: {
        MemoryMaintenanceSession(authorization: token, workflowIDs: [], consolidator: provider)
      })
    let first = Task { await runner.runIfEligible() }
    await provider.waitUntilEntered()
    await runner.interrupt()
    await first.value
    await runner.runIfEligible()
    #expect(await repository.preparations == 1)
    #expect(await repository.commits == 0)
    await provider.release()
    await runner.shutdown()
    #expect(await repository.commits == 0)
  }

  @Test func activityPreemptsUncooperativeBackgroundRequestAndDiscardsItsLateResult() async throws {
    let repository = MaintenanceRepositoryProbe()
    let activity = MaintenanceActivityProbe()
    let provider = MaintenanceProviderProbe()
    let token = ContextReferenceAuthorization(providerFingerprint: "fixture")
    let runner = MemoryMaintenanceRunner(
      repository: repository, eligible: { await activity.idle },
      session: {
        MemoryMaintenanceSession(authorization: token, workflowIDs: [], consolidator: provider)
      })
    await runner.runIfEligible()
    #expect(await repository.preparations == 0)
    await activity.setIdle(true)
    let running = Task { await runner.runIfEligible() }
    let deadline = ContinuousClock.now.advanced(by: .seconds(2))
    while await !provider.entered && ContinuousClock.now < deadline { await Task.yield() }
    #expect(await provider.entered)
    let start = ContinuousClock.now
    await activity.setIdle(false)
    await running.value
    #expect(start.duration(to: .now) < .seconds(1))
    await provider.release()
    #expect(await repository.commits == 0)
    #expect(await repository.preparations == 1)
    await runner.shutdown()
  }
}

private actor MaintenanceActivityProbe {
  var idle = false
  func setIdle(_ value: Bool) { idle = value }
}

private final class MonitorLifetime: Sendable {
  @TaskLocal static var current: MonitorLifetime?
  let retired: AsyncStream<Void>.Continuation
  init(_ retired: AsyncStream<Void>.Continuation) { self.retired = retired }
  deinit { retired.finish() }
}

private actor PausedMaintenancePoll {
  private var entered: AsyncStream<Void>.Continuation?
  private var pending: CheckedContinuation<Bool, Never>?

  func pauseNext() -> AsyncStream<Void> {
    let signal = AsyncStream<Void>.makeStream()
    entered = signal.continuation
    return signal.stream
  }

  func check() async -> Bool {
    guard let entered else { return true }
    self.entered = nil
    return await withCheckedContinuation {
      pending = $0
      entered.finish()
    }
  }

  func resume() {
    pending?.resume(returning: true)
    pending = nil
  }
}
private actor MaintenanceProviderProbe: MemoryConsolidating {
  private(set) var entered = false
  private var continuation: CheckedContinuation<MemoryConsolidationResult, Never>?
  private var entryWaiters: [CheckedContinuation<Void, Never>] = []
  func waitUntilEntered() async {
    if entered { return }
    await withCheckedContinuation { entryWaiters.append($0) }
  }
  func consolidate(_ batch: MemoryConsolidationBatch) async throws -> MemoryConsolidationResult {
    entered = true
    for waiter in entryWaiters { waiter.resume() }
    entryWaiters.removeAll()
    return await withCheckedContinuation { continuation = $0 }
  }
  func release() {
    continuation?.resume(returning: .init(memories: []))
    continuation = nil
  }
}
private actor MaintenanceRepositoryProbe: ContextMemoryRepository {
  private(set) var preparations = 0
  private(set) var commits = 0
  func setContextAuthorization(_ id: UUID?) async throws {}
  func recordForegroundContextRequest(authorization: ContextReferenceAuthorization, now: Date) async throws {}
  func memories() async throws -> [LongTermMemory] { [] }
  func saveMemory(_ memory: LongTermMemory, expectedRevision: Int64) async throws {}
  func deleteMemory(id: UUID, expectedRevision: Int64) async throws {}
  func relevantMemories(scope: ContextMemoryScope, now: Date) async throws -> [LongTermMemory] { [] }
  func prepareMemoryBatch(authorizationID: UUID, allowedWorkflowIDs: Set<UUID>, excludedApplications: Set<String>, now: Date) async throws
    -> MemoryConsolidationBatch?
  {
    preparations += 1
    return .init(historyGeneration: .initial, authorizationID: authorizationID, memoryRevision: 0, sources: [], relatedMemories: [])
  }
  func commitMemoryBatch(_ batch: MemoryConsolidationBatch, result: MemoryConsolidationResult) async throws { commits += 1 }
  func memoryMaintenanceStatus(now: Date) async throws -> MemoryMaintenanceStatus { .init() }
  func appendScreenSummary(_ summary: ScreenReferenceSummary, runID: UUID, generation: RunHistoryWriteGeneration, authorization: ContextReferenceAuthorization)
    async throws
  {}
  func recordUserCorrection(_ correction: ConfirmedMemoryCorrection, recordID: UUID) async throws {}
}
