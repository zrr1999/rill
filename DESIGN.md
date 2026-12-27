---
name: Rill native macOS
description: A quiet native Mac workspace for dictation, content reuse, and editable drafts.
typography:
  title:
    fontFamily: "system-ui"
    fontWeight: 600
  headline:
    fontFamily: "system-ui"
    fontWeight: 600
  body:
    fontFamily: "system-ui"
  supporting:
    fontFamily: "system-ui"
  subtitle:
    fontFamily: "system-ui"
    fontWeight: 500
  timer:
    fontFamily: "system-ui"
    fontWeight: 600
    fontFeature: "tnum"
  key-hint:
    fontFamily: "ui-monospace"
    fontWeight: 500
  draft-editor:
    fontFamily: "system-ui"
    fontSize: "body"
rounded:
  chip: "6pt"
  badge: "8pt"
  row: "10pt"
  section: "12pt"
  card: "14pt"
  panel: "16pt"
  recorder-compact: "24pt"
  recorder-expanded: "20pt"
spacing:
  compact: "4pt"
  row: "8pt"
  card: "12pt"
  panel: "16pt"
  section: "20pt"
  page: "24pt"
components:
  main-window:
    width: "960pt"
    height: "720pt"
  main-sidebar:
    width: "200pt"
  settings-window:
    width: "760pt"
    height: "640pt"
  settings-sidebar:
    width: "176pt"
  unified-panel:
    width: "668pt"
    height: "468pt"
    rounded: "19pt"
  unified-panel-compact:
    width: "620pt"
    height: "400pt"
  panel-sidebar:
    width: "194pt"
  panel-mode-control:
    width: "192pt"
  panel-search:
    height: "30pt"
    padding: "{spacing.panel}"
  draft-editor:
    typography: "{typography.draft-editor}"
    padding: "4pt 22pt"
  card:
    rounded: "{rounded.card}"
    padding: "{spacing.panel}"
  recorder-compact:
    width: "248pt"
    height: "48pt"
    rounded: "{rounded.recorder-compact}"
    padding: "0pt 12pt"
  recorder-expanded:
    width: "360pt"
    height: "96pt"
    rounded: "{rounded.recorder-expanded}"
    padding: "10pt 14pt"
---

# Design System: Rill

## Overview

**Creative North Star: "Quiet native Mac workspace"**

Rill uses SwiftUI and AppKit on macOS 26 or later. System typography, semantic colors, native selection, and compact controls keep dictation and content reuse close to the user's current task. The existing Rill identity and recording overlay remain the visual baseline. Content, its current state, and the next useful action establish hierarchy.

[PRODUCT.md](PRODUCT.md) provides product constraints; [UI direction](docs/ui-direction.md) owns navigation and interaction contracts. The tokens above describe current source values in logical macOS points. Window and sidebar tokens are default or preferred sizes, except the explicitly named minimum and fixed recording surfaces. `system-ui` and `ui-monospace` name native font families; the SwiftUI roles remain authoritative. Semantic colors cannot be represented faithfully as fixed CSS colors, so they are mapped below without invented RGB values or tonal ramps.

**Key Characteristics:**

- Native navigation and controls, with opaque reading and editing surfaces.
- All Records, Activity, and Workflows grouped above Collections.
- Collections and Drafts share one panel and retain their native view state.
- The existing compact and expanded recording overlay remains recognizable.

## Colors

The palette follows the current system appearance and user accent. Background, text, selection, and status use their native semantic roles.

| Role | Native mapping | Use |
| --- | --- | --- |
| Primary accent | `Color.accentColor` | Primary actions, selected custom controls, pending-content entry |
| Primary text | `.primary`, `NSColor.labelColor` | Labels, content, and the normal recording waveform |
| Supporting text | `.secondary`, `NSColor.secondaryLabelColor` | Sources, time, save state, keyboard hints, recognition hypothesis |
| Window surface | `NSColor.windowBackgroundColor` | Opaque workspace and panel base |
| Control surface | `NSColor.controlBackgroundColor` | Shared glass accessibility surface and key hints |
| Editor surface | `NSColor.textBackgroundColor` with `NSColor.textColor` | Native editable draft text |
| Separation | `NSColor.separatorColor`, native `Divider` | Boundaries between controls and content |
| Selection | Native `List(selection:)` and native controls | Emphasized and inactive selection, including the corresponding text color |
| Warning / failure | `Color.orange` / `Color.red` | Actionable warnings, failed saves, recording duration limits |

**The Native Selection Rule.** Let native lists and controls resolve selection background and foreground together. Custom row selection uses `rillSelection`; its accent wash and contrast-aware border are a separate treatment, not a replacement for native list selection.

Status includes text and an action or symbol; color alone does not communicate failure or confirmation. Resolve SwiftUI colors in the view's current environment before passing them to fixed-color Core Animation layers, as [VoiceActivityIndicator](Sources/RillUI/VoiceActivityIndicator.swift) does for the recording waveform.

## Typography

Use the macOS system font and platform Chinese fallback. There is no separate display face. Floating workspace text uses semantic styles: `.title3` for document headings, `.body` for previews and the native editor, `.callout` for actions and list titles, and `.caption` for supporting text. Panel, recorder, mode, and sidebar frames use `RillDynamicLength` so they follow the body text size between a control minimum and a screen-safe maximum. The 668×468 page and 194pt sidebar are preferred sizes; available screen space can still shrink the page.

| Token role | Source role | Use |
| --- | --- | --- |
| `title` | `.title2.weight(.semibold)` | Sheet and content-operation titles |
| `headline` | `.headline` | Section and disclosure headings |
| `body` | `.body` or native default | Record text and ordinary labels |
| `supporting` | `.caption` | Source, time, save state, and action hints |
| `subtitle` | `.callout.weight(.medium)` | Live recognition text |
| `timer` | `.caption.monospacedDigit().weight(.semibold)` | Stable recording time and countdown |
| `key-hint` | `.caption2.monospaced().weight(.medium)` | Recorder Esc key hint |
| `draft-editor` | `NSFont.preferredFont(forTextStyle: .body)` | Native `NSTextView` |

The editor's exact font and text insets come from [BufferDraftTextEditor](Sources/RillUI/BufferDraftTextEditor.swift). SwiftUI supporting variants also use `.subheadline.weight(.medium)`, `.caption2`, and semibold captions where needed; they are native roles rather than another application-wide size scale.

Input-method candidates default to the 20pt system font. Their text, numbers and
comments may use a user-selected installed font and size from 10–48pt. This is a
candidate-panel preference; settings controls retain system typography and the
panel uses an opaque system control background in both appearances. The selected
row pairs the system selection background with its contrasting text color and
exposes its selected state to accessibility. The highlight extends into the side
margins so numbers and text stay aligned as the selection moves.
Candidate lists that exceed the visible display height scroll, keeping the
selected row in view.

**The Stable Label Rule.** Preserve functional labels and counts at their intrinsic width. Truncate the next-item preview, not the Drafts entry name; allow longer English and Chinese labels to wrap where the control permits it.

## Layout

Spacing follows [RillSpacing](Sources/RillUI/RillCard.swift): compact inline gaps, row gaps, card insets, panel insets, section gaps, and page margins. Reuse those named steps. Component-specific dimensions, such as the recorder's text insets and the native editor's padding, remain local to their owners.

| Surface | Implemented layout | Source |
| --- | --- | --- |
| Main window | Default size in frontmatter; sidebar min/ideal/max 180/200/260pt | [App scene](Sources/RillApp/VoiceInputApplication.swift), [MainShellView](Sources/RillUI/MainShellView.swift) |
| Records | Split list/detail at 700pt of record content width; narrower content shows list or selected detail | [RecordWorkspaceView](Sources/RillUI/RecordWorkspaceView.swift) |
| Settings | Same main window; settings sidebar min/ideal/max 160/176/220pt; Back returns to the previous page | [MainShellView](Sources/RillUI/MainShellView.swift), [SettingsDetailView](Sources/RillUI/SettingsWindowView.swift) |
| Unified panel | Default and compact verification sizes in frontmatter; geometry is selected before opening and stays fixed during interaction | [RecordPanelPlacement](Sources/RillApp/RecordPanelPlacement.swift), [RecordPanelController](Sources/RillApp/RecordPanelController.swift) |
| Collections preview | Fixed 194pt list column beside an opaque content preview | [RecordQuickPanelView](Sources/RillUI/RecordQuickPanelView.swift) |
| Drafts | Fixed 194pt native list with single-line titles and metadata beside the native editor | [RecordBufferDraftView](Sources/RillUI/RecordBufferDraftView.swift) |
| Unified panel | Centered on the pointer screen; preferred size scales with body text and shrinks to the visible frame | [RecordPanelController](Sources/RillApp/RecordPanelController.swift) |
| Recording overlay | Fixed compact/expanded surface sizes in frontmatter; shadow insets are outside those surfaces | [LiveSubtitleOverlay](Sources/RillUI/LiveSubtitleOverlay.swift) |

Settings has six sidebar pages: General, Input, Model services, Vocabulary & Memory, Privacy, and Data. Model services contains four expandable modules: speech recognition, classification and scoring, language model, and speech synthesis. Their titles follow the interface language without bilingual suffixes. The initial overview shows all four modules collapsed; a service deep link expands and focuses its module. Input owns Fn, wake listening, and panel shortcuts; each service owns its connection or local model resources. Settings replaces the main sidebar until Back. The selected pane is the window subtitle; pages mount on first visit and preserve drafts while hidden while remaining outside hit testing and accessibility navigation.

Main-window navigation keeps All Records, Activity, and Workflows in one top group, Collections below, and a glass Settings button in the bottom safe-area bar. `ToolbarSpacer` separates global search from the contextual toolbar actions. A single toolbar search opens grouped results. The Records compact Back path preserves selection; exact record navigation opens detail again even for the same selected record.

The menu bar extra starts with Open Rill Main Window, All Records, Activity, Open Launcher, Open Drafts, and Take Screenshot. Status and recovery items follow these destinations so changing status never moves the first command.

## Elevation & Depth

Native window and panel depth carries the hierarchy. The unified panel uses Liquid Glass for the page, navigation sidebar, mode track, selected mode, and action buttons. Reading surfaces, record previews, and draft editing stay opaque. Reduce Transparency or Increase Contrast selects an opaque control background through `RillGlass`. Each mounted mode owns a separate `GlassEffectContainer` so hidden effects cannot join the visible pane. The header has its own container. Custom effects apply directly to their content; native `.glass` and `.glassProminent` button styles own pointer, pressed, and disabled feedback. The primary action uses the system accent color. Reading surfaces, record previews, and draft editing stay opaque; individual records do not receive glass shells.

The sidebar and paper are inset 8pt. `ConcentricRectangle` resolves their corners inside the panel's container shape. The selected mode uses `glassEffectID` and a short matched geometry transition, without animating the editor or window geometry. This follows Apple's [Liquid Glass guidance](https://developer.apple.com/documentation/swiftui/applying-liquid-glass-to-custom-views) and [material hierarchy](https://developer.apple.com/design/human-interface-guidelines/materials).

**The Content Surface Rule.** Keep text and payloads on their own opaque surface. Apply translucent material to navigation and controls without lowering the opacity of their text or icons.

The recorder and floating workspace share [RillGlass](Sources/RillUI/RillGlass.swift). It applies native regular Liquid Glass directly to the custom surface, including the recorder's Esc hint. Reduce Transparency or Increase Contrast selects an opaque control background. Glass buttons retain the system's accessibility adaptations. The recorder retains its fixed compact and expanded frames, waveform, network disclosure, countdown, continue action, and Esc hint. System glass supplies its depth; no custom tint, outline, or additional shadow is layered over the surface. The native floating panels use `NSPanel.hasShadow`.

Main-window Drafts, Copy, Settings, and workflow actions use native glass button styles. Primary workflow and explicit output actions use `.glassProminent`. The Drafts entry stays above the nested record splits. `safeAreaBar` keeps record inspector actions, the global search field, settings heading, and workflow actions visible beside scrolling content. `scrollEdgeEffectStyle(.soft)` lets that content recede under its controls. Settings keeps grouped native forms and a semantic heading for each pane; Activity gives its history heading a stronger type hierarchy. Shared content cards retain quaternary tonal fills through `RillCardProminence`.

Reduce Motion disables the custom card/selection transitions, panel fades, meter interpolation, and copy/status symbol bounce. The recorder's geometry transition has one AppKit owner. Motion constants stay with their owning implementation; none of these transitions delays capture, editing, or output authorization.

## Shapes

[RillRadius](Sources/RillUI/RillSelection.swift) supplies the chip, badge, row, section, card, and panel radii in frontmatter. Rounded rectangles use continuous corners where specified by the source. Native buttons, lists, fields, and window chrome keep their platform geometry instead of being wrapped in new borders.

The recorder is the explicit local exception to the shared radius scale: its compact capsule and expanded surface use the two recorder radii. Preserve that silhouette and the space reserved for timer, Esc hint, and near-limit action.

The system input source uses a filled 22 × 16pt badge with 4pt corners on a
22 × 18pt canvas. The Rill mark is a transparent cutout; the system's template
rendering tints the opaque badge. This matches neighboring input sources;
the application's own menu-bar icon retains its unboxed outline.

## Components

### Native actions and navigation

The main window gives Rill a Dock icon and the native application menu when active. Closing it returns Rill to the menu bar. Both the application menu and the menu bar extra place Check for Updates… immediately below Settings. The command stays visible but disabled when the updater is unavailable. The quick panel and recording overlay leave the foreground app’s menu in place.

Use native buttons and menus. Main-window and floating-workspace output uses `.glassProminent`; secondary copy and administration remain separate actions. Compact panel controls use `.controlSize(.small)`. Records keeps Copy reachable and secondary actions in the More menu. Selection, hover, keyboard focus, and inactive-window appearance come from native controls. Functional icons use SF Symbols through existing project conventions; icon-only buttons retain help and accessibility labels.

The floating workspace uses a quiet text action for finishing editing or adding a draft, native `.glass` for Copy, and accent-colored `.glassProminent` for Send or Paste. Native styles own activation, accessibility, and pointer feedback. Actions keep their intrinsic label width inside a footer at least 56pt tall. The Collections footer shows the controller-provided delivery target as supporting text; Paste keeps a short visible label and exposes the full target in help and accessibility text. Long target names yield space before action labels do. Small custom draft actions keep a minimum 28pt hit height.

### Search and text input

`PanelSearchField` and the global-search bridge retain `NSSearchField` focus and keyboard handling. The panel search height and padding are extracted above; draft search uses the opaque text background. Global search remains navigation and does not paste a selected result. Empty states group their explanation and recovery action in `ContentUnavailableView`; search fits the available viewport so source-failure notices do not push Clear Search out of view. Failure symbols carry warning color while explanations use semantic text colors.

Drafts uses one mounted `NSTextView` with native selection, undo, scrolling, and IME composition. Return inserts a newline in the editor; Command-Return sends explicitly outside composition. The list's Return action, layered Escape, and target handoff follow [continuous output](docs/continuous-output.md). Preserve the editor, query, selection, and undo state across panel mode changes.

### Launcher

The launcher occupies the same nonactivating window as the floating workspace, with a native search field above a single opaque results list. The footer identifies the selected target and offers Open and Actions. Command-K and Escape switch between actions and results without moving keyboard focus out of search. Command-P limits results to recent projects without clearing the query. Projects show a text path and editor name alongside the local or remote icon. A launch runs after the panel has closed.

### Unified panel

[UnifiedRecordPanelView](Sources/RillUI/UnifiedRecordPanelView.swift) hosts Collections and Drafts behind one segmented control and one [RecordPanelController](Sources/RillApp/RecordPanelController.swift) lifecycle. Hidden content remains mounted but cannot receive interaction or accessibility focus. Collections keeps Copy, Add to Drafts, and explicit output distinct.

In Collections, a single click selects immediately and a double-click pastes. The Paste button shows ↩. Return or keypad Enter pastes the highlighted record from search or the results list. Only results for the current query can be pasted.

Drafts retains a native checkbox for clipboard collection. Voice collection belongs to the active workflow's output choices, shared by its detail, Fn settings and native menu. Automatic outputs appear on and disabled; optional outputs can all be off. Each choice is stored in the workflow's adjacent state file and reports conflicts without discarding external edits. Explicit new-item and draft dictation use dedicated workflow declarations with a single Record destination.

The single Model services sidebar page groups four service modules. Speech recognition and synthesis share a native picker layout. Each shows its own model name and parameter count. Model identifiers, resources and residency stay inside their owning module. Workflows show their tasks and reasoning levels without connection or credential controls. The item list uses `.listStyle(.inset)` with native selection colors. See [RecordBufferDraftView](Sources/RillUI/RecordBufferDraftView.swift).

The default Cmd+Cmd shortcut opens the panel and restores the last mode, initially Collections. The shortcut, Escape, or close button dismisses it; composition and attached confirmation sheets take precedence. Switching to another window also dismisses the panel. Closing leaves no persistent strip and preserves collected content and drafts. Enabling a collection source or receiving new content does not open the panel. Mode changes do not send content.

The draft output target is captured when the panel begins a new active editing visit, immediately before becoming the key window. Mode changes within the same editing visit and Send do not recapture or retarget it. The displayed target remains controller-owned and is revalidated at the output boundary.

The panel opens at the center of the pointer's screen, within a 12pt margin. Its default 668×468pt size scales with text size and shrinks to fit available space. Content changes do not move the window. Placement is owned by [RecordPanelPlacement](Sources/RillApp/RecordPanelPlacement.swift), and focus and dismissal by [RecordPanelController](Sources/RillApp/RecordPanelController.swift).

### Cards and disclosure

`rillCard` uses the frontmatter padding and radius by default, with prominent, regular, and subdued quaternary fills. Use it for existing grouped or actionable content. Native lists and forms do not need additional card wrappers. `RillHoverButtonStyle` supplies the shared hover cue: a border and small press response for cards, a stroke for chips, a quiet fill for settings rows, and a tint for compact navigation labels. Reduce Motion disables those transitions.

Record bodies and Copy lead the detail view; collection membership and metadata use disclosure. A record row keeps its pin, source, and time on one supporting line. Activity emphasizes current work, pending choices, and recovery, while successful runs stay compact. Workflow details lead with purpose, trigger, output, and enabled state before optional technical steps. The first-run sheet keeps permission and model actions in a bounded scroll area with a visible way to defer. Once the model is prepared, the first-run sheet offers an unchecked option to keep it in memory and explains the memory cost. Disabling the selected model hides voice setup prompts. When ready, the same sheet invites a hold-to-talk trial and shows the resulting transcript. A compact panel accompanies System Settings while the user grants access.

### Recording overlay

The foreground startup sheet owns the first microphone request for Fn dictation. If permission is missing when the shortcut is pressed, the overlay points to Rill’s Privacy settings without opening a dialog over the target app.

Preserve the incumbent compact/expanded composition, measured waveform, streaming text, network disclosure, monospaced timer, Esc hint, and near-limit continue action. It remains an active-recording surface, not the Drafts editor. The waveform stays neutral until measured levels arrive; its environment-resolved semantic color follows the current appearance. See [LiveSubtitleOverlay](Sources/RillUI/LiveSubtitleOverlay.swift), [VoiceActivityIndicator](Sources/RillUI/VoiceActivityIndicator.swift), and [LiveSubtitlePanelController](Sources/RillApp/LiveSubtitlePanelController.swift).

When the recording shortcut has no runnable workflow, reuse the expanded surface for a five-second notice. A failure symbol, headline and localized recovery hint replace the recording controls. The notice passes clicks through, leaves keyboard focus with the target and yields immediately to the next recording.

## Do's and Don'ts

### Do

- **Do** preserve native controls, semantic colors, system typography, and the existing Rill icon assets.
- **Do** keep content and editing opaque, with accessibility fallbacks local to the material owner.
- **Do** preserve RecordStore, draft revision, privacy, capture, and delivery ownership while changing presentation.
- **Do** preserve search focus, exact navigation, Settings deep links, native undo, IME precedence, and layered Escape.
- **Do** keep Copy, Add to Drafts, and explicit output distinct, with save and copy feedback based on actual results.
- **Do** preserve the current recording overlay structure and use measured audio levels for its waveform.
- **Do** verify English and Chinese, light and dark appearance, compact widths, and each accessibility display setting in the native app.

### Don't

- **Don't** replace semantic colors with a fixed RGB palette or synthesize a native tonal ramp from mockups.
- **Don't** force a selected text color independently of the native selection background and window emphasis.
- **Don't** create another content store, editor window, or output target when switching Collections and Drafts.
- **Don't** turn workflow descriptions into visual editing controls or model summaries into a new global selector.
- **Don't** treat static renders, synthetic browser previews, or local checks as physical macOS or release acceptance.
