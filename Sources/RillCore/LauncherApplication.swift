import Foundation

/// Keep the concrete bundle URL. Several installed builds can share a bundle identifier.
package struct LauncherApplication: Identifiable, Sendable, Equatable {
  package let url: URL
  package let bundleIdentifier: String
  package let name: String
  package let isRunning: Bool

  package var id: URL { url }

  package init(url: URL, bundleIdentifier: String, name: String, isRunning: Bool) {
    self.url = url
    self.bundleIdentifier = bundleIdentifier
    self.name = name
    self.isRunning = isRunning
  }
}

package enum LauncherCommand: Equatable, Sendable {
  case openApplication(LauncherApplication)
  case openProject(RecentProject, using: ProjectEditor)
  case reveal(URL)
}
