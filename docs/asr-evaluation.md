# ASR 质量评测、回放与实验验收

语音最终结果以完整 WAV 为准，流式输出只作预览。开启实时预览且本次会执行保留原意润色的本地 Qwen 听写，自动在自然停顿处提前离线识别。只有核对完整 WAV 后才能复用已完成的前段。普通转写、唤醒词、字幕和代理模式继续整段离线识别。

## 当前证据

仓库包含 `tools/` 内部包中的 Release worker 回放、质量评分、性能比较工具和 120 个采集槽位 `Evals/ASR/collection-plan.json`，**不包含 120 条已录制、已授权的音频**。槽位分为 72 条开发集和 48 条保留验收集；参考文本当前为空，不能直接通过评分。填写参考文本前，应听取实际录音并人工复核；提示用户朗读的句子不能直接当作真值。合成语料只用于开发对照。合并自动分段前，需用已获授权的真人录音做配对评测，并按[产品验收清单](release-qa-checklist.md#long-dictation-at-natural-pauses)核对录音、预览、润色和交付。

## 数据与隐私

1. 只使用获授权音频。Rill 的语料录音归档仍是用户主动启用、独立加密的本地归档；保留现有关闭与清除入口。
2. 记录来源为 `microphone`、`synthetic` 或 `public_fixture`，三者分别报告。合成音频不能代替真人麦克风验收。
3. 同一音频字节用于基线与候选；以 SHA-256 校验身份。固定开发集和验收集，不能按结果重分组。
4. 语音、参考文本、识别结果和凭据不提交仓库。每轮原始结果存于本机私有目录；比较报告只包含标识、计数和统计，输出权限为 `0600`。
5. 每个条件至少重复三次，保留失败、取消和全部重复结果，不选择最好一次。

## 清单与结果格式

把采集清单复制到私有目录，完成每个槽位的录音、授权记录和人工转写。 `references` 分别是 `raw`（原始 ASR 真值）、`vocabulary`（确定性词汇处理期望）和 `final`（产品最终文本期望）；未评估的阶段省略该键，不写空字符串冒充缺测。静音的真实期望才是 `""`。`required_terms` 标记专名、数字、否定词， `forbidden_terms` 标记不应插入的热词；两者按完整 token 序列匹配。这些词表不能代替人工检查整段遗漏、尾音截断与编辑成本。

每个结果文件是 JSONL。第一行是运行身份：

```json
{"schema_version":1,"run_id":"unique-run-id","source_revision":"full-git-sha","source_digest":"source-content-sha256","model_id":"exact-model-id","model_revision":"exact-model-revision","configuration_digest":"configuration-sha256","device":"chip-memory-input-device","os_version":"exact-system-build","evidence_kind":"microphone"}
```

后续每行是一条重复结果：

```json
{"case_id":"chinese-01","cache_state":"warm","repetition":1,"audio_sha256":"64-lowercase-hex-characters","status":"ok","texts":{"raw":"实际输出","vocabulary":"词汇处理输出","final":"最终输出"},"metrics":{"release_to_final_ms":340,"release_to_saved_ms":355,"release_to_paste_posted_ms":370,"peak_memory_bytes":123456789}}
```

示例数值仅说明格式。未知测量应省略字段，不能填 `0`。状态是 `ok`、`failed`、`cancelled`。缓存条件是 `cold_process`、`cold_model`、 `first_inference`、`warm`、`idle_recovery`；不同条件分别比较。运行身份中的配置摘要应包括语言、词库内容版本、热词策略、预览 profile、模型驻留、预热、后处理和输出配置；任何一个配置变化都是单独的实验。

## 时间口径

所有耗时使用单调时钟。采集端记录以下指标，并经已有诊断清洗通道发布：

- `firstPreviewObservedMillis`：采集源启动至宿主首次观察到可展示的非空预览。
- `stablePreviewObservedMillis`：同一时间原点至宿主首次观察到 worker 的 confirmed 文本。
  不以“连续两次相同文本”冒充模型确认；未出现则缺测。
- `captureStopMillis`、`captureDrainMillis`、`capturePreviewRetireMillis`、`captureFinalizeMillis`：各收尾阶段耗时。
- `captureTailSampleCount`：收尾排空时写入 WAV 的样本数；`previewDeliveredSampleCount`：实际交给预览会话的总样本数。
  预览尚未就绪、失败或丢弃有界预缓存时，两者不能据此推断相等或完整覆盖。

端到端实验分别记录 `first_preview_ms`、`stable_preview_ms`、 `release_to_final_ms`、`release_to_saved_ms`、`release_to_paste_posted_ms`。首次预览的采集原点与 Fn 按下原点必须注明，不能混合比较。粘贴派发只表示宿主派发，不能推断目标应用已显示。现有分段耗时不能相加冒充未采集的端到端时间。峰值内存需声明进程范围（App、worker 或两者）并保持两组一致。

## 独立比较与综合验收

质量评测与性能基准共用同一份 corpus 和两份原始回放 JSONL，分别输出报告：

```bash
uv run --locked --project tools rill-eval-quality asr --corpus /private/asr/corpus.json \
  --baseline /private/asr/baseline.jsonl --candidate /private/asr/candidate.jsonl \
  --output /private/asr/quality-report.json --split validation

mise exec -- uv run --locked --project tools rill-bench-asr --corpus /private/asr/corpus.json \
  --baseline /private/asr/baseline.jsonl --candidate /private/asr/candidate.jsonl \
  --target release_to_final_ms --output /private/asr/performance-report.json --split validation

uv run --locked --project tools rill-accept-asr --quality-report /private/asr/quality-report.json \
  --performance-report /private/asr/performance-report.json \
  --goal performance --output /private/asr/acceptance-report.json
```

原始 JSONL 保持 schema 1；独立报告是 schema 2，`kind` 为 `quality`、`performance` 或 `acceptance`。报告包含语料和完整运行内容的 SHA-256、来源身份、分组覆盖情况、缺测原因及 `pass` / `fail` / `incomplete` 判定。通过返回 0，失败或证据不齐返回 2。不同语料、运行结果或 split 的报告不能组合。报告不会输出转写正文。

质量评分保留大小写和标点、只做 NFC 正规化；CER 忽略空白，WER 将中文单字、英文词和标点作为 token。报告汇总及每个场景的 CER/WER、关键内容错误、静音幻觉，以及按录音分组重采样的原始 CER 差值 95% 区间。同录音重复结果不视为独立语料；缺少两个独立非静音样本时不生成可信区间，非劣性结论为 incomplete。汇总改善不能掩盖新增关键内容错误或静音幻觉。质量评分不需要耗时或内存数据。

性能比较不需要人工参考文本，但仍核验音频身份、成功工作量及测量范围；失败和取消不得丢弃。 `--target` 必填，例如 worker 回放使用 `worker_request_ms`，宿主隔离回放使用 `host_replay_to_final_ms`。同等性能通过默认回归检查；目标和其他已测指标的 P95 不得恶化超过 5%。目标缺测为 incomplete，其他指标的缺失保持缺失。CPU simulation、worker 请求、宿主回放和真实松键延迟分别解释，不能互相替代。

独立分析支持小规模及合成数据。`accept-asr` 才要求至少 120 个语料条目、至少 40 条保留验收样本、每个 case/cache 条件至少三次重复、麦克风来源、完整配对，以及质量与性能各自通过。综合验收还要求目标耗时与峰值内存完整；`--goal performance` 要求目标 P95 至少改善 10%， `--goal quality` 只保留默认性能回归预算。零基线不能证明性能改善。这些是实验准入规则，**不是完整产品或发布验收**。整段遗漏、尾音、误改、编辑成本以及 Fn、权限、焦点、IME、VoiceOver 等仍需人工核验。

ASR 的 CE 在本机显式运行，私有录音不上传 GitHub。三套 LLM 的每周与手动托管 CE、报告规则和凭据配置见 [质量评测入口](../Evals/README.md)；普通 PR CI 只验证工具、契约和性能工作负载。

## Release worker 回放

`EncryptedCorpusRecordingArchiveStore` 提供独立的只读评测接口，逐条校验 receipt、音频认证与长度，拒绝符号链接；不会在应用启动时解密整个归档。在“设置 → 存储”中可选择归档录音、声明麦克风/合成/公开 fixture 来源、选择开发集或保留验收集，并明确授权导出到本地私有目录。导出只包含选中的 WAV、SHA256、待填写参考文本的 corpus 和说明文件；不填虚假的空白参考。目录权限为 0700，文件为 0600；取消/失败清理暂存目录，无法清理时显示剩余目录并提供 Finder 入口。该剩余目录提示保留在本次应用会话中。导出不上传；仍需本人听取并标注参考文本。已有获授权 PCM WAV 也可以使用下面的工具。

```sh
uv run --no-build --script scripts/build_driver.py release --result-file /private/path/release.json
uv run --locked --project tools rill-replay-asr --build-receipt /private/path/release.json \
  --corpus /private/path/corpus.json --configuration /private/path/configuration.json \
  --cache-state cold_process --repetitions 3 --output /private/path/cold.jsonl
```

corpus 顶层须指定 `evidence_kind`；每条音频增加 `consent: "authorized"`、 `audio_path`（相对 corpus 文件）及 `audio_sha256`。输入必须是 16 kHz 单声道 PCM16 WAV。 configuration 指定 `model_id`、仓库锁定的 `model_revision`、可选 `language` 与 `keyterms`。工具校验 Release 构建收据、源代码指纹和二进制摘要；worker 返回的模型 revision 必须匹配。模型须事先安装；回放不会下载模型、访问麦克风、生成历史或执行输出动作。

工具支持进程冷启动、已运行进程内的冷模型、显式加载后的首次推理和热推理。热模式在每个 worker 的首次计分前执行一次清单内音频的非计分推理。失败行保留，失败退出码为 2；输出独占创建且为 0600，不覆盖已有结果；临时音频在请求成功、失败或取消时删除。

`worker_request_ms` 从发送请求前到收到结果，包含该请求引起的加载与排队； `worker_inference_ms` 由 worker 报告。两者都不是松键到文本显示的延迟。预览配置可测 worker 原始候选时间，并记录该 worker 的进程峰值内存，详见下文。它不测用户可见字幕、保存、粘贴、完整模型池闲置恢复或 App+worker 总峰值内存；缺失项保持缺失，因此单靠回放报告不能通过完整产品性能门槛。词汇与 LLM 阶段也不由此工具代跑。

## 实验顺序与尚缺证据

先补同录音回放与完整端到端时间采集，再比较公开流式 profile、驻留、一次性合成音频预热及缓存回收。预热只能复用已有资源队列，不读取麦克风、不自动下载、不产生历史。先在 M5 Pro / 64 GB 建基线，再覆盖低内存 Apple Silicon 与最低支持系统。目前没有本轮真人 ASR 对照、Release 连续取消压测或上述跨设备性能结论。

250 ms 保护等待在公开接口没有可靠退出保证前保留。

### 长录音停顿分段对照

用同一份 Release 构建和同一批授权音频，分别配置回放工具的 `"preview_profile": "realtime"`（整段）与 `"preview_profile": "pause-aware"`（允许分段），其余配置保持一致。两者均使用实时预览。这里的 `pause-aware` 仅用于回放对照，无需修改工作流。两组均在预览结束后提交完整 WAV。使用 `rill-bench-asr --target worker_finish_to_final_ms` 比较尾部等待时间，从发送预览结束指令前计到离线结果返回，包含预览收尾，不含快捷键、润色、保存或粘贴。每条结果的 `recognition_segments` 记录实际用于最终结果的段数，值为 1 表示走整段识别。两组同时比较 CER、WER 和切口处的重复、漏字、专名、数字与否定。

分段从每段满 18 秒且已有至少 8 秒人声开始寻找切点。Silero 判为无人声、均方根音量连续低于 −40 dBFS 达 416 毫秒才会选择安静区间的中点。超过 30 秒时允许 288 毫秒的停顿。恢复人声约 0.8 秒、尾段至少 1 秒后才提交。满一分钟仍找不到可用停顿就停止寻找，保留尚未识别的整段。松键时未完成的分段仍在尾段中。润色只收到一次按时间排序的拼接正文与段数提示，模型可跨停顿衔接句子。

回放也接受 `preview_profile: "realtime" | "agent" | "subtitle"`，以真实时间发送 100 ms PCM 帧，保留不足一帧的尾部；完成预览后仍用同一完整 WAV 离线识别。 `worker_first_hypothesis_ms` 和 `worker_first_confirmed_ms` 从 worker started 后开始发送 PCM 计时，它们可能包含控制标记，是原始 worker 候选时间，不是用户可见字幕或 Fn 时间；`stream_prepare_ms`、`preview_retire_ms` 单独报告。流式热词仍标记 unsupported。profile 失败保留为失败结果，不改走无预览冒充成功。

`--cache-state idle_recovery --idle-seconds 30` 测量 worker 模型驻留后的闲置恢复；配置 `idle_release_model: true` 通过现有公开 release 请求比较释放策略。这不是 App 自动闲置策略的验收。warm/idle 每个 worker 先做一次明示的未计分推理，只使用清单内获授权音频。cold_model 测量释放后包含加载的识别请求，first_inference 则先单独记录 `model_prepare_ms`，再测首次推理。cold_process 包含 worker 首次请求等待，不将进程创建 API 返回时间当作模型已就绪。

`peak_memory_bytes` 来自 Darwin `getrusage(RUSAGE_SELF).ru_maxrss`，单位为 bytes，范围是该 worker 进程生命周期的最大 RSS，包含模型加载；不是 App+worker 总峰值。比较器拒绝不同测量范围的配对。生命周期/合成音频实验只报告原始结果，不能越过真人语料和产品路径门槛启用新默认策略。

## Release 宿主处理路径

`uv run --locked --project tools rill-replay-product` 通过生产 SessionCoordinator、真实 Release worker、词汇处理、空白规范化、加密 SQLite 提交和隔离输出端运行清单。它不访问麦克风、不粘贴、不下载模型，也不写入用户数据库。配置中的 `replacements` 是 `pattern` / `replacement` 对；没有 LLM 步骤。

```sh
uv run --locked --project tools rill-replay-product --build-receipt /private/path/release.json \
  --corpus /private/path/corpus.json --configuration /private/path/configuration.json \
  --cache-state warm --repetitions 3 --output /private/path/host-warm.jsonl
```

该工具使用同一 manifest 的 Release 领域测试构建范围，Debug/Release 缓存分别隔离。完整 CI 仍构建全部生产目标、运行全量测试。`first_inference` 在每个计分请求前显式释放和加载模型； `warm` 先运行一条独立留存的非计分热身，然后重复完整清单。热身失败会中止运行。 `host_replay_to_final_ms`、`host_replay_to_saved_ms` 和 `host_replay_to_isolated_dispatch_ms` 从宿主准入前开始计时；后两者仅在实际保存/派发时存在，不等同于松键或真实应用粘贴。识别得到无语音时，验证本次没有 Record 提交和输出，只记录真实 raw 及识别耗时；不伪造后处理或保存结果。

结果核对实际 worker 模型与 revision，结果音频摘要必须匹配当前 corpus；源码/产物在前后校验均有效才标为 `evidence_validation: passed`。中断、构建失败或身份失效的报告不能用于比较；完整行集含运行失败时返回非零。各阶段正文和热身结果只保留在私有报告，不进入诊断或仓库。合成录音、缺少人工标注或缺少总峰值内存时，宿主报告仍不能通过完整质量与性能准入门槛。
