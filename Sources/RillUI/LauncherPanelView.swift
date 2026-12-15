import AppKit
import RillCore
import SwiftUI

struct LauncherSettingsSection: View {
  let model: AppModel

  private func text(_ key: LauncherText) -> String { L10n.launcher(key, language: model.settings.language) }

  var body: some View {
    Section(text(.title)) {
      Toggle(
        text(.shortcut),
        isOn: Binding(get: { model.launcher.shortcutEnabled }, set: model.setLauncherShortcutEnabled)
      )
      .accessibilityIdentifier("settings.launcher.shortcut")
      if model.launcher.shortcutUnavailable {
        HStack {
          Label(text(.conflict), systemImage: RillSystemSymbol.exclamationmarkTriangle.rawValue)
            .font(.caption).foregroundStyle(.orange)
          Spacer()
          Button(text(.retry)) { model.launcher.configureShortcut(enabled: true) }
        }
      } else {
        Text(text(.shortcutHelp)).font(.caption).foregroundStyle(.secondary)
      }
      ForEach(ProjectEditor.allCases, id: \.self) { editor in
        Toggle(
          String(format: text(.source), editor.rawValue),
          isOn: Binding(
            get: { model.launcher.projectEditors.contains(editor) },
            set: { model.setLauncherProjects(editor, enabled: $0) })
        )
      }
      Text(text(.projectsHelp)).font(.caption).foregroundStyle(.secondary)
    }
    .disabled(!model.settings.canMutateScalarSettings(in: .input))
  }
}

package struct LauncherPanelView: View {
  private let launcher: LauncherModel
  private let settings: SettingsPersistenceModel
  private let onSubmit: (LauncherCommand) -> Void
  private let onCancel: () -> Void

  package init(model: AppModel, onSubmit: @escaping (LauncherCommand) -> Void, onCancel: @escaping () -> Void) {
    self.launcher = model.launcher
    self.settings = model.settings
    self.onSubmit = onSubmit
    self.onCancel = onCancel
  }

  private func text(_ key: LauncherText) -> String { L10n.launcher(key, language: settings.language) }

  private var placeholder: String {
    if launcher.projectsOnly { return text(.projectHint) }
    return text(launcher.projectEditors.isEmpty ? .placeholder : .expandedHint)
  }

  private var loading: Bool { launcher.isLoadingProjects || !launcher.projectsOnly && launcher.isRefreshing }

  private func submit(_ index: Int? = nil) {
    if let command = launcher.command(at: index) { onSubmit(command) }
  }

  package var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        PanelSearchField(
          text: Binding(get: { launcher.query }, set: launcher.setQuery),
          placeholder: placeholder, identifier: "launcher.search",
          controlSize: .large, onMove: launcher.move, onSubmit: { submit() }, onDigit: { submit($0) },
          onCancel: onCancel
        )
        .frame(height: 36)
        if loading && launcher.results.isEmpty { ProgressView().controlSize(.small) }
        Button {
          launcher.toggleProjects()
        } label: {
          Text(verbatim: "\(text(launcher.projectsOnly ? .all : .projects))  ⌘P")
            .font(.callout).fixedSize()
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("launcher.projects")
      }
      .padding(.horizontal, 14).padding(.vertical, 10)
      if launcher.openFailed {
        Label(text(.failure), systemImage: RillSystemSymbol.exclamationmarkTriangle.rawValue)
          .foregroundStyle(.orange).font(.callout).padding(.bottom, 8)
      }
      if !launcher.unavailableEditors.isEmpty {
        let names = ProjectEditor.allCases.filter(launcher.unavailableEditors.contains).map(\.rawValue)
        Label(
          String(format: text(.unavailable), names.joined(separator: ", ")),
          systemImage: RillSystemSymbol.exclamationmarkTriangle.rawValue
        ).font(.callout).foregroundStyle(.secondary).padding(.bottom, 8)
      }
      Group {
        if let index = launcher.actionIndex, let item = launcher.selected {
          actions(item, selected: index)
        } else {
          results
        }
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .background(RecordPanelAppearance.paper)
      .clipShape(RecordPanelAppearance.paneShape)
      .padding(.horizontal, RecordPanelAppearance.paneInset)
      footer
    }
    .foregroundStyle(Color(nsColor: .labelColor))
    .rillGlass(in: RoundedRectangle(cornerRadius: RecordPanelAppearance.cornerRadius, style: .continuous))
    .containerShape(RoundedRectangle(cornerRadius: RecordPanelAppearance.cornerRadius, style: .continuous))
    .clipShape(RoundedRectangle(cornerRadius: RecordPanelAppearance.cornerRadius, style: .continuous))
    .accessibilityIdentifier("launcher.panel")
  }

  private var results: some View {
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(spacing: 2) {
          ForEach(launcher.results.enumerated(), id: \.element.id) { index, entry in
            row(at: index, selected: index == launcher.selection) {
              icon(entry)
              VStack(alignment: .leading, spacing: 2) {
                Text(entry.title).font(.body.weight(.medium)).lineLimit(1)
                if case .project = entry.id {
                  Text(verbatim: entry.detail).font(.caption).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).help(entry.detail)
                }
              }
              Spacer(minLength: 10)
              if entry.isRunning {
                Text(text(.running)).font(.caption).foregroundStyle(.secondary)
              } else if case .openProject(let project, let editor) = entry.commands.first {
                if project.isWorkspace { Text(text(.workspace)).font(.caption).foregroundStyle(.secondary) }
                Text(verbatim: editor.rawValue).font(.callout).foregroundStyle(.secondary).fixedSize()
              }
            }
            .id(entry.id)
          }
        }.padding(6)
      }
      .overlay {
        if launcher.results.isEmpty && !loading && !launcher.isSearching {
          if launcher.projectsOnly && launcher.projectEditors.isEmpty {
            ContentUnavailableView(text(.noSources), systemImage: RillSystemSymbol.folder.rawValue, description: Text(text(.options)))
          } else {
            ContentUnavailableView(text(launcher.projectsOnly ? .emptyProjects : .empty), systemImage: RillSystemSymbol.magnifyingglass.rawValue)
          }
        }
      }
      .onChange(of: launcher.selected?.id) { _, id in
        if let id { proxy.scrollTo(id) }
      }
    }
  }

  private func actions(_ entry: LauncherEntry, selected: Int) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      HStack {
        icon(entry)
        Text(entry.title).font(.headline).lineLimit(1)
      }.padding(12)
      Divider().padding(.bottom, 6)
      ForEach(entry.commands.enumerated(), id: \.offset) { index, command in
        row(at: index, selected: index == selected) {
          switch command {
          case .openApplication: Label(text(.open), systemImage: RillSystemSymbol.arrowForward.rawValue)
          case .openProject(_, let editor):
            Label(String(format: text(.openIn), editor.rawValue), systemImage: RillSystemSymbol.arrowForward.rawValue)
          case .reveal: Label(text(.reveal), systemImage: RillSystemSymbol.folder.rawValue)
          }
          Spacer()
        }
      }
    }.padding(6)
  }

  @ViewBuilder
  private func icon(_ entry: LauncherEntry) -> some View {
    switch entry.id {
    case .application(let url):
      Image(nsImage: NSWorkspace.shared.icon(forFile: url.path))
        .resizable().scaledToFit().frame(width: 30, height: 30).accessibilityHidden(true)
    case .project(let project):
      let symbol: RillSystemSymbol = project.remoteAuthority != nil ? .network : (project.isWorkspace ? .doc : .folder)
      Image(systemName: symbol.rawValue)
        .font(.title2).foregroundStyle(Color.accentColor).frame(width: 30, height: 30).accessibilityHidden(true)
    }
  }

  private func row<Content: View>(at index: Int, selected: Bool, @ViewBuilder content: () -> Content) -> some View {
    Button {
      submit(index)
    } label: {
      HStack(spacing: 10) {
        content()
        if selected {
          Image(systemName: RillSystemSymbol.chevronRight.rawValue)
            .font(.caption.weight(.semibold)).foregroundStyle(.secondary).accessibilityHidden(true)
        }
        if index < 9 {
          Text(verbatim: "⌘\(index + 1)").font(.callout.monospacedDigit()).foregroundStyle(.secondary)
        }
      }
      .padding(.horizontal, 12).frame(minHeight: 42)
      .background(selected ? Color.accentColor.opacity(0.16) : .clear, in: RoundedRectangle(cornerRadius: 8))
      .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }

  private var footer: some View {
    HStack(spacing: 12) {
      if let selected = launcher.selected {
        Text(verbatim: selected.detail)
          .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary).layoutPriority(-1)
      }
      Spacer(minLength: 0)
      if launcher.selected != nil {
        Button {
          submit()
        } label: {
          Text(verbatim: "\(text(launcher.actionIndex == nil ? .open : .done))  ↩")
        }.buttonStyle(.plain)
        Divider().frame(height: 13)
        Button {
          launcher.toggleActions()
        } label: {
          Text(verbatim: "\(text(launcher.actionIndex == nil ? .actions : .back))  ⌘K")
        }.buttonStyle(.plain)
      }
    }
    .font(.callout)
    .padding(.horizontal, 18).frame(minHeight: 56)
  }
}

private extension LauncherEntry {
  var detail: String {
    switch id {
    case .application(let url): return (url.path as NSString).abbreviatingWithTildeInPath
    case .project(let project):
      if let name = project.remoteName { return name + " · " + project.path }
      let home = FileManager.default.homeDirectoryForCurrentUser.path
      return project.path.hasPrefix(home + "/") ? "~" + project.path.dropFirst(home.count) : project.path
    }
  }
}
