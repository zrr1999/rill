# Transcript-first contextual correction

Screen context, long-term memory and vocabulary correction are separate, opt-in controls in Settings. Screen and memory references apply to authorized voice workflows whose only LLM step is one rewrite and which have no snippet-expansion step. Voice-assistant workflows and historical audio replay do not capture a screen. Changing the provider, credentials or privacy configuration revokes the grant. Enabling the feature requires a new grant for the selected provider and current workflows.

The recognized transcript is the sole content source. References can resolve clear recognition errors in names, homophones and identifiers; they cannot add facts, answer questions, change tone, remove uncertainty, or substitute a newer fact for the user's words. The provider receives this fixed contract independently of user-controlled reference data. When a phrase is ambiguous, the model should keep that phrase and continue editing the rest.

Contextual correction and rewrites with `preserve_content = true` ask the model to preserve negation scope, conditions, quantities, units, versions, URLs, code and command-line arguments. With `preserve_content = true`, passages of at least 80 non-whitespace characters also receive instructions to remove empty transitions, combine restarts, split sentences and group topics.

Rill compares detected HTTP(S) links, code and quantities against the transcript sent to the model, including when a reference suggests another value. Explicit identifiers, quoted code and command flags must survive in order. Spoken names can become identifiers. Spacing around units and unambiguous Chinese number formatting can change. The model handles wording, including edits within negative sentences. The [evaluation suites](../Evals/README.md) assess meaning separately.

The rewrite deadline is five seconds through 500 characters. Longer cleanup allows one second per 100 input characters, capped at 15 seconds. This changes the timeout only. There is no second request or retry.

With the built-in cleanup failure policy, a detected change to a protected value, a recoverable request failure, an empty or malformed response, or incomplete generation preserves the text immediately before the rewrite. The executor records a skipped step and a fallback, omits a successful model trace and delivers once. Cancellation, revoked authorization, authentication errors and explicit provider refusals still stop delivery.

## Vocabulary references

Vocabulary correction applies only to new authorized recordings in a context-eligible workflow whose rewrite declares `preserve_content = true`. Text input and historical audio do not acquire this reference. It uses its own default-off consent switch and the existing provider-bound grant; no screen permission or memory access is required. Sensitive source applications, Secure Input, cloud privacy restrictions and revoked grants prevent its use.

`VocabularyRecognitionHintResolver` retains all enabled, applicable, deduplicated hotwords after workflow binding and scope filtering. `ResolvedWorkflowPlan` keeps this complete list separately from the existing 50-candidate ASR projection, even when the recognizer does not support hotwords. `PrivacyRunGate` passes the admission snapshot to `ContextMemoryController`; no second vocabulary read occurs. When an unconditional cleanup step will run and a glossary is ready, both capture and final recognition omit the terms packed into that reference. Any remaining ASR hints keep their order and provider limits. An empty list cancels pending hotword ranking. Without a usable reference, the usual ASR hints remain in effect. The glossary never changes explicit local mapping rules.

The model receives the transcript as the sole content source. If a glossary is attached or the recognizer reports using a hotword prompt, cleanup asks the model to choose each word from its sentence context. An ordinary term can replace an incorrectly recognized product name, and a product name can correct a homophone. No term is mandatory. Ambiguous input stays unchanged. A hotword usage count triggers the general instruction only and cannot authorize sharing vocabulary.

`CorrectionVocabularyReference` packs whole terms in existing priority order into at most 12,000 UTF-8 bytes, including the encoded glossary object's JSON overhead and escaping. Oversized terms are skipped and packing continues. This is an LLM reference budget, not a claim about the ASR model's context capacity. Vocabulary edits during recording apply to the next run. No extra model call is introduced.

`RunContextPreparation` owns the ready glossary alongside the optional tasks. A failed or timed-out screen/memory preparation preserves it. Freezing transfers it into `ContextualCorrectionRequest.vocabularyReference`; the shared `hasCorrectionReferences` predicate bypasses the classification polishing gate only when usable references exist. Empty references preserve the normal cleanup path. The provider serializes terms under `reference_data.vocabulary`, never as instructions or mandatory replacements. The main request uses the same length-based deadline and fallback as cleanup without references.

History stores only eligible/included/omitted counts, encoded size and reference status. Complete reference lists are absent from traces, receipts and memory consolidation inputs; a term actually spoken can still occur in normal history. Older settings decode with vocabulary correction disabled, and older receipts have no vocabulary section. No persistence schema or source-version change is needed for these optional fields.

## Request ownership and timing

- At launch, Rill can read context preferences while it restores the model
  configuration. It checks the saved grant after the provider and credential
  have loaded. Only a matching grant with available privacy settings can become
  active. The global hotkey and wake word wait for that decision while the
  memory list loads independently. Each recording still checks the workflow
  and focused application.
- `ScreenContextCapture` locates the display from the focused input element,
  excludes Rill and enabled sensitive applications, and produces an in-memory
  JPEG no larger than 2560 pixels / 2 MiB. AX IPC has short timeouts, and both AX
  work and JPEG encoding run off the main actor.
- `PrivacyRunGate` prepares the snapshot before microphone start. The 250 ms
  deadline includes optional provider/history lookups and discards late frames.
  Missing permissions or capture failures skip
  context without preventing recording.
- `RunContextPreparation` starts independent image and memory summary requests
  after microphone capture starts. Each has a 10-second deadline. It freezes
  already-completed results synchronously when recognition ends. No task group
  teardown or join delays the main request; unused memory work is cancelled.
  Explicit candidate choices, vocabulary replacements and local cleanup still
  determine the transcript passed to the rewrite; they do not refresh references.
- `CapturedAudioProcessingQueue` transfers that same preparation to
  `SessionCoordinator`. The Responses request runs once under the rewrite deadline.
  Recoverable errors retain the existing transcript fallback; cancellation and
  privacy failures stop delivery. A late result never changes delivered text.
- Successful screen summaries can update the same still-current encrypted history
  source within the auxiliary lifetime. Source revisions advance; evidence counts
  do not. Images, base64, temporary memory summaries and glossary reference lists are never persisted.

History lists reference readiness/sending states. Sending a reference is not a claim that a correction is verified. Failed requests have an unconfirmed-delivery state. The stored LLM trace contains transcript text, not the full multimodal input.

## Memory ownership and forgetting

`SQLitePersistenceStore` remains the sole transaction owner. Schema 14 adds protected memories, source revisions/cursors, authorization and daily counters, and permanent-deletion exclusions. Its authenticated schema and writer barriers prevent old writers from silently bypassing source revision tracking.

Sources are grouped by recording ID, including revisions, cleanup outputs, explicit vocabulary corrections, and screen observations. Screen observations remain a separate evidence kind. Runtime extraction receives only matching terms and confirmed corrections from at most five active memories, never broader personal summaries. Existing vocabulary rules continue to own term replacement.

Automatic consolidation can merge only compatible unconfirmed, unlocked entries. New correction/replacement proposals need confirmation. Editing a candidate and confirming it activates it; locks prevent automatic replacement. Users can set an explicit expiry in the editor. Expiry and confirmed replacement archive memories; inactivity changes ranking only. History deletion preserves committed memories. Memory deletion also excludes every contributing source from future learning. Temporary runtime memory summaries never enter the source table.

Each commit atomically verifies the authorization permit, history generation, source versions and memory revision before advancing the cursor. Revocation and commit share a synchronous lock boundary after acquiring the database write lock, so a busy database does not stall input freezing or revocation. UI operation generations prevent an old save/load completion from silently reauthorizing after a configuration change. Each recording has a child permit: cancelling it also rejects queued screen-summary writes at commit without revoking other recordings or the user's grant.

## Idle organization

The macOS scheduler requests work every 15 minutes with 5 minutes of tolerance. It starts only after 5 minutes of continuous system idle and when both recording controllers, both audio queues, session coordinator, playback and history maintenance are idle. Activity, a recording start, sleep or revocation cancels work; interrupted batches remain pending across restart.

Batches contain at most 10 sources and 12,000 encoded UTF-8 bytes, with a 30-second model deadline. Eight daily background reservations include failures/cancellation. A UTC date boundary resets this budget; rolling the clock backwards cannot refill it. Frontend summaries have a separate counter; main request usage appears in history. No pending eligible sources means no model request. Ineligible local pages can be scanned without a model call, and only an actual scope change retries them. Normal maintenance produces no notification.

## Validation and manual acceptance

The targeted tests cover freezing without waiting, ignored cancellation, independent summaries, queue-to-provider delivery, encoding and redaction, source deduplication, provenance, encrypted persistence, clear/revoke/delete races, expiry, daily limits, background preemption, and stale UI authorization completions.

`Evals/ContextCorrection/cases.json` contains 40 fixed synthetic cases. The opt-in provider test renders each reference in memory and compares the existing text-only cleanup with reference-assisted cleanup. It writes only text outcomes, content-match judgments, fallback counts and latency to the private run directory under `.artifacts/evals/context-correction/`:

```sh
# Supply DEEPSEEK_API_KEY securely in this process environment.
uv run --locked --project tools rill-eval-quality context-correction
RILL_CONTEXT_MAC_PROBE=1 uv run --no-build --script scripts/build_driver.py test --filter ScreenContextCaptureTests
```

The fixed expected-content match ignores whitespace, punctuation and letter case. It is a regression signal, not a human semantic judgment. Review mismatches for improvements, unnecessary changes, invented facts and lost negation/conditions; report latency and fallback rate alongside accuracy. The dataset is intentionally small and cannot establish production accuracy.

The vocabulary-only corpus in `Evals/VocabularyCorrection/cases.json` contains 49 fixed synthetic cases covering common words mistaken for product names, names beyond the ASR candidate cap, identifiers, irrelevant terms, renamed projects, negation, numbers and reference injection. Its opt-in evaluation keeps the transcript and deadline constant. A nonempty vocabulary also activates the production word-choice instructions and negation check. It repeats each case three times and reverses group order on the second repetition. This compares the full vocabulary correction behavior. It does not measure ASR or the classification gate. Empty transcription makes no request.

```sh
# Supply DEEPSEEK_API_KEY securely in this process environment.
uv run --locked --project tools rill-eval-quality vocabulary-correction
```

The report at `.artifacts/evals/vocabulary-correction/<run-id>/observations.json` contains per-call output, exact matches, fallback flags, reported token usage, reference counts. The separate performance summary contains P50/P95 request latency. Missing token usage stays null. Exact matches ignore only surrounding whitespace, preserving identifier case and punctuation; manual review must distinguish harmless formatting from semantic overcorrection. These request measurements do not measure microphone-to-insertion latency or ASR accuracy. The normal run history continues to record ASR and LLM time separately.

The third group uses **actual ASR terms only when known**. The synthetic corpus has no actual ASR witness, so its report explicitly lists skipped comparisons. An explicitly supplied `RILL_VOCABULARY_EVALUATION_CASES` JSON path may add `asrEvidence: {terms, usedCount, omittedCount, provenance}` per sample. The terms must come from the final provider/worker input, with matching usage counters and zero further omissions; a pre-tokenizer candidate list is insufficient. Running that opt-in test uploads the selected corpus. Never infer this evidence from the first 16/50 candidates or substitute a mock result for live evaluation.

For vocabulary acceptance, start with screen permission denied and screen/memory features off. Enable only vocabulary correction, record a clearly spoken project name beyond the ASR budget in builtin Smart Cleanup, and inspect reference counts plus separate ASR/LLM durations in that run's history. Edit the vocabulary during recording and verify only the next recording sees it. Disable the switch or revoke the provider during a request and verify no stale result is delivered. Repeat with a rewrite that omits `preserve_content`, text replay and failed-audio retry to confirm no glossary upload. These checks require the candidate App, microphone and actual target text field; the opt-in settings render does not establish their result.

Physical acceptance needs an unlocked Mac with Accessibility and Screen Recording permissions: record short and long utterances in a real text field, move the input between displays, put a sensitive window on the captured display, revoke permission while summaries are in flight, and start recording during idle maintenance. Check that the mic starts after capture/skip, the correct display is selected, excluded windows are absent, and no old result is inserted after cancellation. The automated Mac probe reports permission/display availability and capture metadata; it does not replace microphone, insertion or multi-display acceptance.

API shape: [DeepSeek Responses](https://api-docs.deepseek.com/guides/responses_api/).

Quality and performance summaries are separate schema-2 reports under each run's `summaries/` directory. Vocabulary and context results are report-only (`not_assessed`), not automatic quality passes. Provider latency is request-scoped and has no regression verdict without a comparison policy. [CE](../Evals/README.md) runs these evaluations weekly or on manual dispatch; their scoring and corpus checks remain in ordinary CI.
