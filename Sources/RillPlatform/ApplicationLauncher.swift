import AppKit
import RillCore

package enum ApplicationLauncher {
  @MainActor
  package static func applications() async throws -> [LauncherApplication] {
    let running = NSWorkspace.shared.runningApplications
      .filter { $0.activationPolicy == .regular }
      .compactMap(\.bundleURL)
    let roots = FileManager.default.urls(for: .applicationDirectory, in: [.userDomainMask, .localDomainMask, .systemDomainMask])
    return try await catalog(roots: roots, running: running)
  }

  @concurrent
  static func catalog(roots: [URL], running: [URL]) async throws -> [LauncherApplication] {
    let active = Set(running.map(\.standardizedFileURL))
    var urls = active
    try appendInstalledApps(roots: roots, to: &urls)
    var apps: [LauncherApplication] = []
    let locales = Locale.preferredLanguages.map(Locale.Language.init(identifier:))
    for url in urls {
      try Task.checkCancellation()
      guard let bundle = Bundle(url: url), let identifier = bundle.bundleIdentifier,
        let info = bundle.infoDictionary, info["CFBundlePackageType"] as? String == "APPL",
        (info["LSBackgroundOnly"] as? NSNumber)?.boolValue != true
      else { continue }
      let fallback = info["CFBundleDisplayName"] as? String ?? info["CFBundleName"] as? String ?? url.deletingPathExtension().lastPathComponent
      let name = bundle.localizedString(forKey: "CFBundleDisplayName", value: fallback, table: "InfoPlist", localizations: locales)
      apps.append(.init(url: url, bundleIdentifier: identifier, name: name, isRunning: active.contains(url)))
    }
    return apps.sorted { lhs, rhs in
      let order = lhs.name.localizedStandardCompare(rhs.name)
      return order == .orderedSame ? lhs.url.path < rhs.url.path : order == .orderedAscending
    }
  }

  private static func appendInstalledApps(roots: [URL], to urls: inout Set<URL>) throws {
    let manager = FileManager.default
    for root in roots {
      guard
        let entries = manager.enumerator(
          at: root, includingPropertiesForKeys: [.isDirectoryKey],
          options: [.skipsHiddenFiles, .skipsPackageDescendants])
      else { continue }
      for case let url as URL in entries {
        try Task.checkCancellation()
        if url.pathExtension.lowercased() == "app" {
          urls.insert(url.standardizedFileURL)
          entries.skipDescendants()
        } else if entries.level >= 3 {
          // Utilities and vendor folders may be nested. Avoid traversing their data trees.
          entries.skipDescendants()
        }
      }
    }
  }

  @MainActor
  package static func editorURL(_ editor: ProjectEditor) -> URL? {
    NSWorkspace.shared.urlForApplication(withBundleIdentifier: editor.provider.bundleIdentifier)
  }

  @concurrent
  static func projectURL(_ project: RecentProject, editor: ProjectEditor) async throws -> URL {
    guard let url = editor.provider.destination(for: project) else { throw CocoaError(.fileReadUnsupportedScheme) }
    if let local = project.localURL {
      var isDirectory: ObjCBool = false
      guard FileManager.default.fileExists(atPath: local.path, isDirectory: &isDirectory),
        isDirectory.boolValue != project.isWorkspace
      else { throw CocoaError(.fileNoSuchFile) }
    }
    return url
  }

  @MainActor
  package static func perform(_ command: LauncherCommand) async throws {
    let workspace = NSWorkspace.shared
    switch command {
    case .open(.application(let app)):
      guard FileManager.default.fileExists(atPath: app.url.path),
        Bundle(url: app.url)?.bundleIdentifier == app.bundleIdentifier
      else { throw CocoaError(.fileNoSuchFile) }
      _ = try await workspace.openApplication(at: app.url, configuration: .init())
    case .open(.project(let project, let editor, _)):
      guard let application = editorURL(editor) else { throw CocoaError(.fileNoSuchFile) }
      let target = try await projectURL(project, editor: editor)
      try Task.checkCancellation()
      _ = try await workspace.open([target], withApplicationAt: application, configuration: .init())
    case .reveal(let target):
      guard let url = target.localURL, FileManager.default.fileExists(atPath: url.path) else { throw CocoaError(.fileNoSuchFile) }
      workspace.activateFileViewerSelecting([url])
    }
  }
}
