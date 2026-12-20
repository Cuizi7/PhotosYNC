# PhotosYNC 0.5.7 图库变化处理实施计划

以 [0.5.7 设计](../specs/2026-12-20-library-changes-design.md) 为准。内联执行，先按外部行为复现，再重构、独立评审并验收。Swift、PhotoKit、SQLite v2、XCTest。目标是让正常图库变化安静收敛，同时保留真实错误和安全边界。

## Global Constraints

只修改图库索引、依赖索引的同步判断、进度和迁移准入。不改变数据库结构、原件优先、画面阈值、来源只读、回执保留、用户发起清理和提交后结算。无可靠版本时保留变更保护。分支从 `7afd36a` 起，构建和验收用同一份产品代码。

## Review Focus

- 原件已算出、编辑版换版，不能把旧的局部结果当成匹配。
- 未知大小的项目消失不影响无关文件。
- 历史关系指向途中消失的对象，不能误记删除或补回原件。
- 视频快速路径及编辑输出失效不能转成来源故障或放行重复写入。
- 暂缓不能因问题列表为空或被截断就通过迁移。

### Task 1: 逐个版本建立图库索引

**涉及** `Sources/Sync/LibraryIndex.swift`、单项分析代码、`Progress.swift`、`SyncLog.swift`、`SyncRound.swift`、`Tests/SyncTests/LibraryChangeTests.swift`、`FakeLibrary.swift`。

- [x] 用模拟图库写 `testMissingSixAndRevisedOne`，断言 `XCTAssertEqual(result.checked, 7)`、`XCTAssertEqual(result.retryCount, 0)`、`XCTAssertTrue(result.issues.isEmpty)`。核对稳定新版可匹配、未知长度不挡其他输入、真实错误保留、清单中途消失的已关联对象状态为 `.unknown`。
- [x] 用 `xcodebuild -project PhotoSync.xcodeproj -scheme PhotoSync -destination 'platform=macOS' -derivedDataPath work/RewriteTests -only-testing:PhotoSyncTests/LibraryChangeTests test` 确认旧实现失败。
- [x] 让 `LibraryIndex.refresh(_:report:)` 按对象收集结果，再同步发布。用 `AssetState` 和 `StaleAsset` 处理变更，最多刷新一次。同版本局部成功可以复用。用 `presence(of: String) -> RelationshipPresence.State` 查询存在性，向本轮结果提供独立的变化统计。
- [x] 重跑以上用例和 `IndexTests`、`RelationshipTests`、`ScaleTests`，检查热缓存不额外读取、关联不丢、十万条清单可用。提交索引与测试。

### Task 2: 判重、实况、按需读取与迁移边界

**涉及** `LibraryIndex`、`Matching`、`SyncRound`、`LivePhoto`、`EditedOutputs`、`Tools/Migrate/Core/Inspection.swift`、相关测试。

- [x] 编写连续变化和视频按需失效的测试，断言 `XCTAssertEqual(result.targets, 0)`、`XCTAssertEqual(result.phase, .partial)`、`XCTAssertTrue(result.issues.isEmpty)`。稳定替代候选仍可跳过。增加独立的迁移测试，断言 `XCTAssertFalse(report.ready)`。
- [x] 用上一任务命令追加 `-only-testing:PhotoSyncTests/MigrationFileTests`，确认未覆盖的决策失败。
- [x] 以单个 ID 的可用性约束现有精确、视觉、编辑、同名和配对查询。使用已失效的直接证据时只暂缓。让 `RoundResult` 的变化状态独立于错误数，迁移完整核对拒绝未解决的变化。保留手动提交严格复核。
- [x] 重跑针对性用例，并运行 `ExactContentTests`、`LivePhotoTests`、`CleanupTests`、`RecoveryTests`。提交实现和回归测试。

### Task 3: 集成验收与本地 0.5.7

- [x] 审查整个变更范围，使用独立测试执行 `xcodebuild -project PhotoSync.xcodeproj -scheme PhotoSync -destination 'platform=macOS' -derivedDataPath work/RewriteTests test`，零失败零跳过。按评审结果回归。
- [x] 在隔离目录以新生成、有唯一标识的素材、独立 v2 库与本批 PhotoKit ID 做真实验收。核对变更、精确、编辑、实况、重启、历史跳过和更优版本。只清理逐项核实的本批 ID，确认无残留和未知请求。
- [x] 验收通过后更新版本和说明到 0.5.7 build 43。

## 本地打包验收

版本提交后从干净工作区执行 `scripts/package-release.sh`。验收 `shasum -a 256 -c SHA256SUMS`、镜像内签名、双架构、v2 资源与来源提交一致性。仅生成本地安装包。
