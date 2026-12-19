# 已修缺陷与回归属性

截至 `94c08b4d`，主线有 48 个 `fix` 提交。另核对了 174 个已合入 PR 的原始提交，其中有 153 个去重的修复标题，包含同步修复和后来退役的实现。同一行为只列一次。
按测试名可定位可执行断言。有限状态穷举全部组合，数值和文本生成器覆盖所列边界，异步测试用事件或可控的完成顺序观察结果。

| 修复 | 可证伪的性质 | 测试入口 |
| --- | --- | --- |
| #176 | 剪贴板归档超预算时，纯文本逐块独立解码后逐码元还原；原剪贴板字节和变更计数都保持，富内容投递失败 | `testKeyboardChunksRoundTripAtEveryScalarBoundary`、`testFocusedApplicationOutputTypesTextWithoutReplacingUnpreservableClipboard` |
| #177 | 持久化重建、授权对象插入顺序和容量变化均保留同一用途的授权；用途变更使旧授权失效 | `testRememberedCloudAuthorizationSurvivesVocabularySetReconstruction` |
| #172 | 已 checkpoint 的 WAL 库在绑定、未绑定和错误密钥下均可只读判别，探测前后主库字节和 sidecar 状态一致 | `testColdStartInspectsCheckpointedWALDatabaseWithoutCreatingLiveSidecars` |
| #111 | 输入到期以原始输入时间为准，跨慢识别、去重和重启；已知与已确认的范围恰好覆盖全部要求时才可确认纠错 | `inputTimeSurvivesSlowRecognitionDeduplicationAndRestart`、`testCorrectionsRequireExactlyTheMissingScopeConfirmations` |
| #106 | 长文档取样窗口有序、唯一且覆盖首尾；在原文和 JSON 编码预算下重采样仍能找到中段 | `testDocumentWindowPlanSamplesTheEntireDocumentWithoutDuplicates`、`testHeadCenterAndTailRemainSearchableAfterRawAndJSONSampling` |
| #104 | 完整坐标任意重排得到相同报告。用重复观测替换另一行时，质量和耗时样本数都恰好减少二，两个报告均标记为不完整 | `test_only_complete_coordinates_can_be_scored_in_any_order` |
| #102 | 工作流和模型的组合决定传输与本地超时预算，超时后返回的响应不能完成旧请求 | `transportBudgetFollowsWorkflowWhileDeepSeekParametersStayIndependent`、`localDeadlineUsesTheSameEligibility`、`cancelledLateResponsesRetainOwnerSlotsAndCannotCompleteCleanup` |
| #101、#55 | 合法格式化保留数量与单位，改数或交换数量被拒；请求句中的动作和对象原样进入清理请求 | `formattingPreservesEachQuantityAndChangingEitherValueIsRejected`、`testRewriteTaskUsesRewriteContract` |
| #56 | 改变短音频时长不丢弃有内容的识别；空串和纯空白转写不触发历史、转换或投递 | `testShortAudioWithContentIsRecognizedRegardlessOfDuration`、`testWhitespaceOnlyVoiceInputIsDiscardedWithoutHistoryTransformOrDelivery` |
| #4、`d688b418` | 缓存请求限于上限，非法值采用默认值；重启后模型同时启用且有下载记录才就绪 | `testCacheLimitHonorsEveryRequestUpToTheWorkerCap`、`testRelaunchRequiresBothEnabledModelAndItsDownloadRecord` |
| #132、#51 | 每种录音触发方式都在采集前播放开始音、停采后播放结束音；已经失效的令牌不能再播放 | `cuesFollowCaptureBoundaries`、`invalidatedTokensCannotPlayLaterCues` |
| #75、`5dc550b8` | 松键进入补录，重按复用同一录音；旧计时器或延迟启动完成不能停止新录音或遗留采集 | `releaseKeepsInputOpenUntilGracePeriodEnds`、`repressContinuesSameCaptureAndNextReleaseGetsNewGracePeriod`、`lateStartupCompletionCleansCaptureAcrossCancellation` |
| `60db7fa9` | 授权后取消只删除运行时拥有的音频；调用方文件保留，取消不产生投递 | `testCancellationAfterAuthorizationClaimCleansUnresolvedCapture` |
| `9c9e2f28` | 后续累计假设不能重新引入已去重的词；后台队列变化不能打开第二个浮窗 | `testLaterCumulativeHypothesesNeverReintroduceRemovedWordOverlap`、`testAudioProcessingQueueDoesNotOpenASecondOverlayWithoutActiveCapture` |
| `2faa54ce` | Fn 同一状态的重复事件不重复启动或停止，三个键码遵守相同的边沿规则；下载到加载的显示进度单调 | `testFnEdgesAreBalancedAcrossRepeatedFlagEventsAndKeyCodeVariants`、`testPreparationProgressIsMonotonicAcrossDownloadAndLoading` |
| #92、#158 | 重装按键监听器失败时等待可观测诊断再验证权限状态；内存编辑的保存、删除与关闭各等待自己的条件 | `testOwnerReportsTapFailureFromItsOwnTypedStream`、`shutdownFlushesAcceptedEditsAndRejectsNewOnes`、`revokedConfigurationCannotBeReauthorizedByAnOlderEdit` |
| #61、#88 | 输入源父项和模式均启用才可选；安装成功或失败留下重复的锁描述符时都允许下次安装 | `selectionRequiresBothParentAndModeEnabled`、`installationReleasesADuplicatedLockDescriptor` |
| #130、#156 | 字母、系统提供的大小写以及 Shift/Caps Lock 的组合决定按键；候选列表无论滚动到哪行都恰有一项选中且可见 | `englishLettersReflectShiftAndCapsLock`、`oversizedCandidatesScrollAndKeepTheSelectedRowVisible` |
| #118、#133、#174、#195 | 各输入源配置都引用实际打包、可随内容失效的模板图标；每个分辨率的图像保留单色模板、透明边界与镂空 | `test_each_input_source_icon_reference_tracks_the_asset_bytes`、`everyBadgeResolutionUsesAMonochromeMaskWithACutout` |
| #57、#150 | 焦点离开后面板关闭，重新获得焦点可取消关闭；sheet 拥有首个 Esc，比较只在对应会话的 sheet 退出后重新出现 | `testAutoHideAndEscapeRespectPanelOwnership`、`testDesktopRegainingFocusCancelsPendingDismissal`、`RecordPanelComparisonReturnTests` |
| #152、#157 | 两种语言下即使两个搜索来源都失败仍可见并可清空查询；重复复制有可见反馈并恢复可用，原生搜索框随占位符更新读屏标签及系统字体；选中标题在浅色和深色下保持文字对比 | `testDesktopEmptySearchKeepsRecoveryVisibleWithBothSourcesUnavailable`、`testDesktopCopyFeedbackReturnsToTheReadyStateInEveryLanguage`、`testRecordSearchFieldTracksTheDisplayedPlaceholderAndSystemFont`、`testSearchResultTitleKeepsItsTextContrastWhenSelectionChanges` |
| #60、`4cd6d414`、`c068ac48` | 紧凑字幕在倒计时前后保留完整 Esc 和操作；展开状态只属于显示过文本的运行；非直接投递完成后恢复原文字和选区 | `testDesktopCompactOverlayKeepsEscapeAndNearLimitActionVisible`、`expansionIsLatchedOnlyForTheRunThatDisplayedText`、`testFinishingNonDirectRunRestoresSelectedTextAndSelection` |
| #53、#54 | 成功、失败和旧历史记录的深链以及不同设置分区，都将第一响应者限制在标题上 | `testDeepLinkFocusStaysWithinTheRunHeader`、`testSettingsNavigationFocusStaysWithinDisclosureHeader` |
| #31、#32 | 各语言的容量告警指向配置上限；Jev 搜索结果可以到达对应设置 | `testBothHistoryWarningsNameTheConfiguredLimitInEveryLanguage`、`testJevItemsAreDiscoverableAndRouteToTheirSettingsPaneInEveryLanguage` |
| #196 | 所有受版本控制的 TOML 输入经过 lint，仅生成的 uv 锁文件豁免格式化 | `test_generated_toml_is_linted_and_only_authored_toml_is_formatted` |
| #167、#117、`2200a2f5` | 两种 SwiftPM 配置的原生依赖精确匹配实际锁文件，禁用不兼容适配器，项目目标自行将警告视为错误 | `test_profiles_keep_native_pins_and_warnings_scoped_to_owned_targets`、`test_every_release_cache_mode_uses_the_resource_compiling_build_engine` |
| `f05d9589`、`bb38ce3a`、#88 | 发布构建在 CI 与各缓存模式下使用能编译资源的引擎；共享 AppKit 状态串行，桌面测试须显式启用 | `test_every_release_cache_mode_uses_the_resource_compiling_build_engine`、`test_test_lanes_isolate_native_state_and_require_opt_in_for_desktop` |
| #18、`2128ea5a` | 发布声明覆盖锁定依赖及嵌套 JSON 授权；不同 locale 下均按 Git 的实际索引标志判断发布资格 | `test_release_notices_cover_locked_packages_and_bundled_json_license`、`run_release_index_flags_case` |

## Squash 中的修复与未标记的回归

| 来源 | 现行性质与入口 |
| --- | --- |
| #2、#17、#29 | 取消、目标改变和剪贴板预留失败遵守各自所有权。`draftTargetRejectsDriftButCanVerifyItsOwnInsertion`、`capturesHistoryWhenBufferReservationFails`、`inputFailureWaitsForTextOutputAndDoesNotReopenAfterShutdown`、`testEventTapRecoverySecondSampleClearsFunctionLatchReleasedWhileTapWasDisabled`。 |
| #49、#73、#77、#83、#84 | 搜索独占焦点，返回途径决定焦点归属。筛选对每种记录和内容类型都保留选择，移除筛选恢复详情。`testBackShortcutLeavesSettingsOnlyWhileGlobalSearchIsClosed`、`testLeavingSettingsThroughATypedRecordDoesNotClaimSidebar`、`testFilteredSelectionHidesInspectorAndReturnsWhenFilterClears`、`testSearchResultTitleKeepsItsTextContrastWhenSelectionChanges`。旧胶囊的悬停和拖动随常驻胶囊退役。 |
| #58、#100、#112、#147 | 设置读取、保存、失败重试和关闭按状态归属生效。重复失败后纠错规则只落盘一次，重开仍能读回同一条规则。非法音频恢复设置默认关闭、保留原值并公开告警。`testUserSettingsMutationsDuringInitialReadWinPerKeyOverStaleSnapshot`、`testShutdownRetriesFailedPrivacySnapshotAfterClosingMutationAdmission`、`testDuplicateRegistrationsFailWithoutSelectingAProvider`、`editsCannotChangeProtectedOrClosingVocabulary`、`blankSelectionsRemainEditableAfterReload`、`testCorrectionRuleWriteFailureIsRetryableWithoutDuplicatingTheRule`、`testInvalidFailedAudioRecoverySettingStaysOffAndReportsWarning`、`testReceiptReadFailureShowsRecoverableStateWithoutLeakingRepositoryError`。 |
| #63、#68、#76、#86、#105、#123、#124 | 目录键在各语言有可显示的翻译，换行不泄漏转义符；记录工作区根据宽度和选择决定可见面板；独立浮窗落在当前屏幕内。`testSurfaceTableCoversEveryKeyWithoutLiteralEscapes`、`testReusedPanelTitleFollowsInterfaceLanguage`、`testSplitThresholdAndSelectionDetermineTheVisiblePanesAtEveryWidth`、`panelOpensCenteredInsideTheCurrentScreen`。 |
| #96、#107、#108、#111 | 事务取消保留原密文且可重试；到期自动更新界面不写回；文件和目录的诊断有各自的操作；订阅能跨失败恢复。`testCancellationInsideGRDBQueueRollsBackScreenSummaryBeforeCommit`、`testOpenManagementUpdatesAtExpiryWithoutRefreshingOrWritingMemories`、`testDesktopCompactListExposesCompleteDiagnosticsAndDistinctLocationActions`、`bufferSubscriptionSurvivesFailedExpiryAndReceivesRecovery`。 |
| #126、#173、#203、#204 | 快捷指令拒绝未获准的运行；输入法未处理的按键保留选区，候选位置随当前组合；Rime 升级失败可重试并复用成功的索引；候选通知尚未送达就选择也只完成对应请求。`testWorkflowIntentRejectsBusyAndLoadingAdmission`、`testVoiceIntentRejectsMissingWorkflowAndApplicationShutdown`、`unhandledEventsPreserveSelectedDocumentText`、`missingCaretKeepsOnlyTheCurrentCompositionAnchor`、打包检查 `check_bundle`、`testAcceptsSelectionWhileRequestDeliveryIsBlocked`。 |
| #10、#14、#59、#65、#71、#87、#126、#163、#165、#171 | 资源下载初始和重定向均要求 HTTPS；编译失败保留可重用产物；源文件或编译器改变使凭据失效；测试元数据不能成为发布输入。`test_benchmark_downloads_require_https_for_the_initial_url_and_redirects`、`test_stale_cache_retries_once_but_compile_error_does_not`、`test_metal_remount_reuses_outputs_but_compiler_changes_invalidate_them`、`run_release_source_revalidation_case`、`test_receipt_preserves_products_and_rejects_changed_inputs`、`test_ci_and_explicit_cache_opt_out_build_without_cached_manifests`。 |
| #81、#90、#129、#146、#163、#165 | Python 脚本入口声明解释器及依赖；文档索引只列导航中的正文；覆盖率对单个和多个测试包都收集所有可执行文件并恢复完整锁文件，无测试包时失败。`test_each_script_entry_point_retains_its_executable_mode_and_uv_metadata`、`test_llms_index_lists_only_navigable_pages_and_excludes_notices`、`test_coverage_restores_the_lock_and_combines_every_test_binary`。格式、脚本可执行位和模块边界同时由仓库现有静态检查验证。 |

已移除的 ImgBot 回调、旧 PR 模板读取器、旧版 gitleaks 安装脚本和旧胶囊没有现行调用入口。
Swift 6.3 的绑定隔离、默认闭包与已移除 SDK 接口（#58、#69、#125、#127），以及 #137 的提交格式升级，由当前构建和 ZenDev 规则验证；复现历史编译故障需要当时的工具链。

物理 Fn 与麦克风、跨应用实际输入、系统输入源菜单与 VoiceOver 朗读、辅助功能材质和真实 MLX 内存峰值需要各自的系统环境。测试分别观察对应的事件、投递结果、可访问性树、资源或配置。历史 SDK 的编译器错误由当前完整构建守护。
