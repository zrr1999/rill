import AppKit
import Darwin
import Foundation
import RillInputMethodContracts
import Security

extension RimeProfileInstaller {
  enum Writer: Equatable {
    case selected, stopped, running(pid_t), unknown
  }

  @MainActor
  private func writer() -> Writer {
    guard InputMethodRegistration.isSwitchedAway else { return .selected }
    guard NSRunningApplication.runningApplications(withBundleIdentifier: InputMethodPaths.legacyBundleIdentifier).isEmpty
    else { return .unknown }
    let instances = NSRunningApplication.runningApplications(withBundleIdentifier: InputMethodPaths.bundleIdentifier)
    guard let instance = instances.first else { return .stopped }
    guard instances.count == 1, instance.processIdentifier > 0,
      instance.bundleURL?.standardizedFileURL == application.standardizedFileURL,
      instance.executableURL?.standardizedFileURL == application.appendingPathComponent("Contents/MacOS/RillInputMethod").standardizedFileURL
    else { return .unknown }
    return .running(instance.processIdentifier)
  }

  @MainActor private(set) static var isUpdatingComponent = false

  @MainActor
  public func update(_ request: InputMethodUpdate) async throws {
    guard installationState() == request.offer else { throw CancellationError() }
    try await validateUpdate()
    guard installationState() == request.offer else { throw CancellationError() }
    guard !Self.isUpdatingComponent else { throw RimeProfileImportError.installationBusy }
    Self.isUpdatingComponent = true
    defer { Self.isUpdatingComponent = false }
    try await Self.waitForExit(request, writer: writer)
    try Task.checkCancellation()
    guard installationState() == request.offer else { throw CancellationError() }
    try await prepareInstallation(importing: nil, to: dataDirectory, application: application, update: request)
  }

  @concurrent
  private func validateUpdate() async throws {
    try Self.validateReplacement(application, helperBundle)
  }

  @MainActor
  static func waitForExit(
    _ request: InputMethodUpdate, writer: () -> Writer, timeout: Duration = .seconds(5),
    pause: () async throws -> Void = { try await Task.sleep(for: .milliseconds(150)) }
  ) async throws {
    guard case .updateAvailable(let installed, let bundled) = request.offer, bundled > installed else { throw CancellationError() }
    var requested: pid_t?
    var deadline: ContinuousClock.Instant?
    while true {
      try Task.checkCancellation()
      let current = writer()
      if current == .stopped { return }
      if let deadline, ContinuousClock.now >= deadline { throw RimeProfileImportError.inputMethodRunning }
      switch current {
      case .selected where requested == nil:
        deadline = nil
        request.progress(.switchSource)
      case .running(let pid):
        if let requested {
          guard requested == pid else { throw RimeProfileImportError.inputMethodRunning }
        } else if installed < 6 {
          // Older components have no way to veto a quit during composition.
          request.progress(.manualExit)
        } else {
          request.progress(.waitingForExit)
          if deadline == nil { deadline = ContinuousClock.now.advanced(by: timeout) }
          if request.requestExit(pid) { requested = pid }
        }
      default: throw RimeProfileImportError.inputMethodRunning
      }
      try await pause()
    }
  }

  // Hold the previous app until registration completes. A pending TIS enumeration is not corruption.
  @concurrent
  func exchangeUpdate(
    _ request: InputMethodUpdate,
    canSwap: (@MainActor @Sendable () -> Bool)? = nil,
    validate: @Sendable (URL, URL) throws -> Void = validateReplacement,
    registration: @MainActor @Sendable (URL) throws -> Void
  ) async throws {
    guard case .updateAvailable(let installed, let bundled) = request.offer, bundled > installed else { throw CancellationError() }
    let staged = try stageApplication(beside: application)
    var retainBackup = false
    defer { if !retainBackup { try? FileManager.default.removeItem(at: staged) } }
    try Task.checkCancellation()
    try validate(application, staged)
    let start = try RimeEngineLock.startup.acquire(in: dataDirectory)
    defer { RimeEngineLock.release(start) }
    let engine = try RimeEngineLock.engine.acquire(in: dataDirectory)
    defer { RimeEngineLock.release(engine) }
    let idle = canSwap ?? { @MainActor in writer() == .stopped }
    guard componentBuild(at: application) == installed, componentBuild(at: staged) == bundled else { throw RimeProfileImportError.sourceChanged }
    await request.progress(.replacing)
    guard await idle() else { throw RimeProfileImportError.inputMethodRunning }
    try Task.checkCancellation()
    try swap(staged, application)
    do {
      guard componentBuild(at: application) == bundled else { throw RimeProfileImportError.deploymentFailed }
      try await registration(application)
    } catch InputMethodRegistrationError.unavailable {
      throw InputMethodRegistrationError.unavailable
    } catch {
      retainBackup = true
      guard await idle() else { throw RimeProfileImportError.inputMethodRunning }
      try swap(staged, application)
      retainBackup = false
      try await registration(application)
      throw RimeProfileImportError.deploymentFailed
    }
  }

  static func validateReplacement(_ installed: URL, _ staged: URL) throws {
    let flags = SecCSFlags(rawValue: 0)
    var original: SecStaticCode?
    var replacement: SecStaticCode?
    var requirement: SecRequirement?
    guard SecStaticCodeCreateWithPath(installed as CFURL, flags, &original) == errSecSuccess, let original,
      SecStaticCodeCreateWithPath(staged as CFURL, flags, &replacement) == errSecSuccess, let replacement,
      SecCodeCopyDesignatedRequirement(original, flags, &requirement) == errSecSuccess, let requirement,
      SecStaticCodeCheckValidity(original, flags, nil) == errSecSuccess
    else { throw RimeProfileImportError.componentSignatureInvalid }

    let status = SecStaticCodeCheckValidity(replacement, flags, requirement)
    if status == errSecSuccess { return }
    // codesign binds a development build's designated requirement to the
    // developer's certificate name. A distribution build has a different issuer.
    guard status == errSecCSReqFailed else { throw RimeProfileImportError.componentSignatureInvalid }
    var information: CFDictionary?
    guard SecCodeCopySigningInformation(original, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess
    else { throw RimeProfileImportError.componentSignatureInvalid }
    let team = (information as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String
    let upgrade = try DevelopmentUpgradeRequirements(team: team)
    guard SecStaticCodeCheckValidity(original, flags, upgrade.installed) == errSecSuccess,
      SecStaticCodeCheckValidity(replacement, flags, upgrade.replacement) == errSecSuccess
    else { throw RimeProfileImportError.componentSignatureInvalid }
  }

  /// Both requirements bind the same Apple team and input source. Only the
  /// installed component may be a development build.
  struct DevelopmentUpgradeRequirements {
    let installed: SecRequirement
    let replacement: SecRequirement

    init(team: String?) throws {
      guard let team, team.utf8.count == 10,
        team.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) })
      else { throw RimeProfileImportError.componentSignatureInvalid }

      func requirement(issuer: String, leaf: String) throws -> SecRequirement {
        let rule = """
          anchor apple generic and identifier "\(InputMethodPaths.bundleIdentifier)"
          and certificate leaf[subject.OU] = "\(team)"
          and certificate 1[field.\(issuer)] exists and certificate leaf[field.\(leaf)] exists
          """
        var requirement: SecRequirement?
        guard SecRequirementCreateWithString(rule as CFString, SecCSFlags(rawValue: 0), &requirement) == errSecSuccess,
          let requirement
        else { throw RimeProfileImportError.componentSignatureInvalid }
        return requirement
      }

      installed = try requirement(issuer: "1.2.840.113635.100.6.2.1", leaf: "1.2.840.113635.100.6.1.12")
      replacement = try requirement(issuer: "1.2.840.113635.100.6.2.6", leaf: "1.2.840.113635.100.6.1.13")
    }
  }
}
