# 开发参考

## 工具链与依赖

使用 Xcode 提供的工具链，并确认 `xcrun metal -v` 可用。需要选择并存 Xcode 时，通过 `DEVELOPER_DIR` 指定当前命令的工具链。测试报告、构建缓存和 App Intents 装配默认查询该工具链的 macOS SDK。显式指定 `SDKROOT` 时，三者都沿用该选择。

Swift 依赖由 `Package.swift` 和 `Package.resolved` 共同声明，构建包装脚本使用锁定解析结果。升级依赖时同时检查安全结果与第三方许可证据。

仅使用标准库的独立 Python 脚本通过 `uv run --script` 运行，由 inline metadata 声明 Python 版本。带第三方依赖的入口（如 `scripts/docs.py`）同时维护 `.py.lock` 并使用 `--locked`，修改依赖后用 `uv lock --script <path>` 更新锁文件。内部评测与回放工具由 `tools/pyproject.toml` 和 `tools/uv.lock` 管理，通过 `uv run --locked --project tools` 调用。

仓库任务定义在 [mise.toml](../mise.toml)，通过 `mise tasks ls` 查看，使用 `mise run <任务> [参数...]` 执行，无需激活 shell。任务从仓库根目录运行，也可以在子目录调用。mise 负责开发工具的版本、安装、PATH 和任务调度；Xcode 工具链与 uv 项目依赖继续由上述入口管理。GitHub Actions 在独立的 macOS job 中分别运行 `scripts/test.sh` 和 `scripts/package_smoke.sh`。以下直接调用脚本的示例从仓库根目录运行；未激活 mise shell 时，用 `mise exec -- <命令>` 加载工具。

升级开发工具时修改 `mise.toml`，运行 `mise lock --platform macos-arm64,macos-x64,linux-x64`，一起提交 `mise.lock`。锁文件保存平台下载地址、校验和及可用的来源证明；Python 项目的 `uv.lock` 和脚本锁文件仍由 uv 管理。如果 mise 报告 postinstall 警告，在仓库根目录运行 `mise exec -- prek install --scope repo --prepare-hooks` 可直接查看安装错误。

## 构建与缓存

`mise run build` 默认只构建 Debug App，适合日常 App/UI 修改。`mise exec -- uv run --no-build --script scripts/build_driver.py release` 构建全部 arm64 Release 产品。Debug 产物在当前 worktree 的 `.build`，Release 产物在 `.artifacts/build/release`。构建驱动负责加锁和缓存失效；不要在构建时手工删除目录，也不要跨 worktree 复制或软链接构建数据库。

构建驱动统一解析 checkout、Debug/Release、构建目录和构建系统选项，重复指定时以最后一次为准；构建目录必须位于 checkout 内且不能包含构建锁。其余 SwiftPM 参数按原顺序传递，`-Xswiftc`、`-Xcc` 等编译器参数的值不会被当作驱动选项。

SwiftBuild 默认按 `Package.swift` 的最低 macOS 版本编译 App 和依赖的 Metal 资源，显式传入的目标平台参数优先。Xcode 27.0 的 Debug 构建可能对 `mlx-swift_Cmlx.bundle/Contents/MacOS` 报 `missing creator for mutated node`。仅含一份 Swift 源码和一份 Metal 内核的 Swift 包也能通过 `swift build --build-system swiftbuild` 复现。SwiftBuild 在调试签名阶段查找资源包中不存在的可执行文件。保留默认调试权限，方便附加调试器。Release 打包仍校验 Metal 资源和签名。

完整依赖图通过 SwiftBuild 编译 String Catalog。`test-domain` 和 `--no-mlx`（`build-no-mlx` / `test-no-mlx`）入口各自使用 `.artifacts/build/` 下的独立构建目录和缩小的依赖图；仅指定测试过滤器不保证缩小首次编译范围。不涉及语音 Worker 或 MLX 的日常 App、UI 和输入法改动，可以使用：

```bash
mise run build --no-mlx
mise run test --no-mlx
mise exec -- uv run --no-build --script scripts/build_driver.py test-domain --filter SessionCoordinatorTests
```

上述缩小依赖图的入口保留锁文件校验，不能替代完整生产依赖图上的 CI 验证。工具链、SDK、依赖声明或构建参数变化时，相应缓存会失效；普通源码修改走增量构建。相应的测试或打包命令附加 `--clean` 可使用干净构建，具体 CI 缓存策略见 [工作流配置](../.github/workflows/ci-tests.yml)。

本地增量 Release 在当前 worktree 缓存 SwiftPM 包清单，并固定编译器的彩色诊断选项，避免在终端和自动化工具间切换时重新编译。语音 worker 产物可以跨 worktree 复用。构建驱动校验 worker 的输入与产物，无法确认时回退源码构建。CI、正式公证发布和显式 `--worker-cache off` 的 Release 构建均关闭这两种缓存。

SwiftBuild 单独构建输入法或语音 worker 时，会清理主应用依赖的 `Sparkle.framework`。命中 worker 缓存时，构建驱动先构建输入法，最后构建 `RillApp`。如果随后无法确认依赖与锁文件一致，驱动会在同一次构建中编译全部产品，确保产物快照包含 Sparkle。

增量 Release 构建时，LLVM 缓存中的调试对象可能已经失效。即使编译成功，`dsymutil` 也可能留下不完整的 dSYM。构建驱动识别到缺失对象的警告后，会清理当前 Release 构建目录，按原顺序重建这批产品一次。重建后仍缺失对象时，构建失败，不生成产物回执。

```bash
mise exec -- uv run --no-build --script scripts/build_driver.py cache status
mise exec -- uv run --no-build --script scripts/build_driver.py cache clean
mise exec -- uv run --no-build --script scripts/build_driver.py release --worker-cache off
```

清理只针对非活动缓存。手动装配时使用构建驱动的 `--result-file` 回执和 `assemble_app_bundle.sh --build-result`，避免从多个构建目录混取产物。回执绑定源码和独立产物快照；App Intents 元数据与 Release 可执行文件一同保存和校验。手动创建的回执快照由调用者在装配结束后清理。

### 工作树池与产物清理

并行任务优先使用固定 4 槽位工作树池（默认位于 `.agents/worktrees/github/zrr1999/rill/slot-1..4`），保持绝对路径稳定以复用 `.build` 和 `.artifacts/build/release` 的增量构建缓存：

```bash
mise run wt:status
mise run wt:acquire -- feat/example --create --task example
mise run wt:acquire -- feat/layer-2 --create --base feat/layer-1 --stack my-stack
mise run wt:release -- slot-1
mise run wt:prune -- --idle-days 14
mise run wt:gc -- --idle-days 7
```

同一 PR stack 传入相同 `--stack` 时，优先留在当前栈占用的干净槽位或复用最近承载过该栈的空闲槽位。`wt:release` 校验工作区干净、无活跃构建锁且无未推送提交（可用 `--allow-unpushed` 覆盖）后才切回 detached 默认分支，清除 `.artifacts/` 下除 `build/` 外的单次验证产物，不删除本地分支，并只读提示可回收的非池工作树构建缓存。`wt:prune` 与 `wt:gc` 默认预演，显式传 `--apply` 才删除闲置的可重建构建目录，不删除源码、未提交改动、非构建证据或托管工作树目录本身。

## 本地安装与调试

`mise exec -- bash scripts/release.sh --install` 使用 Developer ID Application 签名，验证完成后退出当前 Rill，替换并启动 `/Applications/Rill.app`。它沿用发布版的 `dev.zrr.Rill`、数据和钥匙串服务。找不到签名身份或选错证书类型时，脚本在构建前退出。替换已有 Developer ID 签名的 Rill 前，脚本还会用旧版签名要求验证新包。验证失败时保留正在运行的版本。若有多个匹配项，用 `SIGN_IDENTITY` 指定完整证书名称或 SHA-1 指纹。本地安装不请求公证，也不启用自动更新。

用以下命令调试独立的 App：

```bash
mise exec -- bash scripts/release.sh --dev
open ".artifacts/release/Rill Dev.app"
```

`--dev` 将 Release 产物装配成 Apple Development 签名的 `dev.zrr.Rill.Dev`，只生成 App，不安装、不打包 DMG。需要断点调试时使用 `mise run build` 的 Debug 可执行文件。两者使用独立的数据目录 `~/Library/Application Support/Rill Dev`、钥匙串服务及 XDG 配置和状态目录下的 `rill-dev/workflows`，不接入日常版的 iCloud 同步和输入法安装。模型下载缓存仍共用。测试全局快捷键前先退出另一个实例，避免两个 App 同时响应。

从旧开发签名切换到发布签名后，macOS 可能要求重新授权。若“输入监控”或“辅助功能”开关已经打开而 Fn 仍不可用，退出 Rill，在“系统设置 → 隐私与安全”中移除对应的旧条目，重新添加 `/Applications/Rill.app` 并授权，再打开 Rill。无需清除语音模型或本地记录。

## 测试

`mise run test` 是日常入口。需要单独排查某一组时，从仓库根目录运行：

```bash
# 在已解锁的桌面验证焦点与键盘路由
mise exec -- scripts/test.sh --desktop-only
# 构建和发布脚本的离线测试
mise exec -- scripts/test.sh --scripts
# Python 开发工具，可以追加 pytest 的 -k 等参数
mise exec -- uv run --no-build --locked --project tools pytest tools/tests
# 一万条记录的目录压力测试
RILL_RECORD_STRESS=1 mise exec -- uv run --no-build --script scripts/build_driver.py test --filter RecordCatalogStressTests
# 原生 UI 渲染证据
RILL_UI_SNAPSHOT_DIR="$PWD/.artifacts/ui-renders" mise exec -- uv run --no-build --script scripts/build_driver.py test --filter 'Render|UIRenderEvidence'
# 取消、重入、乱序、半写入共用一个固定种子。默认 1024 次，随领域测试进入 CI。
# 同一条序列加长到整晚时只加大次数，不换种子。每个回合含一次提交前取消的 SQLite 事务。
RILL_LIFECYCLE_PROPERTY_TRIALS=200000 mise exec -- uv run --no-build --script scripts/build_driver.py test --filter LifecycleFaultPropertyTests
```

`--scripts` 按 Git 索引列出 `scripts/tests/` 下的 `*_test.py` 和 `*_test.sh`，逐个运行，遇到失败立即退出。新增测试用 `git add` 纳入索引后即可运行。

领域测试并行运行。原生测试显式使用 `--no-parallel`，避免不同 Swift Testing 套件争用主线程，耗尽录音等操作的时间预算。桌面 XCTest 串行运行。桌面测试复用 Debug 构建。压力用例独立执行，分组见 [测试脚本](../scripts/test.sh)。本地运行 `mise run test --desktop --evidence` 与 macOS tests job 一样启用桌面测试、一万条记录压力测试和原生 UI 渲染证据；渲染输出写入 `.artifacts/ui-renders/`。

依赖真实键盘焦点或外部辅助功能窗口树的 XCTest 使用 `testDesktop…` 前缀，并在操作应用窗口前调用 `requireInteractiveDesktop()`。它用独立 AppKit panel 探测焦点，失败即记录测试失败，不能跳过后当作通过；探测成功后还须验证被测窗口实际取得焦点。

性能对照使用同一机器和环境的基线与候选样本。质量评测和性能对照分别见 [Evals](../Evals/README.md) 和 [Benchmarks](../Benchmarks/README.md)。原生交互验收见 [QA 清单](release-qa-checklist.md)。

## 质量检查与报告

`mise run check` 只读检查源文件；需要修复格式时显式运行 `mise run format`。Python 保留 Ruff 与 ty，deptry 检查运行时依赖，Import Linter 约束构建元数据不能依赖评测策略。ast-grep 约束领域模块的偏好存取边界，Semgrep 检查原始评测文件的权限；两者分别维护违规与合法样例。

`mise run coverage` 在 `.artifacts/quality/` 生成 Python XML 和 Swift LCOV、文本摘要。覆盖率测试明确使用与生产构建一致的 SwiftBuild，避免随 Xcode 默认值改变测试包组织方式，并使用原子计数器避免并发测试丢失覆盖率计数。Swift 报告合并领域测试和 RillPlatformTests 的测试二进制，排除桌面交互、基准和模型评测，仅覆盖该入口编译的模块；不代表 App、UI、输入法和语音 worker 已完成覆盖率采集。

`Coverage` 作业负责采集覆盖率并上传到 Codecov。SonarQube Cloud 统一使用自动分析，通过 GitHub 集成读取源码并发布独立检查；源码与测试范围由根目录的 `.sonarcloud.properties` 配置。CI 和 CE 不再运行 SonarScanner，也不需要 `SONAR_TOKEN`。自动分析不接收覆盖率报告，覆盖率由 Codecov 和本地报告负责。

[仓库持续评估](../.github/workflows/ce-repository-quality.yml) 每周或手动运行 Swift CodeQL、结构指标、外部链接、覆盖率、性能与变异测试。`reports` 作业生成重复代码、复杂度与外部链接报告；`mutation` 作业在独立 Python 环境中检验质量评分辅助函数的测试。复现命令见各作业及其引用的组合 Action。尚未建立预算的指标与变异结果用于审查，不设统一分数线。[模型持续评估](../.github/workflows/ce-quality.yml) 保留自己的触发条件，依赖明确配置的服务和固定合成用例；真实音频与设备验收仍按对应评测文档执行。

## GitHub Actions

常规 CI 仅监听目标为 `main` 的 PR 和合并队列，不在合并后的 push 或手动事件中重复运行。需要构建时，合并队列使用干净环境，PR 在各检查成功后保存构建缓存，供同一 PR 的后续更新和重试恢复。缓存按测试或打包用途、工具链和依赖区分，失败时不写入缓存。CE 负责定时及手动持续评估，触发条件、并发组与权限独立配置。

PR 和合并队列通过 `.github/actions/detect-changes/` 比较实际检出内容与事件基线。只新增或修改根目录的 `CONTRIBUTING.md` 和 `docs/` 下的普通指南时，保留文档站、安全、开发工具和汇总检查，跳过 macOS 构建、测试、覆盖率和性能任务。PR 同时跳过未签名 DMG。随应用分发的 `README.md`、输入法的 `docs/input-method-dependencies.md` 和发布清单仍保留应用构建。无法确认基线时运行完整检查。

工作流负责触发条件、作业依赖、运行环境、权限和超时。检出仓库后，CI 和 CE 从 `.github/actions/` 引用共用步骤：`setup-tools` 准备工具与缓存，`audit-dependencies`、`coverage` 和 `preview-simulation` 分别执行依赖审计、覆盖率采集和预览性能测量。

`setup-tools` 通过 mise-action 缓存工具安装；独立的 Actions cache 保留 uv 下载和 prek hook 环境，按工具与依赖锁文件失效。它们与 Swift 构建缓存分别管理。

开发工具测试由独立 job 执行。macOS tests job 执行仓库脚本检查及领域、原生、压力与桌面测试；`Build Rill.app` job 构建一次 Release，装配、签名并验证同一份 App，再归档供验收使用。依赖审计和秘密扫描由静态检查工作流负责。本地可分别运行 `mise run check`、`mise run test --desktop --evidence` 和 `mise run package:smoke`；脚本和开发工具的定向命令见[测试](#测试)。

Workflow 文件名和 job ID 使用小写 kebab-case。文件按职责使用 `ci-`、`ce-`、`cd-`、 `policy-` 前缀，显示名称对应 `CI - <Purpose>`、`CE - <Purpose>`、 `CD - <Purpose>`、`Policy - <Purpose>`。`policy` 同时覆盖仓库治理规则的检查与执行；自动化是执行方式，不单列类别。

[Policy - Check](../.github/workflows/policy-check.yml) 只读校验 PR 元数据，检出 base commit 的模板。标题规范化由独立的 [Policy - Fix](../.github/workflows/policy-fix.yml) 执行，以 `contents: read` 读取默认分支配置，并仅为该 job 授予所需的 `pull-requests: write` 和 `actions: write`；不检出 PR 代码，也不读取上游运行产物。

官方 `jdx/arbitre` Action 在 CI 中离线检查 workflow 与本地 action 文件；zizmor 继续在 prek 中检查安全规则。仓库 CE 在受信任的主分支执行 `jdx/arbitre` 严格在线审计，查询失败不能算作通过。CodeQL 分析 Swift、C、Python 与 Actions。Swift 源码分析使用独立的 native 构建目录，避开 tracer 与 SwiftBuild Metal 资源编译的冲突；这份分析产物不用于 App 装配，生产构建仍使用 SwiftBuild；`mise run audit:dependencies` 使用 OSV-Scanner 审计 Swift 锁定版本、精确 Git 提交和全部受 Git 跟踪的 uv 锁文件（`uv.lock` 和 `*.py.lock`）。

仓库规则使用实际检查名称：[Policy - Check](../.github/workflows/policy-check.yml) 的汇总检查是 `All Required Checks Passed (Policy)`，[CI - Tests](../.github/workflows/ci-tests.yml) 的汇总检查是 `All Required Checks Passed (Tests)`。后者要求范围判定、开发工具测试、所需的 tests / release lane 和 Record workload 检查成功，仅接受范围判定明确不需要运行的跳过项；失败、取消或缺少范围输出均阻断。[CI - Static Checks](../.github/workflows/ci-static-checks.yml) 的汇总检查 `All Required Checks Passed (Static Checks)` 要求文档与仓库检查、Actions、Python、C/C++ 的 CodeQL 分析及 Swift/Python 依赖审计全部成功；失败、取消或跳过均阻断。合并规则可同时要求三项 CodeQL 检查、CodeQL 扫描结果和 `Dependency Vulnerabilities`（或仅依赖三项 `All Required Checks Passed (*)` 汇总门禁）。修改检查名称时同步核对[当前仓库规则](https://github.com/zrr1999/rill/rules/23828255)，合并步骤见[发布文档](releasing.md#合并门禁)。

CodeQL job 成功表示分析完成；PR 的漏洞阻断由仓库规则中的 CodeQL 扫描结果要求负责，采用 GitHub 默认阈值：普通告警为 error，安全告警为 high 或 critical。GitHub 的[扫描结果规则](https://docs.github.com/en/code-security/concepts/code-scanning/merge-protection)不适用于 merge group，因此队列仍保留上述分析与依赖审计的必需检查。

面向 Swift 的 macOS 测试、打包冒烟检查和公证发布任务，使用 `xcode-27` 镜像，以 macOS 27 SDK 编译完整依赖图。Record workload 和质量评测不编译这张图，继续使用 `macos-26`。

## 验证报告与故障定位

测试与打包检查在 `.artifacts/preflight/run.*/` 保存 `summary.md`、`source.json` 和阶段日志。从摘要中的首个失败阶段开始定位。CI 同时上传报告，初始化失败时应直接检查对应 Actions 步骤。

源码基线记录提交、Git 状态和文件指纹，验证期间不要修改源码；发生漂移后从稳定输入重新运行。PR CI 可能检出合并快照，核对报告中的 source revision 与 PR head/base。

先读 `toolchain.log` 确认环境，再查对应阶段日志。打包时，`build.log` 记录 Release 编译，`assemble.log` 记录资源和工作流检查，`verify.log` 记录签名、语音 Worker 和输入法验证。设置 `RILL_PREFLIGHT_APP_DIR` 后，`archive.log` 记录归档过程。构建驱动只针对识别出的缓存损坏清理重试，不自动重跑测试断言失败。

### 隔离启动验证

在 macOS 上用本次归档的临时签名包复现 `Build Rill.app` 的启动检查。只对自己构建的包运行此命令。临时签名没有团队标识，预检包的主程序不启用 Hardened Runtime，以便加载随包签名的 Sparkle。开发证书安装和正式发布仍启用 Hardened Runtime。

```bash
archive_dir="$(mktemp -d)"
RILL_PREFLIGHT_APP_DIR="$archive_dir" mise run package:smoke
mise exec -- uv run --no-build --script scripts/smoke_launch.py "$archive_dir"/Rill-preflight-*.zip
```

脚本核对 SHA-256、签名和预检包的启动测试版本，再用同一份 App 和临时数据库启动三次。首次检查内置工作流和默认设置，第二次切换界面语言后立即请求正常退出，第三次检查设置恢复。每次都要等到 AppKit 启动完成、模型就绪、退出清理完成，且进程正常结束。脚本退出时清理临时副本和数据，保留原始归档。

CI 把启动结果单独写入摘要和报告中的 `launch.log`。该步骤暂不阻断合并。它不显示 SwiftUI 窗口，不使用个人凭据、工作流目录或生产数据库，也不启用全局热键、剪贴板监听或云同步。桌面交互和发布签名仍按[验收清单](release-qa-checklist.md)单独验证。

## 生成物与脚本维护

脚本按职责使用，不按 CI 步骤各建一个入口：

- 文件读写：`scripts/file_io.py` 统一校验 JSON 清单、计算文件摘要并原子替换输出。清单拒绝重复字段，读取时检查大小和文件变化。构建回执允许使用软链接，缓存清单必须是普通文件。
- 仓库检查：`mise run check` 执行 prek；密钥、迁移边界和提交消息校验使用同一个
  `scripts/check_repository.sh` 入口，分别由 Gitleaks、仓库规则和 Zendev 负责，工作流检查由 CI 中的官方 `jdx/arbitre` Action 负责。
- 构建与验证：`scripts/test.sh` 负责测试，`scripts/package_smoke.sh` 验证 Release 装配；`scripts/build_driver.py` 管 SwiftPM 构建、
  缓存和产物回执。CI 使用官方 `actions/cache`；依赖键来自 `Package.resolved`，另用构建驱动
  识别 runner 已安装的 Xcode、SDK 和 Metal 编译器。mise 的锁文件只覆盖 mise 安装的工具。
- 覆盖率：`mise run coverage` 用 pytest 和 LLVM 生成报告，托管 CI 交给 Codecov 汇总。
- 交付：`scripts/release.sh` 是签名和安装入口；App、输入法和许可生成各自保留独立装配入口。
- 基准与诊断分别使用 `scripts/build_benchmarks.sh` 和 `scripts/diagnostics.py`。

### 生成物

- 内建工作流位于 `Sources/RillPlatform/Resources/BuiltinWorkflows/`，与用户工作流
  共用解析和验证路径；格式与执行契约见 [工作流文档](workflow-toml.md)。
- 依赖变化后，同步 `Package.resolved` 与受审许可清单
  `scripts/third_party_notices_manifest.json`（含证据 SHA-256）。渲染后的
  `THIRD_PARTY_NOTICES.md` 不入库：本地预览运行
  `uv run --script scripts/generate_third_party_notices.py`；装配脚本在打包时
  生成同一文件并复制到 App 的 `Contents/Resources`。打包时漏登记依赖、证据缺失或
  无法读取会失败；原文 SHA-256 变化只在打包日志中提示，声明照常附上实际使用的原文和哈希。
  复核变更后再更新清单的哈希。CI 通过真实打包验证，不核对已提交的渲染文本。
  漏洞查询由 CI/CE 的 OSV-Scanner 执行，
  本地可显式运行 `mise run audit:dependencies`；离线预检不做漏洞判断。
  许可生成和审计固定读取自身 checkout 的锁文件和仓库清单，不接受替换这些输入的
  命令行参数。许可证生成仍支持 `--checkouts-dir` 和
  `--output`，用于选择构建缓存和打包临时产物。
  仓库检查的 JSON 输入和构建回执只读取普通文件，单文件上限为 32 MiB；读取期间
  文件变化会失败。锁文件和受审清单拒绝符号链接，构建回执仍允许显式指定符号链接。
- 图标从受审矢量事实源生成，资源、校验值与生成方法见 [图标设计](icon-design.md)。
- 文档站的依赖与构建入口见 [文档站维护](documentation.md)。
