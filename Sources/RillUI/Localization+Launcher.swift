import Foundation

package enum LauncherText: CaseIterable {
  case actions
  case all
  case back
  case conflict
  case done
  case empty
  case emptyProjects
  case expandedHint
  case failure
  case menu
  case noSources
  case open
  case openIn
  case options
  case placeholder
  case projectHint
  case projects
  case projectsHelp
  case retry
  case reveal
  case running
  case shortcut
  case shortcutHelp
  case source
  case title
  case unavailable
  case workspace
}

extension L10n {
  package static func launcher(_ key: LauncherText, language: AppLanguage) -> String {
    switch key {
    case .actions: catalogString("launcher.actions", language: language)
    case .all: catalogString("launcher.all", language: language)
    case .back: catalogString("launcher.back", language: language)
    case .conflict: catalogString("launcher.conflict", language: language)
    case .done: catalogString("launcher.done", language: language)
    case .empty: catalogString("launcher.empty", language: language)
    case .emptyProjects: catalogString("launcher.emptyProjects", language: language)
    case .expandedHint: catalogString("launcher.expandedHint", language: language)
    case .failure: catalogString("launcher.failure", language: language)
    case .menu: catalogString("launcher.menu", language: language)
    case .noSources: catalogString("launcher.noSources", language: language)
    case .open: catalogString("launcher.open", language: language)
    case .openIn: catalogString("launcher.openIn", language: language)
    case .options: catalogString("launcher.options", language: language)
    case .placeholder: catalogString("launcher.placeholder", language: language)
    case .projectHint: catalogString("launcher.projectHint", language: language)
    case .projects: catalogString("launcher.projects", language: language)
    case .projectsHelp: catalogString("launcher.projectsHelp", language: language)
    case .retry: catalogString("launcher.retry", language: language)
    case .reveal: catalogString("launcher.reveal", language: language)
    case .running: catalogString("launcher.running", language: language)
    case .shortcut: catalogString("launcher.shortcut", language: language)
    case .shortcutHelp: catalogString("launcher.shortcutHelp", language: language)
    case .source: catalogString("launcher.source", language: language)
    case .title: catalogString("launcher.title", language: language)
    case .unavailable: catalogString("launcher.unavailable", language: language)
    case .workspace: catalogString("launcher.workspace", language: language)
    }
  }
}
