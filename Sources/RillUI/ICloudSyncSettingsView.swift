import SwiftUI
import RillCore

struct ICloudSyncSettingsView: View {
  let model: ICloudSyncModel
  let language: AppLanguage

  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text("iCloud").font(.headline)
      ForEach(ICloudSyncScope.allCases, id: \.self) { scope in
        Toggle(
          L10n.catalogString("icloud." + scope.rawValue, language: language),
          isOn: Binding(
            get: { model.enabled.contains(scope) }, set: { model.set(scope, enabled: $0) })
        )
        .disabled(model.isChanging || model.status == .unsigned)
      }
      Text(L10n.catalogString("icloud.detail", language: language))
        .font(.caption).foregroundStyle(.secondary)
      if model.status != .off {
        Text(L10n.catalogString("icloud.status." + model.status.rawValue, language: language))
          .font(.caption).foregroundStyle(.secondary)
      }
      if !model.failed.isEmpty {
        Text(
          ICloudSyncScope.allCases.filter(model.failed.contains).map {
            L10n.catalogString("icloud." + $0.rawValue, language: language)
          }.joined(separator: " · ")
        ).font(.caption)
      }
      if !model.enabled.isEmpty {
        Button(L10n.catalogString("icloud.syncNow", language: language)) { model.syncNow() }
          .disabled(model.isChanging || model.isSyncing)
      }
    }
  }
}
