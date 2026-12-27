# Rill Technical Privacy and Data Flow Notice

Last updated: 2026-12-16

This notice describes the data behavior of the current Rill build. It is a technical product disclosure, not a substitute for any formal legal privacy policy that may be required for a future distribution channel.

## Data processed by Rill

Rill processes microphone audio during explicit voice capture. Wake-word listening is off by default; enabling it keeps a local microphone/VAD/ASR path active until listening is stopped. Model preloading alone does not acquire the microphone. Depending on the workflow and privacy settings, it may also process selected text, stored clipboard items, scoped vocabulary terms, workflow configuration, delivery results, and content-free diagnostic or run-receipt metadata.

Opening the launcher reads application names, bundle identifiers, locations and running status from macOS. Queries stay local and are cleared on dismissal. The optional Command-Space shortcut is off by default.

Project sources are off by default and enabled separately. For Cursor and VS Code, the launcher reads local recent history, including folder and workspace locations and remote identifiers. Individual file entries are discarded. For Codex, it reads only saved project roots in the local project list, not threads or prompts. Opening in Codex sends the selected local folder path to the desktop app to start a new thread. The list is released when the launcher closes. Disabling an editor clears choices that depend on it as their only source or chosen editor. Up to 32 successful application or project choices, including target locations and the selected editor, are kept in memory until quit. Rill does not write them to its database, sync them, or send them to a model. Searching does not connect to remote hosts. Opening a project passes its location to the selected editor, which may connect to the remote environment.

Clipboard monitoring can capture allowed text, images, and copied-file references. Rill skips capture when Secure Input, an unknown focus boundary, a configured sensitive application, a protected pasteboard type, or an explicit capture-exclusion tag requires it to fail closed.

In Settings → Privacy, choose how passive capture handles common API key, access token and private key formats. **Vault** (default) saves only the full text of a matching copy in a separate local vault, excluding alternate images and file references. **Regular history** allows ordinary capture, including search, pending output and eligible workflows. **Never save** skips the entire matching copy. All three respect the exclusions above and leave the system clipboard unchanged.

Detection runs locally and logs no matched text. It can miss secrets or flag ordinary text. It does not inspect image pixels, file contents, existing records or text explicitly submitted to a workflow.

Global-search and quick-panel keyword, pinyin, and approximate text matching run locally on stored records. Folded text and pinyin stay in a capacity-bounded memory cache; this fast path adds no persistent index, downloads no model, and sends no queries or records to an external service.

Optional **Search by meaning** downloads a fixed, verified Qwen3 embedding model only after the user chooses the download action. Hugging Face and its download infrastructure receive normal model-download network metadata, but no search query or record content. Queries, eligible text/file names, source identity, and tags are processed in a separate local helper. Derived vectors remain in a 128 MiB logical-content memory cache, are invalidated for changed tags/deleted records, and are cleared at shutdown; they are not persisted or uploaded. The helper releases its model after 30 idle seconds. Long records have bounded partial coverage; image contents and referenced-file contents are not read for semantic search.

**Global model selection:** Fast and Intelligent each have their own model, endpoint and Keychain credential; workflows select only a role. Classification features use one session selection: TypeSafe Jev (`api.typesafe.ai/v1/systemone`), or Cloudflare Clef, Clef 2 or Clef Flash (`api.cloudflare.com/client/v4/accounts/{account_id}/ai/run/@cf/cloudflare/{model}`). The classification paragraphs below apply to the selected service. Cloudflare receives the same bounded text payloads and score questions described for Jev. The account ID, selection, token and automatic-use switches are session-only. Changing the selected service/account clears its token and revokes previous authorizations. Each service's own retention and data practices apply; Rill cannot inspect or delete its server records.

Optional **Compare with classification** is a separate, per-request cloud action. After preview and explicit confirmation, Rill sends the displayed query and up to 10 text excerpts or file names (each at most 1,800 UTF-8 bytes) to the globally selected classification service. Requests contain a fixed relevance rubric; record IDs, source apps, tags, images and referenced-file contents are not included as metadata or attachments. Text itself may contain sensitive information, so review every excerpt before sending. The API key is held in memory for this App session only, can be cleared in Settings → Voice & Models → API Providers, and is never written to settings, Keychain or diagnostics. Opening the sheet, saving a key and ordinary search do not contact the service. No automatic retry occurs. Scores and token usage remain transient. Source privacy rules, capture exclusions, Secure Input and catalog revision are checked before submission and before displaying a response; unknown sources fail closed. Closing or changing the query cancels the operation, but already-sent data cannot be recalled and may incur usage. The selected service's own terms and retention controls govern server-side data; Rill cannot inspect or delete those records. Candidate comparison uses its own explicit send action every time and does not reuse remembered workflow cloud authorizations.

Candidate comparison, hotword selection and the optional **classification polishing check** share one session-only API key. The polishing check is off by default and requires its own switch; saving a key does not enable it. When enabled for a supported cleanup step, it sends the transcript and rewrite instruction to the selected classification endpoint to decide whether the LLM rewrite can be skipped. Screen, memory and polishing-vocabulary references are not sent to the classification polishing check; runs using those references bypass this check. Uncertain or failed checks keep the original LLM path. Clearing the key disables both automatic switches and invalidates all three uses; replacing it invalidates old requests. Already-sent requests cannot be recalled. The key and polishing choice are never persisted.

Going from a comparison to Settings keeps only the query, filters, selected ID and candidate IDs in memory. Returning reloads and validates current records and prepares a new preview without sending. Closing Settings or cancelling the return discards this intent.

Image previews decode stored image bytes in memory, including the larger-image sheet; Rill does not export plaintext image files for preview. Visible file previews read the referenced file's current metadata and use macOS Quick Look for thumbnails. Opening a full file preview explicitly lets Quick Look read that file. Rill does not copy or upload its contents or persist thumbnails; macOS Quick Look and file providers may use their own caches or retrieve provider-managed files. Closing a preview cancels thumbnail requests and releases Rill's preview resources.

Rill does not operate an analytics or advertising endpoint in this build. Sanitized runtime diagnostics are stored locally and are not uploaded by Rill itself.

## Network destinations

- Release builds check GitHub for software updates about every eight hours and download signed updates by default. GitHub receives ordinary request metadata including the IP address and app version. These requests contain no audio, text records, or system profile. You can turn off automatic downloads in General settings. Local builds have no update feed.
- **Optional intelligent hotword selection:** disabled by default, with a separate consent switch and the shared classification API key held only for the current App session. Enabling it allows background requests to the globally selected classification service: at most 50 existing, enabled, scope-matching hotwords bound to the workflow, the application and workflow names, and already-authorized selected text. Selection exceeding 1,800 UTF-8 bytes is omitted entirely. This feature collects no additional selection and sends no audio, clipboard, screen or history. Recording starts without waiting for the network. A cache miss keeps the current rule-based hotwords and prepares rankings after microphone capture starts for subsequent matching recordings; only final recognition uses them. The memory-only cache holds at most 32 entries for five minutes. Requests have a two-second budget and no automatic retries. Source application, privacy policy and session authorization are checked before sending and after receiving; disabling selection cancels requests and clears cached rankings. Imported audio and failed-audio retries do not trigger this upload. Diagnostics contain only closed status codes, counts and timing. Already-sent data cannot be recalled; the selected service governs service-side processing and retention.
- **Local MLX speech and synthesis:** Rill downloads catalog-pinned Qwen ASR, Qwen TTS, and Silero VAD model files from Hugging Face and its download storage when preparing an enabled model. Qwen3-ASR and Qwen3-TTS CustomVoice each offer 0.6B and 1.7B INT8 models. Repository revisions, retained file sizes, and SHA-256 digests are checked before publishing a private local model directory. Model downloads send no microphone audio or recognized text. Recognition, wake-phrase matching, and local speech synthesis run on this Mac after preparation; system speech may be used as the documented synthesis fallback.
- **Smart Cleanup with DeepSeek:** uses the global Fast model endpoint, model and Keychain credential. When configured for DeepSeek V4.1 Flash (`deepseek-flash`), rewrite requests disable thinking, have a 5-second budget and reject incomplete output. Audio remains in the local recognition path. Cloud authorization is scoped to the configured model, endpoint and credential.
- **Optional vocabulary-assisted cleanup:** off by default, with its own consent switch bound to the current Fast model provider. New recordings in builtin Smart Cleanup with its default instruction may send enabled, scope-matching hotwords from bound vocabulary collections, up to 12,000 encoded UTF-8 bytes. This independent budget can include terms not used by ASR. It requires no screen permission or history access and adds no summary request. References are frozen at recording admission and cannot supply unspoken content. Secure Input, sensitive applications, cloud restrictions and revocation prevent their use. Only reference counts, encoded size and sending status are added to history; the full glossary is not copied into traces or used as new memory evidence. Custom workflows, text input and historical audio are excluded.
- **Screen capture safeguards** apply to manual screenshots and optional screen context. Rill discards the frame if it detects a change in the display, foreground process, or set of sensitive processes during capture.
- **Manual screenshots** use Screen Recording permission to freeze the display under the pointer in memory. Rill excludes its own windows and enabled sensitive apps. Review the preview for content behind excluded windows. Only copying or saving writes the result to the system clipboard or a chosen file. Other apps can read the clipboard. Rill does not automatically add screenshots to Records or send them to models.
- **Weft webpage selection** requires enabling the integration in Weft and pressing Tab during a screenshot. Both apps verify the other local process. Weft receives a window identifier and returns the visible selection as a PNG for preview. The connection carries no desktop image, page URL, DOM or separate page text. The selected pixels can include sensitive information.
- **Optional screen context and long-term memory:** both are off by default and require a separate grant for the current provider and workflows. Screen context captures the input display before recording, excludes Rill and enabled sensitive applications, and sends an in-memory JPEG plus optional summaries to an image-capable provider. Capture has a 250 ms budget; each independent summary has 10 seconds. Transcription remains the sole content source. Original images, base64 payloads, complete multimodal requests, and temporary memory summaries are not stored. Encrypted screen summaries may be retained with history. Idle organization sends batches of authorized voice history, explicit corrections, screen observations, and scope identifiers (workflow, application bundle ID, language) to the configured LLM, up to 10 sources / 12 KB per request and 8 background requests per day. Source kinds remain distinct. Long-term memories survive history cleanup; permanent memory deletion excludes their sources from relearning. Provider or privacy changes revoke active context work. Custom endpoints without confirmed image support receive no images.
- **LLM Provider (OpenAI-compatible Responses API):** an enabled voice or text workflow can send text through an LLM rewrite or answer step. With a readable API key, cloud text processing authorization when required, and permission from the active privacy policy, Rill sends the API key, the step's current input text, and its instruction to the configured Responses API endpoint. Input can be a transcript, clipboard text explicitly submitted with **Run clipboard text**, a record replayed through a workflow, or an earlier processing step's result. These inputs use the same workflow cloud authorization and privacy checks. Without the optional context features described above, the request does not additionally attach microphone audio, selected text, other clipboard contents, application names, or bundle identifiers. The request is non-streaming and sets `store: false`; that request setting is not a promise that the endpoint operator keeps no security, abuse-monitoring, billing, or operational records. The configured endpoint operator's terms and data controls govern data after it reaches the service. Rill cannot inspect or delete provider-side records.
- **Apple Shortcuts:** a workflow can hand final text to a user-selected Shortcut. The Shortcut, its actions, and any services it contacts are controlled by the user and are outside Rill's ability to inspect. Running Rill's Shortcuts actions is also explicit: Start or Stop Voice Input uses the existing recording owner, Run Workflow follows that workflow's own output, and Copy Last Transcription copies the text and returns it to Shortcuts. If there is no transcription, the action fails and does not write the clipboard.
- **Markdown file output:** a workflow can append final text to a local Markdown path selected by the user. Rill does not upload that file. Appends use a same-directory atomic transaction and reject linked paths, multiply linked files, non-UTF-8 content, and files over 64 MiB.

Third-party services and user-created automations apply their own retention, account, and privacy terms after data reaches them. Rill's local history controls cannot delete data held by those destinations.

## Local storage and retention

The optional Rill Dev app uses separate macOS permissions, Keychain services, workflow files and local storage under `~/Library/Application Support/Rill Dev`. Clearing history in one app leaves the other profile intact. Both apps use the same model downloads. Rill Dev does not sync with iCloud or manage the installed input method.

The clipboard vault retains the most recent 50 matching texts, source app names and timestamps separately from regular history, search, workflows and iCloud. It uses Rill’s local encryption key. Unavailable vault storage causes a skipped save. Opening it requires macOS authentication. The vault locks on close, app switch or after one minute. You can delete individual entries or copy the full text to the local clipboard, where other apps can read it. Changing modes or clearing regular history leaves vault entries intact.

Editable pending drafts store their initial text, available raw recognition text, current edits and unapplied speech suggestions in the existing encrypted Record catalog. Closing the panel retains drafts; removing a pending item deletes its draft, while immutable Records and workflow history follow their own deletion and retention rules. Drafts do not expire automatically. Difference comparison runs locally, adds no cloud request and does not automatically learn vocabulary. Dictation uses the enabled voice workflow and its existing cloud authorization; the editor does not add the surrounding draft text to those requests.

Rill stores settings, clipboard state, run history, run receipts, and sanitized diagnostics in the user's Application Support area. Sensitive stored payloads are protected with AES-256-GCM using a root key held in macOS Keychain. Each text role’s LLM credential is stored in Keychain rather than ordinary settings rows. Diagnostics record only allowlisted provider, stage, result category, duration, and coarse status-code metadata; they do not record the API key, request text, response text, prompt, or OpenAI error body.

In the daily app, dictation start, submit, and focused-insert outcome also append one content-free line to `~/Library/Application Support/LocalTimeline/events.jsonl` (directory 0700, file 0600, at most 1 MiB). Development builds, unbundled executables, and launch smoke tests skip this file. The directory is shared with other local apps that write the same record format. Each line has a millisecond timestamp, the source `rill`, a kind, an optional run id, and for insertion a boolean outcome. It does not include transcript text, audio, prompts, or credentials, and Rill never uploads it.

Voice activity history also retains the recognized text and each executed text-processing result, including vocabulary replacement and LLM cleanup. Completed steps remain available when a later step fails. These snapshots use the same encrypted history storage and retention controls; they are not added to diagnostic exports. LLM steps also retain API-reported input, output, and total token counts when available; missing counts are not estimated. Selected recognition and text-processing steps retain measured milliseconds in encrypted history and content-free run receipts, including failures, cancellations, and transcript fallbacks. The workflow step option `record_duration` defaults to enabled for recognition and LLM calls and disabled for other steps. Receipts separately retain captured audio length and output-action elapsed milliseconds; this does not retain audio samples or recording start times. Timing covers the recognition executor or transformer call, including request preparation and response parsing, but excludes recording, queueing, candidate selection, and delivery. Candidate selection can record its own wait when explicitly enabled. Older entries cannot reconstruct intermediate results, token counts, or exact durations that were not recorded; text-only input has no recognition duration.

Clipboard history and run/diagnostic history default to 30 days. The user can independently select 1 day, 1 week, 30 days, 1 year, or no automatic pruning. Automatic clipboard pruning preserves pinned items. Explicitly clearing clipboard history removes pinned history but preserves items that are still active in a Stack, Queue, or List so pending delivery is not silently destroyed.

When persistent storage is available, a spoken run saved by the Record store keeps its encrypted audio, recognition text and output text locally. The audio is limited to 32 MiB per run; the fact table admits up to 10,000 runs and 512 MiB total. If saving the catalog is interrupted, the pending utterance can be recovered on the next launch. Deleting the Record also deletes the attached utterances, including repeated dictations with the same text. Removing one collection membership keeps the Record and its audio. These recordings stay on this Mac.

Failed-audio recovery is off by default. If explicitly enabled, eligible pre-delivery failures can be stored encrypted for at most 24 hours, with a maximum of 3 entries, 16 MiB per entry, and 32 MiB total. Recovery controls allow individual deletion or clearing all retained failed recordings.

Search weights are stored under `~/Library/Application Support/Rill/Models/record-search` (about 1.2 GB, plus download staging). Abandoned download staging is reclaimed on the next explicit download. Removing the App does not delete these weights.

Downloaded ASR models remain under `~/Library/Application Support/Rill/Models/mlx-audio-swift`; synthesis models and Hugging Face download caches use their own Rill-managed model/cache directories. The ASR catalog currently requires approximately 1.01 GB for the 0.6B model or 2.46 GB for the 1.7B model, plus temporary download/cache space. Old sherpa-onnx directories can remain after an upgrade but are not the current recognition runtime. Removing the App does not automatically remove downloaded models or caches. Model weights do not contain the user's recordings or transcripts.

### Optional iCloud sync

Each Mac starts with clipboard history, personal vocabulary and learned input dictionaries turned off. Enabling a category uploads existing eligible content and future changes to this Apple Account’s private CloudKit database. Clipboard records include text or image bytes, creation time and source bundle identifier. Capture exclusions and sensitive-app rules apply. Vocabulary includes saved entries and the collection information needed to initialize their scope. Typing suggestions, typing statistics, file references, recordings, workflow history and credentials stay local. Rime exchanges only dictionary snapshots containing words and frequency information.

Small values use CloudKit encrypted fields. Large values travel as encrypted CloudKit assets via a private temporary directory during upload. Local sync checkpoints use Rill’s encrypted settings store. Deleting synchronized clipboard history or a word propagates to other enabled Macs. A cloud deletion marker retains its opaque identifier to prevent an offline Mac from restoring the body. Turning a category off keeps existing copies. A changed Apple Account requires a new opt-in.

### Optional input method vocabulary suggestions

The Rill input method runs in its own process. Its bundled default scheme works without Squirrel; importing an existing profile is optional and happens once. Rime stores its schemas, full personal userdb and language resources under `~/Library/Application Support/Rill/InputMethod/`, independently of Squirrel. Imported profiles stay local. The optional iCloud input dictionary switch exchanges Rime's learned-word snapshots. Rill vocabulary and Rime learning are independent.

Typing suggestions are off by default and the allowed-app list starts empty. When enabled for an application, committed text (at most 2 KiB per event) crosses a nonblocking local Unix stream connection protected by a mode-0700 directory and mode-0600 socket files. Both peers verify the connected process audit token and require the expected application identity signed by the same Apple developer team. Disconnected or unverified peers receive no learning content; ad-hoc development builds keep typing available but do not enable this learning connection. The host checks the current authorization revision, client app, existing sensitive-app policy, secure-input state, event age and event ID. Disconnects drop events; reconnection never replays missed typing.

The host extracts short terms in memory and stores only aggregated suggestions, counts, source application identifiers and last-seen time in the existing encrypted settings store. It does not retain a sequential typing transcript, add typing to Record history, or send unconfirmed suggestions to speech or context memory. Pending/ignored suggestions expire after 30 days (checked on start, new commits and hourly maintenance). Confirmation adds a hotword to the existing vocabulary library. Confirmed provenance is retained for deduplication and undo; it can be deleted from input method settings. Revoking learning or an app invalidates queued events immediately. Rime's own user dictionary learning continues independently.

## Your controls

When cloud confirmation is enabled, the default action is **Allow and Remember**. Rill saves that authorization across restarts and skips later prompts for the same workflow and provider configuration, including after reinstalling or updating the App while retaining its data. **Allow Once** applies only to the current run. You can revoke saved authorizations in Settings > Privacy; changing the workflow or provider configuration requires confirmation again.

The Settings screen provides controls for the speech provider, OpenAI API key, Responses API Base URL and model ID, explicit configuration verification, cloud confirmation, sensitive applications, Secure Input behavior, history preview exposure, history retention, history clearing, failed-audio recovery, provider credentials, and clipboard capture. Verification sends the API key and fixed non-user content to the configured endpoint and does not record the response text. Clipboard capture can also be paused or bypassed for the next external copy from the menu bar.

The history preview setting changes what text is exposed to the visual and accessibility UI: Full shows the complete result, Restricted exposes at most 96 summarized characters per result or processing step, and Hidden exposes no result text. It does not delete the underlying local record.

Rill does not yet provide a single "erase everything" command. Use the available history, failed-audio, credential, and clipboard controls for those data categories. Rill does not currently reveal or delete trusted model files in the App. Removing the App alone may not remove Keychain items or downloaded models.

## Product boundaries

Once Fn dictation starts, switching to another allowed app keeps the recording active. Rill checks the foreground app's identity and Secure Input state without reading a new selection or redirecting the result. Cloud workflows stop if the foreground identity cannot be verified, Secure Input is active or the app's rules forbid capture or cloud processing.

Privacy checks are designed to fail closed when settings, focus identity, exact clipboard-item identity, or a processing destination cannot be verified. A preview or explanation is never an execution authorization; the runtime rechecks applicable policy before side effects.

For captured speech or explicitly supplied text, recoverable rewrite failures (network errors, rate limiting, timeout, incomplete or invalid results) may deliver the complete text from before the rewrite, under the same output and privacy policy. Activity reports skipped cleanup. Partial cloud output is rejected. Cancellation, privacy restrictions, credential/configuration failures, authentication failures and refusal stop delivery; assistant runs never fall back to echoing the request.

This notice covers Rill's current behavior only. macOS, DeepSeek, OpenAI, Apple Shortcuts, user-selected files, and any other software invoked by a Shortcut have their own data practices.

---

# Rill 技术隐私与数据流说明

更新日期：2026-12-12

本文说明当前 Rill 构建的数据行为，是面向产品的技术披露；它不替代未来分发渠道可能要求的正式法律隐私政策。

## Rill 处理的数据

Rill 在用户发起语音采集时处理麦克风音频。唤醒词监听默认关闭；开启后，本地麦克风、VAD 和 ASR 路径会持续工作，直到用户停止监听。仅预加载模型不会占用麦克风。根据工作流和隐私设置，它还可能处理选中文本、已保存的剪贴板条目、作用域词汇、工作流配置、投递结果，以及不含正文的诊断与运行收据元数据。

剪贴板监听可捕获策略允许的文本、图片和复制文件引用。遇到 Secure Input、未知焦点边界、已配置的敏感 App、受保护的粘贴板类型或明确的捕获排除标签时，Rill 会采用 fail-closed 策略跳过捕获。

在“设置 → 隐私”中，可以为常见的 API 密钥、访问令牌和私钥格式选择处理方式。默认的“保险柜”只在本机单独保存本次复制中包含密钥的完整文本，不保存附带的图片和文件引用。“普通记录”允许照常采集，内容可能出现在搜索、待发区和工作流中。“完全不记录”跳过整条复制。三种方式都遵守上述排除规则，采集过程不改写系统剪贴板。

检测在本机进行，不把匹配到的正文写入日志。格式检测可能漏判或误判，检查范围不包括图片内容、文件正文、已有记录和主动提交给工作流的文本。

快捷面板在本机对已保存记录执行关键词、拼音和近似文字匹配。规范化正文与拼音数据只在有容量上限的内存缓存中保留；这条快速检索路径不新增持久化搜索索引、不下载搜索模型，也不向外部服务发送查询或记录。

“按含义补充”是可选功能，只有点击下载按钮后才获取固定版本、经校验的本地搜索模型（约 1.2 GB）。下载服务会收到普通网络连接元数据，但查询、记录正文、文件名、来源和标签均在本机的独立辅助进程中处理，不上传。向量只保存在限额为 128 MiB 逻辑内容的内存缓存中；标签变化、记录删除会使缓存失效，退出时清空，不新增持久化索引。模型在空闲 30 秒后释放。长记录仅搜索部分内容，不读取图片或文件引用指向的正文。权重存放于 `~/Library/Application Support/Rill/Models/record-search`，卸载 App 不会自动移除；下次主动下载会清理中断下载的临时文件。

**全局模型选择：**快速与智能类别各自保存模型、地址和 Keychain 凭据；工作流仅选择类别。分类功能在会话内统一选择 TypeSafe Jev（`api.typesafe.ai/v1/systemone`）或 Cloudflare Clef、Clef 2 或 Clef Flash（`api.cloudflare.com/client/v4/accounts/{account_id}/ai/run/@cf/cloudflare/{model}`）。下文 Jev 分类功能的数据范围同样适用于所选 Cloudflare 服务：只发送相同的有限文本与评分问题。分类模型选择、账户 ID、Token 和自动开关均仅在本次会话内保留。更换服务或账户会清除 Token 并撤销旧授权。数据保留由所选服务商决定，Rill 无法检查或删除服务端记录。

**用分类模型比较候选：**这是独立的逐次确认云端操作。预览并点击发送后，Rill 将显示的查询及最多 10 条文字片段或文件名（每项最多 1,800 UTF-8 字节），连同固定相关性评分规则，发送到全局选择的分类服务。不附带记录 ID、来源应用、标签、图片或引用文件正文；文字本身仍可能包含敏感信息，请检查预览。Key 只在本次 App 会话内存中暂存，可在“设置 → 语音与模型 → API 服务”清除，不写入设置、Keychain 或诊断。打开面板、暂存 Key 和普通搜索均不调用该服务；不自动重试，评分和用量只临时展示。发送前和展示响应前检查来源隐私规则、捕获排除、Secure Input 和目录版本，未知来源会阻止请求。关闭或改变查询会取消操作，但已发送的数据无法撤回，仍可能计费；服务端保留策略由所选服务决定，Rill 无法检查或删除。每次候选比较都需要主动发送，不复用工作流的持久云端授权。

**分类模型润色判断：**与候选比较、热词挑选共用本次会话中的 Key，默认关闭，需单独开启开关；暂存 Key 不会启用。支持的整理步骤会把转写与润色要求发送到所选分类服务地址，判断是否可跳过 LLM 改写。屏幕、记忆和润色词库参考不发送给 分类模型润色判断，使用这些参考的运行直接进入主整理请求。不确定或判断失败时沿用原有 LLM 路径。清除 Key 会关闭两个自动开关并撤销三种用途的旧授权；替换 Key 会使旧请求失效。已发送请求无法收回。Key 与判断开关均不持久化。

候选比较前往设置时，只在内存保留查询、筛选、选择和候选 ID。返回会重新读取和校验记录，生成新预览而不发送；关闭设置或取消返回会丢弃该意图。

图片预览和大图在内存中解码已保存的图片，Rill 不为预览导出明文图片文件。可见文件预览读取引用路径当前的元数据，并通过 macOS Quick Look 生成缩略图；主动打开完整预览后，Quick Look 会读取该文件。Rill 不复制或上传文件正文，也不持久化缩略图；macOS Quick Look 和文件提供商可能使用各自缓存或获取由提供商管理的文件。关闭预览会取消缩略图请求并释放 Rill 的预览资源。

当前构建没有 Rill 自营的分析或广告上报端点。经过净化的运行诊断仅保存在本机，Rill 不会主动上传这些诊断。

## 网络目的地

- 发行版默认约每八小时向 GitHub 检查一次软件更新并自动下载签名版本。GitHub 会收到 IP 地址、应用版本等常规请求信息。检查更新不会发送录音、记录正文或系统配置报告。可在“常规”设置中关闭自动下载。本地开发构建没有更新源。
- **可选智能挑选热词：**默认关闭，使用独立授权开关，共用仅在本次 App 会话内存中保留的 分类模型 Key。启用后允许向全局选择的分类服务发送后台请求，内容限于工作流绑定、已启用且作用域匹配的最多 50 个已有热词、应用名称、工作流名称及已授权选区。选区超过 1,800 UTF-8 字节时整段省略。不额外采集选区，不发送音频、剪贴板、屏幕或历史记录。录音不等待网络；缓存未命中时本次保留规则挑词，麦克风开始采集后才准备排序，供后续相同上下文的最终识别使用。缓存仅在内存中保留，最多 32 项、有效期 5 分钟。请求限时 2 秒，不自动重试；发送前和接收后复核来源应用、隐私策略及会话授权。关闭开关会取消请求并清空缓存。导入音频和失败重试不触发这类上传。诊断只包含限定状态、计数和耗时。已发送的数据无法撤回，服务端处理与保留由所选服务决定。
- **MLX 本地语音识别与合成：**准备已启用的模型时，Rill 从 Hugging Face 及其下载存储获取目录中固定版本的 Qwen ASR、Qwen TTS 和 Silero VAD 文件。Qwen3-ASR 和 Qwen3-TTS CustomVoice 均提供 0.6B 和 1.7B 两个 INT8 模型。程序在发布私有本地模型目录前核对仓库 revision、保留文件大小及 SHA-256。模型下载不发送麦克风音频或识别文本。准备完成后，识别、唤醒词匹配和本地语音合成在本机运行；合成路径可按产品说明回退到系统语音。
- **使用 DeepSeek 的智能整理：**使用全局快速模型类别的地址、模型和 Keychain 凭据。配置 DeepSeek V4.1 Flash（`deepseek-flash`）后，润色请求关闭思考，预算为 5 秒，不接受截断结果。音频继续在本地识别，云端授权绑定所配置的模型、地址和凭据。
- **词库辅助润色：**独立开关默认关闭，需要为当前 LLM 服务授权。只有使用默认整理指令的内置 Smart Cleanup 新录音可发送已绑定、启用且匹配范围的热词，编码 JSON 最多 12,000 字节；该预算独立于 ASR，因此可包含识别阶段未使用的词。无需屏幕权限或历史访问，不增加摘要请求。参考在录音准入时冻结，不能补充用户未说出的内容。安全输入、敏感应用、云端隐私限制与撤权会阻止使用。历史仅额外保存参考计数、编码大小与发送状态，不复制完整词表，也不将其作为新的记忆证据。自定义工作流、文本输入与历史录音不使用此参考。
- **屏幕采集保护**适用于手动截图和可选的屏幕上下文。采集期间如果检测到显示器、前台进程或敏感进程集合发生变化，Rill 会丢弃画面。
- **手动截图**使用屏幕录制权限，在内存中定格鼠标所在显示器。Rill 排除自身和启用的敏感应用，请在预览中确认被排除窗口下方的内容。只有复制或保存才将选区写到系统剪贴板或所选文件。其他应用可能读取剪贴板。Rill 不自动把截图存入记录或发送给模型。
- **Weft 网页选取**需要在 Weft 开启联动并在截图时按 Tab。两端在本机相互验证进程身份。Weft 收到窗口标识，返回可见选区的 PNG 用于预览。联动不传桌面底图、网页地址、网页结构或单独的正文。选区像素可能包含敏感信息。
- **可选屏幕上下文与长期记忆：**两者默认关闭，需为当前服务与工作流单独授权。屏幕上下文在录音前采集输入所在显示器，排除 Rill 和已启用的敏感应用，将内存中的 JPEG 与可选摘要发给具备图片能力的服务。截图预算 250 毫秒，两个独立摘要各限 10 秒；转写始终是唯一内容主体。原图、base64、完整图文请求和临时记忆摘要不保存；屏幕摘要可加密保存在历史中。空闲整理会将已授权语音历史、明确纠正、屏幕观察，以及工作流、应用 bundle ID 和语言等范围信息分批发送给已配置 LLM，每次最多 10 条来源、12 KB，每天最多 8 次后台请求。来源类型分别标记；长期记忆独立于历史清理留存，永久删除记忆后其来源不再参与学习。服务或隐私配置变化会撤销当前上下文任务；未确认图片能力的自定义地址不会收到图片。
- **LLM Provider（OpenAI-compatible Responses API）：**已启用的语音或文本工作流都可以通过大模型改写或回答步骤发送文本。提供的 API Key 可读取、在需要时获得云端文本处理授权且当前隐私策略允许运行后，Rill 会把 API Key、当前步骤的输入正文和步骤指令发送到已配置的 Responses API 地址。输入可以是语音转写、通过“运行剪贴板文本”主动提交的剪贴板正文、使用工作流重放的记录正文，或前序处理步骤的结果；这些输入沿用相同的工作流云端授权与隐私检查。未开启上述可选上下文功能时，请求不会额外附带麦克风音频、选中文本、其他剪贴板内容、App 名或 bundle ID。请求采用非流式并设置 `store: false`；该请求参数不等于地址运营方不保留任何安全、滥用监测、计费或运行记录。数据到达服务后适用地址运营方的服务条款和数据控制，Rill 无法检查或删除 provider 侧记录。
- **Apple 快捷指令：**工作流可把最终文本交给用户选择的快捷指令。快捷指令的动作及其访问的服务由用户控制，Rill 无法检查其后续行为。用户主动运行 Rill 的快捷指令动作也是显式的：开始或停止语音输入使用现有录音所有者，运行工作流只按该工作流自己的输出声明进行，复制上次转写会写入剪贴板并把文本交回快捷指令。没有转写时动作失败，不会写入剪贴板。
- **Markdown 文件输出：**工作流可把最终文本追加到用户选择的本地 Markdown 路径；Rill 不会上传该文件。追加使用同目录原子事务，并拒绝链接路径、多重硬链接、非 UTF-8 内容和超过 64 MiB 的文件。

数据到达第三方服务或用户自动化后，适用其自身的留存、账户与隐私条款。Rill 的本地历史控制无法删除这些目的地持有的数据。

## 本地存储与留存

可选的开发版 Rill Dev 使用独立的 macOS 授权、钥匙串服务、工作流文件和本地目录 `~/Library/Application Support/Rill Dev`。清除一方的历史记录不会影响另一方。两个版本共用已下载的模型。开发版不参与 iCloud 同步，也不管理已安装的输入法。

剪贴板保险柜沿用 Rill 的本地加密密钥，单独保留最近 50 条命中的文本、来源应用名和时间，不进入普通历史、搜索、工作流或 iCloud。保险柜不可用时跳过保存。打开保险柜需通过 macOS 身份验证，关闭、切换应用或满 1 分钟后自动锁定。可以逐条删除，也可以将全文复制到本机剪贴板，其他应用可读取复制出的内容。更改处理方式或清理普通历史不会移除保险柜条目。

待发草稿的初始文字、可用的识别原文、当前修改和未应用语音建议保存在现有加密 Record 目录中。关闭面板会保留草稿；移除待发项会删除对应草稿，原始记录与工作流历史沿用各自的删除、留存规则。草稿不自动过期。差异比较只在本机运行，不新增云端请求，也不自动学习词汇。听写沿用已启用语音工作流及其现有云端授权；编辑器不会把草稿上下文额外附加到请求中。

Rill 在用户的 Application Support 区域保存设置、剪贴板状态、运行历史、运行收据和净化后的诊断。敏感持久化正文使用 macOS Keychain 中的根密钥和 AES-256-GCM 保护；快速和智能两组模型的 API Key 保存在 Keychain，而不是普通设置行中。诊断只记录白名单内的 provider、阶段、结果分类、耗时和粗粒度状态码信息，不记录 API Key、请求正文、响应正文、prompt 或服务端错误正文。

在日常版中，听写开始、提交和焦点插入结果还会向 `~/Library/Application Support/LocalTimeline/events.jsonl` 追加一行不含正文的记录（目录 0700，文件 0600，最多 1 MiB）。开发版、独立可执行文件和启动冒烟测试不会写入此文件。该目录与写入同一记录格式的其他本机应用共用。每行只有毫秒时间戳、来源 `rill`、事件种类、可选的运行 id，以及插入时的成败；不含转写正文、音频、prompt 或凭据，Rill 也不会上传它。

语音活动历史还会保留识别文本及各个实际执行步骤的结果，包括词替换和大模型润色；后续步骤失败时，已完成步骤的文本仍可查看。这些快照沿用加密历史存储和留存控制，不进入诊断导出。大模型步骤同时保留接口实际返回的输入、输出和总 token 用量，不估算缺失的计数。选中的识别及文本处理步骤还会在加密历史和不含正文的运行收据中保存毫秒级耗时，包括失败、取消和转写回退。步骤选项 `record_duration` 对识别和大模型调用默认开启，其他步骤默认关闭；运行收据另行记录音频长度和输出动作耗时，不保存音频样本或录音开始时间。计时覆盖识别执行器或文本处理器调用中的请求准备、处理和响应解析，不包含录音、排队、候选选择和投递；候选选择可单独开启等待耗时记录。旧记录未保存的中间结果、token 用量或精确耗时无法补回；直接处理文本时不生成识别耗时。

剪贴板历史和运行/诊断历史默认保留 30 天。用户可以分别选择 1 天、1 周、30 天、1 年或不自动清理。自动清理会保留已置顶条目；用户显式清除剪贴板历史时会删除已置顶历史，但仍保留 Stack、Queue 或 List 中等待投递的条目，避免静默破坏待投递内容。

持久存储可用且语音工作流写入 Record 时，Rill 在本机加密保存该次录音、识别正文与输出正文。每条音频上限 32 MiB，总计上限为 10,000 条、512 MiB。目录提交中断时，下次启动可恢复待入库的语音。删除 Record 会一并删除关联录音，包括正文相同的多次听写；仅移除集合成员会保留 Record 和录音。这些录音只保存在本机。

失败录音恢复默认关闭。明确开启后，符合条件的投递前失败录音可加密保留最多 24 小时，最多 3 条、单条 16 MiB、总计 32 MiB；用户可逐条删除或清空全部恢复录音。

ASR 模型保存在 `~/Library/Application Support/Rill/Models/mlx-audio-swift`；语音合成模型和 Hugging Face 下载缓存使用各自的 Rill 模型／缓存目录。当前 ASR 目录中的 0.6B 模型约需 1.01 GB，1.7B 模型约需 2.46 GB，下载时还需要临时文件和缓存空间。升级后旧 sherpa-onnx 目录可能仍然存在，但当前识别不使用它。移除 App 不会自动删除模型和缓存；模型权重不包含用户录音或转写正文。

### 可选的 iCloud 同步

每台 Mac 的剪贴板历史、个人词汇、输入法学习词库默认分别关闭。开启某一项后，已有的合规数据及后续变化会上传到该 Apple 账户的 CloudKit 私有数据库。剪贴板同步文字、图片、创建时间和来源应用标识，沿用捕获排除和敏感应用规则。个人词汇包含已保存的词条和初始化其适用范围所需的集合信息。打字建议和统计、文件引用、录音、工作流历史及凭据保存在本机。输入法交换含词条和词频的 Rime 用户词典快照。

小条目使用 CloudKit 加密字段，大条目通过私有临时目录作为 CloudKit 加密附件上传。同步进度保存在 Rill 的本地加密设置中。删除已同步的剪贴板记录或个人词条会传到其他已开启该项的 Mac。云端保留条目标识的删除标记，以便离线设备重新上线后应用删除。关闭开关会保留现有副本。切换 Apple 账户后需重新选择同步项目。

### 可选的输入法词汇建议

Rill 输入法运行在独立进程中。随包的默认方案不依赖 Squirrel；导入已有配置是可选的，且只进行一次。Rime 把方案、完整的个人 userdb 和语言资源保存在 `~/Library/Application Support/Rill/InputMethod/`，与 Squirrel 相互独立。导入的配置保存在本机。可单独开启 iCloud 输入法学习词库同步，交换 Rime 的用户词典快照。Rill 个人词汇与 Rime 学习独立管理。

打字建议默认关闭，允许的 App 列表开始时为空。为某个 App 开启后，上屏文本（每次事件最多 2 KiB）通过非阻塞的本地 Unix 流连接传递。该连接由权限为 0700 的目录和 0600 的套接字文件保护。两端都核对接通进程的 audit token，并要求对端是由同一 Apple 开发者团队签名的预期应用身份。断开或未通过核验的对端不会收到学习内容；ad-hoc 开发构建仍可输入，但不会启用这条学习连接。宿主检查当前授权版本、客户端 App、既有敏感 App 策略、Secure Input 状态、事件时间和事件 ID。断开时丢弃事件；重新连接不会重放错过的输入。

宿主在内存中提取短词，只把汇总后的建议、次数、来源应用标识和最近出现时间写入现有的加密设置存储。它不保留按时间顺序的打字记录，不把输入写入 Record 历史，也不把未确认的建议发给语音或上下文记忆。待处理或已忽略的建议在 30 天后过期（启动时、新的上屏时和每小时维护时检查）。确认后会把热词加入现有词库。已确认的来源信息保留用于去重和撤销，可在输入法设置中删除。撤销学习或某个 App 会立即使队列中的事件失效。Rime 自己的用户词典学习继续独立进行。

## 用户控制

开启云端确认时，弹窗默认操作为**允许并记住**。Rill 会在重启后保留授权，同一工作流和服务配置下不再重复询问，保留应用数据的重装或更新也不会使授权失效；**仅这一次**只授权当前运行。可在“设置 > 隐私”中撤销已保存的授权；更改工作流或服务配置后需要重新确认。

设置页提供语音 provider、OpenAI API Key、Responses API Base URL 与模型 ID、显式配置验证、云端确认、敏感 App、Secure Input 行为、历史预览暴露、历史留存与清除、失败录音恢复、provider 凭据和剪贴板捕获控制。验证会把 API Key 与固定的非用户内容发送到已配置地址，且不记录响应正文。菜单栏还可以暂停剪贴板捕获，或跳过下一次外部复制。

历史预览设置控制视觉界面和辅助功能界面实际接收的文本：完整预览显示全部结果；受限预览对每个结果或处理步骤最多显示 96 个摘要字符；隐藏预览不暴露结果正文。该设置不会删除底层本地记录。

Rill 目前没有单一的“清除全部数据”命令。历史、失败录音、凭据和剪贴板数据可使用当前提供的分类控制；Rill 当前不会在 App 内显示或删除可信模型文件。仅移除 App 不一定会删除 Keychain 条目或已下载模型。

## 产品边界

Fn 听写开始后，切换到其他允许的应用可以继续录音。Rill 会检查前台应用身份和安全输入状态，不读取新应用的选区，也不更改输出目标。前台应用身份无法确认、启用安全输入或应用规则禁止捕获或云端处理时，使用云端的工作流会中止录音。

当设置、焦点身份、精确剪贴板条目身份或处理目的地无法验证时，隐私检查会采用 fail-closed 策略。预览或解释不是执行授权；运行时会在副作用发生前重新检查适用策略。

对于已录制语音或主动提供的文本，网络错误、限流、超时、不完整或无效结果等可恢复的改写失败，可以在相同输出与隐私策略下投递改写前的完整文本，并在活动中提示未完成整理。云端部分结果不会被投递。取消、隐私阻止、凭据或配置错误、认证失败及拒绝会停止投递；语音助手不会回退为复述请求。

本文只覆盖当前 Rill 行为。macOS、DeepSeek、OpenAI、Apple 快捷指令、用户选择的文件，以及快捷指令调用的其他软件均有各自的数据实践。
