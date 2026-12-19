import RillCore
import SwiftUI

public struct RecordBufferDraftView: View {
  @Bindable private var model: RecordBufferDraftModel
  @Bindable private var voice: VoiceRunModel
  @Bindable private var settings: SettingsPersistenceModel
  private let setClipboardCollection: (Bool) -> Void
  private let onFinishEditing: () -> Void
  private let copyText: (String) -> Void
  private var language: AppLanguage { settings.language }
  @State private var showsDiscard = false
  @State private var comparesRecognition = true
  @State private var query = ""
  @State private var showsCollectionControls = false
  @State private var showsDetails = false
  @State private var showsFailure = false
  @State private var copyFeedback: UUID?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var sendFeedback = 0

  public init(model: AppModel, onFinishEditing: @escaping () -> Void = {}) {
    self.model = model.recordWorkspace.buffers.editor
    self.voice = model.voice
    self.settings = model.settings
    self.onFinishEditing = onFinishEditing
    copyText = { [weak model] in model?.copyTextToClipboard($0) }
    setClipboardCollection = { [weak model] enabled in
      model?.setSystemClipboardCaptureEnabled(enabled)
    }
  }

  private func text(_ key: SurfaceText) -> String { L10n.surface(key, language: language) }
  private var isRecording: Bool {
    if case .recording = voice.workflowAudioRunState { return true }
    return false
  }

  private func panelText(_ key: RecordPanelText) -> String {
    L10n.recordPanel(key, language: language)
  }

  public var body: some View {
    content
      .accessibilityIdentifier("record-buffer.drafts")
      .alert(text(.removeThisPendingItem), isPresented: $showsDiscard) {
        Button(text(.remove), role: .destructive) { model.discardSelected() }
        Button(text(.cancel), role: .cancel) {}
      } message: {
        Text(text(.draftEditsWillBeDiscarded))
      }
      .sheet(isPresented: $showsCollectionControls) {
        VStack(alignment: .leading, spacing: 16) {
          Text(panelText(.draftSources)).font(.headline)
          collectionControls
          HStack {
            Spacer()
            Button(panelText(.done)) { showsCollectionControls = false }
          }
        }.padding(20).frame(width: 560)
      }
      .sheet(isPresented: $showsDetails) {
        VStack(alignment: .leading, spacing: 0) {
          if let session = model.session { ScrollView { draftDetails(session) } }
          HStack {
            Spacer()
            Button(panelText(.done)) { showsDetails = false }
          }.padding(12)
        }.frame(width: 520, height: 340)
      }
      .sheet(isPresented: $showsFailure) {
        VStack(alignment: .leading, spacing: 16) {
          if let failure = model.failure {
            Text(failureText(failure))
            failureActions(failure)
          }
          HStack {
            Spacer()
            Button(panelText(.done)) { showsFailure = false }
          }
        }.padding(20).frame(width: 440)
      }
  }

  private var content: some View {
    VStack(spacing: 0) {
      HStack(spacing: RecordPanelAppearance.paneInset) {
        VStack(spacing: 9) {
          HStack(spacing: 4) {
            Text(panelText(.draftList)).font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Button {
              model.newItem()
            } label: {
              Label(panelText(.newItem), systemImage: RillSystemSymbol.plus.rawValue)
                .font(.caption)
                .frame(minHeight: 28).contentShape(Rectangle())
            }
            .buttonStyle(.plain).foregroundStyle(.secondary)
            .help(panelText(.newDraft))
            .accessibilityLabel(panelText(.newDraft))
            .accessibilityIdentifier("record-buffer.new")
            .disabled(model.isBusy || model.session?.hasMarkedText == true)
            Menu {
              Button(
                isRecording ? text(.finishRecording) : text(.recordNewItem),
                action: model.dictateNewItem
              )
              .disabled(model.isBusy || model.session?.hasMarkedText == true || (voice.isRunning && !isRecording))
              Button(panelText(.configureDraftSources)) { showsCollectionControls = true }
              Divider()
              Button(text(.remove), role: .destructive) { showsDiscard = true }
                .disabled(model.selectedID == nil || model.isBusy || model.session?.hasMarkedText == true)
            } label: {
              Image(systemName: RillSystemSymbol.ellipsisCircle.rawValue)
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).frame(width: 22)
            .foregroundStyle(.secondary)
            .accessibilityLabel(panelText(.draftOptions))
          }.controlSize(.small).frame(minHeight: 28).padding(.horizontal, 13).padding(.top, 10)
          HStack(spacing: 5) {
            Image(systemName: RillSystemSymbol.magnifyingglass.rawValue)
              .font(.callout).foregroundStyle(.secondary)
            TextField(panelText(.searchDrafts), text: $query)
              .textFieldStyle(.plain).font(.callout)
              .accessibilityIdentifier("record-buffer.search")
          }
          .padding(.horizontal, 8).recordPanelSearchSurface().padding(.horizontal, 9)
          BufferDraftList(model: model, language: language, query: query)
        }.rillScaledWidth(RecordPanelAppearance.sidebarWidth, minimum: 180, maximum: 240)
          .rillGlass(in: RecordPanelAppearance.paneShape)
        editor.frame(maxWidth: .infinity, maxHeight: .infinity)
          .background(RecordPanelAppearance.paper)
          .clipShape(RecordPanelAppearance.paneShape)
      }
      .padding(RecordPanelAppearance.paneInset)
      footer
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private var footer: some View {
    HStack(spacing: 8) {
      if let failure = model.failure {
        Button {
          showsFailure = true
        } label: {
          Label(failureText(failure), systemImage: RillSystemSymbol.exclamationmarkCircle.rawValue).lineLimit(1)
        }.buttonStyle(.plain).foregroundStyle(.red).help(failureText(failure))
      } else {
        Text(
          model.targetName.map { text(.sendTo) + $0 }
            ?? panelText(.sendWhenReady)
        )
        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
        .truncationMode(.middle)
        .help(model.targetName.map { text(.sendTo) + $0 } ?? panelText(.sendWhenReady))
      }
      Spacer(minLength: RillSpacing.row)
      Button(panelText(.doneEditing), action: onFinishEditing)
        .buttonStyle(.borderless).foregroundStyle(Color.accentColor)
        .fixedSize(horizontal: true, vertical: false).frame(minHeight: 32)
        .disabled(model.session == nil || model.session?.hasMarkedText == true)
        .accessibilityIdentifier("record-buffer.finish-editing")
      Button {
        guard let session = model.session else { return }
        copyFeedback = UUID()
        copyText(session.text)
      } label: {
        HStack(spacing: RillSpacing.compact) {
          if copyFeedback != nil {
            Image(systemName: RillSystemSymbol.checkmark.rawValue)
              .symbolEffect(.bounce, value: copyFeedback)
              .symbolEffectsRemoved(reduceMotion)
          }
          Text(copyFeedback == nil ? panelText(.copy) : L10n.presentation(.copied, language: language))
        }
      }
      .buttonStyle(.glass).buttonBorderShape(.capsule)
      .fixedSize(horizontal: true, vertical: false)
      .disabled(model.session?.text.isEmpty != false || model.isBusy || model.session?.hasMarkedText == true)
      .sensoryFeedback(.success, trigger: copyFeedback)
      .accessibilityLabel(copyFeedback == nil ? panelText(.copy) : L10n.presentation(.copied, language: language))
      .accessibilityIdentifier("record-buffer.copy")
      .task(id: copyFeedback) {
        guard copyFeedback != nil else { return }
        do { try await Task.sleep(for: .milliseconds(1500)) } catch { return }
        copyFeedback = nil
      }
      Button(panelText(.send)) {
        sendFeedback &+= 1
        model.send()
      }
      .buttonStyle(.glassProminent).buttonBorderShape(.capsule)
      .fixedSize(horizontal: true, vertical: false)
      .disabled(model.selectedID == nil || model.isBusy || model.session?.hasMarkedText == true)
      .sensoryFeedback(.impact, trigger: sendFeedback)
      .help(text(.returnSendsWhileEditingReturn))
      .accessibilityIdentifier("record-buffer.send")
    }
    .font(.callout).controlSize(.large)
    .padding(.horizontal, 15).frame(minHeight: 56)
    .accessibilityIdentifier("record-buffer.actions")
  }

  private var collectionControls: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 24) {
        Toggle(
          text(.collectClipboardInDrafts),
          isOn: Binding(
            get: { settings.systemClipboardCaptureEnabled },
            set: { setClipboardCollection($0) })
        )
        .disabled(!settings.canMutateScalarSettings(in: .systemClipboard))
        .help(text(.collectsNewCopiesAfterEnabling))
        .accessibilityIdentifier("record-buffer.collect-clipboard")
        Spacer(minLength: 0)
      }
      .toggleStyle(.checkbox)
      Text(text(.opensAutomaticallyIncludingAfterRestart))
        .font(.caption).foregroundStyle(.secondary)
    }
    .padding(.horizontal, 14).padding(.bottom, 12)
  }

  @ViewBuilder private var editor: some View {
    if let session = model.session {
      VStack(alignment: .leading, spacing: 0) {
        HStack(alignment: .top, spacing: 12) {
          VStack(alignment: .leading, spacing: 4) {
            Text(text(.editText)).font(.title3.weight(.medium)).lineLimit(1)
            Text(
              model.buffers.first(where: { $0.id == session.entryID.bufferID }).map {
                L10n.bufferName($0.buffer, language: language) + " · " + text($0.buffer.policy.draftLabel)
              } ?? panelText(.drafts)
            )
            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
          }
          Spacer(minLength: 0)
          Button(action: model.dictateHere) {
            Label(text(.dictateHere), systemImage: RillSystemSymbol.micBadgePlus.rawValue)
              .font(.caption)
              .frame(minHeight: 28).contentShape(Rectangle())
          }
          .buttonStyle(.plain).foregroundStyle(.secondary)
          .disabled(model.isBusy || voice.isRunning || session.hasMarkedText)
        }.padding(.horizontal, 22).padding(.top, 18).frame(height: 72, alignment: .top)
        BufferDraftTextEditor(
          model: model, session: session,
          accessibilityLabel: text(.pendingText)
        )
        .task(id: session.text) { await session.updateSummary() }
        .id(session.id)
        .frame(minHeight: 48)
        HStack {
          saveState(session)
          Spacer(minLength: 8)
          if let summary = session.summary {
            Text(L10n.recordPanelCharacterCount(summary.characterCount, language: language))
              .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
          }
          Button {
            model.showsChanges = true
            showsDetails = true
          } label: {
            Text(session.saved.suggestions.isEmpty ? panelText(.reviewEdits) : panelText(.reviewResults))
              .frame(minHeight: 28).contentShape(Rectangle())
          }.buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
        }.padding(.horizontal, 22).frame(height: 36)
      }
    } else {
      ContentUnavailableView {
        Label(text(.selectAnItem), systemImage: RillSystemSymbol.textCursor.rawValue)
      } description: {
        Text(text(.editSelectAndUndoText))
      }
    }
  }

  private func saveState(_ session: BufferEditingSession) -> some View {
    HStack(spacing: 4) {
      if !model.isSaving && !session.hasUnsavedChanges {
        Image(systemName: RillSystemSymbol.checkmark.rawValue)
      }
      Text(
        model.isSaving
          ? text(.saving)
          : session.hasUnsavedChanges ? text(.unsaved) : text(.saved))
    }.font(.caption).foregroundStyle(.secondary)
  }

  @ViewBuilder private func failureActions(_ failure: RecordBufferDraftModel.Failure) -> some View {
    if failure == .saving { Button(panelText(.retrySave), action: model.retrySaving) }
    if failure == .changed { Button(text(.saveAsNewDraft), action: model.saveAsNewItem) }
  }

  private func draftDetails(_ session: BufferEditingSession) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      if !session.saved.suggestions.isEmpty {
        VStack(alignment: .leading, spacing: 8) {
          Text(text(.speechResultsAreReadyTo))
            .font(.caption).foregroundStyle(.secondary)
          ForEach(session.saved.suggestions) { suggestion in
            Text(suggestion.text).textSelection(.enabled).lineLimit(4)
            HStack {
              Button(text(.insertAtSelection)) { model.resolveSuggestion(suggestion, insert: true) }
              Button(text(.dismiss)) { model.resolveSuggestion(suggestion, insert: false) }
            }.disabled(model.isBusy || session.hasMarkedText)
          }
        }.padding(12)
        Divider()
      }
      DisclosureGroup(text(.reviewChanges), isExpanded: $model.showsChanges) {
        if model.showsChanges {
          VStack(alignment: .leading, spacing: 8) {
            if session.saved.recognitionText != nil {
              Picker(text(.compareWith), selection: $comparesRecognition) {
                Text(text(.recognition)).tag(true)
                Text(text(.initialDraft)).tag(false)
              }.pickerStyle(.segmented)
            }
            let original = comparesRecognition ? session.saved.recognitionText ?? session.saved.originalText : session.saved.originalText
            ScrollView {
              diffText(original: original, edited: session.text)
                .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 100)
            Text(text(.deletionsAreStruckThroughAdditions))
              .font(.caption).foregroundStyle(.secondary)
          }.padding(.top, 8)
        }
      }.padding(12)
    }
  }

  private func diffText(original: String, edited: String) -> Text {
    BufferTextDiff(original: original, edited: edited).segments.reduce(Text("")) { result, segment in
      let part = Text(segment.text)
      let styled =
        segment.kind == .removed
        ? part.strikethrough().foregroundColor(.red)
        : segment.kind == .inserted ? part.underline().foregroundColor(.accentColor) : part
      return Text("\(result)\(styled)")
    }
  }

  private func failureText(_ failure: RecordBufferDraftModel.Failure) -> String {
    switch failure {
    case .capacity: text(.theDraftExceedsTheLocal)
    case .empty: text(.enterSomeTextBeforeSending)
    case .loading: text(.couldNotLoadItemsReopen)
    case .saving: text(.editsAreNotSavedRetry)
    case .changed: text(.theItemChangedYourEdits)
    case .recording: text(.couldNotStartRecordingCheck)
    }
  }
}

private struct BufferDraftList: View {
  let model: RecordBufferDraftModel
  let language: AppLanguage
  let query: String
  @State private var searchResult: (listingID: UUID, items: [BufferItemSummary])?

  private func text(_ key: SurfaceText) -> String { L10n.surface(key, language: language) }

  var body: some View {
    let listing = model.listing
    let session = model.session
    let filter = BufferDraftFilter(
      listingID: listing.id, query: query, editingID: session?.entryID,
      livePreview: query.isEmpty ? nil : session?.summary?.preview, emptyTitle: text(.emptyDraft))
    // Keep the last result visible while typing, but never expose removed items.
    let items =
      query.isEmpty || searchResult == nil
      ? listing.displayItems : (searchResult?.listingID == listing.id ? searchResult?.items : nil)
    return BufferDraftRows(model: model, items: items ?? [], language: language)
      .onKeyPress(.return) {
        model.send()
        return .handled
      }
      .disabled(model.isBusy || session?.hasMarkedText == true)
      .overlay {
        if items?.isEmpty == true {
          Text(
            query.isEmpty
              ? text(.createADraftOrCollect)
              : L10n.recordPanel(.noMatchingDrafts, language: language)
          )
          .foregroundStyle(.secondary).multilineTextAlignment(.center).padding()
        }
      }
      .task(id: filter) {
        guard !filter.query.isEmpty else {
          searchResult = nil
          return
        }
        guard let matches = try? await filter.matches(in: listing), !Task.isCancelled else { return }
        searchResult = (listing.id, matches)
      }
  }
}

private struct BufferDraftRows: View {
  let model: RecordBufferDraftModel
  let items: [BufferItemSummary]
  let language: AppLanguage

  var body: some View {
    Table(items, selection: Binding(get: { model.selectedID }, set: { if let id = $0 { model.select(id) } })) {
      TableColumn(L10n.recordPanel(.draftList, language: language)) { item in
        BufferDraftRow(item: item, model: model, language: language)
      }
    }
    .tableColumnHeaders(.hidden)
    .tableStyle(.inset(alternatesRowBackgrounds: false))
    .scrollContentBackground(.hidden)
  }
}

// Keep a fixed row per ID and observe the live preview only in the edited row.
private struct BufferDraftRow: View {
  let item: BufferItemSummary
  let model: RecordBufferDraftModel
  let language: AppLanguage

  private func text(_ key: SurfaceText) -> String { L10n.surface(key, language: language) }

  var body: some View {
    if let buffer = model.buffers.first(where: { $0.id == item.id.bufferID })?.buffer {
      let session = model.session
      let preview = item.id == session?.entryID ? session?.summary?.preview : nil
      VStack(alignment: .leading, spacing: 5) {
        Text(item.state == .preparing ? text(.recognizing) : item.draftTitle(livePreview: preview, emptyTitle: text(.emptyDraft)))
          .font(.callout.weight(.medium)).lineLimit(1)
        Text(
          L10n.bufferName(buffer, language: language) + " · "
            + (item.suggestionCount > 0
              ? text(.resultToReview)
              : item.hasEdits
                ? text(.edited)
                : item.state != .ready ? text(.inProgress) : text(buffer.policy.draftLabel))
            + (buffer.isEnabled ? "" : text(.disabledSuffix))
        )
        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
      }
      .frame(maxWidth: .infinity, minHeight: 43, alignment: .leading)
      .padding(.vertical, 5)
    }
  }
}

private extension RecordBuffer.Policy {
  var draftLabel: SurfaceText {
    switch self {
    case .stack: .stack
    case .queue: .queue
    case .set: .reusable
    }
  }
}
