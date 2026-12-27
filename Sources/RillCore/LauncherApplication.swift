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

/// A project retains its source editors even if the user opens it with a different one.
package enum LauncherTarget: Identifiable, Equatable, Sendable {
  package enum ID: Hashable, Sendable {
    case application(URL)
    case project(RecentProject)
  }

  case application(LauncherApplication)
  case project(RecentProject, using: ProjectEditor, sources: Set<ProjectEditor>)

  // Running status, preferred editor and source availability can all change during a visit.
  package var id: ID {
    switch self {
    case .application(let app): .application(app.id)
    case .project(let project, _, _): .project(project)
    }
  }

  package var localURL: URL? {
    switch self {
    case .application(let app): app.url
    case .project(let project, _, _): project.localURL
    }
  }
}

package enum LauncherCommand: Equatable, Sendable {
  case open(LauncherTarget)
  case reveal(LauncherTarget)

  package var target: LauncherTarget {
    switch self {
    case .open(let target), .reveal(let target): target
    }
  }
}
