# Rill input method development

Rill uses a separate InputMethodKit app with the pinned Rime 1.18.0 engine, Lua, Octagram and Predict. The input method depends only on that runtime and the small local communication contract. It keeps typing when Rill is closed. Dependency provenance and licenses are in [input-method-dependencies.md](input-method-dependencies.md).

用户安装、可选导入与学习说明见[输入法指南](input-method.md)。

## Build and package

The installed input method has its own integer `CFBundleVersion`. When a component change needs to reach existing installations, increment it in [the assembly script](../scripts/assemble_input_method.py) and add its localized changes to `L10n.inputMethodChanges` and the string catalog. The update sheet includes changes after the installed build through the bundled build. A host version change alone never triggers the sheet.

Run `mise run package:smoke` to validate the complete package, or use the local assembly commands in [CONTRIBUTING.md](../CONTRIBUTING.md). The assembled Rill app contains `Contents/Helpers/RillInputMethod.app`; signing covers nested libraries and helpers before the outer app. Ad-hoc builds cannot validate an authorized learning connection.

Downloaded Rime runtimes and default dictionary assets are cached outside individual worktrees in `~/Library/Caches/Rill/InputMethodAssets` (override with `RILL_INPUT_METHOD_CACHE_DIR`; CI isolates them under `.artifacts/input-method-cache`) and verified against pinned SHA-256 digests on every assembly.

The bundle identifier is `dev.zrr.inputmethod.Rill`; the literal `.inputmethod.` segment is required for macOS discovery. The selectable mode is the same identifier with `.Hans` appended. Keep the packaged plist, IMK server and IPC signature identity aligned through `InputMethodPaths`. The old `dev.zrr.Rill.InputMethod` identifier is only used to detect a running legacy component before repair.

Registration must verify that TIS enumerates the selectable mode even when `TISRegisterInputSource` returns `noErr`. Repair atomically replaces the component. On first launch with a different librime version, the helper holds the profile lock while Rime recompiles the existing schemas and dictionaries. It records the new version after deployment succeeds so the next launch can retry a failed build. A complete component whose sources are not yet enumerated is pending system registration, not a broken installation. Adding and selecting the source happens in System Settings. On the tested macOS 27 session, `TISEnableInputSource` returned `noErr` without enabling the parent or adding Rill to System Settings; do not offer a programmatic activation button. A mode's default-enabled flag alone does not mean its parent is enabled. Settings project the current filesystem/TIS state and explain the logout/login step when a newly installed source is absent from System Settings.

## Default Pinyin profile

The default `rill_pinyin` schema and its compiled table share a name. The table imports `pinyin_simp` and adds a small technical vocabulary. The translator explicitly keeps `pinyin_simp` as its user dictionary so changing the compiled table does not create a second learning database. A separate `custom_phrase.txt` table accepts tab-separated phrase, code and weight columns.

The signed DefaultProfile contains the pinned Simplified Chinese Octagram model. Keep it out of SharedData so importing a personal schema cannot change its language model. The packaged check verifies the model bytes and replays an ambiguous phrase that needs contextual ranking. Component updates and repair leave existing profiles intact.

## Component updates

A confirmed update runs in the main window and opens input settings only if intervention is needed. Finish composing and switch sources before continuing. Builds before 6 require a manual quit once. The host resumes automatically once the component has exited. Build 6 and later accept a short-lived request over the authenticated local connection, even with learning disabled. Only the installed instance receives it. The input method rechecks the source and refuses to quit with any active session. The host waits up to five seconds for a requested exit and never forces it.

Before requesting exit and again on the staged copy, the host checks the installed component’s designated requirement. A development signature can pin a particular developer certificate. For that mismatch only, a valid Apple Development component can move to Developer ID Application signing for the same team and input method identifier. The reverse migration is disallowed. Signature failures leave both the installed component and the profile in place.

The host pauses new dictionary refreshes while updating. It verifies the replacement, takes the installation, startup and engine locks, then checks for a new writer before exchanging the bundles. It does not import or replace the profile. A failed registration attempts to restore the previous bundle under the same locks. If another instance appeared, retain the backup instead of swapping underneath it. Pending enumeration leaves the new component in place.

## Dictionary sync

During a focus change, InputMethodKit can close the last session just before it opens the next one. The running input method clears the departing composition and retains the cleared native session across idle gaps when no dictionary sync is pending so librime keeps loaded dictionaries, language models, and Lua state warm. Each new client gets a fresh context before the old one is destroyed. Opening a session cancels any pending sync wait and leaves dictionary requests on disk. When a sync request is pending, after one continuous second without clients the engine destroys the retained session before servicing the request on the main thread. The standalone refresh helper still handles requests immediately.

The host still polls iCloud when the local dictionary is idle. After a successful refresh, it remembers the installation and file metadata for the user databases and this Mac’s exports in memory. It skips the next local export only if that state is unchanged and no refresh is pending. An edit after the helper removes the request belongs to the next refresh. A peer snapshot still requests a merge when the input method is idle.

## Wanxiang spelling

For an imported `wanxiang` schema with `lua_processor@*typo_corrector`, CRime replaces the input-rewriting processor with a bundled [candidate translator](../Resources/rill_correction.lua) in the live Rime configuration. Keep the schema handle open across sessions. The compiled schema, Lua files and spelling table on disk stay unchanged. The default Rill Pinyin profile uses spelling rules in the schema and does not use this adapter.

The translator honors the schema's `corrector` switch. It reads lowercase spelling pairs from `lua/data/typo_pinyin.txt` and applies non-overlapping matches to a temporary lookup string. To bound work per keystroke it accepts up to 16 letters per side and 64 lowercase letters per segment. On a rule match it favors an exact hit from the active read-only `wanxiang_en` table. Otherwise it offers at most one complete dictionary phrase using the original segment range. Missing rules, mixed case and partial matches leave the normal translators in control. Only Rime handles editing and committing.

## Reproducible checks

Candidate appearance is a versioned `InputMethodAppearance` value shared by the
host and helper. `InputMethodAppearanceStore` atomically writes
`~/Library/Application Support/Rill/input-method-appearance.json`; this file is
the single source of truth and contains only presentation settings. It sits
outside the Rime profile so changing appearance before installation does not
create a partial profile. The helper caches accepted settings, reloads on
activation and change notifications, uses defaults when the file is absent, and
keeps its last valid settings on other read, decoding, or validation errors.
Missing fonts fall back to the system font. Neither Rime
deployment nor the learning connection is required for appearance changes.

`uv run --script scripts/tests/input_method_test.py` checks that a modified cached dictionary is rejected.

`uv run --script scripts/validate_input_method.py bundle PATH/TO/RillInputMethod.app` checks deployment, plugin loading, six candidates, full-pinyin commits and copied userdb reopening. Synthetic profiles exercise both OpenCC directions with the bundled dictionaries, converting 汉字 to 漢字 and 漢語 to 汉语. The probe uses resources from the app. Run it from the matching checkout so it can also verify the packaged template icon and its plist references. It does not modify real input sources or the user's profile.

`RILL_IME_VALIDATION_BUNDLE=/path/to/RillInputMethod.app uv run --no-build --script scripts/build_driver.py test --filter 'RimeProfileInstallerTests|InputMethodUpdateTests'` exercises the installer and dictionary refresh across session changes using temporary copies of the packaged default profile.

The packaged executable also supports `--probe-profile COPIED_PROFILE INPUTS_JSON OUTPUT_JSON` for controlled replay. The JSON input is an array of at most 32 keystroke strings. Use `\r` for Return, `\b` for Backspace and `\u001b` for Escape. The bundle check replays these keys and numbered selection against a synthetic Wanxiang profile. Always use a disposable copy because replay commits text and can change Rime frequencies. The output contains candidates and commits and must remain private when using personal dictionaries.

For migration acceptance, stop Squirrel, copy its complete profile and compare all `.userdb` file hashes before deployment. Compare `rime_dict_manager` backups from the copies for text, reading, commit count and dynamic weight. Run the same input sequence on separate copies of the original and imported profiles; compare candidate order without sharing either user's data in logs or commits.

`uv run --script scripts/validate_input_method.py migration --original FROZEN_PROFILE --migrated IMPORTED_PROFILE --bundle PATH/TO/RillInputMethod.app --report REPORT.json` automates that comparison on disposable copies and records the bundled engine’s SHA-256 alongside counts and equality results. It checks complete database bytes, all reading/phrase/count/weight/tick rows, and eight fixed candidate/commit replays with the packaged engine.

## Mac acceptance

Automation and the headless Rime probe do not establish physical input quality. Record results for TextEdit, browser, Codex, VS Code, WeChat and Terminal, covering:

- Marked text, six vertical candidates, digits/arrows/Return/Escape, paging, mouse
  choice, English/Chinese switching, and existing selected-text preservation.
- With ABC and Rill enabled, confirm macOS offers Caps Lock switching in Keyboard
  settings. Enable it, tap Caps Lock twice and check that the input source changes
  both ways without locking uppercase. Hold until the light comes on, type
  uppercase letters, then unlock. Repeat after switching apps. Check that an
  existing imported profile retains its own bindings after a component update.
  Shift-letter input preserves case without toggling modes; left
  and right modifier bindings remain distinct. Shift-symbol input (such as
  Shift-/ for a question mark) follows the active keyboard layout, with or without
  Caps Lock; Control, Option and Command shortcuts retain their key symbols.
  Imported bilingual schemas return
  Chinese and English candidates for the same input and preserve word casing.
- Same-app field changes, mouse cursor moves, app/source switches while composing,
  and no late commit to a newly focused client.
- Type continuously, page through candidates, then shorten the composition.
  Check row titles, selection and click targets at a stationary and a moving
  caret, including transitions into and out of a scrolling list at large sizes.
- With no candidates, direct input skips caret and pointer queries. The first
  empty result closes a visible panel and clears its cached position. Repeated
  empty results leave the hidden panel alone.
- Light/dark appearance, long candidates, display edges and multiple displays.
  Candidate placement follows the caret's display, including displays above or
  left of the primary screen. The IMK line-height query uses an offset relative
  to the inline session. When that query has no usable position, query the
  client's document-range rectangle before using the current composition's
  cached position. When this composition has no cached position either, place
  the panel at the pointer on the display that contains it. Clients that return
  a caret point without a line height are supported.
- Fn voice input, normal copy/paste, Rill exit, lost socket, IME restart and userdb
  recovery after normal exit.
- Learning disabled, empty allowlist, sensitive apps, revoked authorization, repeat
  events, confirmation/undo, and restart during accepted writes.

Speech accuracy uses fixed recordings and reference transcripts with the same model/settings, alternately enabling and disabling confirmed hotwords. Report term hits, ordinary-sentence regressions, latency and manual edit cost. A passing hint propagation test is not evidence of an accuracy improvement.
