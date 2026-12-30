import Darwin
import Foundation
import RillInputMethodContracts
import Security
import Testing

@testable import RillPlatform

struct RimeProfileInstallerTests {
  @Test(arguments: [false, true]) @MainActor
  func installationReleasesADuplicatedLockDescriptor(firstAttemptFails: Bool) async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let installer = RimeProfileInstaller(helperBundle: fixture.helper)
    let lockURL = fixture.destination.deletingLastPathComponent()
      .appendingPathComponent("input-method-import.lock")
    var inheritedLock: Int32 = -1
    defer { if inheritedLock >= 0 { close(inheritedLock) } }
    do {
      try await installer.prepareInstallation(
        importing: nil, to: fixture.destination, application: fixture.application,
        inputMethodIsStopped: {
          if inheritedLock >= 0 { return !firstAttemptFails }
          inheritedLock = (try? duplicateRimeLock(at: lockURL)) ?? -1
          return inheritedLock >= 0 && !firstAttemptFails
        })
      #expect(!firstAttemptFails)
    } catch RimeProfileImportError.inputMethodRunning {
      #expect(firstAttemptFails)
    }
    try #require(inheritedLock >= 0)
    try await installer.prepareInstallation(
      importing: nil, to: fixture.destination, application: fixture.application,
      inputMethodIsStopped: { true })
    #expect(FileManager.default.fileExists(atPath: fixture.application.path))
  }

  @Test func freshInstallationUsesOnlyBundledDataEvenWhenSquirrelIsRunning() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let installer = RimeProfileInstaller(helperBundle: fixture.helper)
    // A fresh install has no migration source or userdb and must never query Squirrel.
    try FileManager.default.removeItem(at: fixture.source)
    try await installer.prepareInstallation(
      importing: nil, to: fixture.destination, application: fixture.application,
      sourceIsStopped: {
        Issue.record("Fresh installation consulted the optional migration source")
        return false
      }, inputMethodIsStopped: { true })
    #expect(FileManager.default.fileExists(atPath: fixture.application.path))
    #expect(
      try String(
        contentsOf: fixture.destination.appendingPathComponent("rill_pinyin.schema.yaml"),
        encoding: .utf8) == "bundled schema")
    #expect(
      try String(
        contentsOf: fixture.destination.appendingPathComponent("opencc/s2t.json"),
        encoding: .utf8) == "shared")
    let installed = try RimeProfileInstaller.fingerprints(fixture.destination)
    try await installer.prepareInstallation(
      importing: nil, to: fixture.destination, application: fixture.application,
      sourceIsStopped: { false }, inputMethodIsStopped: { true })
    #expect(try RimeProfileInstaller.fingerprints(fixture.destination) == installed)
  }

  @Test func freshInstallationRefusesAnActiveRillInputMethod() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let installer = RimeProfileInstaller(helperBundle: fixture.helper)
    await #expect(throws: RimeProfileImportError.self) {
      try await installer.prepareInstallation(
        importing: nil, to: fixture.destination, application: fixture.application,
        inputMethodIsStopped: { false })
    }
    #expect(!FileManager.default.fileExists(atPath: fixture.destination.path))
    #expect(!FileManager.default.fileExists(atPath: fixture.application.path))
  }

  @Test func importPreservesCompleteUserDatabaseAndAddsMissingSharedData() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let importer = RimeProfileInstaller(helperBundle: fixture.helper)
    let before = try RimeProfileInstaller.fingerprints(fixture.source)
    try await importer.prepareInstallation(
      importing: fixture.source, to: fixture.destination,
      application: fixture.application, sourceIsStopped: { true }, inputMethodIsStopped: { true })
    #expect(try RimeProfileInstaller.fingerprints(fixture.source) == before)
    #expect(
      try Data(contentsOf: fixture.destination.appendingPathComponent("wanxiang.userdb/000001.log"))
        == fixture.databaseBytes)
    #expect(
      try String(
        contentsOf: fixture.destination.appendingPathComponent("opencc/s2t.json"), encoding: .utf8)
        == "shared")
    #expect(
      try String(
        contentsOf: fixture.destination.appendingPathComponent("opencc/custom.json"),
        encoding: .utf8) == "user override")
    #expect(FileManager.default.fileExists(atPath: fixture.application.path))
    let installation = try String(
      contentsOf: fixture.destination.appendingPathComponent("installation.yaml"), encoding: .utf8)
    struct RuntimeManifest: Decodable { let version: String }
    let manifest = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .appendingPathComponent("scripts/rime_runtime_manifest.json")
    let runtime = try JSONDecoder().decode(RuntimeManifest.self, from: Data(contentsOf: manifest))
    #expect(installation.split(separator: "\n").contains("rime_version: '\(runtime.version)'"))
    #expect(installation.contains("installation_id: 'rill-"))
    #expect(!installation.contains("old-installation-id"))
    await #expect(throws: RimeProfileImportError.self) {
      try await importer.prepareInstallation(
        importing: fixture.source, to: fixture.destination,
        application: fixture.application, sourceIsStopped: { true }, inputMethodIsStopped: { true })
    }
  }

  @Test func activeWriterAndSymlinkedProfilesCannotBeInstalled() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let importer = RimeProfileInstaller(helperBundle: fixture.helper)
    await #expect(throws: RimeProfileImportError.self) {
      try await importer.prepareInstallation(
        importing: fixture.source, to: fixture.destination,
        application: fixture.application, sourceIsStopped: { false }, inputMethodIsStopped: { true }
      )
    }
    #expect(!FileManager.default.fileExists(atPath: fixture.destination.path))
    try FileManager.default.createSymbolicLink(
      at: fixture.source.appendingPathComponent("linked-data"),
      withDestinationURL: fixture.shared)
    await #expect(throws: RimeProfileImportError.self) {
      try await importer.prepareInstallation(
        importing: fixture.source, to: fixture.destination,
        application: fixture.application, sourceIsStopped: { true }, inputMethodIsStopped: { true })
    }
    #expect(!FileManager.default.fileExists(atPath: fixture.application.path))
  }

  @MainActor
  @Test func updateDetectionRereadsTheReplacedComponentAndPreservesUserData() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let installer = RimeProfileInstaller(
      helperBundle: fixture.helper, dataDirectory: fixture.destination, application: fixture.application)
    try component(fixture.helper, "10")
    #expect(installer.installationState() == .notInstalled)
    try component(fixture.application, "9")
    #expect(installer.installationState() == .needsRepair)
    try FileManager.default.createDirectory(at: fixture.destination, withIntermediateDirectories: true)
    try fixture.databaseBytes.write(to: fixture.destination.appendingPathComponent("personal.userdb"))
    let before = try RimeProfileInstaller.fingerprints(fixture.destination)
    #expect(installer.installationState() == .updateAvailable(installed: 9, bundled: 10))
    #expect(throws: InputMethodRegistrationError.self) {
      try InputMethodRegistration.register(
        fixture.application, registerSource: { _ in 0 }, queryState: { installer.installationState() })
    }
    try await installer.prepareInstallation(
      importing: nil, to: fixture.destination, application: fixture.application,
      inputMethodIsStopped: { true })
    #expect(try RimeProfileInstaller.fingerprints(fixture.destination) == before)
    #expect(installer.installationState() == InputMethodRegistration.state())

    try component(fixture.application, "11")
    #expect(installer.installationState() == InputMethodRegistration.state())
    try component(fixture.application, "invalid")
    #expect(installer.installationState() == .needsRepair)
  }

  @Test func repairReplacesOnlyTheComponentWhileSquirrelIsRunning() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let files = FileManager.default
    try files.createDirectory(at: fixture.destination, withIntermediateDirectories: true)
    try fixture.databaseBytes.write(
      to: fixture.destination.appendingPathComponent("personal.userdb"))
    try files.createDirectory(at: fixture.application, withIntermediateDirectories: true)
    try Data("old component".utf8).write(to: fixture.application.appendingPathComponent("old"))
    // Repair must not require or redeploy the bundled default profile.
    try files.removeItem(at: fixture.bundled)
    let before = try RimeProfileInstaller.fingerprints(fixture.destination)
    let installer = RimeProfileInstaller(helperBundle: fixture.helper)
    try await installer.prepareInstallation(
      importing: nil, to: fixture.destination, application: fixture.application,
      sourceIsStopped: {
        Issue.record("Repair consulted Squirrel")
        return false
      },
      inputMethodIsStopped: { true })
    #expect(try RimeProfileInstaller.fingerprints(fixture.destination) == before)
    #expect(!files.fileExists(atPath: fixture.application.appendingPathComponent("old").path))
    #expect(
      files.fileExists(
        atPath: fixture.application.appendingPathComponent("Contents/Helpers/rime_deployer").path))
  }

  @Test func existingInstallationRejectsImportBeforeAskingToQuitSquirrel() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    try FileManager.default.createDirectory(
      at: fixture.destination, withIntermediateDirectories: true)
    let installer = RimeProfileInstaller(helperBundle: fixture.helper)
    await #expect(throws: RimeProfileImportError.alreadyImported) {
      try await installer.prepareInstallation(
        importing: fixture.source, to: fixture.destination, application: fixture.application,
        sourceIsStopped: {
          Issue.record("Already-installed import consulted Squirrel")
          return false
        },
        inputMethodIsStopped: { false })
    }
  }

  @Test @MainActor func writerStartingDuringComponentCopyLeavesExistingInstallationIntact()
    async throws
  {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let files = FileManager.default
    try files.createDirectory(at: fixture.destination, withIntermediateDirectories: true)
    try files.createDirectory(at: fixture.application, withIntermediateDirectories: true)
    try fixture.databaseBytes.write(to: fixture.application.appendingPathComponent("old"))
    let before = try RimeProfileInstaller.fingerprints(fixture.application)
    var checks = 0
    let installer = RimeProfileInstaller(helperBundle: fixture.helper)
    await #expect(throws: RimeProfileImportError.inputMethodRunning) {
      try await installer.prepareInstallation(
        importing: nil, to: fixture.destination, application: fixture.application,
        inputMethodIsStopped: {
          checks += 1
          return checks == 1
        })
    }
    #expect(try RimeProfileInstaller.fingerprints(fixture.application) == before)
  }

  func component(_ url: URL, _ build: String) throws {
    let contents = url.appendingPathComponent("Contents")
    let binary = contents.appendingPathComponent("MacOS/RillInputMethod")
    try FileManager.default.createDirectory(at: binary.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data().write(to: binary)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)
    let info = ["CFBundleVersion": build, "CFBundleShortVersionString": "0.1.0", "CFBundleIdentifier": InputMethodPaths.bundleIdentifier]
    try PropertyListEncoder().encode(info).write(to: contents.appendingPathComponent("Info.plist"), options: .atomic)
  }

  @Test func requiresPositiveEvidenceOfAnotherInputSource() {
    for source in [
      nil, "", InputMethodPaths.bundleIdentifier, InputMethodPaths.inputSourceIdentifier,
      InputMethodPaths.legacyBundleIdentifier + ".Hans",
    ] {
      #expect(!InputMethodUpdate.isSwitchedAway(sourceID: source, bundleID: nil))
    }
    #expect(!InputMethodUpdate.isSwitchedAway(sourceID: "unknown-mode", bundleID: InputMethodPaths.bundleIdentifier))
    #expect(InputMethodUpdate.isSwitchedAway(sourceID: "com.apple.keylayout.ABC", bundleID: nil))
  }

  @Test func designatedRequirementAcceptsTheSameCodeAndRejectsOtherSignedCode() throws {
    // Two signed platform tools exercise Security.framework without needing a signing identity.
    let original = URL(fileURLWithPath: "/usr/bin/true")
    try RimeProfileInstaller.validateReplacement(original, original)
    do {
      try RimeProfileInstaller.validateReplacement(original, URL(fileURLWithPath: "/usr/bin/false"))
      Issue.record("Accepted an unrelated signed executable")
    } catch let error as RimeProfileImportError {
      #expect(error == .componentSignatureInvalid)
      #expect(error.localizedDescription.contains("signature"))
    }
  }

  @Test func developmentUpgradeBindsBothSigningRolesToOneTeamAndInputMethod() throws {
    let upgrade = try RimeProfileInstaller.DevelopmentUpgradeRequirements(team: "A1B2C3D4E5")
    // Inspect the predicates compiled by Security rather than relying on the text layout.
    for (requirement, issuer, leaf) in [
      (upgrade.installed, "1.2.840.113635.100.6.2.1", "1.2.840.113635.100.6.1.12"),
      (upgrade.replacement, "1.2.840.113635.100.6.2.6", "1.2.840.113635.100.6.1.13"),
    ] {
      var expression: CFString?
      try #require(SecRequirementCopyString(requirement, SecCSFlags(rawValue: 0), &expression) == errSecSuccess)
      let rule = try #require(expression as String?)
      #expect(rule.contains("anchor apple generic"))
      #expect(rule.contains(InputMethodPaths.bundleIdentifier))
      #expect(rule.contains("subject.OU") && rule.contains("A1B2C3D4E5"))
      #expect(rule.contains("certificate 1[field.\(issuer)]"))
      #expect(rule.contains("certificate leaf[field.\(leaf)]"))
      #expect(!rule.contains(" or "))
    }
    for team in [nil, "", "A1B2C3D4E", "A1B2C3D4E!", "a1b2c3d4e5"] {
      #expect(throws: RimeProfileImportError.componentSignatureInvalid) {
        _ = try RimeProfileInstaller.DevelopmentUpgradeRequirements(team: team)
      }
    }
  }

  // The signed fixtures are read-only inputs. Exchange only disposable copies,
  // with a synthetic profile and no registration or running input source.
  @Test(.enabled(if: ProcessInfo.processInfo.environment["RILL_TEST_DEVELOPMENT_IME"] != nil))
  @MainActor func signedDevelopmentComponentUpgradesToDistributionOnly() async throws {
    let environment = ProcessInfo.processInfo.environment
    let development = URL(fileURLWithPath: try #require(environment["RILL_TEST_DEVELOPMENT_IME"]))
    let distribution = URL(fileURLWithPath: try #require(environment["RILL_TEST_DISTRIBUTION_IME"]))
    try RimeProfileInstaller.validateReplacement(development, distribution)
    try RimeProfileInstaller.validateReplacement(distribution, distribution)
    #expect(throws: RimeProfileImportError.componentSignatureInvalid) {
      try RimeProfileInstaller.validateReplacement(distribution, development)
    }

    let fixture = try Fixture()
    defer { fixture.remove() }
    let files = FileManager.default
    try files.createDirectory(at: fixture.application.deletingLastPathComponent(), withIntermediateDirectories: true)
    try files.copyItem(at: development, to: fixture.application)
    try files.createDirectory(at: fixture.destination.deletingLastPathComponent(), withIntermediateDirectories: true)
    try files.copyItem(at: fixture.source, to: fixture.destination)
    let installer = RimeProfileInstaller(
      helperBundle: distribution, dataDirectory: fixture.destination, application: fixture.application)
    let oldBuild = try #require(installer.componentBuild(at: fixture.application))
    let newBuild = try #require(installer.componentBuild(at: distribution))
    try #require(oldBuild < newBuild)
    let request = InputMethodUpdate(
      offer: .updateAvailable(installed: oldBuild, bundled: newBuild),
      requestExit: { _ in false }, progress: { _ in })
    try await installer.exchangeUpdate(request, canSwap: { true }) { url in
      #expect(installer.componentBuild(at: url) == newBuild)
    }
    #expect(try Data(contentsOf: fixture.destination.appendingPathComponent("wanxiang.userdb/000001.log")) == fixture.databaseBytes)
    let plist = fixture.application.appendingPathComponent("Contents/Info.plist")
    try (Data(contentsOf: plist) + Data(" ".utf8)).write(to: plist)
    #expect(throws: RimeProfileImportError.componentSignatureInvalid) {
      try RimeProfileInstaller.validateReplacement(development, fixture.application)
    }
  }

  @Test @MainActor func staleOrUnsignedUpdateNeverAsksAWriterToQuit() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    try component(fixture.helper, "7")
    try component(fixture.application, "6")
    try FileManager.default.createDirectory(at: fixture.destination, withIntermediateDirectories: true)
    let installer = RimeProfileInstaller(
      helperBundle: fixture.helper, dataDirectory: fixture.destination, application: fixture.application)
    let request = InputMethodUpdate(
      offer: .updateAvailable(installed: 6, bundled: 7),
      requestExit: { _ in
        Issue.record("Refuse the invalid offer before contacting the writer")
        return false
      }, progress: { _ in Issue.record("Unexpected replacement") })
    await #expect(throws: RimeProfileImportError.componentSignatureInvalid) {
      try await installer.update(request)
    }
    #expect(installer.componentBuild(at: fixture.application) == 6)
    try component(fixture.helper, "8")
    await #expect(throws: CancellationError.self) {
      try await installer.update(request)
    }
    #expect(installer.componentBuild(at: fixture.application) == 6)
    #expect(try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path).isEmpty)
  }

  @Test @MainActor func registrationFailureAfterRelaunchRetainsTheOldCopyWithoutASwapBack() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    try component(fixture.helper, "7")
    try component(fixture.application, "6")
    try FileManager.default.createDirectory(at: fixture.destination, withIntermediateDirectories: true)
    let installer = RimeProfileInstaller(
      helperBundle: fixture.helper, dataDirectory: fixture.destination, application: fixture.application)
    let request = InputMethodUpdate(offer: .updateAvailable(installed: 6, bundled: 7), requestExit: { _ in false }, progress: { _ in })
    var idle = true
    await #expect(throws: RimeProfileImportError.inputMethodRunning) {
      try await installer.exchangeUpdate(request, canSwap: { idle }, validate: { _, _ in }) { _ in
        idle = false
        throw InputMethodRegistrationError.registrationFailed(-1)
      }
    }
    #expect(installer.componentBuild(at: fixture.application) == 7)
    let siblings = try FileManager.default.contentsOfDirectory(at: fixture.application.deletingLastPathComponent(), includingPropertiesForKeys: nil)
    let backup = try #require(siblings.first(where: { $0.lastPathComponent != fixture.application.lastPathComponent }))
    #expect(installer.componentBuild(at: backup) == 6)
  }

  @Test @MainActor func updateWaitsForSwitchAndActualExitWithoutRetargeting() async throws {
    var requested: [pid_t] = []
    var phases: [InputMethodUpdatePhase] = []
    for installed: UInt in [5, 6] {
      let request = InputMethodUpdate(
        offer: .updateAvailable(installed: installed, bundled: 7),
        requestExit: {
          requested.append($0)
          return true
        }, progress: { phases.append($0) })
      var states: [RimeProfileInstaller.Writer] = [.selected, .running(123), .running(123), .stopped]
      try await RimeProfileInstaller.waitForExit(request, writer: { states.removeFirst() }, pause: {})
      #expect(states.isEmpty)
      #expect(phases.first == .switchSource)
      #expect(phases.last == (installed == 5 ? .manualExit : .waitingForExit))
      #expect(requested == (installed == 5 ? [] : [123]))
      phases.removeAll()
    }
    let update = InputMethodUpdate(
      offer: .updateAvailable(installed: 6, bundled: 7),
      requestExit: {
        requested.append($0)
        return true
      }, progress: { _ in })
    var writers: [RimeProfileInstaller.Writer] = [.running(456), .running(789)]
    await #expect(throws: RimeProfileImportError.inputMethodRunning) {
      try await RimeProfileInstaller.waitForExit(update, writer: { writers.removeFirst() }, pause: {})
    }
    await #expect(throws: RimeProfileImportError.inputMethodRunning) {
      try await RimeProfileInstaller.waitForExit(update, writer: { .running(321) }, timeout: .zero, pause: {})
    }
    await #expect(throws: RimeProfileImportError.inputMethodRunning) {
      try await RimeProfileInstaller.waitForExit(update, writer: { .unknown }, pause: {})
    }
    await #expect(throws: CancellationError.self) {
      try await RimeProfileInstaller.waitForExit(update, writer: { .selected }, pause: { throw CancellationError() })
    }
    #expect(requested == [123, 456, 321])
  }

  @Test @MainActor func componentUpdateChecksEngineAndRegistrationBeforeDiscardingOldBundle() async throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    try component(fixture.helper, "7")
    try component(fixture.application, "6")
    try FileManager.default.createDirectory(at: fixture.destination, withIntermediateDirectories: true)
    let data = fixture.destination.appendingPathComponent("personal.userdb")
    try fixture.databaseBytes.write(to: data)
    let installer = RimeProfileInstaller(helperBundle: fixture.helper, dataDirectory: fixture.destination, application: fixture.application)
    let request = InputMethodUpdate(offer: .updateAvailable(installed: 6, bundled: 7), requestExit: { _ in false }, progress: { _ in })
    let engine = try RimeEngineLock.engine.acquire(in: fixture.destination)
    await #expect(throws: RimeProfileImportError.installationBusy) {
      try await installer.exchangeUpdate(request, canSwap: { true }, validate: { _, _ in }, registration: { _ in Issue.record("Writer still active") })
    }
    RimeEngineLock.release(engine)
    var inherited: [Int32] = []
    defer { for fd in inherited { close(fd) } }
    await #expect(throws: RimeProfileImportError.inputMethodRunning) {
      try await installer.exchangeUpdate(
        request,
        canSwap: {
          inherited = [RimeEngineLock.startup, .engine].compactMap {
            try? duplicateRimeLock(at: fixture.destination.appendingPathComponent($0.rawValue))
          }
          return false
        },
        validate: { _, _ in }, registration: { _ in Issue.record("Unexpected swap") })
    }
    try #require(inherited.count == 2)
    var versions: [UInt] = []
    await #expect(throws: RimeProfileImportError.deploymentFailed) {
      try await installer.exchangeUpdate(request, canSwap: { true }, validate: { _, _ in }) { url in
        versions.append(try #require(installer.componentBuild(at: url)))
        if versions.count == 1 { throw InputMethodRegistrationError.registrationFailed(-1) }
      }
    }
    #expect(versions == [7, 6])
    #expect(installer.componentBuild(at: fixture.application) == 6)
    await #expect(throws: InputMethodRegistrationError.unavailable) {
      try await installer.exchangeUpdate(request, canSwap: { true }, validate: { _, _ in }) { _ in
        throw InputMethodRegistrationError.unavailable
      }
    }
    #expect(installer.componentBuild(at: fixture.application) == 7)
    #expect(try Data(contentsOf: data) == fixture.databaseBytes)
  }

  private struct Fixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var source: URL { root.appendingPathComponent("source") }
    var shared: URL { helper.appendingPathComponent("Contents/Resources/SharedData") }
    var helper: URL { root.appendingPathComponent("helper.app") }
    var bundled: URL { helper.appendingPathComponent("Contents/Resources/DefaultProfile") }
    var destination: URL { root.appendingPathComponent("target/InputMethod") }
    var application: URL { root.appendingPathComponent("apps/RillInputMethod.app") }
    let databaseBytes = Data([0, 255, 17, 0, 28, 3])

    init() throws {
      for url in [
        source.appendingPathComponent("wanxiang.userdb"), source.appendingPathComponent("opencc"),
        shared.appendingPathComponent("opencc"), helper.appendingPathComponent("Contents/Helpers"),
        bundled,
      ] {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
      }
      try databaseBytes.write(to: source.appendingPathComponent("wanxiang.userdb/000001.log"))
      try Data("schema".utf8).write(to: source.appendingPathComponent("wanxiang.schema.yaml"))
      try Data("bundled schema".utf8).write(
        to: bundled.appendingPathComponent("rill_pinyin.schema.yaml"))
      try Data("installation_id: old-installation-id".utf8).write(
        to: source.appendingPathComponent("installation.yaml"))
      try Data("user override".utf8).write(to: source.appendingPathComponent("opencc/custom.json"))
      try Data("shared override".utf8).write(
        to: shared.appendingPathComponent("opencc/custom.json"))
      try Data("shared".utf8).write(to: shared.appendingPathComponent("opencc/s2t.json"))
      let deployer = helper.appendingPathComponent("Contents/Helpers/rime_deployer")
      // The real Rime deployment/ABI is exercised by validate_input_method.py. This fixture
      // isolates import atomicity and byte preservation from dictionary compilation.
      try Data(
        """
        #!/bin/sh
        mkdir -p build
        if [ -f rill_pinyin.schema.yaml ]; then
          touch build/rill_pinyin.schema.yaml build/pinyin_simp.table.bin
        else
          touch build/wanxiang.schema.yaml build/wanxiang.table.bin
        fi

        """
        .utf8
      ).write(to: deployer)
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: deployer.path)
    }
    func remove() { try? FileManager.default.removeItem(at: root) }
  }
}
