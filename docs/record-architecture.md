# Record architecture

Status: accepted, Record catalog v4 / SQLite schema 17.

## Decision

Rill is a local-first Record flow and Record routing system. The system clipboard is one source and one sink. It does not own stored content, grouping, routing, delivery state, or workflow history.

`RecordStore` is the single actor that owns immutable Records and the mutable metadata, activity, membership, collection, buffer, route, lease, and persistence CAS coordinates around them. `RecordIngestionCoordinator` owns source → privacy → route → atomic ingest. `RecordDeliveryCoordinator` resolves the target route and exact membership lease. `SessionCoordinator` executes the selected output action or collection insertion, then settles that lease through `RecordStore`, which creates the content-free delivery receipt. Settlement retries do not repeat the external output.

## Invariants

- A Record payload never changes. Edit and Replace create a derived Record.
- A spoken utterance's audio and recognition text are an immutable fact,
  committed in their own transaction before the catalog transaction. The same
  run keeps the first audio and text. If the process dies before the catalog
  commit, the next open restores that fact into the catalog once. If a draft
  cannot fit its suggestion, the fact stays pending and the catalog remains
  usable. Recovery retries on the next open after space is freed. A failed
  insertion does not remove the fact or a payload that already committed.
- An editable pending draft belongs to a buffer entry, not the Record. Sending
  commits a derived Record and replaces that exact entry without changing its
  sequence, memberships or capture routes. See [draft contracts](continuous-output.md#editable-drafts).
- A membership belongs to exactly one Record and one collection and carries an
  ordinal, active/consumed state, and revision. Reactivating a consumed
  membership keeps its identity and assigns a new ordinal.
- All Records is a virtual de-duplicated timeline, not a privileged collection.
- Removing a membership never deletes its Record; global deletion is explicit.
- Deleting Inbox or Voice Input leaves subsequent captures in All Records when
  no remaining rule supplies a destination. Packaged dictation treats Voice
  Input as a preferred collection. Explicit targets in custom workflows must exist.
- Selection and consumption are independent policies. Stack, Queue, and List
  are only presets.
- Capture routing visits matching rules in their saved order and adds each
  destination once. Older catalogs retain the order in which their rules load.
  Capture creates a Record or reuses the earliest one with the same payload.
  SHA-256 selects candidates and exact payload equality confirms a match.
  Provenance and creation time stay with that Record.
  Missing destination memberships are added. A consumed membership in a requested
  destination becomes active and receives a new ordinal at the front of that
  collection. Edit and Replace still create a derived Record and are not folded
  into an existing payload. A system-clipboard capture counts as a copy, including
  the first one. Successful delivery to any other sink counts as a use. Copying
  the Record back to the system clipboard counts as another copy and does not
  increment the use count. Delivery routing uses highest priority, then stable
  rule ID, and retains the rule's ordered collection list.
- After a payload read, the store rechecks that list in order. The first
  eligible collection and its current selection policy determine the lease.
  A request for a specific Record must still match the selected membership.
  Cancellation during the read leaves the membership available.
- The lease captures the consumption policy when the store grants it.
  Successful delivery consumes only the leased membership when that policy
  calls for consumption. A failed delivery releases the lease and records
  only a closed failure code.
- Workflow execution history remains `WorkflowResultRecord` plus
  `WorkflowRunReceipt`; Record delivery does not create a second timeline.
- Collection membership events are published only after the graph commit and
  carry exact Record, membership, membership revision, and store revision
  coordinates. Legacy automation actions that were never executable remain
  fail-closed, but their trigger decisions still produce durable run receipts.

## System clipboard boundary

Native copy, cut, and paste remain owned by the foreground application. Rill asynchronously reads clipboard changes and records permitted content. Collection previews, capture controls, privacy changes, and shutdown never write back to the clipboard. The capture port exposes reads only; the global input tap has no native paste interception or replay path.

AppKit can return the same pasteboard object when a second caller opens it by name.
A promised representation holds exclusive access to that board until the provider
returns, even when the caller has timed out or cancelled. Other boards remain
available. A waiting write rechecks the change count before replacing anything.
A vault copy requires the current foreground authorization and fails immediately
if the board is busy.

After the existing capture exclusions, a local format check routes suspected secrets before Record ingestion. Regular history uses the unchanged Record path. Never save discards the whole copy. Vault (the default) releases the provisional buffer reservation and queues only text and source metadata. No Record, collection membership, workflow event, search document or sync item is created. A handling-mode change across the payload read discards the capture.

The vault uses a private key namespace in the encrypted SQLite key/value store, outside the settings codec. Its encrypted metadata index, independently sealed text and eviction beyond 50 entries commit in one transaction. Opening the vault requires macOS authentication. The UI fetches a body only on explicit copy and publishes one concealed, host-only pasteboard item. The session ends on close, application deactivation or after one minute. A vault failure never falls back to Record ingestion.

Command-Shift-V uses independent buffers and clipboard-free text or native drag output; see [continuous output](continuous-output.md) for its confirmation, reservation, and migration contracts.

Other explicitly requested output uses the shared delivery workflow. The conditional clipboard transaction restores every saved representation unless the clipboard changed after the temporary write. If the original clipboard is protected or cannot be archived, Rill attempts text insertion by keyboard with the same target checks and leaves the clipboard alone. Images and files require a clipboard transaction. Pausing history capture does not disable explicit output.

## Content previews

The quick panel and record inspector share `RecordContentPreview`. Opening the quick-panel preview loads only the selected immutable payload; changing selection, closing the panel, or refreshing the catalog cancels the previous request. A refresh keeps an already loaded preview when its exact subject remains valid. Preview reads do not acquire delivery leases, consume memberships, or touch the clipboard.

Images are decoded off the main actor with ImageIO downsampling (768 pixels for the inline preview, at most 2048 for the expanded sheet). Decoded images belong to visible views and are released when those views disappear, without writing plaintext image files or maintaining a process-wide image cache.

Visible file rows read metadata and request cancellable Quick Look thumbnails. Full Quick Look views are created only when explicitly opened, do not autoplay, and close with their sheet. File URLs reference current filesystem contents, not captured copies; missing or unreadable files show an unavailable state. Rill does not persist file thumbnails or contents. macOS Quick Look and file providers manage their own rendering, caches, and access behavior.

## Persistence and migration

SQLite schema 17 stores encrypted catalog nodes and immutable payload blobs separately. The catalog holds headers and previews; payloads are loaded on demand through a bounded cache. Metadata-only changes retain the payload ciphertext. Spoken audio and its recognition text live in `voice_utterance_facts`, sealed separately and committed before the catalog transaction that publishes the Record. A failed catalog commit leaves that fact in place. A repeated utterance references its existing Record in the first transaction, so deleting the Record also deletes pending audio. The catalog transaction marks the run as cataloged. Startup restores pending runs without emitting capture events. Dictate Here restores its suggestion to the original draft, with its selection and raw recognition. A deleted draft leaves only the history. The local fact table admits at most 10,000 runs and 512 MiB of plaintext body and audio in total, with at most 32 MiB of audio per run. When full, dictation reports the voice budget and asks the user to delete saved voice Records.

Startup key checks inspect a stable private copy of the database and its SQLite sidecars. SQLite may recreate missing WAL sidecars in that disposable copy after a clean shutdown; inspection leaves the live files unchanged. Existing key bindings and authenticated schema floors must still validate before persistent storage becomes available.

`RecordStore` also reuses one immutable catalog snapshot while its graph and admission state remain unchanged. Reopening a panel or adding an observer does not rebuild every summary. Any graph mutation, including rollback and buffer delivery activity, invalidates the snapshot; admission failures invalidate it even when the graph revision does not change. Publication still follows commit.

Record headers store a SHA-256 of the canonical payload bytes. Headers written before the digest existed are filled from the stored payload on the next non-derived ingest and committed with that graph write. A failed commit rolls the digest fill back with the rest of the graph.

The pre-Record clipboard graph is decoded only by `LegacyClipboardMigration`. Record graph v1 and catalogs v2/v3 remain readable and migrate forward to catalog v4. Legacy pending memberships become disabled buffers; new default buffers start empty. Encrypted buffer deltas share the graph transaction and revision owner. Catalog mutations, payload writes, and legacy-row removal share one transaction with revision checks and authenticated readback. A failed commit rolls back the database transaction and the RecordStore's committed graph state. Catalog v4 adds mutable draft bodies to encrypted buffer entries. A v3 catalog's first mutation upgrades the manifest atomically; older binaries reject v4 instead of silently discarding edits and sending the original Record.

The migration is forward-only. There is no dual runtime or downgrade contract. Old workflow TOML names remain accepted at the file-loader boundary and are normalized immediately; canonical serialization uses Record terminology only.

## Local quick-panel search

`RecordQuery` defaults to case- and accent-insensitive literal AND matching across payload text, file names, source identity, and tags. Source, kind, pin, and collection filters apply before reading a payload. Results retain recency order; each store call scans at most 256 records. The quick panel scans further pages until it fills 50 results or reaches the end.

Only when the entire literal search is empty and the query supports approximation do the quick panel and global search retry with `matching: .approximate`. This mode adds ASCII word prefixes, anchored subsequences, bounded adjacent-transposition/edit matching, and Chinese full pinyin or initials from Foundation transliteration. All query terms must match. It does not score or reorder literal results. Pagination retains the matching mode and rejects pages from a different catalog revision. Direct store queries keep literal behavior unless they explicitly opt in.

Approximation accepts up to eight ASCII terms and 160 UTF-8 bytes. URL queries, absolute paths, and single-token queries containing three consecutive digits remain literal. Numeric terms in an expanded multi-term query must retain a whole token match. Pinyin terms require 3–40 letters, full syllable boundaries, and common CJK characters; polyphonic names, dialects, Chinese synonyms, and semantic paraphrases are not guaranteed. No result is an acceptable outcome.

`RecordStore` owns a transient FIFO cache of folded payload text and derived search data, budgeted together at 16 MiB of logical content (not heap RSS). Preparing approximate matches updates each document's byte cost in place without moving it to the back of the queue. Deleted records lose their cached data. Source names and current tags share preparation only within a single scan batch. Transliteration runs off the store actor, checks cancellation between bounded chunks, and validates the catalog revision before publishing results. A cold full-history miss can read and prepare every eligible payload; this is not a persistent inverted index.

This path uses no model, downloaded data, server, telemetry, or new persistent index. Clipboard capture and explicit output retain their existing owners. Store/model tests do not establish physical keyboard, IME, focus, or paste acceptance; those require the macOS checklist.

### Optional semantic candidates

`RecordSemanticSearch` receives a Core `RecordEmbeddingProvider` port; AppBootstrap injects `RecordWorkerEmbedder` with its own supervised helper process. The panel's explicit meaning-search action leaves literal/approximate results first and appends a deduplicated candidate section without replacing the selected ID. Missing weights show a separate 1.2 GB download action. Neither opening the App nor typing invokes a download.

The actor serializes superseding searches through cancellation and a drained predecessor, applies source/kind/pin/collection filters before payload reads, and checks the catalog revision before returning. Numeric identifier tokens with three consecutive digits must match exactly; standalone URLs and absolute paths remain on the literal path. Image content is excluded. File records contribute names only. Scores are maximum chunk cosine similarities, not calibrated probabilities or acceptance thresholds; the ten nearest eligible records may include unrelated candidates. The validated 1,024-dimension vectors are scored with Swift SIMD, keeping platform math SDKs out of Runtime.

Qwen3-Embedding-0.6B runs in the helper via the existing locked MLX graph. Queries have a 256-token limit; document windows are 248 tokens with stride 192 and a maximum of 16. When there are more windows, starts are sampled evenly across the document, including both endpoints. Before IPC, long documents contribute head, center and tail segments within a total 40 KiB UTF-8 budget, including separators. Segment boundaries preserve Unicode scalars, even when one combining grapheme exceeds the budget. If JSON escaping exceeds 48 KiB, all three segments are resampled from the complete document within 8,191 total UTF-8 bytes and the encoded size is checked again. Partial coverage from either input sampling or model windows is reported and retained in the cache rather than presented as exhaustive. The 128 MiB logical vector cache is transient, observes committed catalog changes for deletion/tag invalidation, and is cleared at shutdown. Resident vectors are scored before admitting missing records, so crossing the cache budget does not turn every warm query into a full re-encode. Failed or cancelled searches reconcile against the current catalog and retain only still-valid vectors for the next query. Cold indexing may visit every eligible record. UI progress is throttled and cancellation retains the task until its worker operation settles. The workspace owns final shutdown; the provider retires the helper after 30 idle seconds.

Model downloads use an exact revision and file inventory with size/SHA-256 verification, reject links and extra model-loader inputs, and publish only verified staging. A filesystem lock excludes concurrent publishers and allows the next explicit download to reclaim abandoned staging. No record text is sent to the model host. See `LOCAL_MODEL_NOTICES.md` and `PRIVACY.md` for the model and data boundaries.

### Optional cloud comparison

`RecordCloudRanking` owns one active comparison and reads the global session classification authorization from `DecisionModelSettingsSource` behind the Core `RecordRankingProvider` port. AppBootstrap injects `DecisionRecordRankingProvider`; the workspace owns service shutdown and panel models own cancelled tasks until drained. The ordinary local search path never calls the service. The explicit comparison action interleaves the current filtered literal and semantic lists, deduplicates IDs and selects at most ten non-image records. Runtime resolves payloads from RecordStore, clips text/file basenames to 1,800 UTF-8 bytes without splitting scalars, and returns an immutable preview. A single-use, ten-minute review must be explicitly confirmed before the fixed HTTPS request.

Source identity, capture exclusions, current focus policy and catalog revision are checked before sending and after receiving. Query/filter/catalog changes and panel closure invalidate the UI review and cancel outstanding work. A provider that ignores cancellation retains the single active slot until it settles; late results cannot publish. Privacy changes after send cannot retract data already received by the selected TypeSafe or Cloudflare service. No automatic retries or remote error bodies reach UI/diagnostics. The provider refuses redirects and validates bounded JSON, model identity, score IDs, ranges and probability consistency. Neither the key nor scores are persisted.

The sheet shows separate 0–2 scores, elapsed request/validation time and token usage. Selecting a candidate only sets the existing quick-panel selected ID; it does not reorder the local list, write the clipboard, deliver a record, consume membership, or change the Record graph. Real-key network acceptance and macOS keyboard/secure-field behavior require separate QA.

## Limits

`RecordStorageLimits.productDefault` admits up to 10,000 Records and 512 MiB of payload, with per-item limits of 1 MiB text and 32 MiB images. Each Record may have at most 32 memberships, the graph at most 320,000 memberships, and each route at most 32 collection references. Retention review protects pinned or tagged Records, Records in collections other than Inbox, buffered Records, and active output leases. Explicit single-Record deletion removes its buffer references atomically, except while that Record is being output or awaiting confirmation. Clipboard transfer budgets are separate from the durable catalog's storage limits.

## Module and lifecycle boundaries

`GlobalInputSource` and focus identity values live in Core. Runtime consumes those contracts; App wires platform input and recording cues. SQLite history, settings, and catalog queries share one GRDB connection behind the persistence actor. GRDB owns connection and statement lifetimes and parameter binding; the existing bounded payload decoders and authenticated schema migrations retain their SQLite C API checks. Queue access is synchronous, including authorized commit and cancellation checks, so graph migration and clear barriers retain their transactional guarantees. UI persistence task ownership is separate from AppModel's settings presentation and retry policy.

See [Architecture](architecture.md) for the dependency graph and state owners.

### Explicit recognition corrections

Voice history retains the Record ID returned by the first successful store
action. A correction for a repeated dictation derives from that Record and
carries the correcting run's identity. Older history uses the original run provenance.

`RecordStore.saveTextCorrection` resolves the original immutable text by exact Record ID or workflow run ID and creates a new user-derived Record. Collections expose the same correction editor as Activity, using the selected Record's current text and known application scope. Its original recognition collection and locale remain explicitly unknown; current membership does not establish recognition scope. This works even after the workflow history has expired or for text without a run ID. It preserves the source and its memberships. The correction has no collection membership, so saving it cannot trigger routing or repeat delivery. An operation ID makes retries idempotent; a deleted original is not resurrected. The workspace owns and drains the accepted write. Remembering vocabulary is a separate, scope-visible command.

The quick panel tracks the latest catalog revision while a query is in flight. An initial stream snapshot does not restart that query. Before publishing, the page must cover the latest observed revision; restored comparison candidates must come from the same revision as the page. An older catalog snapshot cannot clear a collection selection made against a newer snapshot.
