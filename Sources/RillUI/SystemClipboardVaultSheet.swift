import AppKit
import RillCore
import SwiftUI

struct SystemClipboardSecretSettingsView: View {
  let language: AppLanguage
  @Binding var selection: SystemClipboardSecretHandling
  let disabled: Bool
  let vaultAvailable: Bool
  let openVault: () -> Void

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Picker(L10n.privacyText(.clipboardSecrets, language: language), selection: $selection) {
          Text(L10n.privacyText(.clipboardNormal, language: language)).tag(SystemClipboardSecretHandling.normal)
          Text(L10n.privacyText(.clipboardVault, language: language)).tag(SystemClipboardSecretHandling.vault)
          Text(L10n.privacyText(.clipboardIgnore, language: language)).tag(SystemClipboardSecretHandling.ignore)
        }
        .pickerStyle(.menu)
        .disabled(disabled)
        .accessibilityIdentifier("settings.privacy.clipboard-secrets")

        Button(L10n.privacyText(.vaultOpen, language: language), action: openVault)
          .buttonStyle(.bordered)
          .disabled(!vaultAvailable)
          .accessibilityIdentifier("settings.privacy.open-vault")
      }
      Text(L10n.privacyText(detail, language: language))
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
    }
  }

  private var detail: PrivacySettingsTextKey {
    switch selection {
    case .normal: .clipboardNormalDetail
    case .vault: vaultAvailable ? .clipboardVaultDetail : .vaultUnavailable
    case .ignore: .clipboardIgnoreDetail
    }
  }
}

struct SystemClipboardVaultSheet: View {
  let session: SystemClipboardVaultSession
  let language: AppLanguage
  @Environment(\.dismiss) private var dismiss
  @State private var deletion: SystemClipboardVaultEntry?

  var body: some View {
    VStack(alignment: .leading, spacing: RillSpacing.dense) {
      HStack {
        Text(L10n.privacyText(.vaultTitle, language: language)).font(.headline)
        Spacer()
        Button(L10n.string(.close, language: language)) { close() }
          .keyboardShortcut(.cancelAction)
      }
      Text(L10n.privacyText(.vaultDetail, language: language))
        .font(.callout)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      if session.error == .vaultFailed {
        Text(L10n.privacyText(.vaultFailed, language: language)).foregroundStyle(.red)
      }
      if session.isBusy && session.entries.isEmpty {
        ProgressView().controlSize(.small)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if session.expiresAt == nil {
        VStack(spacing: RillSpacing.dense) {
          Label(L10n.privacyText(.vaultLocked, language: language), systemImage: RillSystemSymbol.lockFill.rawValue)
            .foregroundStyle(.secondary)
          Button(L10n.surface(.unlock, language: language)) { Task { await unlock() } }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else if session.entries.isEmpty {
        Text(L10n.privacyText(.vaultEmpty, language: language))
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        List(session.entries) { entry in
          HStack {
            VStack(alignment: .leading) {
              if let app = entry.applicationName {
                Text(verbatim: app).lineLimit(1)
              }
              Text(entry.capturedAt, format: .dateTime.year().month().day().hour().minute().second())
                .foregroundStyle(.secondary)
            }
            Spacer()
            Button(
              session.copiedID == entry.id
                ? L10n.presentation(.copied, language: language) : L10n.text(.copy, language: language)
            ) { Task { await session.copy(entry.id) } }
            Button(L10n.surface(.delete, language: language), role: .destructive) { deletion = entry }
          }
          .padding(.vertical, 4)
          .buttonStyle(.bordered)
          .disabled(session.isBusy)
        }
        .listStyle(.inset)
      }
    }
    .padding(RillSpacing.page)
    .frame(minWidth: 460, minHeight: 320)
    .task { await unlock() }
    .task(id: session.expiresAt) {
      guard let expiry = session.expiresAt else { return }
      try? await Task.sleep(until: expiry, clock: .continuous)
      if !Task.isCancelled { close() }
    }
    .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
      if session.expiresAt != nil { close() }
    }
    .onDisappear { session.end() }
    .confirmationDialog(
      L10n.privacyText(.vaultDelete, language: language),
      isPresented: Binding(get: { deletion != nil }, set: { if !$0 { deletion = nil } }),
      titleVisibility: .visible, presenting: deletion
    ) { entry in
      Button(L10n.surface(.delete, language: language), role: .destructive) {
        Task { await session.delete(entry.id) }
      }
      Button(L10n.quickRecord(.cancel, language: language), role: .cancel) {}
    }
  }

  private func unlock() async {
    await session.unlock(reason: L10n.privacyText(.vaultAuthenticate, language: language))
  }

  private func close() {
    session.end()
    dismiss()
  }
}
