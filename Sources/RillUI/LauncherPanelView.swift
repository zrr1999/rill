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

  private func submit(_ index: Int? = nil) {
    if let command = launcher.command(at: index) { onSubmit(command) }
  }

  package var body: some View {
    VStack(spacing: 0) {
      HStack(spacing: 12) {
        PanelSearchField(
          text: Binding(get: { launcher.query }, set: launcher.setQuery),
          placeholder: text(.placeholder), identifier: "launcher.search",
          controlSize: .large, onMove: launcher.move, onSubmit: { submit() }, onDigit: { submit($0) },
          onCancel: onCancel
        )
        .frame(height: 36)
        if launcher.isRefreshing && launcher.results.isEmpty { ProgressView().controlSize(.small) }
      }
      .padding(.horizontal, 14).padding(.vertical, 10)
      if launcher.openFailed {
        Label(text(.failure), systemImage: RillSystemSymbol.exclamationmarkTriangle.rawValue)
          .foregroundStyle(.orange).font(.callout).padding(.bottom, 8)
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
            row(at: index, command: entry.primaryCommand, selected: index == launcher.selection) {
              icon(entry)
              Text(entry.title).font(.body.weight(.medium)).lineLimit(1)
              if entry.application.isRunning {
                Text(text(.running)).font(.caption).foregroundStyle(.secondary)
              }
              Spacer(minLength: 10)
            }
            .id(entry.id)
          }
        }.padding(6)
      }
      .overlay {
        if launcher.results.isEmpty && !launcher.isRefreshing && !launcher.isSearching {
          ContentUnavailableView(text(.empty), systemImage: RillSystemSymbol.magnifyingglass.rawValue)
        }
      }
      .onChange(of: launcher.selected?.id, initial: true) { _, id in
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
        row(at: index, command: command, selected: index == selected) {
          switch command {
          case .openApplication: Label(text(.open), systemImage: RillSystemSymbol.arrowForward.rawValue)
          case .reveal: Label(text(.reveal), systemImage: RillSystemSymbol.folder.rawValue)
          }
          Spacer()
        }
      }
    }.padding(6)
  }

  private func icon(_ entry: LauncherEntry) -> some View {
    Image(nsImage: NSWorkspace.shared.icon(forFile: entry.application.url.path))
      .resizable().scaledToFit().frame(width: 30, height: 30).accessibilityHidden(true)
  }

  private func row<Content: View>(
    at index: Int, command: LauncherCommand, selected: Bool, @ViewBuilder content: () -> Content
  ) -> some View {
    Button {
      // A directory refresh can reorder rows between mouse-down and mouse-up.
      guard launcher.command(at: index) == command else { return }
      onSubmit(command)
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
        Text(verbatim: (selected.application.url.path as NSString).abbreviatingWithTildeInPath)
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
