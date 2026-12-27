import AppKit
import RillCore
import SwiftUI
import UniformTypeIdentifiers

struct WorkflowDocumentLibraryView: View {
  @Bindable var model: AppModel
  @State private var selectedID: UUID?
  @State private var showsCompactList = true
  @State private var pendingDeletion: WorkflowDefinition?
  @State private var explanation: WorkflowExplanationSheetRequest?
  @State private var legacyExportFailed = false

  private var selection: WorkflowDefinition? { model.workflowLibrary.workflows.first { $0.id == selectedID } }

  var body: some View {
    VStack(spacing: 0) {
      if let error = model.workflowLibrary.workflowLibraryError {
        Label(error, systemImage: RillSystemSymbol.exclamationmarkTriangle.rawValue)
          .font(.callout).foregroundStyle(.orange).textSelection(.enabled).padding()
      }
      if model.workflowLibrary.legacyWorkflowSettingsPresent {
        HStack(alignment: .firstTextBaseline, spacing: RillSpacing.dense) {
          Label(
            L10n.resource("workflow.legacySettingsFound").string(for: model.settings.language),
            systemImage: RillSystemSymbol.exclamationmarkTriangle.rawValue
          )
          .font(.callout)
          .foregroundStyle(.orange)
          Spacer()
          Button(L10n.resource("workflow.exportLegacySettings").string(for: model.settings.language)) {
            exportLegacyWorkflowSettings()
          }
          .accessibilityIdentifier("workflow.legacy.export")
        }
        .padding(RillSpacing.panel)
        .accessibilityIdentifier("workflow.legacy.warning")
      }
      if legacyExportFailed {
        Label(
          L10n.resource("workflow.exportLegacySettingsFailed").string(for: model.settings.language),
          systemImage: RillSystemSymbol.exclamationmarkTriangle.rawValue
        )
        .foregroundStyle(.red)
        .padding(.horizontal, RillSpacing.panel)
      }
      GeometryReader { geometry in
        if geometry.size.width >= 700 {
          HSplitView {
            workflowList.frame(minWidth: 250, idealWidth: 290, maxWidth: 360)
            workflowDetail.frame(minWidth: 340, maxWidth: .infinity)
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
          .padding(1)
          .clipped()
        } else if showsCompactList || selection == nil {
          workflowList
        } else {
          VStack(spacing: 0) {
            HStack {
              Button {
                showsCompactList = true
              } label: {
                Label(L10n.workflowDocument(.labelWorkflows, language: model.settings.language), systemImage: RillSystemSymbol.chevronLeft.rawValue)
              }
              Spacer()
            }.padding()
            Divider()
            workflowDetail
          }
        }
      }
    }
    .navigationTitle(L10n.workflowDocument(.labelWorkflows, language: model.settings.language))
    .toolbar { ToolbarItemGroup(placement: .primaryAction) { libraryActions } }
    .task(id: model.settings.isLoading) {
      if !model.settings.isLoading { await model.reloadWorkflowFiles() }
      if selectedID == nil { selectedID = model.workflowLibrary.workflows.first?.id }
    }
    .task(id: model.workflowEditorNavigationRequest?.id) {
      guard let request = model.workflowEditorNavigationRequest else { return }
      selectedID = request.workflowID
      showsCompactList = false
      model.workflowEditorNavigationRequest = nil
    }
    .onChange(of: model.workflowLibrary.workflows.map(\.id)) { _, ids in
      if selectedID == nil || !ids.contains(where: { $0 == selectedID }) { selectedID = ids.first }
    }
    .sheet(item: $explanation, onDismiss: model.workflowLibrary.cancelWorkflowExplanation) { request in
      WorkflowExplanationSheet(model: model, workflowID: request.workflowID)
    }
    .confirmationDialog(
      L10n.workflowDocument(.labelRemoveThisCustomization, language: model.settings.language),
      isPresented: Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } }),
      titleVisibility: .visible
    ) {
      Button(L10n.workflowDocument(.labelRemove, language: model.settings.language), role: .destructive) {
        guard let workflow = pendingDeletion else { return }
        pendingDeletion = nil
        Task {
          if model.workflowLibrary.builtInWorkflows.contains(where: { $0.id == workflow.id }) {
            await model.restoreBuiltInWorkflowToDefault(workflow)
          } else {
            await model.deleteCustomWorkflow(workflow)
          }
          await model.reloadWorkflowFiles()
        }
      }
    }
  }

  private var workflowList: some View {
    List(
      selection: Binding(
        get: { selectedID },
        set: {
          selectedID = $0
          showsCompactList = false
        })
    ) {
      ForEach(model.workflowLibrary.workflows) { workflow in
        HStack(spacing: RillSpacing.row) {
          Image(systemName: RillSystemSymbol.resolvedName(workflow.ui.symbolName)).frame(width: 24)
          VStack(alignment: .leading, spacing: RillSpacing.compact) {
            Text(model.localizedWorkflowName(for: workflow)).font(.headline)
            Text(L10n.workflowTrigger(workflow.trigger, gesture: workflow.properties.gesture, language: model.settings.language))
              .font(.caption).foregroundStyle(.secondary)
          }
          Spacer(minLength: 0)
          if model.isWorkflowEnabled(workflow) {
            Image(systemName: RillSystemSymbol.checkmarkCircleFill.rawValue)
              .foregroundStyle(.secondary)
              .accessibilityLabel(L10n.workflowDocument(.labelEnabled, language: model.settings.language))
          }
        }.padding(.vertical, RillSpacing.row).tag(workflow.id)
      }
      ForEach(Array(model.workflowLibrary.workflowFileIssues.enumerated()), id: \.offset) { _, issue in
        VStack(alignment: .leading, spacing: RillSpacing.row) {
          Label(issue.filename, systemImage: RillSystemSymbol.exclamationmarkTriangle.rawValue)
            .font(.headline).foregroundStyle(.orange)
          Text(L10n.workflowFileIssue(issue, language: model.settings.language))
            .font(.callout).textSelection(.enabled)
            .fixedSize(horizontal: false, vertical: true)
          if let directory = model.workflowConfigurationDirectoryURL {
            Button(L10n.workflowDocument(issue.target == .file ? .labelOpenFile : .labelShowConfigurationLocation, language: model.settings.language)) {
              let url = issue.resolvedURL(in: directory)
              if issue.target == .file { openFile(url) } else { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            }
          }
        }
        .padding(.vertical, RillSpacing.row)
        .accessibilityIdentifier("workflow.document.issue.\(issue.filename)")
      }
    }.listStyle(.inset(alternatesRowBackgrounds: false))
      .safeAreaInset(edge: .bottom, spacing: 0) {
        Text(L10n.workflowDocument(.newWorkflowReviewHint, language: model.settings.language))
          .font(.caption).foregroundStyle(.secondary)
          .frame(maxWidth: .infinity, alignment: .leading)
          .padding(RillSpacing.panel)
      }
  }

  @ViewBuilder private var workflowDetail: some View {
    if let workflow = selection {
      ScrollView {
        VStack(alignment: .leading, spacing: RillSpacing.section) {
          HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: RillSpacing.row) {
              Text(model.localizedWorkflowName(for: workflow)).font(.title2.weight(.semibold))
              if let description = workflow.documentDescription, !description.isEmpty {
                Text(description).foregroundStyle(.secondary)
              }
            }
            Spacer()
          }
          if let readiness = model.workflowEnablementError(for: workflow) {
            Label(readiness, systemImage: RillSystemSymbol.exclamationmarkTriangle.rawValue).foregroundStyle(.orange)
          }
          LabeledContent(L10n.workflowExplanationCopy(.trigger, language: model.settings.language)) {
            Text(L10n.workflowTrigger(workflow.trigger, gesture: workflow.properties.gesture, language: model.settings.language))
          }
          if let speechRoute = workflow.plan.setup.speechRoute,
            !speechRoute.recognizerID.isEmpty
          {
            LabeledContent(L10n.resource("workflow.declaredSpeechRoute").string(for: model.settings.language)) {
              Text(speechRoute.recognizerID)
                .font(.callout.monospaced())
                .textSelection(.enabled)
            }
            if let speechLanguage = speechRoute.language, !speechLanguage.isEmpty {
              LabeledContent(L10n.resource("workflow.declaredSpeechLanguage").string(for: model.settings.language)) {
                Text(speechLanguage).font(.callout)
              }
            }
          }
          VStack(alignment: .leading, spacing: RillSpacing.row) {
            Text(L10n.workflowExplanationCopy(.outputs, language: model.settings.language)).font(.headline)
            WorkflowOutputChoices(model: model, workflow: workflow)
          }
          Toggle(
            L10n.workflowDocument(.labelEnabled, language: model.settings.language),
            isOn: Binding(
              get: { model.isWorkflowEnabled(workflow) },
              set: { model.setWorkflowEnabled($0, for: workflow.id) }
            )
          ).toggleStyle(.switch).fixedSize()
            .disabled(
              model.workflowLibrary.invalidWorkflowFileIDs.contains(workflow.id) || model.workflowLibrary.isUpdatingWorkflowEnabledStates
                || model.settings.isLoading)
          DisclosureGroup(L10n.workflowExplanationCopy(.transforms, language: model.settings.language)) {
            VStack(alignment: .leading, spacing: RillSpacing.row) {
              ForEach(Array(workflow.plan.process.allSteps.enumerated()), id: \.offset) { index, step in
                Text("\(index + 1). " + WorkflowStepPresentation.stepTitle(step.kind, language: model.settings.language))
              }
            }.frame(maxWidth: .infinity, alignment: .leading)
          }.id(workflow.id)
          if workflow.inputKind == .record {
            Text(L10n.resource("workflow.record-input.required").string(for: model.settings.language))
              .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
          }
          Text(L10n.workflowDocument(.labelEditExternally, language: model.settings.language)).font(.caption).foregroundStyle(.secondary)
        }.padding(RillSpacing.page).frame(maxWidth: .infinity, alignment: .topLeading)
      }
      .safeAreaBar(edge: .bottom, spacing: 0) {
        GlassEffectContainer(spacing: RillSpacing.row) { workflowActions(workflow) }
          .padding(RillSpacing.panel)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      .scrollEdgeEffectStyle(.soft, for: .vertical)
    } else {
      ContentUnavailableView(
        L10n.workspace(.selectWorkflow, language: model.settings.language), systemImage: RillSystemSymbol.point3ConnectedTrianglepathDotted.rawValue)
    }
  }

  private func workflowActions(_ workflow: WorkflowDefinition) -> some View {
    ViewThatFits(in: .horizontal) {
      HStack {
        runButton(workflow)
        fileAndExplanationActions(workflow)
      }
      VStack(alignment: .leading, spacing: RillSpacing.row) {
        runButton(workflow)
        HStack { fileAndExplanationActions(workflow) }
      }
    }
  }

  private func runButton(_ workflow: WorkflowDefinition) -> some View {
    Button(L10n.workflowDocument(workflow.inputKind == .audio ? .labelRun : .labelRunClipboardText, language: model.settings.language)) {
      if workflow.inputKind == .audio {
        model.runWorkflow(workflow)
      } else if workflow.inputKind == .text {
        Task {
          guard let text = await model.readClipboardTextAction() else { return }
          model.runWorkflowText(text, workflow: workflow)
        }
      }
    }.disabled(
      workflow.inputKind == .record || !model.isWorkflowEnabled(workflow) || model.voice.isRunning
        || model.workflowLibrary.invalidWorkflowFileIDs.contains(workflow.id)
    )
    .buttonStyle(.glassProminent)
  }

  @ViewBuilder private func fileAndExplanationActions(_ workflow: WorkflowDefinition) -> some View {
    Button(L10n.workflowDocument(.labelOpenFile, language: model.settings.language)) { open(workflow) }
      .buttonStyle(.glass)
      .accessibilityIdentifier("workflow.document.open.\(workflow.id)")
    Button(L10n.workflowExplanationCopy(.button, language: model.settings.language)) {
      model.workflowLibrary.explainWorkflowBeforeRun(workflow)
      explanation = .init(workflowID: workflow.id)
    }
    .buttonStyle(.glass)
    .accessibilityIdentifier("workflow.document.explain.\(workflow.id)")
    Menu {
      Button(L10n.workflowDocument(.labelDuplicate, language: model.settings.language)) { open(workflow, duplicate: true) }
      Button(
        L10n.workflowDocument(
          model.workflowLibrary.builtInWorkflows.contains(where: { $0.id == workflow.id }) ? .labelRestoreDefault : .labelDelete,
          language: model.settings.language), role: .destructive
      ) { pendingDeletion = workflow }
    } label: {
      Image(systemName: RillSystemSymbol.ellipsisCircle.rawValue)
    }
    .help(L10n.workflowDocument(.labelMoreActions, language: model.settings.language))
    .accessibilityLabel(L10n.workflowDocument(.labelMoreActions, language: model.settings.language))
    .buttonStyle(.glass)
    .menuIndicator(.hidden)
    .buttonBorderShape(.circle)
  }

  @ViewBuilder private var libraryActions: some View {
    Menu {
      Button(L10n.workflowDocument(.labelGeneralTemplate, language: model.settings.language)) {
        Task { if let url = await model.newWorkflowFile() { openFile(url) } }
      }
      Divider()
      ForEach(model.workflowLibrary.builtInWorkflows) { workflow in
        Button(L10n.workflowDocument(.labelNewFrom, language: model.settings.language) + model.localizedWorkflowName(for: workflow)) {
          open(workflow, duplicate: true)
        }
      }
    } label: {
      Label(L10n.workflowDocument(.labelNewWorkflow, language: model.settings.language), systemImage: RillSystemSymbol.plus.rawValue)
    }
    .labelStyle(.titleAndIcon)
    .accessibilityIdentifier("workflow.document.new")
    .disabled(model.settings.isLoading || !model.isWorkflowLibraryAvailable)
    Menu {
      Button(L10n.workflowDocument(.labelImportTOML, language: model.settings.language), action: importFile)
      if let directory = model.workflowConfigurationDirectoryURL {
        Button(L10n.workflowDocument(.labelShowConfigurationFolder, language: model.settings.language)) {
          NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: directory.path)
        }
      }
      Button(L10n.workflowDocument(.labelReloadFiles, language: model.settings.language)) { Task { await model.reloadWorkflowFiles() } }
    } label: {
      Label(L10n.workflowDocument(.labelMoreActions, language: model.settings.language), systemImage: RillSystemSymbol.ellipsisCircle.rawValue)
    }
  }

  private func open(_ workflow: WorkflowDefinition, duplicate: Bool = false) {
    Task {
      if let url = await model.workflowFileForEditing(workflow, duplicate: duplicate) { openFile(url) }
    }
  }

  private func openFile(_ url: URL) {
    if !NSWorkspace.shared.open(url) {
      NSWorkspace.shared.open(
        [url], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"),
        configuration: NSWorkspace.OpenConfiguration()
      )
    }
  }

  private func exportLegacyWorkflowSettings() {
    Task { @MainActor in
      do {
        let data = try await model.legacyWorkflowSettingsBackup()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "rill-retired-workflow-settings.json"
        panel.begin { response in
          guard response == .OK, let url = panel.url else { return }
          do {
            try data.write(to: url, options: .atomic)
          } catch {
            Task { @MainActor in legacyExportFailed = true }
          }
        }
      } catch {
        legacyExportFailed = true
      }
    }
  }

  private func importFile() {
    let panel = NSOpenPanel()
    panel.allowedContentTypes = [UTType(filenameExtension: "toml") ?? .plainText]
    panel.begin { response in
      guard response == .OK, let url = panel.url else { return }
      Task { @MainActor in
        if let file = await model.importWorkflowFile(from: url) { openFile(file) }
      }
    }
  }
}
