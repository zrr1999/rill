import Foundation

package enum ProjectEditor: String, CaseIterable, Sendable {
  case cursor = "Cursor"
  case vsCode = "VS Code"
  case codex = "Codex"

  package var provider: any ProjectProvider {
    switch self {
    case .cursor:
      CodeProjectProvider(
        settingKey: .launcherCursorProjectsEnabled, bundleIdentifier: "com.todesktop.230313mzl4w4u92",
        history: .code(folder: "Cursor", shared: false), scheme: "cursor")
    case .vsCode:
      CodeProjectProvider(
        settingKey: .launcherVSCodeProjectsEnabled, bundleIdentifier: "com.microsoft.VSCode",
        history: .code(folder: "Code", shared: true), scheme: "vscode")
    case .codex:
      CodexProjectProvider()
    }
  }
}

package enum ProjectHistory: Sendable {
  case code(folder: String, shared: Bool)
  case codex
}

package protocol ProjectProvider: Sendable {
  var settingKey: AppSettingKey { get }
  var bundleIdentifier: String { get }
  var history: ProjectHistory { get }
  /// A nil destination excludes the action without checking the filesystem.
  func destination(for project: RecentProject) -> URL?
}

private struct CodeProjectProvider: ProjectProvider {
  let settingKey: AppSettingKey
  let bundleIdentifier: String
  let history: ProjectHistory
  let scheme: String

  func destination(for project: RecentProject) -> URL? {
    guard let authority = project.remoteAuthority else { return project.localURL }
    var components = URLComponents()
    components.scheme = scheme
    components.host = "vscode-remote"
    components.path = "/" + authority + project.path
    return components.url
  }
}

private struct CodexProjectProvider: ProjectProvider {
  let settingKey = AppSettingKey.launcherCodexProjectsEnabled
  let bundleIdentifier = "com.openai.codex"
  let history = ProjectHistory.codex

  func destination(for project: RecentProject) -> URL? {
    // Codex parses form data, where an unescaped '+' means a space.
    guard project.remoteAuthority == nil, !project.isWorkspace,
      let path = project.path.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
    else { return nil }
    return URL(string: "codex://threads/new?path=\(path)")
  }
}
