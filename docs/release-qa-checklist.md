# Release QA Checklist

Copy this checklist for each release candidate. Keep the automated results and device observations together, and complete the checkboxes using the exact packaged candidate on real systems.

## Automated prerequisite evidence

Attach evidence from the exact candidate commit before beginning device QA:

- `mise run check` and `mise run test --clean --desktop --evidence`: repository hooks,
  Swift tests including desktop, record stress and UI render checks.
- `mise run package:smoke --clean`: arm64 Release build, bundle assembly and
  ad-hoc signing verification.
- `mise exec -- scripts/check_repository.sh commit-messages`: complete messages validated with the
  pinned ZenDev profile.
- `mise run audit:dependencies`: current
  advisory results for the exact locked dependency revisions.
- The corresponding successful GitHub checks and the final DMG SHA-256.

Preserve logs, toolchain versions, expected skips, source commit, and artifact hashes together. Local development runs and historical WhisperKit/sherpa-onnx results do not satisfy current MLX speech-worker candidate gates. The current source and locked model catalog determine which tests and models apply.

The `Build Rill.app` job in `CI - Tests` retains a `native-preflight-app-release-<run id>-<attempt>` artifact for 14 days. It contains the arm64 app assembled and signature-verified by that run, its ZIP SHA-256, and the source revision/dirty state. Verify the checksum before extraction and record the app's embedded build identity for interaction QA. The bundle keeps the existing ad-hoc signature and `preflight` version; distribution trust and notarization still need the release candidate. The local package smoke check can save the same evidence by setting `RILL_PREFLIGHT_APP_DIR` to an artifact directory. CI exports after the Release lane passes; the parallel Tests lane may still be running. Use the app for acceptance only when that run's `All Required Checks Passed (Tests)` aggregate succeeds. Run the local test suite separately before accepting a local smoke package. An existing archive is preserved rather than overwritten.

Automated checks do not prove Gatekeeper behavior after a real download, permission prompts, physical Fn or input-method behavior, acoustic quality, or VoiceOver usability. Record those results below with the packaged candidate.

## Release identity

- Candidate version:
- Commit SHA:
- Source tree SHA-256:
- Dependency notice manifest SHA-256 (`scripts/third_party_notices_manifest.json`):
- Speech scope (`cloud-only` or `cloud + trusted local`):
- Local catalog maturity (`technical-preview`, `production-ready`, or `N/A`):
- Catalog model IDs and order:
- Default local model ID (`N/A` when local is opt-in preview only):
- Per-model manifest SHA-256 (`N/A` only for a declared `cloud-only` candidate):
- Per-source evidence SHA-256:
- DMG SHA-256 / sidecar path:
- Signing identity fingerprint:
- Notarization request ID:
- Preflight log / SHA-256:
- Tester and date:

All applicable fields above must identify the same clean, uniquely tagged source commit. The speech scope is immutable candidate identity: changing between `cloud-only` and `cloud + trusted local` requires a new candidate. Any rebuild, model-manifest change, signing change, or DMG change invalidates the remaining results.

## Test matrix

Record the exact hardware model, architecture, macOS build, input method, App language, and whether the account was newly created.

| Required environment | Hardware / OS evidence | Result | Evidence path |
| --- | --- | --- | --- |
| macOS 26.0, Apple Silicon |  |  |  |
| Latest macOS supported by the candidate, Apple Silicon |  |  |  |
| Clean local account |  |  |  |

`LC_BUILD_VERSION minos` and deployment-target checks are build evidence only; they do not replace running the notarized candidate on macOS 26.

## Installation and trust

- [ ] Download the final DMG through the intended distribution channel.
- [ ] Verify its sidecar checksum before opening it.
- [ ] Confirm Gatekeeper accepts the DMG and installed App without an override.
- [ ] Confirm the stapled ticket and Developer ID identity match the release
      record.
- [ ] Confirm the installed App includes the release's `LICENSE`, `README.md`,
      privacy notice, and third-party notices without changes.
- [ ] Follow the source link beside the binary download without repository
      privileges; verify the source and build instructions match this candidate.
- [ ] Verify the private reporting channel listed in `SECURITY.md` is reachable.

For a declared `cloud-only` candidate:

- [ ] The Activity page and Settings identify trusted local speech as unavailable; model
      preparation performs no model-host request, and an old downloaded-model ID
      cannot make the App report Ready.

For a declared `cloud + trusted local` candidate:

- [ ] Record each catalog model's maturity, exact ID, manifest digest, source
      revisions, evidence digests, download size and retained-storage size.
- [ ] Launch once online, complete the reviewed model download, quit, disconnect
      networking, and confirm a second launch uses the verified local snapshot.
- [ ] Corrupt a disposable test snapshot and confirm the App never loads it and
      performs at most one authorized rebuild.
- [ ] Repeat online preparation, no-network restart, installed-App microphone
      input, cancellation and shutdown separately for every selectable model.
- [ ] Record synthetic technical-audio evidence separately from human-consented
      corpus results; speaker playback captured by a microphone proves the
      hardware/runtime path but does not satisfy model-quality thresholds.

## App icon surfaces

Run these checks on macOS 26.0 and the current supported macOS with the exact installed candidate. Clear stale Finder/Dock icon caches or reinstall the candidate before recording a failure.

- [ ] Applications, Finder, Dock, Launchpad, Spotlight, and the App switcher all
      show the routed voice cursor artwork rather than a generic or stale icon.
- [ ] On macOS 26, every surface shows a transparent rounded icon body
      with no opaque square corners, fringe, or clipped shadow.
- [ ] At 16 px and 32 px, two input lanes, a separate coral routing node, and a
      separate coral insertion cursor remain distinguishable in light and dark
      appearances.
- [ ] On macOS 26, system adaptation does not add a double mask, unwanted
      background plate, excessive inset, or material that obscures the glyph.
- [ ] Finder Get Info reports `Rill.icns`, and the installed ICNS SHA-256
      matches the release artifact recorded above.
- [ ] The installed Rill input source uses the monochrome rounded badge with a
      cutout routed voice cursor in the input menu and source switcher, including
      the highlighted menu row, in light and dark appearances at 1x and 2x display
      scales. No generic icon, extra background tile, clipping, or records
      indicator appears.

## Clean-account first run

- [ ] With Fn recording enabled and microphone access undecided, the first
      foreground setup sheet requests microphone access once. Background
      launch, a disabled Fn workflow, or reopening deferred setup must not
      initiate a request. Input Monitoring and Accessibility still require
      their respective setup actions.
- [ ] Deny microphone access, then press Fn. Check the recording notice
      points to Privacy settings without a system alert, start cue, or
      microphone activity. Grant access and verify a new press can record.
- [ ] Denying each permission produces an actionable state and does not loop.
- [ ] Granting each permission recovers without deleting user settings.
- [ ] The Activity page remains incomplete when Input Monitoring preflight passes but
      the shared active event tap cannot be installed; retrying after permission
      changes must activate Fn and the clipboard-panel shortcut independently
      of whether Clipboard Capture is enabled. Native Command-C, Command-X, and
      Command-V must pass through unchanged with capture enabled or disabled.
- [ ] Keychain creation, restart, logout/login, and App relaunch preserve readable
      encrypted state.
- [ ] In a disposable account, save a test LLM credential in a login Keychain
      build, then launch a build signed with an application identifier twice.
      Smart Cleanup remains available after migration and after replacing the
      credential and relaunching. Clearing the credential blocks the required
      rewrite before Fn recording starts.
- [ ] Revoking a permission while recording or delivering fails closed and cleans
      temporary audio.
- [ ] With queued records present, native copy/paste and menu-bar Paste use the
      original system clipboard. Queue changes, capture pause/resume, privacy
      changes, and app exit do not replace clipboard contents.
- [ ] Explicit panel output works for text, images, and files with capture on or
      off. Temporary output restores the original clipboard unless the user has
      copied newer content during delivery.

## Input and global shortcuts

Run each case with the Simplified Chinese and US input sources and with at least TextEdit, Safari, and a password field as the foreground target. Exercise the clipboard-panel shortcut cases with Clipboard Capture both enabled and disabled.

- [ ] With Clipboard Capture on, Left Command double tap opens the clipboard
      panel once.
- [ ] With Clipboard Capture on, Right Command double tap opens the clipboard
      panel once.
- [ ] Mixed left/right Command taps follow the same one-pair behavior.
- [ ] `Command tap → unrelated key/modifier → Command tap` does not open it.
- [ ] Holding Fn with either Command tap does not open it.
- [ ] A mouse click or scroll between Command taps resets the pair.
- [ ] A Command hold longer than 350 ms, or a next press more than 350 ms after
      the previous release, does not open it.
- [ ] A third Command tap does not overlap with the completed pair.
- [ ] With Clipboard Capture off, left, right, and mixed Command double taps still
      open the panel; Settings keeps the shortcut recorder and the menu bar keeps
      the explicit panel shortcut.
- [ ] Push-to-talk press/release, event-tap interruption, and permission loss do
      not leave recording latched.
- [ ] In a test profile with Smart Cleanup selected and its required API key
      missing, press Fn over a text editor. Confirm the overlay points to
      Language Model settings, focus stays in the editor, and capture never
      starts. Check the five-second dismissal and the failure details in
      Activity. Restore a valid test configuration and retry before dismissal.
      The previous timer must not hide the recording.
- [ ] With Toggle Recording off, release physical Fn about half a second before
      finishing a phrase: the recording surface disappears immediately and stays
      hidden while capture continues for 500 ms; the final words reach recognition. The stop cue plays
      only after capture closes; a new recording can then start.
- [ ] Re-press Fn during that 500 ms tail: the same recording continues without
      another start cue, its surface reappears, and the next release receives a fresh 500 ms tail.
- [ ] Hold Fn for 20, 60 and 120 seconds with a recognizer that permits that duration,
      then release once: capture closes after the tail without another key press.
      Repeat after an event-tap interruption and check that no recording remains latched.
- [ ] During the tail, Esc, input/authorization loss and App shutdown stop capture
      immediately without a stop cue or delayed output. A stale release timer must
      not stop a subsequent recording.
- [ ] Start Smart Cleanup in a test editor. Once recording starts, bring a
      second allowed app forward and release Fn there. Check that the full
      phrase is saved and the second app receives no text. Repeat with a
      blocked app or Secure Input and verify cancellation before processing.
- [ ] With Toggle Recording on, Fn release does not stop; the second press stops
      exactly once. Local Qwen still stops automatically at 20 seconds; other
      recognizers retain their provider limits. Restore Toggle Recording off before
      the short-dictation pass.
- [ ] Text is never delivered after the target App, PID, or secure-input state
      changes.

### Long dictation at natural pauses

Before merging automatic segmentation, use the candidate with local Qwen,
realtime preview and Smart Cleanup. Hold physical Fn in an empty local editor.
Use only consented speech and a provider approved for that material.

- [ ] Start with a short phrase, then dictate for 45–60 seconds. After 20–25
      seconds, pause for a second mid-sentence, then continue. Include a product
      name, a draft release, a number, a negation and a conditional correction
      across a pause. Check preview continuity, the final syllable and a single
      paste into the original editor. For a successful split, confirm
      `provider.openai.rewrite.started` reports `provider.segment_count` above
      one. Compare the delivered meaning with the audio.
- [ ] Repeat without a clear pause and with plain transcription. Check the
      full recording is recognized without duplicated or missing text. Verify
      one more short utterance after cancelling during a long recording.
      No cancelled text should appear in either result.
- [ ] Pair the same authorized recordings in both [ASR replay modes](asr-evaluation.md#长录音停顿分段对照).
      Review errors at each boundary and compare worker latency separately
      from physical Fn release through save and paste. Record model, hardware,
      workflow, results and any remaining gaps without attaching private audio.

## Manual screenshots

- With clipboard capture disabled, use the menu and a recorded shortcut. Check denied permission, recovery, Secure Input and exclusion of sensitive apps.
- Drag in both directions and press Space on separate 1× and 2× displays, including a secondary display left of the primary one. Confirm the preview and PNG match, including the top edge.
- Check Escape, lock, Space switch, retry, cancelled save, repeated shortcut, and shutdown. Check focus and VoiceOver in both languages. Verify a new external copy during export survives and Rill does not recapture its own PNG.
- With the default Weft profile and a matching signing team for `com.zrr1999.weft` and `dev.zrr.Rill`, verify Tab on a normal HTTPS page. Select a short code block in a comment and drag a region after scrolling. Check for exactly one picker, then one Rill preview, with no Weft menu or automatic output.
- Reject a mismatched signature, private window and stale document. Test disconnection before and after handoff, focus loss, repeated capture and late replies. Confirm desktop-only behavior with integration disabled.

## Clipboard capture control

Run this pass with pre-existing Clipboard history so disabling automatic capture cannot be confused with deleting stored content.

- [ ] Turn Clipboard Capture off in Settings and confirm the menu-bar control and
      main Clipboard page immediately show the same disabled state while existing
      history remains readable and explicit history actions remain available.
- [ ] With capture off, copy a unique canary in another App, wait at least two
      monitor intervals, and confirm no new Clipboard item, route assignment, or
      debug payload is created.
- [ ] Quit and relaunch the installed candidate, confirm capture is still off,
      then copy a second unique canary and confirm the disabled behavior persists
      from cold start without a transient capture.
- [ ] Re-enable capture and confirm neither disabled-period canary is backfilled;
      only a new copy made after re-enabling is captured. Turn capture off again
      before completing a voice-focused candidate pass.
- [ ] While capture is off, confirm the shared event tap still supports the voice
      hotkey and that explicit copy, paste, and delivery operations do not silently
      re-enable background capture.

## VoiceOver and keyboard navigation

Complete the pass in both App languages.

- [ ] All Records, collections, Activity, Workflows, and all six settings pages in the
      main window have a coherent VoiceOver reading and focus order. Model services
      is one sidebar page with four expandable service modules; their titles use only
      the selected interface language. Deep links expand and focus their module,
      and only the selected page exposes its controls. Wake listening belongs to Input.
      Back (⌘[) returns
      to the page that was open before Settings. Settings → Data → Diagnostics remains
      accessible without changing that saved route.
- [ ] Restricted history previews expose only the same truncated text shown
      visually; disabled previews expose no body text.
- [ ] Run History can move Older then Newer without duplicates or jumps, a new
      run offers an explicit refresh to the newest snapshot, and an expired
      deep link is explained instead of showing a false empty state.
- [ ] Global search remains responsive while searching a large retained history;
      a superseded query never publishes stale matches, and a history failure
      leaves record, collection, page, workflow, and settings results usable.
      Record results come first, Show More retains selection, and a deleted record
      reports that it is unavailable rather than selecting a different item.
- [ ] Confirm an input method update both while composing and after switching
      sources. Verify cancellation, legacy manual exit, idle cooperative exit,
      and retry after refusal. Confirm that no unrelated input method quits,
      the original dictionary reopens, and failed registration leaves a
      recoverable component.
- [ ] Global-search arrow selection moves VoiceOver focus to exactly one current
      result; Return opens the announced result, and refreshed results never
      leave focus on an item that disappeared.
- [ ] When Global History Retry is focused and activation removes it, keyboard and
      VoiceOver focus returns to the global search field. When the main Clipboard
      persistence Retry disappears after recovery, focus returns to Search in
      Current/History or the section picker in Routing; if Retry was not focused,
      Activity → Clipboard keeps sidebar focus.
- [ ] Empty states, loading counts, privacy reasons, destructive confirmations,
      progress, success, and failure states are announced once and remain
      understandable without color.
- [ ] Escape, Tab, Shift-Tab, Space, Return, and arrow-key behavior is predictable.
- [ ] From All Records, Down visits each collection, Activity, then Workflows.
      Changing the list selection keeps sidebar keyboard focus after mouse tracking.
      At content widths below 700pt, Back restores the selected row; searching for
      the same record again enters and focuses its detail. Search never pastes.
- [ ] Selecting All Records exits any selected collection. Search
      gains a visible focus ring only after explicit focus, and Tab/Shift-Tab use
      the native key-view order.
- [ ] Cmd-comma and the sidebar Settings button open the same native Settings
      window. Search and failure recovery open the exact pane and expanded section,
      including context memory after it has been collapsed. Closing Settings restores
      the main window with its collection, selection and scroll position intact.
- [ ] Ordinary main-window routes restore sidebar focus; typed Record and History
      destinations focus the selected detail. Re-selecting an ordinary current route
      does not steal focus from an edited control.
- [ ] Floating panels restore focus and do not pass keystrokes into the foreground
      App. No disabled sheet entry is reachable through keyboard or accessibility
      actions.
- [ ] Clipboard deletion opened by the detail button, context menu, and Delete key
      uses the same confirmation, announces merged-item count and irreversibility,
      and Cancel preserves every item. Delete does not escape a Chinese or English
      text/input-method edit, and parent shortcuts stay inactive while a sheet or
      confirmation is present.
- [ ] In the clipboard panel and main Record inspector, preview a captured image,
      open the larger image, then close it with Escape. A second Escape closes
      the quick-panel preview before dismissing the panel; no paste occurs.
- [ ] Preview a multi-file record (image, PDF, text), navigate previous/next in
      Quick Look, and close the sheet. Confirm the parent stays open and its
      original paste target is retained. Check missing/unreadable files and
      unsupported thumbnail formats, and verify media does not autoplay.
- [ ] Switch records rapidly and close previews while thumbnails load. Only the
      current record appears, and ordinary copy/paste and search stay responsive.

## Speech and privacy paths

- [ ] Launch with Smart Cleanup selected for Fn, a configured text service and
      no matching grant. After voice setup, the foreground window should show
      the workflow and service host before recording. **Ask When Recording**
      keeps the per-run choice. Reactivating the window should not repeat the
      startup question. Local dictation should skip it entirely.
- [ ] Choose **Allow and Remember** at startup, press Fn, quit,
      relaunch, and reinstall the candidate while retaining its data. With the
      same workflow and service configuration, startup and Fn both skip the
      question. A sensitive application still blocks cloud processing. Revoking
      that grant or changing the service configuration requires confirmation;
      **Allow Once** still prompts on the next run.
- [ ] For `cloud-only`, local setup and preparation remain unavailable across
      restart and never fall back to an ambient cache, legacy loader, or model
      network request.
- [ ] For `cloud + trusted local`, reviewed model setup, first load, offline
      restart, dictation, local recording/level/processing overlay, cancellation,
      and shutdown pass on each required architecture. Local partial-text subtitles
      are tested separately; local batch recognition is not labeled live.
- [ ] With a trusted local engine persisted and model prewarm disabled, relaunch
      the installed candidate and confirm the model reaches an observable ready
      state before the first voice-hotkey capture; that first capture must not be
      discarded merely to trigger background model loading.
- [ ] Submit silence and non-speech room noise through each enabled speech path;
      the App reports that no speech was detected, performs no transformation or
      output action, creates no failed-audio recovery offer, and remains ready for
      an immediate retry.
- [ ] With the trusted local engine, start a main-window short dictation, speak
      for at least 300 ms, then stop speaking. Recording leaves the recording
      state without a second click within 2.5 s, creates exactly one result, and
      records terminal reason `speechEnded`.
- [ ] Repeat with a roughly 700 ms pause between two spoken clauses. The pause
      does not end capture; the final 1.4 s trailing silence ends it once.
- [ ] Start trusted-local short dictation and remain silent. It cancels in the
      12–13.5 s window, creates no transform/output/recovery artifact, records
      terminal reason `initialSilenceTimedOut`, and permits an immediate retry.
- [ ] Record the microphone model, input route, approximate mouth distance, and
      repeatable background-noise source. Voice Processing activation failure,
      route change, conversion failure, or input loss is explicit and never
      downgrades to an unprocessed live path.
- [ ] For `cloud + trusted local`, cancelling MLX speech-model preparation immediately
      returns Settings to an actionable state; reconfiguration can start a
      replacement without old progress or completion appearing, and quitting
      waits for both active and retired provider work.
- [ ] For every speech path enabled by this candidate, Chinese-first,
      English-first, and mixed-language dogfood evidence is attached together
      with explicit acceptance thresholds approved before the run.
      `docs/asr-dogfood-results.md` is historical exploratory TTS evidence and
      is not a release threshold or candidate result.
- [ ] Sensitive App, unknown focus, Secure Input, disabled preview, and revoked
      credentials all fail closed without body text in diagnostics.
- [ ] Wake word is off by default. Enabling it explains continuous in-memory
      microphone use, requires the selected local Qwen ASR, exposes model and
      listening status, and provides an immediate stop control. After model
      preparation, an offline relaunch starts listening without network access.
      With wake listening enabled, start and record from another microphone App:
      it must remain eligible to acquire input. Rill uses the coexistence-friendly
      input-only frontend while idle, switches to VoiceProcessingIO only for an
      explicit recognition run, and fully releases VPIO when that run ends.
      The in-app readiness card must also agree with the activation gate for
      microphone permission, local ASR, LLM configuration, cloud privacy, and
      system/local speech output. A known-invalid or failed-verification LLM
      configuration must leave listening off; missing local TTS must remain an
      explicit system-voice fallback rather than a blocker.
- [ ] In quiet and repeatable everyday-noise conditions, the configured default
      wake phrase triggers on at least 90% of first attempts. Record phrase,
      speaker, distance, input route, background source, attempt count, hits,
      false accepts, and measured wake-to-command-listening latency.
- [ ] Run 30 consecutive real-microphone `wake phrase + command` attempts,
      including short pauses between phrase and command. Every accepted combined
      utterance preserves the command and enters the workflow without a second
      STT pass. Separately verify phrase-only activation: speech during or after
      the cue preserves the perceptual first syllable, 12 s initial silence
      cancels cleanly, and 1.4 s trailing silence finishes exactly once.
- [ ] While a non-matching wake candidate is still being recognized, speak the
      configured wake phrase again. The listener remains truthful and eventually
      evaluates the newest complete candidate; it retains at most one queued
      managed WAV, removes any displaced candidate, and never replays stale audio.
- [ ] Run an eight-hour negative set containing ordinary conversation, music,
      television, and silence. Record the exact audio environment and allow at
      most one false wake; do not substitute upstream fixtures or synthetic
      noise for this candidate gate.
- [ ] While capture is busy, TTS is playing, microphone permission is revoked,
      or the input route changes, no new wake is emitted. The VAD/ASR gate resets rather than
      replaying buffered audio. Fn/interactive capture preempts ambient wake
      listening immediately and ambient listening resumes when microphone
      capture ownership ends, without waiting for recognition, LLM, delivery,
      or playback to finish.
- [ ] With wake listening enabled, run 30 ordinary Fn dictations that do not
      begin with a configured wake phrase. None starts an assistant run or cue.
      While one assistant LLM request is still pending, complete another Fn
      recording and verify its STT result proceeds on the interactive lane;
      diagnostics identify `interactive` and `assistant` processing lanes, and
      TTS model work never queues on the ASR worker supervisor.
- [ ] During a long streaming hypothesis, the live-subtitle panel keeps its
      standard fixed frame; text preserves the latest two lines without width
      or height growth. Once expanded, the current run keeps that frame through
      processing even when the hypothesis becomes empty. A new run resets the
      compact layout; neither layout steals key focus from the foreground App.
- [ ] Record wake-listening idle CPU and memory, cold model preparation time,
      warm startup time, and detection latency on every supported Mac tier.
      Repeat the chain with built-in microphone/speaker and headphones, on the
      minimum supported macOS as well as the primary development system.
- [ ] `speech.speak` follows configured copy/inject/stack actions and reads the
      final result once with Qwen3-TTS in Chinese and English using reviewed
      preset voices. Stopping from UI and Esc cancels playback, cleans the
      managed WAV, and restores wake listening without replaying the text.
- [ ] With macOS output unmuted and at an audible level, Fn capture and wake-word
      activation use the same start cue. Hold-to-talk, toggle, manual, and menu-bar
      capture play one start cue after authorization and wait for its playback
      to complete before starting microphone capture, then play one stop cue
      after input closes. Cancellation and rapid replacement never replay
      stale cues; wake activation never duplicates its start cue. Verify with
      speakers and headphones that the start cue does not obscure the first
      syllable or appear in the transcript. A voice-assistant run speaks its LLM
      answer once; History shows the recognized input for older records and the
      exact ordered text sent to each LLM step for new records, without exposing
      those bodies when history preview is restricted or disabled.
- [ ] With Qwen TTS absent, unsupported, damaged, or failing before playback,
      system speech is used once. A failure after playback begins never repeats
      the result with system speech; action receipts and temporary-file cleanup
      remain correct for success, cancellation, failure, and App quit.

## External output actions

Use disposable local destinations and remove them after the candidate is signed off. Do not use a real automation, note archive, or sensitive transcription as test data.

- [ ] A disposable Shortcut receives one intended transcription through the
      configured `Run Shortcut` workflow and runs exactly once. A missing or
      renamed Shortcut fails visibly without exposing its input in diagnostics.
- [ ] Cancelling or quitting during a long-running Shortcut terminates the
      subprocess, records cancellation rather than failure, runs no later output
      action, and leaves no `rill-shortcut-*` plaintext file in the temporary
      directory.
- [ ] `Append to Markdown` creates an isolated `.md` file, appends a second run
      with the documented separator, and leaves valid UTF-8 with neither a
      duplicate nor a truncated entry.
- [ ] If displaced-original cleanup is forced to fail after a committed append,
      the UI reports committed cleanup pending, retry removes only the verified
      old inode, and cancelling the caller never re-appends the logical entry.
- [ ] Empty paths, non-Markdown extensions, unwritable destinations, cancellation,
      and quit are visible and fail closed without modifying an unrelated file.
- [ ] Shortcuts and Markdown runs respect the same sensitive-App, unknown-focus,
      Secure Input, cloud-confirmation, receipt, and history-preview policies as
      built-in delivery actions.

## Persistence and lifecycle

- [ ] Quit during recording, queued recognition, clipboard paste, model preload,
      and history clearing either completes safely or cancels the quit while
      cleanup continues.
- [ ] Relaunch shows only durable current-generation history, receipts, and
      diagnostics; cleared generations do not reappear.
- [ ] Clipboard Stack / Queue / List behavior survives restart without duplicating
      or consuming an item twice.
- [ ] Make the persisted clipboard state unreadable, structurally invalid, or
      larger than the candidate schema's metadata/blob bounds and confirm startup fails
      closed: existing durable data is not overwritten and session changes are
      clearly identified as non-persistent. Open Reset Storage and verify the
      confirmation names both
      saved and session-only items, groups, and App routing as irreversible;
      Cancel preserves everything, forced storage deletion failure preserves the
      protected row and complete session state, and a successful retry clears the
      old row and session graph exactly once before restoring availability.
- [ ] With a Stack / Queue paste lease in flight, try to reassign its App and to
      create a group with that assignment. Both mutations fail without a partial
      route/group/item change; the paste completes or returns its exact lease, and
      a consumed history-only item is never reactivated by a later assignment.
- [ ] Copy a multi-item rich clipboard and large image near the temporary archive
      and image budgets. The main UI remains responsive while ImageIO works,
      in-budget content restores every original representation, and an external
      copy during image processing wins without being overwritten. With an
      over-budget or unreadable clipboard, dictation and Record text use keyboard
      insertion into the focused app without replacing the clipboard. Image and
      file paste must fail before replacement.
- [ ] Force a clipboard save failure and confirm the main Clipboard page retains
      the warning, automatic retry and the single-flight immediate Retry do not
      duplicate state, successful recovery clears the warning, and the floating
      panel never presents a second banner.
- [ ] Make one collection setting and one scalar setting unreadable, then force a
      settings save failure. Unaffected domains still load, unavailable values are
      not replaced by defaults, failed current-session values remain visibly
      unsaved, and retry/restart recovers without exposing a key, value, path, or
      raw storage error.
- [ ] Quit while clipboard mutations, clipboard persistence, settings reads, and
      settings saves are in flight. Work accepted before shutdown drains before
      termination; new mutation/read/save requests are rejected, and a candidate
      that cannot prove the drain complete refuses or cancels that quit rather
      than silently losing state.
- [ ] Failed-audio recovery remains off by default and, when enabled, respects its
      TTL, capacity, retry authorization, and deletion behavior.

## Sign-off

Apple Voice Processing and AGC are capture-frontend controls. Until controlled raw-versus-processed acoustic A/B evidence is attached, release notes must not describe them as a dedicated broadband denoiser, claim a quantitative noise reduction level, or imply that every diagnostics/prerecorded path is processed.

- Product:
- Privacy/security:
- Release engineering:
- Accessibility:
- Known limitations linked from release notes:

Any unchecked required or scope-applicable item is a release blocker. Mark the other speech-scope branch `N/A` in the copied candidate checklist; leaving both branches unresolved is not acceptable. A feature can be treated as out of scope only when its UI, documentation, and stored-configuration migration are updated in the same release.

## Continuous output (Command-Shift-V)

Use the exact candidate and an isolated test database. Application compatibility is established per app and content type; see [continuous output](continuous-output.md).

- [ ] Native Command-C/X/V pass through with capture on/off and with pending entries.
- [ ] Default and custom Output Next shortcuts work, report conflicts, and do not repeat while held.
- [ ] Verify Chinese IME, emoji, long multiline text, selection replacement, shortcut release,
      and focus changes. No output may press Return to send or submit.
- [ ] Confirm unverified text explicitly, then advance exactly once. Retry targets the same entry.
- [ ] Accept/cancel image, promised PNG, single-file and multi-file drags. Originals remain unchanged.
      Rejection, missing source, write failure, or partial delivery retains the fixed entry.
- [ ] Record general-pasteboard contents and changeCount before and after text/image/file output,
      cancellation, retry, and confirmation. Repeat with a newer external copy during output;
      only that external copy may change the general pasteboard.
- [ ] Restart with ready and unconfirmed entries; ready entries persist and unconfirmed ones cannot resend automatically.
- [ ] Legacy buffers are disabled after migration, default buffers are empty, and Raycast history is not backfilled.

### Editable pending drafts

- [ ] Press Cmd+Cmd in an external App. The unified panel opens centered on the
      pointer's display, initially in Collections. Switch to Drafts, close, and
      invoke again: the last mode returns. Repeat the shortcut in either mode to
      close it, leaving no resident capsule or other idle Record window.
- [ ] Check Escape, the header Close button, Done Editing, and focus loss to
      another window. Each dismisses the panel without losing saved text or
      selection. An attached sheet closes before the panel; physical IME candidates
      take precedence. Returning focus during the dismissal delay keeps it open.
- [ ] Change modes, counts, selections and output status while preparing to click
      Copy or Send. Window geometry and the bottom action positions stay fixed.
- [ ] Invoke on each display, including after disconnecting a display. Keep the
      page inside the visible screen with a 12pt margin; smaller screens reduce
      its size. Verify Close and both mode controls with keyboard and VoiceOver.
- [ ] Enable voice collection and clipboard collection separately, both in Settings
      and in Drafts. Each enables the same saved preference without opening the
      panel. Relaunch with either enabled and receive new items: it stays hidden.
- [ ] Send a pending item: the Record panel closes before output. Required output
      confirmation and file/image dragging remain available in their temporary
      window. Reopen explicitly to continue editing; arrivals and Send never
      recapture the target from the original editing visit.
- [ ] Open Drafts from both the menu bar and Record toolbar in Chinese/English,
      light/dark appearance and a narrow window; inspect selection contrast and VoiceOver labels.
- [ ] With the physical Chinese IME, compose, choose candidates, replace a selection,
      undo and enter multiline text. Return must not send during composition;
      Command-Return sends only after composition. Escape unwinds composition, editor, then panel.
- [ ] Copy externally and complete another recognition while editing. List arrivals
      must not switch drafts, move the caret, consume the IME key or write the general pasteboard.
- [ ] Try Record New Item and Dictate Here, including edits, selection changes,
      switching drafts and closing during recognition. Late results remain bound
      proposals; applying a final result is one native undo step.
- [ ] Close during creation/saving, reopen and restart with an empty first draft,
      edited speech and unapplied suggestions. On save failure, local text remains
      available to retry or explicitly save as a new draft.
- [ ] Invalidate the captured target or its selection during editing, without
      starting a new editing visit. Send must retain the item instead of choosing a new target.
      Opening from Rill must support preparing the item and explicit shortcut handoff.
- [ ] Verify Fn release when the panel opens during capture, editor key pass-through,
      uncertain-output confirmation and shutdown while a draft write is blocked.
