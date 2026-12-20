# PhotosYNC 同步关系与迁移 Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 已关联的文件在 Photos 删除后继续参与判重，保留更优版本的导入能力。通过一次性工具把旧库转换成可独立使用的新库。

**Architecture:** 同一 Photos 对象可有多份来源。每份来源保存路径、版本、角色、内容和匹配依据，当前归属与最初写入身份分开。索引按目标返回判重结果。独立 Swift 工具使用新版存储和匹配接口，单独处理旧格式。

**Tech Stack:** macOS 13+、Swift、SQLite、PhotoKit、Accelerate、XCTest。

**Spec:** [同步关系与删除后的判重](../specs/2026-12-19-sync-relationships-design.md)

## Global Constraints

- 来源只读，无反向写入，无删除事件表。任何一份关联文件可见即为存在，未完整检查时不得推断缺失。
- 先按字节数与 SHA-256 匹配。单帧照片采用 0.98、长短边覆盖、像素总数、编辑状态、原件字节数。只比较直接证据。
- 实况两份资源必须匹配同一个目标。RAW 只预留角色。共享、编辑和额外资源的清理保护不变。
- 保留唯一系统写入槽、未决阻断、异步边界核验和真实回执。手动清理经系统明确成功才转移关系。
- 生产库与应用不切换。真实库快照只做本轮专项验收，禁止跟随快照路径扫描个人媒体。真实图库只允许改动本轮新建且逐个核实的合成项目。
- 测试按 [验证入口](../../testing/README.md) 运行。下文 `XCT` 代表 `xcodebuild -project PhotoSync.xcodeproj -scheme PhotoSync -configuration Debug -destination 'platform=macOS' -derivedDataPath "$PWD/work/RewriteTests" test`。

## Review Focus

1. 换父目录会使旧库的同一版本同时有回执和跳过。迁移只保留一份关系和原回执。
2. 同名视频第一次命中可能根本没有读取内容。先补齐来源哈希，改名不重导。
3. 清理 A 保留 B 后，仅 A 覆盖的新图 C 仍可导入，重建索引不能复活 A 的画面。
4. 已删除的实况目标不能复活或与另一项目的动态视频拼接。恢复同一项目后重新核对。
5. 只有 WAL 中有最新记录或存在未决操作时，工具不能漏掉数据或提交切换。

---

### Task 1: 固化外部行为

**Files:** `Tests/SyncTests/RelationshipTests.swift`、`Tests/SyncTests/LivePhotoTests.swift`、`Tests/SyncTests/RecoveryTests.swift`。

- [x] 写 `testSkippedOriginalSurvivesRemovalAndRename`、`testMissingVisualWinnerStillAllowsUpgrade` 和 `testSameNameSkipSurvivesRename`。第一次跳过后移除图库对象，重启并改名，验证 `XCTAssertEqual(fake.physicalWrites, 0)`。仅更优版本新增 1 项。
- [x] 运行 `XCT -only-testing:PhotoSyncTests/RelationshipTests`，确认旧版重导场景失败，保存日志。各任务的新行为先复现再修。
- [x] 仅在新规则改变外部结果的地方修订旧预期。剥离旧库直开与旧事件格式的测试，保留未知写入恢复和原格式迁移样本。将用例与对应行为按路径提交。

### Task 2: 新库、写入和关系转移

**Files:** `Sources/Sync/{Schema.sql,Store.swift,Relationships.swift,LibraryWriter.swift,PhotoLibrary.swift,SyncLog.swift}`、`PhotoSync.xcodeproj/project.pbxproj`、`Tests/SyncTests/{RecoveryTests,RelationshipStoreTests}.swift`。

- [x] 先测 v1/未知版本原样拒绝，成功、拒绝、未决与迟到回调的归属，确认清理后 `XCTAssertEqual(link.target, keeper)` 且原写入 ID 仍为 A。
- [x] SQLite 版本 2。以 `FileLink` 和 `Store.links() throws -> [FileLink]`、`Store.link(_ links: [FileLink], asset: Asset?) throws`、`Store.linkedAssets() throws -> [String: Asset]` 为边界。按完整路径和版本唯一。持久化有效指纹、角色和目标快照。回执和关系在同一事务结算，清理只转移已确认的项目。
- [x] 删除应用内旧表读取、旧事件解析和一次性修复接口。原修复工具及其测试隔离到旧版本环境。拒绝无关数据库、未决写入和高版本的覆盖。
- [x] 运行 `XCT -only-testing:PhotoSyncTests/RecoveryTests -only-testing:PhotoSyncTests/RelationshipStoreTests`，应全部通过。按路径提交存储变更。

### Task 3: 带目标身份的判重与两端存在性

**Files:** `Sources/Sync/{LibraryIndex,Matching,EditedOutputs,SyncRound,SourceScan,SourceAnalyzer,Relationships}.swift`、`Tests/SyncTests/{RelationshipTests,ExactContentTests}.swift`。

- [x] 增加 A 与 B 清理前后、间接相似、同路径换版、多个副本及局部扫描的测试。确认仅 A 覆盖的 C 在直接删除 A 后新增 0，清理 A 转给 B 后新增 1。
- [x] 精确、编辑、视觉和同名匹配返回目标 ID 及依据。索引复用原有批量计算，按有效的直接目标择优。对缺失目标恢复代表画面，对已转移文件仅保留精确别名。对首次同名命中补算完整来源哈希并复核版本。
- [x] 用本轮来源观察和完整的图库清单推导 `present / missing / unknown`，不落删除标志。未扫描、掉线或校验失败不得当成缺失。
- [x] 运行 `XCT -only-testing:PhotoSyncTests/RelationshipTests -only-testing:PhotoSyncTests/ExactContentTests -only-testing:PhotoSyncTests/ScaleTests`，验证新增、跳过、清理范围与增量读取，提交匹配变更。

### Task 4: 实况与编辑输出

**Files:** `Sources/Sync/{LivePhoto,LivePhotoVerification,EditedOutputs}.swift`、`Tests/SyncTests/LivePhotoTests.swift`。

- [x] 复现实况精确跳过后改扫父目录重导、编辑实况目标被移除和新来源出现更优配对。确认读不到成员或配对冲突时不会错误登记。
- [x] 让精确、编辑、复用和补齐路径传递实际目标，一组只提交一次关系。用目标与当前清单替代持久删除标记。完整实况与半份资源分开核实，不用历史对象提供真实资源。
- [x] 运行 `XCT -only-testing:PhotoSyncTests/LivePhotoTests -only-testing:PhotoSyncTests/CleanupTests`，确认恢复、清理保护和不重复写入，提交实况变更。

### Task 5: 独立迁移工具与合成验收

**Files:** `Tools/Migrate/{Core,Main.swift,migrate.command,README.md}`、`Tests/SyncTests/MigrationTests.swift` 及测试目标成员。

- [x] 合成旧库覆盖同版本多来源、缺失目标、原件/编辑/视觉、旧配对、仅同名、失去目标、拒绝记录及 WAL。预期 `XCTAssertEqual(report.unresolved, 0)` 才可切换，已逐项放弃的旧跳过单列。未决请求和未知版本失败。
- [x] 独立入口 `migrate.command preview --source <旧库> --output <新库>` 生成候选库和本地报告。复用新版关系和直接匹配规则。独立的 `apply` 阶段再核验源、候选与备份，独占执行，支持中断恢复。预演无媒体写入，不覆盖已有输出。
- [x] 运行 `XCT -only-testing:PhotoSyncTests/MigrationTests`，使用合成文件验证工具的预演、拒绝和切换。成功后新库独立重开。按路径提交工具、说明和测试。

### Task 6: 真实快照与真实 Photos 分开验收

**Files:** 更新 `README.md`、`docs/{README,live-photo,product-requirements,testing/README}.md`、`CHANGELOG.md`。私有证据只存于 `work/`。

- [x] 对最终改动做独立评审和完整 `XCT`，要求 0 失败、0 跳过。验证 macOS Release 编译及模型、数据库资源。
- [x] 用 SQLite 在线备份 API 只读取得当前数据库一致快照，在独立目录检验完整性并记录摘要。只对副本运行迁移预演，禁用真实媒体读取。复核回执、去重路径版本、跳过归属、无法还原、未决与需补核项目，检查输入副本未变。必要的实盘核验列为未完成，不推测。
- [x] 用同版源码、全新标记和隔离数据库在真实系统图库验证照片、视频、实况、编辑输出、已跳过项目删除后重扫、改名与择优。通过测试回执、资源角色、原件哈希和保护状态限制清场。仅移除本轮创建的项目，逐 ID 复查无残留，不清空最近删除。
- [x] 将现行规则合入主题文档，校验链接和 `git diff --check`，提交并分开报告两类真实验收。不得切换生产数据、安装、合并或发布。
