import Foundation
import Observation
import RillCore

@MainActor @Observable
public final class ICloudSyncModel {
  enum Status: String { case off, ready, syncing, updated, unsigned, accountUnavailable, accountChanged, zoneRemoved, rimePending, retry }
  private struct Preferences: Codable {
    var account: String?
    var scopes: Set<ICloudSyncScope> = []
  }

  public private(set) var enabled: Set<ICloudSyncScope> = []
  private(set) var status: Status
  private(set) var failed: Set<ICloudSyncScope> = []
  private(set) var isChanging = true
  private(set) var isSyncing = false
  private var accountID: String?
  private let settings: any SettingsStore
  private let transport: (any ICloudSyncTransport)?
  private let replicas: [ICloudSyncScope: any ICloudSyncReplica]
  private var configuration: Task<Void, Never>?
  private var work: Task<Void, Never>?
  private var timer: Task<Void, Never>?
  private var stopped = false

  public init(settings: any SettingsStore, transport: (any ICloudSyncTransport)?, replicas: [ICloudSyncScope: any ICloudSyncReplica]) {
    self.settings = settings
    self.transport = transport
    self.replicas = replicas
    self.status = transport == nil ? .unsigned : .off
  }

  public func start() {
    guard transport != nil, configuration == nil, !stopped else { return }
    configuration = Task {
      defer {
        isChanging = false
        configuration = nil
      }
      do {
        if let value = try await settings.string(forKey: .iCloudSyncSettings) {
          let preferences = try JSONDecoder().decode(Preferences.self, from: Data(value.utf8))
          try Task.checkCancellation()
          if let account = preferences.account {
            accountID = account
            enabled = preferences.scopes
          }
        }
        schedule()
      } catch { if !Task.isCancelled { status = .retry } }
    }
  }

  func set(_ scope: ICloudSyncScope, enabled enable: Bool) {
    guard let transport, !isChanging, !stopped, enable != enabled.contains(scope) else { return }
    isChanging = true
    timer?.cancel()
    work?.cancel()
    let previous = work
    if !enable { enabled.remove(scope) }
    configuration = Task {
      defer {
        isChanging = false
        configuration = nil
      }
      await previous?.value
      do {
        try Task.checkCancellation()
        var updated = enabled
        var account = accountID
        if enable {
          let current = try await transport.account()
          try Task.checkCancellation()
          if account != current { updated.removeAll() }
          account = current
          updated.insert(scope)
        }
        try await save(scopes: updated, account: account)
        try Task.checkCancellation()
        enabled = updated
        accountID = account
        failed.remove(scope)
        schedule()
      } catch {
        if !Task.isCancelled { status = enable ? .accountUnavailable : .retry }
      }
    }
  }

  private func save(scopes: Set<ICloudSyncScope>, account: String?) async throws {
    let data = try ICloudSyncEncoding.encode(Preferences(account: account, scopes: scopes))
    try await settings.setString(String(decoding: data, as: UTF8.self), forKey: .iCloudSyncSettings)
  }

  private func schedule() {
    timer?.cancel()
    guard !enabled.isEmpty, !stopped else {
      status = .off
      return
    }
    status = .ready
    syncNow()
    timer = Task { [weak self] in
      while !Task.isCancelled {
        do { try await Task.sleep(for: .seconds(120)) } catch { return }
        self?.syncNow()
      }
    }
  }

  func syncNow() {
    guard let transport, let accountID, !enabled.isEmpty, work == nil, !stopped else { return }
    isSyncing = true
    status = .syncing
    work = Task {
      defer {
        work = nil
        isSyncing = false
      }
      do {
        guard try await transport.account() == accountID else { throw ICloudSyncError.accountChanged }
        var failures: Set<ICloudSyncScope> = []
        var reset: Set<ICloudSyncScope> = []
        var waitingForInput = false
        for scope in ICloudSyncScope.allCases where enabled.contains(scope) {
          try Task.checkCancellation()
          guard let replica = replicas[scope] else {
            failures.insert(scope)
            continue
          }
          do {
            try await ICloudSyncSession(transport: transport, settings: settings).run(scope, replica: replica, account: accountID)
          } catch ICloudSyncError.accountChanged { throw ICloudSyncError.accountChanged } catch ICloudSyncError.waitingForInputMethod {
            waitingForInput = true
          } catch ICloudSyncError.zoneRemoved {
            // Re-creating a zone would re-upload local data after an iCloud
            // deletion. Require the user to enable this category again.
            enabled.remove(scope)
            try await save(scopes: enabled, account: accountID)
            try await settings.removeValue(forKey: scope.checkpointKey)
            reset.insert(scope)
          } catch {
            try Task.checkCancellation()
            failures.insert(scope)
          }
        }
        try Task.checkCancellation()
        failed = failures.union(reset)
        if !reset.isEmpty { status = .zoneRemoved } else if !failures.isEmpty { status = .retry } else { status = waitingForInput ? .rimePending : .updated }
      } catch ICloudSyncError.accountChanged {
        guard !Task.isCancelled else { return }
        enabled.removeAll()
        timer?.cancel()
        do { try await save(scopes: [], account: nil) } catch {
          status = .retry
          return
        }
        self.accountID = nil
        status = .accountChanged
      } catch {
        if !Task.isCancelled { status = .accountUnavailable }
      }
    }
  }

  func beginShutdown() {
    stopped = true
    configuration?.cancel()
    timer?.cancel()
    work?.cancel()
  }

  public func stop() async {
    beginShutdown()
    await configuration?.value
    await work?.value
  }
}
