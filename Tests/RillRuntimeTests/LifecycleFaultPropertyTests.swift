import Dispatch
import Foundation
import SQLite3
import XCTest

@testable import RillCore
@testable import RillPersistence
@testable import RillWorkflows

/// One fixed-seed generator interleaves cancellation, reentrancy, out-of-order
/// action indexes, and a screen-summary write cancelled inside its SQLite
/// transaction. The assertions are the repaired contracts: an out-of-order or
/// second terminal does not stick, a new diagnostic generation survives a clear
/// that is still draining, and a cancelled transaction does not change the
/// sealed history row.
///
/// CI runs `LifecycleFaultProperty.ciTrialCount` trials from
/// `LifecycleFaultProperty.seed`. Set `RILL_LIFECYCLE_PROPERTY_TRIALS` to
/// continue that same sequence — `200000` for a long run, and higher for a
/// full night. Each trial cancels one SQLite transaction before commit, so the
/// cost grows linearly with the count. See the development guide.
private enum LifecycleFaultProperty {
  static let seed: UInt64 = 0xF47E_3C11_A5B0_6D21
  static let ciTrialCount = 1024
  static let trialCountEnvironment = "RILL_LIFECYCLE_PROPERTY_TRIALS"

  static func trialCount() -> Int {
    guard
      let raw = ProcessInfo.processInfo.environment[trialCountEnvironment],
      let value = Int(raw),
      value > 0
    else {
      return ciTrialCount
    }
    return value
  }
}

final class LifecycleFaultPropertyTests: XCTestCase {
  func testInterleavedCancellationReentrancyReorderAndPartialWrite() async throws {
    let fixture = try await PartialWriteFixture.make()
    defer { fixture.remove() }
    var rng = SplitMix64(seed: LifecycleFaultProperty.seed)
    for trial in 0..<LifecycleFaultProperty.trialCount() {
      let schedule = FaultSchedule.draw(trial: trial, rng: &rng)
      try await runLifecycleFaultTrial(schedule, fixture: fixture)
    }
  }
}

private struct ContractBreak: Error {
  var message: String
}

private func broken(
  _ message: String,
  file: StaticString = #filePath,
  line: UInt = #line
) throws -> Never {
  XCTFail(message, file: file, line: line)
  throw ContractBreak(message: message)
}

private struct SplitMix64: RandomNumberGenerator {
  private var state: UInt64

  init(seed: UInt64) {
    state = seed
  }

  mutating func next() -> UInt64 {
    state &+= 0x9E3779B97F4A7C15
    var mixed = state
    mixed = (mixed ^ (mixed >> 30)) &* 0xBF58476D1CE4E5B9
    mixed = (mixed ^ (mixed >> 27)) &* 0x94D049BB133111EB
    return mixed ^ (mixed >> 31)
  }

  mutating func int(in range: Range<Int>) -> Int {
    let span = UInt64(range.count)
    precondition(span > 0)
    return range.lowerBound + Int(next() % span)
  }
}

private enum FaultClass: CaseIterable, Equatable {
  case cancellation
  case reentrancy
  case reorder
  case partialWrite
}

private enum ReceiptStep: Sendable {
  case begin(slot: Int)
  case beginAction(slot: Int, index: Int)
  case finishAction(slot: Int, index: Int, result: WorkflowActionResultCode)
  case finish(slot: Int, termination: WorkflowRunTermination)
  case discard(slot: Int)

  var slot: Int {
    switch self {
    case .begin(let slot), .beginAction(let slot, _), .finishAction(let slot, _, _),
      .finish(let slot, _), .discard(let slot):
      return slot
    }
  }
}

private enum ScheduledStep: Sendable {
  case receipt(ReceiptStep)
  case partialWrite
  case recordFresh(Int)
  case recordStale(Int)
}

private struct FaultSchedule: Sendable {
  var trial: Int
  var runIDs: [UUID]
  var steps: [ScheduledStep]
  var freshEvents: [DiagnosticEvent]
  var staleEvents: [DiagnosticEvent]
  var seedEvent: DiagnosticEvent

  func context(_ detail: String) -> String {
    "seed \(String(LifecycleFaultProperty.seed, radix: 16)) trial \(trial) \(detail)"
  }

  static func draw(trial: Int, rng: inout SplitMix64) -> FaultSchedule {
    let runIDs = [stableRunID(trial: trial, slot: 0), stableRunID(trial: trial, slot: 1)]
    let outOfOrderIndex = rng.int(in: 1..<8)
    let legalResult = actionResult(rng: &rng)
    let termination: WorkflowRunTermination =
      rng.int(in: 0..<2) == 0 ? .completed : .cancelled(stage: .recognizing)
    let spine: [ScheduledStep] = [
      .receipt(.begin(slot: 0)),
      .receipt(.beginAction(slot: 0, index: outOfOrderIndex)),
      .receipt(.beginAction(slot: 0, index: 0)),
      .receipt(.finish(slot: 0, termination: termination)),
      .receipt(.finishAction(slot: 0, index: 0, result: legalResult)),
      .receipt(.finish(slot: 0, termination: termination)),
    ]
    var tail: [ScheduledStep] = [
      .receipt(.finish(slot: 0, termination: .completed)),
      .partialWrite,
    ]
    let freshCount = rng.int(in: 1..<4)
    let staleCount = rng.int(in: 1..<4)
    for index in 0..<freshCount {
      tail.append(.recordFresh(index))
    }
    for index in 0..<staleCount {
      tail.append(.recordStale(index))
    }
    let extraCount = rng.int(in: 4..<8)
    for _ in 0..<extraCount {
      tail.append(.receipt(randomReceiptStep(rng: &rng)))
    }
    let freshEvents = (0..<freshCount).map { index in
      lifecycleEvent(timestamp: 90_000_000 + TimeInterval(trial * 8 + index))
    }
    let staleEvents = (0..<staleCount).map { index in
      lifecycleEvent(timestamp: 100_000_000 + TimeInterval(trial * 8 + index))
    }
    return FaultSchedule(
      trial: trial,
      runIDs: runIDs,
      steps: spine + shuffled(tail, rng: &rng),
      freshEvents: freshEvents,
      staleEvents: staleEvents,
      seedEvent: lifecycleEvent(timestamp: 80_000_000 + TimeInterval(trial))
    )
  }
}

private func stableRunID(trial: Int, slot: Int) -> UUID {
  let value = UInt64(trial)
  return UUID(
    uuid: (
      UInt8(truncatingIfNeeded: value >> 56),
      UInt8(truncatingIfNeeded: value >> 48),
      UInt8(truncatingIfNeeded: value >> 40),
      UInt8(truncatingIfNeeded: value >> 32),
      UInt8(truncatingIfNeeded: value >> 24),
      UInt8(truncatingIfNeeded: value >> 16),
      UInt8(truncatingIfNeeded: value >> 8),
      UInt8(truncatingIfNeeded: value),
      0xF4,
      0x7E,
      0xA5,
      0xB0,
      0x6D,
      0x21,
      0xC0,
      UInt8(slot)
    )
  )
}

private func lifecycleEvent(timestamp: TimeInterval) -> DiagnosticEvent {
  DiagnosticEvent(
    timestamp: Date(timeIntervalSince1970: timestamp),
    subsystem: .session,
    level: .info,
    untrustedEvent: "session.lifecycle-property",
    message: "lifecycle"
  )
}

private enum ReceiptDraw: CaseIterable {
  case begin
  case beginAction
  case finishAction
  case finish
  case discard
}

private func randomReceiptStep(rng: inout SplitMix64) -> ReceiptStep {
  let slot = rng.int(in: 0..<2)
  let draw = ReceiptDraw.allCases[rng.int(in: 0..<ReceiptDraw.allCases.count)]
  switch draw {
  case .begin:
    return .begin(slot: slot)
  case .beginAction:
    return .beginAction(slot: slot, index: rng.int(in: -2..<9))
  case .finishAction:
    return .finishAction(slot: slot, index: rng.int(in: -1..<6), result: actionResult(rng: &rng))
  case .finish:
    let termination: WorkflowRunTermination =
      rng.int(in: 0..<2) == 0 ? .completed : .cancelled(stage: .delivering)
    return .finish(slot: slot, termination: termination)
  case .discard:
    return .discard(slot: slot)
  }
}

private func actionResult(rng: inout SplitMix64) -> WorkflowActionResultCode {
  let results = WorkflowActionResultCode.allCases
  return results[rng.int(in: 0..<results.count)]
}

private func shuffled<T>(_ items: [T], rng: inout SplitMix64) -> [T] {
  var items = items
  guard items.count > 1 else { return items }
  for index in stride(from: items.count - 1, through: 1, by: -1) {
    items.swapAt(index, rng.int(in: 0..<(index + 1)))
  }
  return items
}

private func faults(in steps: [ScheduledStep]) -> Set<FaultClass> {
  var covered: Set<FaultClass> = []
  for step in steps {
    switch step {
    case .partialWrite:
      covered.insert(.partialWrite)
    case .recordFresh, .recordStale:
      covered.insert(.reentrancy)
    case .receipt(let receipt):
      switch receipt {
      case .beginAction(_, let index) where index != 0:
        covered.insert(.reorder)
      case .finish:
        covered.insert(.cancellation)
      case .begin, .beginAction, .finishAction, .discard:
        break
      }
    }
  }
  return covered
}

private struct RunModel: Sendable {
  enum Phase: Equatable, Sendable {
    case absent
    case open(nextAction: Int, activeAction: Int?)
    case terminal(persisted: Bool)
  }

  var runID: UUID
  var phase: Phase = .absent
  var completed: [WorkflowActionResultCode] = []
  var termination: WorkflowRunTermination?
}

private final class RunLedger: @unchecked Sendable {
  var models: [RunModel]

  init(runIDs: [UUID]) {
    models = runIDs.map { RunModel(runID: $0) }
  }
}

private final class FreshEventLog: @unchecked Sendable {
  var events: [DiagnosticEvent] = []
}

private func predictedFailure(_ step: ReceiptStep, model: RunModel) -> WorkflowRunReceiptRecorderError? {
  let runID = model.runID
  switch model.phase {
  case .absent:
    switch step {
    case .begin:
      return nil
    case .beginAction, .finishAction, .finish, .discard:
      return .runNotStarted(runID: runID)
    }
  case .terminal:
    return .terminalAlreadyFinalized(runID: runID)
  case .open(let nextAction, let activeAction):
    switch step {
    case .begin:
      return .runAlreadyStarted(runID: runID)
    case .beginAction(_, let index):
      if activeAction != nil {
        return .actionAlreadyInProgress(runID: runID)
      }
      if index != nextAction {
        return .unexpectedActionIndex(expected: nextAction, actual: index)
      }
      return nil
    case .finishAction(_, let index, _):
      guard let activeAction else {
        return .actionNotInProgress(runID: runID)
      }
      if index != activeAction {
        return .actionIndexMismatch(expected: activeAction, actual: index)
      }
      return nil
    case .finish:
      if activeAction != nil {
        return .terminalWhileActionInProgress(runID: runID)
      }
      return nil
    case .discard:
      if activeAction != nil || nextAction != 0 || !model.completed.isEmpty {
        return .cannotDiscardProcessedRun(runID: runID)
      }
      return nil
    }
  }
}

private func applying(_ step: ReceiptStep, to model: RunModel) -> RunModel {
  var model = model
  switch step {
  case .begin:
    model.phase = .open(nextAction: 0, activeAction: nil)
  case .beginAction(_, let index):
    guard case .open(let nextAction, nil) = model.phase, index == nextAction else {
      preconditionFailure("Accepted beginAction does not match the open run.")
    }
    model.phase = .open(nextAction: nextAction, activeAction: index)
  case .finishAction(_, let index, let result):
    guard case .open(let nextAction, let activeAction) = model.phase, activeAction == index else {
      preconditionFailure("Accepted finishAction does not match the active action.")
    }
    model.completed.append(result)
    model.phase = .open(nextAction: nextAction + 1, activeAction: nil)
  case .finish(_, let termination):
    guard case .open(_, nil) = model.phase else {
      preconditionFailure("Accepted finish does not match an idle open run.")
    }
    model.phase = .terminal(persisted: true)
    model.termination = termination
  case .discard:
    guard case .open(0, nil) = model.phase, model.completed.isEmpty else {
      preconditionFailure("Accepted discard does not match an untouched open run.")
    }
    model.phase = .terminal(persisted: false)
  }
  return model
}

private func perform(
  _ step: ReceiptStep,
  recorder: WorkflowRunReceiptRecorder,
  ledger: RunLedger,
  context: String
) async throws {
  let model = ledger.models[step.slot]
  let expected = predictedFailure(step, model: model)
  do {
    switch step {
    case .begin:
      try await recorder.begin(runID: model.runID, workflowID: nil, trigger: .manual)
    case .beginAction(_, let index):
      try await recorder.beginAction(runID: model.runID, actionIndex: index)
    case .finishAction(_, let index, let result):
      try await recorder.finishAction(runID: model.runID, actionIndex: index, result: result)
    case .finish(_, let termination):
      _ = try await recorder.finish(runID: model.runID, termination: termination)
    case .discard:
      try await recorder.discardEmptyInput(runID: model.runID)
    }
  } catch let error as WorkflowRunReceiptRecorderError {
    if error != expected {
      try broken("\(context) got \(error), expected \(String(describing: expected))")
    }
    return
  } catch {
    try broken("\(context) unexpected error \(error)")
  }
  if let expected {
    try broken("\(context) succeeded, expected \(expected)")
  }
  ledger.models[step.slot] = applying(step, to: model)
}

private actor ReentrantClearRepository: DiagnosticRepository, DiagnosticHistoryMaintaining {
  private var generation: RunHistoryWriteGeneration = .initial
  private var stored: [DiagnosticEvent] = []
  private var lastClearIntentID: UUID?
  private var hook: (@Sendable (RunHistoryWriteGeneration, RunHistoryWriteGeneration) async throws -> Void)?

  func installHook(
    _ hook: @escaping @Sendable (RunHistoryWriteGeneration, RunHistoryWriteGeneration) async throws -> Void
  ) {
    self.hook = hook
  }

  func captureRunHistoryWriteGeneration() async throws -> RunHistoryWriteGeneration {
    generation
  }

  func save(_ event: DiagnosticEvent) async throws {
    try await save(event, generation: generation)
  }

  func save(
    _ event: DiagnosticEvent,
    generation writeGeneration: RunHistoryWriteGeneration
  ) async throws {
    guard writeGeneration == generation else {
      throw DiagnosticRepositoryError.writeObsoletedByClearBarrier
    }
    stored.append(event)
  }

  func events(matching query: DiagnosticQuery) async throws -> [DiagnosticEvent] {
    var events = stored
    if let runID = query.runID {
      events = events.filter { $0.runID == runID }
    }
    if let subsystem = query.subsystem {
      events = events.filter { $0.subsystem == subsystem }
    }
    if let minimumLevel = query.minimumLevel {
      events = events.filter { $0.level.severity >= minimumLevel.severity }
    }
    if let since = query.since {
      events = events.filter { $0.timestamp >= since }
    }
    if let limit = query.limit, limit >= 0 {
      events = Array(events.prefix(limit))
    }
    return events
  }

  func deleteEvents(olderThan cutoff: Date) async throws -> Int {
    let originalCount = stored.count
    stored.removeAll { $0.timestamp < cutoff }
    return originalCount - stored.count
  }

  func deleteAllEvents() async throws -> Int {
    let removedCount = stored.count
    stored.removeAll(keepingCapacity: false)
    return removedCount
  }

  func deleteEvents(
    obsoletedBy transition: RunHistoryClearTransition,
    preservingLegacyRowsAfter legacyUpperBound: Date?
  ) async throws -> Int {
    guard legacyUpperBound == nil else {
      throw RunHistoryGenerationError.unsupported
    }
    if generation == transition.nextGeneration, lastClearIntentID == transition.intentID {
      return 0
    }
    guard generation == transition.previousGeneration else {
      throw RunHistoryGenerationError.clearTransitionConflict
    }
    generation = transition.nextGeneration
    lastClearIntentID = transition.intentID
    let removedCount = stored.count
    stored.removeAll()
    let installedHook = hook
    hook = nil
    if let installedHook {
      try await installedHook(transition.previousGeneration, transition.nextGeneration)
    }
    return removedCount
  }
}

private final class MonotonicClock: @unchecked Sendable {
  private let lock = NSLock()
  private var nanoseconds: UInt64 = 0

  func advance() -> UInt64 {
    lock.lock()
    defer { lock.unlock() }
    nanoseconds &+= 1_000_000
    return nanoseconds
  }
}

private func runLifecycleFaultTrial(
  _ schedule: FaultSchedule,
  fixture: PartialWriteFixture
) async throws {
  if faults(in: schedule.steps) != Set(FaultClass.allCases) {
    try broken(schedule.context("generator missed a fault class"))
  }
  let repository = InMemoryWorkflowRunReceiptRepository()
  let clock = MonotonicClock()
  let recorder = WorkflowRunReceiptRecorder(
    repository: repository,
    wallClock: { Date(timeIntervalSince1970: 1_700_000_000) },
    monotonicClock: { clock.advance() },
    maximumPersistenceAttempts: 1,
    persistenceRetryDelay: { (_: Int) async -> Void in }
  )
  let diagnosticsRepository = ReentrantClearRepository()
  let diagnostics = DiagnosticsRecorder(repository: diagnosticsRepository)
  let ledger = RunLedger(runIDs: schedule.runIDs)
  let freshLog = FreshEventLog()
  await diagnostics.record(schedule.seedEvent)
  let generation = try await diagnosticsRepository.captureRunHistoryWriteGeneration()
  let transition = try RunHistoryClearTransition(advancing: generation)
  await diagnosticsRepository.installHook { previous, _ in
    for step in schedule.steps {
      let context = schedule.context("\(step)")
      switch step {
      case .receipt(let receipt):
        try await perform(receipt, recorder: recorder, ledger: ledger, context: context)
      case .partialWrite:
        try await fixture.rejectCancelledScreenSummary(
          term: "t\(schedule.trial)",
          context: context
        )
      case .recordFresh(let index):
        let event = schedule.freshEvents[index]
        await diagnostics.record(event)
        freshLog.events.append(event)
      case .recordStale(let index):
        await diagnostics.record(schedule.staleEvents[index], generation: previous)
      }
    }
  }

  _ = try await diagnostics.deleteEvents(
    obsoletedBy: transition,
    preservingLegacyRowsAfter: nil
  )
  let expectedFresh = freshLog.events.map(DiagnosticEventSanitizer.sanitize)
  let snapshot = await diagnostics.snapshot()
  if snapshot != expectedFresh {
    try broken(schedule.context("reentrant diagnostics changed"))
  }
  let stored = try await diagnosticsRepository.events(matching: DiagnosticQuery())
  if stored != snapshot {
    try broken(schedule.context("diagnostic cache and repository diverged"))
  }
  let forbidden = Set(
    (schedule.staleEvents + [schedule.seedEvent]).map(\.timestamp)
  )
  if snapshot.contains(where: { forbidden.contains($0.timestamp) }) {
    try broken(schedule.context("stale diagnostic generation returned"))
  }

  _ = try await diagnostics.deleteEvents(
    obsoletedBy: transition,
    preservingLegacyRowsAfter: nil
  )
  let replayed = await diagnostics.snapshot()
  if replayed != expectedFresh {
    try broken(schedule.context("replaying the clear dropped the new generation"))
  }
  let conflict = try RunHistoryClearTransition(advancing: generation)
  do {
    _ = try await diagnostics.deleteEvents(
      obsoletedBy: conflict,
      preservingLegacyRowsAfter: nil
    )
    try broken(schedule.context("an older clear generation was accepted"))
  } catch RunHistoryGenerationError.clearTransitionConflict {
  } catch let error as ContractBreak {
    throw error
  } catch {
    try broken(schedule.context("older clear failed as \(error)"))
  }
  let afterConflict = await diagnostics.snapshot()
  if afterConflict != expectedFresh {
    try broken(schedule.context("rejected clear changed the new generation"))
  }

  for model in ledger.models {
    let receipts = try await repository.receipts(
      matching: WorkflowRunReceiptQuery(runID: model.runID)
    )
    switch model.phase {
    case .terminal(persisted: true):
      if receipts.count != 1 {
        try broken(schedule.context("run \(model.runID) persisted \(receipts.count) receipts"))
      }
      let receipt = receipts[0]
      if receipt.actionDetails.map(\.actionIndex) != Array(receipt.actionDetails.indices) {
        try broken(schedule.context("run \(model.runID) stored an out-of-order action"))
      }
      if receipt.actionDetails.map(\.result) != model.completed {
        try broken(schedule.context("run \(model.runID) stored unexpected action results"))
      }
      if receipt.termination != model.termination || receipt.detailsTruncated {
        try broken(schedule.context("run \(model.runID) changed its single terminal"))
      }
    case .absent, .open, .terminal(persisted: false):
      if !receipts.isEmpty {
        try broken(schedule.context("run \(model.runID) persisted a receipt it did not finish"))
      }
    }
  }
}

private final class ArmableHistorySealProtector: LocalDataProtector, @unchecked Sendable {
  private let base: any LocalDataProtector
  private let lock = NSLock()
  private var armed = false
  private var blocked = false
  private var signaled = false
  private var gate = DispatchSemaphore(value: 0)
  private var activeGate: DispatchSemaphore?
  private var waiters: [CheckedContinuation<Void, Never>] = []

  init(base: any LocalDataProtector) {
    self.base = base
  }

  func seal(_ plaintext: Data, context: LocalDataProtectionContext) throws -> String {
    let semaphore: DispatchSemaphore?
    let pending: [CheckedContinuation<Void, Never>]
    lock.lock()
    if armed && context.namespace == "history_records" {
      armed = false
      blocked = true
      semaphore = gate
      activeGate = gate
      pending = waiters
      waiters.removeAll()
    } else {
      semaphore = nil
      pending = []
    }
    lock.unlock()
    for waiter in pending {
      waiter.resume()
    }
    semaphore?.wait()
    return try base.seal(plaintext, context: context)
  }

  func open(_ envelope: String, context: LocalDataProtectionContext) throws -> Data {
    try base.open(envelope, context: context)
  }

  func arm() {
    lock.lock()
    armed = true
    blocked = false
    signaled = false
    gate = DispatchSemaphore(value: 0)
    activeGate = nil
    lock.unlock()
  }

  func waitUntilBlocked() async {
    await withCheckedContinuation { continuation in
      lock.lock()
      if blocked {
        lock.unlock()
        continuation.resume()
        return
      }
      waiters.append(continuation)
      lock.unlock()
    }
  }

  func unblock() {
    lock.lock()
    let semaphore = activeGate
    let shouldSignal = semaphore != nil && !signaled
    if shouldSignal {
      signaled = true
    }
    lock.unlock()
    if shouldSignal {
      semaphore?.signal()
    }
  }
}

private struct SQLiteProbeError: Error, CustomStringConvertible {
  var description: String
}

private final class PartialWriteFixture: @unchecked Sendable {
  let directory: URL
  let databaseURL: URL
  let protector: ArmableHistorySealProtector
  let store: SQLitePersistenceStore
  let authorization: ContextReferenceAuthorization
  let generation: RunHistoryWriteGeneration
  let runID: UUID
  let recordID: UUID
  var expected: WorkflowResultRecord

  private init(
    directory: URL,
    databaseURL: URL,
    protector: ArmableHistorySealProtector,
    store: SQLitePersistenceStore,
    authorization: ContextReferenceAuthorization,
    generation: RunHistoryWriteGeneration,
    runID: UUID,
    recordID: UUID,
    expected: WorkflowResultRecord
  ) {
    self.directory = directory
    self.databaseURL = databaseURL
    self.protector = protector
    self.store = store
    self.authorization = authorization
    self.generation = generation
    self.runID = runID
    self.recordID = recordID
    self.expected = expected
  }

  static func make() async throws -> PartialWriteFixture {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("rill-lifecycle-fault-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let databaseURL = directory.appendingPathComponent("history.sqlite")
    let base = try AESGCMDataProtector(
      key: Data(repeating: 0x5A, count: AESGCMDataProtector.keyByteCount)
    )
    let protector = ArmableHistorySealProtector(base: base)
    let store = try SQLitePersistenceStore(
      databaseURL: databaseURL,
      localDataProtector: protector
    )
    let authorization = ContextReferenceAuthorization(providerFingerprint: "lifecycle-fault")
    let draft = WorkflowResultRecord(
      runID: UUID(),
      workflowID: UUID(),
      workflow: .init(fallbackName: "Cancellation"),
      finalText: "Original transcript",
      timestamp: Date(timeIntervalSince1970: 100),
      outcome: .completed,
      correctionSource: .init(
        preMappingText: "Original transcript",
        context: .init(),
        references: .init(image: .sent, imageSummary: .pending)
      ),
      trigger: .hotkey
    )
    try await store.save(draft)
    try await store.setContextAuthorization(authorization.id)
    let generation = try await store.captureRunHistoryWriteGeneration()
    let loaded = try await store.records(matching: .all)
    guard loaded.count == 1, let runID = loaded[0].runID else {
      throw SQLiteProbeError(description: "Lifecycle fixture did not retain its history row.")
    }
    return PartialWriteFixture(
      directory: directory,
      databaseURL: databaseURL,
      protector: protector,
      store: store,
      authorization: authorization,
      generation: generation,
      runID: runID,
      recordID: loaded[0].id,
      expected: loaded[0]
    )
  }

  func remove() {
    try? FileManager.default.removeItem(at: directory)
  }

  func rejectCancelledScreenSummary(term: String, context: String) async throws {
    let summary = ScreenReferenceSummary(terms: [term], observations: [])
    if !summary.isValid || expected.correctionSource?.references?.screenSummary == summary {
      try broken("\(context) screen summary was not a distinct valid write")
    }
    let before = try correctionCiphertext()
    protector.arm()
    let write = Task {
      try await store.appendScreenSummary(
        summary,
        runID: runID,
        generation: generation,
        authorization: authorization
      )
    }
    await protector.waitUntilBlocked()
    write.cancel()
    protector.unblock()
    do {
      try await write.value
      try broken("\(context) cancellation committed the screen summary")
    } catch is CancellationError {
    } catch let error as ContractBreak {
      throw error
    } catch {
      try broken("\(context) cancellation failed as \(error)")
    }
    let afterCancel = try correctionCiphertext()
    if afterCancel != before {
      try broken("\(context) cancelled write changed the sealed correction source")
    }
    let loaded = try await store.records(matching: .all)
    if loaded != [expected] || !authorization.isValid {
      try broken("\(context) cancelled write changed the visible history row")
    }

    try await store.appendScreenSummary(
      summary,
      runID: runID,
      generation: generation,
      authorization: authorization
    )
    let committed = try await store.records(matching: .all)
    guard
      committed.count == 1,
      committed[0].correctionSource?.references?.screenSummary == summary,
      authorization.isValid
    else {
      try broken("\(context) the connection did not accept a write after rollback")
    }
    let afterCommit = try correctionCiphertext()
    if afterCommit == before {
      try broken("\(context) the committed screen summary left the sealed row unchanged")
    }
    expected = committed[0]
  }

  private func correctionCiphertext() throws -> String {
    var database: OpaquePointer?
    guard sqlite3_open(databaseURL.path, &database) == SQLITE_OK, let database else {
      throw SQLiteProbeError(description: "Failed to open the lifecycle history database.")
    }
    defer { sqlite3_close(database) }
    guard
      sqlite3_exec(database, "PRAGMA busy_timeout = 2000;", nil, nil, nil) == SQLITE_OK,
      sqlite3_exec(database, "PRAGMA wal_checkpoint(FULL);", nil, nil, nil) == SQLITE_OK
    else {
      throw SQLiteProbeError(
        description: "Failed to checkpoint lifecycle history: \(sqliteMessage(database))"
      )
    }
    var statement: OpaquePointer?
    guard
      sqlite3_prepare_v2(
        database,
        "SELECT correction_source_json FROM history_records WHERE id = ?;",
        -1,
        &statement,
        nil
      ) == SQLITE_OK,
      let statement
    else {
      throw SQLiteProbeError(description: "Failed to read the sealed correction source.")
    }
    defer { sqlite3_finalize(statement) }
    let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    let bound = recordID.uuidString.withCString { cString in
      sqlite3_bind_text(statement, 1, cString, -1, transient)
    }
    guard bound == SQLITE_OK, sqlite3_step(statement) == SQLITE_ROW, let raw = sqlite3_column_text(statement, 0) else {
      throw SQLiteProbeError(description: "The lifecycle history row has no sealed correction source.")
    }
    return String(cString: raw)
  }
}

private func sqliteMessage(_ database: OpaquePointer) -> String {
  String(cString: sqlite3_errmsg(database))
}
