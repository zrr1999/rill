import AppKit
import SwiftUI
import RillCore

extension SettingsView {
  var ttsServiceSettingsSection: some View {
    settingsDisclosure(.tts) {
      speechModelPoolSettings(
        for: .textToSpeech,
        selection: Binding(
          get: { model.settings.ttsModelIdentifier },
          set: { _ = model.setPreferredTTSModel($0) }
        )
      )
      .disabled(model.settings.hasUnavailableScalarSettings(in: .localSpeech))
    }
  }

  var speechEngineSection: some View {
    settingsDisclosure(.speech) {
      ForEach(
        [
          ScalarSettingsDomain.speechRoute,
          .localSpeech,
        ].filter { model.settings.hasUnavailableScalarSettings(in: $0) }
      ) { domain in
        unavailableScalarSettingsWarning(domain)
      }

      if !model.localSpeechAvailability.isAvailable {
        Label(
          L10n.localSpeechAvailabilityDescription(
            model.localSpeechAvailability,
            language: model.settings.language
          ),
          systemImage: RillSystemSymbol.exclamationmarkTriangleFill.rawValue
        )
        .font(.caption)
        .foregroundStyle(.orange)
        .accessibilityIdentifier("settings.local-speech-unavailable")
      }

      if let metadataError = model.voice.downloadedLocalSpeechModelsError {
        settingsDomainLoadFailure(
          message: metadataError,
          retryIdentifier: "settings.local-speech-metadata.retry"
        )
      }

      VStack(alignment: .leading, spacing: RillSpacing.row) {
        if model.localSpeechTrustMaterialAvailable {
          speechModelPoolSettings(
            for: .speechToText,
            selection: Binding(
              get: { model.selectedTrustedLocalSpeechModelIdentifier },
              set: { _ = model.setPreferredLocalSpeechModel($0) }
            )
          )

          if model.voice.localSpeechPreparationState == .preparing {
            let preparationStage = LocalSpeechPreparationPresentation.stage(
              displayedProgress: model.voice.localSpeechPreparationProgress
            )
            VStack(alignment: .leading, spacing: 6) {
              HStack {
                Text(
                  L10n.text(
                    preparationStage.localizedKey,
                    language: model.settings.language
                  )
                )
                .foregroundStyle(.secondary)
                Spacer()
                if let downloadFraction = preparationStage.downloadFraction {
                  Text(
                    downloadFraction,
                    format: .percent.precision(.fractionLength(0))
                  )
                  .font(.caption.monospacedDigit())
                  .foregroundStyle(.secondary)
                }
                Button(L10n.text(.localSpeechCancelPreparation, language: model.settings.language)) {
                  model.voice.cancelLocalSpeechModelPreparation()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .accessibilityIdentifier("settings.local-speech.cancel-preparation")
              }
              if let downloadFraction = preparationStage.downloadFraction {
                ProgressView(value: downloadFraction, total: 1)
                  .controlSize(.small)
                  .progressViewStyle(.linear)
              } else {
                ProgressView()
                  .controlSize(.small)
              }
            }
            .transition(.opacity)
          } else if model.voice.localSpeechPreparationState == .ready {
            VStack(alignment: .leading, spacing: RillSpacing.compact) {
              HStack(alignment: .firstTextBaseline, spacing: RillSpacing.card) {
                Label(
                  L10n.text(.localSpeechPreparationReady, language: model.settings.language),
                  systemImage: RillSystemSymbol.checkmarkCircleFill.rawValue
                )
                .foregroundStyle(.green)

                Spacer()

                Button(
                  L10n.text(.localSpeechReleaseMemory, language: model.settings.language)
                ) {
                  model.voice.releaseLocalSpeechModelMemory()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(
                  L10n.text(
                    .localSpeechReleaseMemoryHint,
                    language: model.settings.language
                  )
                )
                .accessibilityIdentifier("settings.local-speech.release-memory")
              }

              if let preparedModel = model.voice.localSpeechPreparedModelIdentifier {
                Text(model.localSpeechModelDisplayName(preparedModel))
                  .font(.caption.monospaced())
                  .foregroundStyle(.secondary)
              }
            }
            .transition(.opacity)
          }

          if let testWorkflow = model.localSpeechTestWorkflow {
            VStack(alignment: .leading, spacing: RillSpacing.compact) {
              Button(model.workflowRunButtonTitle(for: testWorkflow)) {
                model.runWorkflow(testWorkflow)
              }
              .disabled(
                !model.canTriggerWorkflow(testWorkflow)
                  || model.voice.localSpeechPreparationState == .preparing
              )
              .accessibilityIdentifier("settings.local-speech.record-test")

              Text(L10n.text(.localSpeechLocalTestHint, language: model.settings.language))
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }

          Text(
            L10n.text(
              model.trustedLocalSpeechModels.isEmpty
                ? .localSpeechPreparationHint
                : .localSpeechTrustedCatalogHint,
              language: model.settings.language
            )
          )
          .font(.caption)
          .foregroundStyle(.secondary)

          if let error = model.voice.localSpeechPreparationError, !error.isEmpty {
            Text(error)
              .font(.caption)
              .foregroundStyle(.red)
          }
        }
      }
      .animation(
        reduceMotion ? nil : .easeInOut(duration: 0.15),
        value: model.voice.localSpeechPreparationState
      )
      .disabled(model.settings.hasUnavailableScalarSettings(in: .localSpeech))

      Text(L10n.text(.settingsSpeechEngineDescription, language: model.settings.language))
        .font(.caption)
        .foregroundStyle(.secondary)
    }
  }

  var selectedLanguageModelSettings: OpenAISettings {
    model.settings.languageModelSettings()
  }

  var llmModelOptions: [LLMModelSelection] {
    switch LanguageModelProvider.infer(from: selectedLanguageModelSettings.baseURL) {
    case .deepSeek: [.deepSeek, .custom]
    case .openAI: [.luna, .terra, .sol, .custom]
    case .compatible: LLMModelSelection.allCases
    }
  }

  var llmModelSelection: Binding<LLMModelSelection> {
    Binding(
      get: { LLMModelSelection(modelIdentifier: selectedLanguageModelSettings.model) },
      set: { selection in
        if let modelIdentifier = selection.modelIdentifier {
          model.setLanguageModelIdentifier(modelIdentifier)
        } else if LLMModelSelection(modelIdentifier: selectedLanguageModelSettings.model) != .custom {
          model.setLanguageModelIdentifier("")
        }
      }
    )
  }

  func llmModelLabel(_ selection: LLMModelSelection) -> String {
    L10n.llmModelLabel(selection, language: model.settings.language)
  }

  var usesThirdPartyOpenAIEndpoint: Bool {
    guard let host = URLComponents(string: selectedLanguageModelSettings.baseURL)?.host?.lowercased() else {
      return false
    }
    return host != "api.openai.com"
  }

  var thirdPartyOpenAICompatibilityHint: String {
    L10n.settingsText(.settingsThirdPartyOpenAIHint, language: model.settings.language)
  }

  var openAIVerificationFailureMessage: String {
    L10n.openAIVerificationFailureMessage(
      model.settings.verificationFailure(),
      language: model.settings.language
    )
  }

  func providerInputRow<Content: View>(
    _ title: String,
    @ViewBuilder content: () -> Content
  ) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(title)
        .font(.caption)
        .foregroundStyle(.secondary)
      content()
        .environment(\.layoutDirection, .leftToRight)
        .multilineTextAlignment(.leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  @ViewBuilder
  func speechModelPoolSettings(for capability: SpeechModelCapability, selection: Binding<String>) -> some View {
    let models = model.speechModelResourceCatalog.filter { $0.capability == capability }
    if !models.isEmpty {
      Picker(L10n.surface(.currentSpeechModel, language: model.settings.language), selection: selection) {
        ForEach(models) { descriptor in
          Text(speechModelName(descriptor))
            .tag(descriptor.id)
            .disabled(!model.settings.enabledSpeechModelIDs.contains(descriptor.id))
        }
      }
      .disabled(model.settings.isLoading || !model.settings.canMutateScalarSettings(in: .speechRoute))
      .accessibilityIdentifier(capability == .speechToText ? "settings.local-speech.model" : "settings.tts.model")

      VStack(alignment: .leading, spacing: RillSpacing.dense) {
        Text(L10n.settingsText(.settingsSpeechModelEnablementDetail, language: model.settings.language))
          .font(.caption)
          .foregroundStyle(.secondary)

        if model.voice.speechModelPoolDegradedByMemoryPressure {
          Label(
            L10n.settingsText(.settingsModelPoolDegraded, language: model.settings.language),
            systemImage: RillSystemSymbol.memorychip.rawValue
          )
          .font(.caption)
          .foregroundStyle(.orange)
          .accessibilityIdentifier("settings.speech-model-pool.degraded")
        }

        ForEach(models) { descriptor in
          VStack(alignment: .leading, spacing: 5) {
            Toggle(
              isOn: Binding(
                get: { model.settings.enabledSpeechModelIDs.contains(descriptor.id) },
                set: { model.setSpeechModelEnabled(descriptor.id, enabled: $0) }
              )
            ) {
              let size = Int64(clamping: descriptor.downloadByteCount).formatted(.byteCount(style: .file).locale(model.settings.language.formattingLocale))
              Text("\(speechModelName(descriptor)) · \(size)")
            }
            .disabled(model.settings.isLoading)

            DisclosureGroup(L10n.surface(.modelDetailsAndResidency, language: model.settings.language)) {
              LabeledContent(L10n.surface(.modelId, language: model.settings.language)) {
                Text(descriptor.id).textSelection(.enabled)
              }
              if let speechModel = model.trustedLocalSpeechModels.first(where: { $0.id == descriptor.id }) {
                Text(model.settings.language == .english ? speechModel.englishDetail : speechModel.simplifiedChineseDetail)
                  .foregroundStyle(.secondary)
                  .accessibilityIdentifier("settings.local-speech.trusted-model-detail")
                Text(model.localSpeechModelHardwareDescription(speechModel))
                  .foregroundStyle(.secondary)
                  .accessibilityIdentifier("settings.local-speech.trusted-model-hardware")
              }
              Toggle(
                L10n.settingsText(.settingsKeepResident, language: model.settings.language),
                isOn: Binding(
                  get: { model.settings.residentSpeechModelIDs.contains(descriptor.id) },
                  set: { model.setSpeechModelResident(descriptor.id, resident: $0) }
                )
              )
              .toggleStyle(.checkbox)
              .controlSize(.small)
              .disabled(
                model.settings.isLoading
                  || !model.settings.enabledSpeechModelIDs.contains(descriptor.id)
              )
            }
            .font(.caption)

          }
          .padding(.vertical, 2)
        }

        if let budget = model.pendingResidentSpeechModelBudget {
          VStack(alignment: .leading, spacing: 6) {
            Label(
              L10n.settingsText(.settingsResidentMemoryWarning, language: model.settings.language),
              systemImage: RillSystemSymbol.exclamationmarkTriangleFill.rawValue
            )
            .foregroundStyle(.orange)
            Text(
              L10n.settingsResidentMemoryBudget(
                estimatedGigabytes: Double(budget.estimatedPeakByteCount) / 1_073_741_824,
                estimatedFractionPercent: budget.estimatedFraction * 100,
                modelList: budget.models.map(\.id).joined(separator: ", "),
                language: model.settings.language
              )
            )
            .font(.caption)
            HStack {
              Button(L10n.settingsText(.settingsEnableAnyway, language: model.settings.language)) {
                model.confirmPendingResidentSpeechModels()
              }
              Button(L10n.recordText(.cancel, language: model.settings.language), role: .cancel) {
                model.cancelPendingResidentSpeechModels()
              }
            }
            .controlSize(.small)
          }
          .padding(RillSpacing.row)
          .background(
            .orange.opacity(0.08),
            in: RoundedRectangle(cornerRadius: RillRadius.badge, style: .continuous)
          )
        }
      }
      .accessibilityIdentifier("settings.speech-model-pool")
    }
  }

  private func speechModelName(_ descriptor: SpeechModelResourceDescriptor) -> String {
    switch descriptor.capability {
    case .speechToText:
      model.localSpeechModelDisplayName(descriptor.id)
    case .textToSpeech:
      model.ttsModelOptions.first { $0.id == descriptor.id }?.displayName ?? descriptor.id
    }
  }
}
