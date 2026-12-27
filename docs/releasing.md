# 发布 Rill

Rill 的正式版本由 Git 标签决定。开发构建使用 `0.0.0-dev+<commit>[.dirty]`；只有干净源码的 HEAD 精确对应唯一 `vMAJOR.MINOR.PATCH` 标签时，打包脚本才使用该版本号。更新开发工具或依赖版本不会自动发布新的 App 版本。

## 准备候选版本

1. 将候选功能通过 PR 合入 `main`，确认不存在尚未纳入的工作区改动。
2. 明确版本号、支持的 macOS/硬件、启用的语音模型以及已知限制。
3. 确认 [AGPL-3.0-only 许可证](../LICENSE) 和对应源码交付准备完毕，
   [SECURITY.md](../SECURITY.md) 中的私密报告渠道已可用，GitHub Actions 实际运行成功。
   按[合并门禁](#合并门禁)核对仓库 rules 中的检查要求，
   并限制直接推送和绕过。
4. 从候选提交运行 `mise run check`、`mise run test --clean --desktop --evidence`、
   `mise run package:smoke --clean`、`mise exec -- scripts/check_repository.sh commit-messages`
   和 `mise run audit:dependencies`。
   保存日志、版本信息和预期跳过项，并确认该提交的 GitHub CI 通过。
5. 按 [CloudKit Schema](#cloudkit-schema) 核对生产环境。维护者授权发布后，为该提交创建并推送唯一的语义版本标签。

如果 GitHub Actions 因账单或额度未启动，或者当前计划无法启用主分支保护，先处理账户条件并复核实际运行结果。仓库中的 YAML 文件本身不证明服务端门禁生效。

## 合并门禁

在[仓库规则](https://github.com/zrr1999/rill/settings/rules)中核对已启用的 required checks，使用[工作流的实际检查名称](development.md#github-actions)，并限制直接推送和绕过。检查名称变化时同步更新规则引用。

仓库采用 squash 合并。合并前，用 [prek.toml](../prek.toml) 配置的 `zendev-message-check` 校验最终 squash 提交的完整信息。

## 签名、公证和验收

发布候选使用 Developer ID Application 证书及 Apple 公证凭据。本地入口从维护者 Mac 的 Keychain 读取；GitHub Actions 入口从受保护的 `release` Environment 导入。在维护者 Mac 上首次配置本地入口时，通过交互式命令保存 notary profile：

```bash
xcrun notarytool store-credentials Rill \
  --apple-id "you@example.com" \
  --team-id "YOURTEAMID"
```

然后从已授权的版本标签构建：

```bash
RILL_ICLOUD_PROVISIONING_PROFILE="/absolute/path/to/Rill-Developer-ID.provisionprofile" \
  SIGN_IDENTITY="Developer ID Application" \
  NOTARY_PROFILE="Rill" \
  bash scripts/release.sh --notarize
```

脚本会从标签提交创建隔离源码快照，关闭 worker 缓存，在该快照中重新执行干净测试并构建 Release，再完成签名、DMG 公证、staple 和 Gatekeeper 复验。脚本不重复执行临时签名的打包冒烟检查；候选版本仍须按上面的准备步骤完整验证。成功后在 `.artifacts/release/` 产生最终 DMG 和 `Rill.dmg.sha256`。凭据只保存在维护者 Keychain 或发布环境的 secret 存储中。

复制 [发布验收清单](release-qa-checklist.md)，记录同一最终包在最低支持系统、当前支持系统和干净账户上的结果。验收包含真实下载后的 Gatekeeper、权限拒绝和恢复、物理 Fn、中文输入法、跨应用文本/图片/文件投递、VoiceOver、模型离线使用、数据迁移及退出排空。每次重新构建、签名或更换模型后重新确认包身份和受影响项。

### iCloud 同步签名

在 Apple Developer 的 macOS App ID `dev.zrr.Rill` 上启用 CloudKit，关联 `iCloud.dev.zrr.Rill`。通过 `RILL_ICLOUD_PROVISIONING_PROFILE` 显式传入描述文件时，Apple Development 签名使用 Development 环境，Developer ID 签名使用 Production 环境。没有配置描述文件的构建仅提供本地功能。

已登记的开发 Mac 也可以默认使用 Production。选择包含当前 Mac、授权本机开发证书和 Production 环境的开发描述文件，在本机仓库执行一次：

```bash
git config --local rill.icloudProductionProfile "/absolute/path/to/Rill-Apple-Development.provisionprofile"
./scripts/release.sh --install --validate-config
```

预检会显示选中的 CloudKit 环境。随后执行 `./scripts/release.sh --install` 即可安装。本设置供该仓库各工作树的 Apple Development 构建使用。显式传入描述文件优先，传入空的 `RILL_ICLOUD_PROVISIONING_PROFILE` 可临时构建本地功能版。运行 `git config --local --unset rill.icloudProductionProfile` 可取消默认值。

从最终 DMG 复制 Rill.app 后，运行 `codesign -d --entitlements - --xml /Applications/Rill.app`。确认主 App 的 iCloud 服务为 `CloudKit`，容器为 `iCloud.dev.zrr.Rill`，环境为 `Production`。Apple 可在描述文件中用 `*` 授权服务，App 签名只声明实际使用的 `CloudKit`。

### CloudKit Schema

剪贴板、个人词汇和 Rime 学习词库各用一个私有区域，共用 [RillSyncItem 定义](schemas/rill.ckdb)。修改同步字段时，在同一提交更新定义及测试。该文件只列出客户端必需的字段，直接导入整份文件可能覆盖容器中其他定义。

在 [CloudKit Console](https://icloud.developer.apple.com/) 的账户 Settings 为所属团队创建 Management Token。令牌只显示一次，建议本机和发布环境分别生成，轮换后在 Settings 撤销旧令牌。复制前暂停剪贴板历史采集，清空剪贴板后再恢复。以下命令在交互提示中接收原文，分别保存到 macOS 钥匙串和 GitHub 的 `release` 环境。请勿把令牌写入命令行参数、仓库或构建产物。

```bash
xcrun cktool save-token --type management --method keychain
gh secret set CLOUDKIT_MANAGEMENT_TOKEN --repo zrr1999/rill --env release
```

在仓库根目录用 Apple Developer Team ID 替换 `YOURTEAMID`。可用 `xcrun cktool get-teams` 确认团队。设置了 `RILL_ICLOUD_PROVISIONING_PROFILE` 时可省略 `--team-id`，脚本从描述文件读取团队。

```bash
python3 -I scripts/cloudkit_schema.py check-development --team-id YOURTEAMID
python3 -I scripts/cloudkit_schema.py check-production --team-id YOURTEAMID
```

两个检查都只导出 Schema，不读取用户记录。如果开发环境缺少记录类型或字段，确认没有其他人在编辑该容器后，运行以下命令。

```bash
python3 -I scripts/cloudkit_schema.py init-development --team-id YOURTEAMID
```

初始化先导出 Development 的完整定义，只补缺项，保留其他类型、索引和权限。字段类型或加密方式冲突时停止。已有定义符合要求时不写入。有变化时由 `cktool` 先验证再导入，并重新导出核对。

用 Development 签名的测试副本验证合成小条目、图片附件和删除。再到 CloudKit Console 的 CloudKit Database 选择 `iCloud.dev.zrr.Rill`，通过 **Deploy Schema Changes** 审阅容器的全部差异，确认后手动部署。生产环境已部署的类型和字段无法删除。部署后重新运行 `check-production`。详见 [Apple 部署说明](https://developer.apple.com/documentation/cloudkit/deploying-an-icloud-container-s-schema)。

检查只确认字段兼容性。正式分发前仍需两台登录同一测试 Apple 账户的 Mac 验证文字、图片、删除、离线词库编辑和 Rime 合并。若读取区域就失败，可按请求时间和请求 ID 核对 CloudKit Console 的 Monitor → Logs。

## GitHub Release

将 `vMAJOR.MINOR.PATCH` 标签推送到 GitHub 即可启动 [CD - Release](../.github/workflows/cd-release.yml)。安装包为 Apple 芯片 Mac 提供 `Rill.dmg` 和 `Rill.dmg.sha256`。带有 Sparkle 的发行版从同一仓库获取签名更新。

### 标签发布和手动演练

仓库管理员在 Settings → Environments 配置两个环境，部署来源均限定为 `main` 分支。`release` 负责生产 Schema 检查和签名，保存下列 Secrets。`release-publish` 由维护者担任 required reviewer，专门审批已验收的安装包。

| Secret | 内容 |
| --- | --- |
| `APPLE_DEVELOPER_ID_P12_BASE64` | Developer ID Application 证书及私钥导出的 `.p12`，Base64 编码 |
| `APPLE_DEVELOPER_ID_P12_PASSWORD` | 该 `.p12` 的导出密码 |
| `APPLE_NOTARY_KEY_BASE64` | 可用于 `notarytool` 的团队 App Store Connect API `.p8`，Base64 编码 |
| `APPLE_NOTARY_KEY_ID` | API Key ID |
| `APPLE_NOTARY_ISSUER_ID` | 团队 API Issuer ID |
| `SPARKLE_PRIVATE_KEY` | Rill 独立的 Ed25519 签名密钥，Base64 编码的 32 字节种子 |
| `APPLE_ICLOUD_PROFILE_BASE64` | Rill 专属的 Developer ID 描述文件，授权 `iCloud.dev.zrr.Rill` 使用 Production CloudKit，以 Base64 编码 |
| `CLOUDKIT_MANAGEMENT_TOKEN` | 该团队的 Management Token 原文，仅在生产 Schema 检查步骤传给 `cktool` |

选定已通过审核的 `main` 提交，用实际版本号替换示例。

```bash
git fetch origin main
git tag -a v1.2.3 origin/main -m 'Rill 1.2.3'
git push origin refs/tags/v1.2.3
```

在 `release` 环境的 Variables 中保存对应的 `SPARKLE_PUBLIC_KEY`（Base64 编码的 32 字节公钥）。使用 Sparkle 的 `generate_keys --account rill` 生成专用密钥，按工具说明安全导出并备份。不要复用其他项目的密钥。公钥嵌入公证构建，本地公证也需提供该环境变量。私钥只交给最终 DMG 的签名步骤。公钥不匹配会停止发布。

标签事件请求 `main` 上的工作流。CD 核对标签对象及其提交在 `main` 中的位置，在 Apple 芯片 runner 上用 `main` 的脚本核对候选提交所需的生产 Schema。令牌缺失、导出失败或字段不兼容都会在导入签名凭据前停止，手动演练同样执行。发布脚本完成测试、Developer ID 签名和 Apple 公证后，CD 挂载最终 DMG，检查 Gatekeeper、版本、来源提交、签名证书及嵌入描述文件授权的 Production CloudKit 权限。

CD 为最终 DMG 生成带 Ed25519 签名的 `appcast.xml`，连同 DMG 和校验文件上传到 Release 草稿并核对 GitHub 的摘要。本次 Actions 运行的摘要提供草稿下载链接和 DMG 的 SHA-256。维护者使用这份 DMG 完成[真机验收](release-qa-checklist.md)，然后回到同一次运行，选择 **Review deployments → release-publish → Approve and deploy**。CD 会重新下载签名作业留下的原件，复核校验和、远端附件和标签，公开版本并回读发布状态。选择 **Reject** 会保留草稿。

首次配置或轮换证书后，可以手动演练构建和公证。

```bash
gh workflow run cd-release.yml --ref main -f tag=v1.2.3
```

演练使用现有标签的提交。输入未使用的版本号时，runner 在自己的检出目录中临时标记当前 `main`。演练把 DMG、校验文件和更新清单保存为可下载的 Actions 产物，临时标签随 runner 一起销毁。

### 更新通道与每日预发布

每天北京时间 02:47 检查 `main`。如果当前提交已经在更新清单中，跳过构建。否则将最近已合入的最高正式版补丁号加一，生成 `vX.Y.Z-nightly.YYYYMMDD.RUN_ID`（UTC 日期）。通过同样的测试、签名、公证和 DMG 检查后才推送该提交的标签，自动公开为 GitHub 预发布。正式版仍走 `release-publish` 人工审批。手动演练不会创建远端标签或更新清单。

发布成功后，CD 将每个通道的最新项目合并到 `updates` 分支的 `appcast.xml`。正式版项目不带通道标记，选择每日版时 Sparkle 同时考虑标记为 `nightly` 的项目。构建号采用提交计数的两倍，正式版再加一，确保同一提交的正式版能覆盖每日版。发布失败时可重跑原发布作业，已有的远端附件必须与原件一致。若版本已公开但清单写入失败，在干净的 `main` 检出中核验原始附件及其摘要，再用 `python3 -I scripts/sparkle_feed.py publish /path/to/appcast.xml` 补发清单。

### 维护者本机准备草稿

维护者本机仍可使用本地 Keychain 准备候选包并上传。`github` 入口在构建前使用分发描述文件和本机 `cktool` 凭据检查生产 Schema。该入口仅上传 DMG 和校验文件，不会更新 Sparkle 清单。需要自动更新的版本应使用以上 CD 流程。同一个版本应选择一个构建入口，确保验收的是准备公开的那份 DMG。

安装 `gh` 并登录有仓库 release 写权限的账号。把[发布说明模板](release-notes-template.md) 复制到仓库外或被忽略的 `.artifacts/` 中，填写版本变化、限制和待完成的验收项。确认当前检出已推送的版本标签后，运行（版本号和路径替换为本次候选）：

```bash
RILL_ICLOUD_PROVISIONING_PROFILE="/absolute/path/to/Rill-Developer-ID.provisionprofile" \
  SIGN_IDENTITY="Developer ID Application" NOTARY_PROFILE="Rill" \
  bash scripts/release.sh github v1.2.3 /absolute/path/release-notes.md
```

此命令会实际提交 Apple 公证并写入 GitHub，只有维护者授权本次候选后才执行。它先核对干净 HEAD、本地标签与 GitHub 标签的 commit，拒绝已有 Release，随后调用 `scripts/release.sh --notarize` 在隔离快照中完成干净测试、Release 构建、签名与公证。上传前再次核对 HEAD、远端标签与 SHA-256；[GitHub CLI](https://cli.github.com/manual/gh_release_create) 的 `--verify-tag --draft` 确保不自动造标签、不直接公开发布。目标仓库明确为 `zrr1999/rill`，fork 维护者需要先修改脚本中的目标。

每次构建保存在独立的 `.artifacts/release/github-<tag>.<suffix>/`，包含本次 `release-notes.md`、`Rill.dmg` 与 `Rill.dmg.sha256`。测试通过不代表已经跑过真实 Developer ID 公证；本入口尚需维护者用真实凭据验证。

### 上传失败与重试

托管发布上传前校验 DMG 和校验文件，上传后核对 GitHub 返回的两个 SHA-256。上传中断时在同一次 Actions 运行上选择 **Re-run failed jobs**，CD 读取此前签名的原件并补传缺失附件。已有附件与候选不一致或远端标签移动会使流程停止。已公开的版本可用原件重复核验。

失败时保留候选目录。先在 GitHub 检查该标签是否留下草稿及已上传的文件；不要直接覆盖资产或删掉已公开的版本。若只有上传失败，可在核对草稿的标签、本地 DMG 校验和以及已有资产一致后，用 `gh release upload` 补传缺失文件，不要使用 `--clobber`。如果创建草稿本身失败，可用 `gh release create` 的 `--verify-tag --draft --notes-file` 上传同一候选，避免为网络失败重新公证。若需要重新构建，应先由维护者处理旧草稿，再重新验收新产物。

## 对外发布

从草稿下载 DMG 和校验文件，在下载目录运行 `shasum -a 256 --check Rill.dmg.sha256`。完成真机验收后，在草稿说明中补齐证据链接和升级限制。托管构建使用上述 Actions 审批公开。单独从本机准备的草稿由维护者在 GitHub Releases 中选择 **Publish release**。Release notes 应说明新增行为、最低系统、模型下载需求、升级限制、已知问题和安全报告入口，并链接该候选的验证记录。下载入口应指向已发布的实际产物。

同时提供与该版本一致的完整对应源码、锁定依赖及构建安装说明，在二进制下载入口清楚标注源码获取方式，并确认下载者无需私有仓库权限即可取得。如果届时源码不可公开访问，仅给出私有仓库链接不满足这个交付步骤； GitHub 自动生成的源码归档也需要核对是否包含构建所需的文件以及依赖源码的获取信息。 App 装配会原样附带 `LICENSE`、包含版权与许可声明的 `README.md`、隐私说明和第三方 notices；预检会检查实际装配结果。

首次发布前不要把 Apple Development/ad-hoc 签名的本地包描述为已公证安装包。

## 迁移与撤回

- 用户升级和卸载说明集中在 [README](../README.md#升级与卸载)，有变化时同步更新。
- 数据库迁移以候选版本的源码和测试为准；已经迁移的数据不承诺能被旧版 App
  读取。撤回下载与代码回滚不等于持久数据可以降级，Release notes 必须说明边界。
- 发现发布缺陷时先停止推荐受影响版本、明确影响范围和恢复方式，再验证替代包。
  保留原标签与校验记录，不用覆盖历史产物隐藏版本差异。
