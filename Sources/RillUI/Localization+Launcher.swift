import Foundation

package enum LauncherText: CaseIterable {
  case actions
  case back
  case conflict
  case done
  case empty
  case failure
  case menu
  case open
  case placeholder
  case retry
  case reveal
  case running
  case shortcut
  case shortcutHelp
  case title
}

extension L10n {
  package static func launcher(_ key: LauncherText, language: AppLanguage) -> String {
    switch key {
    case .actions: catalogString("launcher.actions", language: language)
    case .back: catalogString("launcher.back", language: language)
    case .conflict: catalogString("launcher.conflict", language: language)
    case .done: catalogString("launcher.done", language: language)
    case .empty: catalogString("launcher.empty", language: language)
    case .failure: catalogString("launcher.failure", language: language)
    case .menu: catalogString("launcher.menu", language: language)
    case .open: catalogString("launcher.open", language: language)
    case .placeholder: catalogString("launcher.placeholder", language: language)
    case .retry: catalogString("launcher.retry", language: language)
    case .reveal: catalogString("launcher.reveal", language: language)
    case .running: catalogString("launcher.running", language: language)
    case .shortcut: catalogString("launcher.shortcut", language: language)
    case .shortcutHelp: catalogString("launcher.shortcutHelp", language: language)
    case .title: catalogString("launcher.title", language: language)
    }
  }
}
