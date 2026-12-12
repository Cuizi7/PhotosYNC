# PhotosYNC Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 重写 macOS 菜单栏同步工具，让用户能看见首次索引进度，稳定地导入多来源媒体，并安全补齐 Live Photo。

**Architecture:** 每次只运行一轮，按图库更新、来源同步、补齐与清理的顺序执行。不同来源可以并行读取，所有图库写入都经同一个对象串行提交。SQLite 记录已知结果和唯一未确认操作，下轮重新计算剩余工作。

**Tech Stack:** Swift、SwiftUI、AppKit、PhotoKit、AVFoundation、ImageIO、Core ML、Accelerate、SQLite、XCTest。

**Spec:** [PhotosYNC 重写设计](../specs/2026-12-12-photosync-redesign-design.md)

## Global Constraints

- **状态**　待用户审阅。以下均为未来步骤。审阅前不执行清理、不改产品代码、不启动 App。
- 目标 macOS 13 及以上。一个应用进程。用系统框架和随包 SSCD Large FP16，不在运行时下载模型。
- 独立数据目录，首次为空。旧版 `~/Library/Application Support/PhotoSync/` 不读、不改、不迁移。测试不用真实图库、生产数据库或其副本。
- 来源严格只读。不跟随符号链接，不自动挂载、存凭据、转码或暂存来源原片。排除 RAW、PSD、旁车、隐藏项和包。普通同步只新增。
- 一次只有一个实际 Photos 写入。结果未知时阻断全部新写入。新旧原件一致、目标完整且无受保护内容，才可定向删除被替代旧项。
- 启动、继续、手动和每 30 分钟触发。界面显示首次索引进度。视觉处理默认 2 GiB，可选 512 MiB、1、2、4、8 GiB。
- **待随计划确认**　首次启用来源前只建索引，此后允许纯图库收尾。已有原生 Live Photo 身份未知时延后无法排除冲突的新配对。对应任务 5、6、8，不将建议当作真实图库操作授权。

## Review Focus

1. 同一文件在系统路径别名或重加来源后被当成新文件。沿用成功历史，拒绝经符号链接越界。任务 2、3。
2. Photos 已提交但本地回调或 SQLite 写入丢失。重启不能重发，删除结果不明时也不能解锁。任务 3。
3. 编辑版失败、配对成功，或反过来。只重试失败的部分，不覆盖旧成功版本或反复读取健康原件。任务 4。
4. 验证之后、真正提交删除之前发生编辑、外删或暂停。只能保留或重新核验，不能扩大删除范围。任务 5、7。
5. NAS 挂起且另一个来源持续有新文件。健康来源能提交，迟到结果不能使停用来源恢复，空闲不轮询。任务 6、8。

---

## 工作范围与执行方法

先用 1–3 验证文件、媒体和持久化。4–6 用模拟图库跑通整轮。7–9 接入系统、控制器和界面。每一步都能用非宿主 XCTest 验证。

| 目录 | 职责 |
| --- | --- |
| `Sources/Sync/` | 媒体分析、目录读取、记录、判重、配对、一轮同步和控制器 |
| `Sources/Mac/` | PhotoKit 接入、登录项、菜单与设置，只有应用入口负责组装真实依赖 |
| `Tests/SyncTests/` | 非宿主 XCTest、临时目录、模拟图库和可控时钟 |
| `Sources/PhotoSyncCore/Resources/AdvancedDedup/` | 原位保留模型与许可，沿用已有 Git LFS 路径 |
| `Tests/Fixtures/`、`Design/Icons/`、`docs/research/` | 已授权样本、图标、机器输入和来源记录。测试图片不打进 App |

下文文件名以表中目录为基准。跨对象传值，仅对外部依赖使用协议。应用与测试直接编译共享源码，测试目标排除应用入口。避免另建框架、服务或常驻工作队列。

**首轮测量参数**　每个来源最多 1 个在读目录，全局最多 4 个来源读取。单次解码、推理和图库写入各限 1 个。来源读取连续 30 秒无响应或图库资源下载 10 分钟无响应时停止等待，底层未结束前仍计入占用。测试用虚拟时间触发。临时原件总量先按 512 MiB 测，超限保留旧项并报告，不能当作原件相同。以上是起测值，按实测调整。写入串行和未确认阻断不随性能调优改变。

**验证命令**　在仓库根目录的同一个 zsh 会话定义以下函数。每个测试步骤的 Swift 片段是对应 XCTest 方法的关键断言，输入由该步骤指定的临时素材或模拟图库准备。

```sh
run_photosync_tests() {
  xcodebuild -project PhotoSync.xcodeproj -scheme PhotoSync \
    -configuration Debug -destination 'platform=macOS' \
    -derivedDataPath "$PWD/work/RewriteTests" test "$@"
}
```

每项先补最小可编译接口，写测试，确认预期的行为断言失败。编译错误、测试未被发现、缺少权重或环境失败都不能当作有效失败。实现后同一命令须通过且执行数量大于零。提交时只暂存该任务文件，执行 `git diff --cached --check` 并核对 `git diff --cached --stat`。任何任务都不合并、推送、安装或发布。

### Task 1 · 从清空后的代码库验证媒体分析

**文件**　重建 `PhotoSync.xcodeproj/project.pbxproj`、`PhotoSync.xcodeproj/xcshareddata/xcschemes/PhotoSync.xcscheme`。在 `Sources/Sync/` 新建 `Media.swift`、`VisualEncoder.swift`、`Matching.swift`。测试用 `MediaTests.swift`。

**接口**　输入原文件 URL。输出 `Media.inspect(_ url: URL, kind: MediaKind, native: Bool) async throws -> MediaInfo`、`VisualEncoder.encode(_ url: URL, budget: Int, previous: Fingerprint?) async throws -> Fingerprint?`、`Matching.covers(_ candidate: Fingerprint, source: Fingerprint) -> Bool` 和 `Matching.sameVideo(_ a: MediaInfo, _ b: MediaInfo) -> Bool`。

- [ ] 核对 `git status --short`、`git diff --cached` 和 `git ls-files --others --exclude-standard`。逐项区分旧版、此前中断的草稿和后续用户改动。只把确认属于旧草稿的 `Config/`、`Sources/Engine/`、`Tests/Specs/` 与工程草稿移到唯一的 `work/` 子目录，保留可找回的副本。已有旧源码、工程、脚本和测试实现的删除只核对一次，不重复清空。干净检出则按同一保留清单先清旧实现。保留 Git、AGENTS、本文与 spec、配置忽略规则、授权素材及机器输入。核对权重 SHA-256 与 Git LFS 指针一致，禁止整体暂存工作树。
- [ ] 单独提交清理结果 `git commit -m "chore: retire previous implementation and retain licensed inputs"`。确认无旧产品 Swift、旧测试或先前草稿进入新目标，再新建工程。共享 scheme 的 Test 动作只构建非宿主 `PhotoSyncTests`，不运行应用。
- [ ] 写 `testFrozenPairs`、`testRealModelDecisions`、`testVideoEvidence`。按 [active-suite.json](../../../Tests/Fixtures/AdvancedDedup/active-suite.json) 的 `kept_case_ids` 选择 [expected-results.json](../../../Tests/Fixtures/AdvancedDedup/expected-results.json) 中的 33 例、42 张图，逐例调用产品判重。预期 11 例跳过、22 例导入。用[自制素材](../../../Tests/Fixtures/LivePhotoPortable/manifest.json) 验证照片、带音轨 MOV、缺时间样本、损坏文件及 9.999、10、10.001 秒边界。相同文件名下，时间差 1 秒或完整设备冲突应判不同，字段缺失不能排除。

```swift
XCTAssertEqual(still.liveID, "11111111-2222-3333-4444-555555555555")
XCTAssertEqual(motion.liveID, still.liveID)
XCTAssertTrue(motion.hasAudio)
XCTAssertNil(missingTime.liveID)
XCTAssertEqual(cases.count, 33)
XCTAssertEqual(actualContentResult, expectedContentResult, caseID)
XCTAssertEqual(actualAction, expectedAction, caseID)
XCTAssertTrue(Matching.covers(rotatedAt098, source: source))
XCTAssertFalse(Matching.covers(shortByOnePixel, source: source))
```

- [ ] 运行 `run_photosync_tests -only-testing:PhotoSyncTests/MediaTests`，确认身份、分数边界和尺寸判断失败。
- [ ] 实现 `MediaInfo` 的媒体类型、精确配对标识、音轨、可靠秒值和完整设备信息。静态图读 Apple Maker Note，MOV 要求非空内容标识和实际静态帧时间样本。只有时长明确大于 10 秒且非原生、没有已知身份的普通视频才省略识别。视频先按含扩展名且大小写一致的原名查候选，再用可靠时间或完整设备信息排除冲突。
- [ ] 实现来源与图库共用的 ImageIO 方向校正、sRGB 全幅缩放和模型推理。按 [模型配置](../../../Sources/PhotoSyncCore/Resources/AdvancedDedup/profile.json) 生成 320 × 320 输入、1,024 维归一化向量和输入摘要。短边、长边由同一候选覆盖且点积 ≥ 0.98 才跳过。可读但不可比较返回 nil，损坏、超预算和模型不可用分别报告。
- [ ] 重跑 MediaTests，逐例核对内容标签与导入动作，无跳过。
- [ ] 提交 `git commit -m "feat: inspect original media and compare visual content"`。

### Task 2 · 只读目录和稳定的文件身份

**文件**　`Sources/Sync/SourceFolder.swift`、`Tests/SyncTests/SourceFolderTests.swift`、`Tests/SyncTests/FixtureDirectory.swift`。

**接口**　消费 `MediaKind`。提供 `SourceFolder.list(_ folder: URL) async throws -> DirectoryPage`、`SourceFile.validate() throws`。每页仅包含直属候选、子目录和逐项问题。文件携带来源 ID、相对路径、原 URL、大小、修改时间和媒体类型。

- [ ] 写 `testReadOnlyTree` 和 `testVersionChange`。临时树含 HEIC、MOV、隐藏项、包、RAW、PSD、旁车、指向树外的链接和一个无权限子目录。用可控读取错误模拟权限失败。比较操作前后文件清单、大小、修改时间和内容。覆盖系统别名、祖先链接和名称前缀相同的相邻目录。

```swift
XCTAssertEqual(page.files.map(\.name).sorted(), ["a.HEIC", "b.MOV"])
XCTAssertEqual(after, before)
XCTAssertEqual(alias.fileKey, original.fileKey)
XCTAssertThrowsError(try changedFile.validate())
```

- [ ] 运行 `run_photosync_tests -only-testing:PhotoSyncTests/SourceFolderTests`，确认越界和错误分类断言失败。
- [ ] 逐级检查根与子项，统一已经核实的系统路径别名，禁止用户符号链接。按路径分量判断重叠。枚举离开主线程，不创建来源缓存。文件解析与版本检查失败只返回相应问题。
- [ ] 重跑 SourceFolderTests，确认实际文件未变化。
- [ ] 提交 `git commit -m "feat: enumerate read-only folders with stable file identities"`。

### Task 3 · 唯一写入入口与可恢复记录

**文件**　`Sources/Sync/` 下的 `Store.swift`、`Schema.sql`、`PhotoLibrary.swift`、`LibraryWriter.swift`。测试用 `FakeLibrary.swift`、`RecoveryTests.swift`。

**接口**　消费任务 1–2 的文件和媒体值。定义 `Asset`、`Resource`、`Change`、`Outcome` 与外部边界 `PhotoLibrary`。提供 `Store.init(at: URL) throws`、`LibraryWriter.submit(_ change: Change, allowed: @escaping () -> Bool) async throws -> Outcome`、`LibraryWriter.reconcile(_ assets: [Asset]) throws -> Bool`。其他业务对象不能直接提交系统变更。

- [ ] 写 `testNewStoreAndReaddedSource`、`testLostCompletion`、`testSingleWriter`。在临时数据库旁放不可读的旧库哨兵。模拟创建前中断、占位 ID 已保存、明确拒绝、已成功但 SQLite 短暂锁住和删除回调丢失。关闭后重新打开数据库，包含独立进程中断用例。另测未知高版本拒绝打开、两个实例竞争、停用重加与外删后的历史。

```swift
XCTAssertFalse(try reopened.reconcile([]))
XCTAssertEqual(fake.physicalWrites, 1)
XCTAssertEqual(fake.maximumConcurrentWrites, 1)
XCTAssertTrue(try reopened.reconcile([matchingCreatedAsset]))
XCTAssertFalse(try interruptedDelete.reconcile([]))
XCTAssertEqual(readded.id, original.id)
```

- [ ] 运行 `run_photosync_tests -only-testing:PhotoSyncTests/RecoveryTests`，确认重启重发或未保留成功的断言失败。
- [ ] 新数据根建议为 `~/Library/Application Support/PhotosYNC-v2/`，测试始终注入临时根。设置也独立。SQLite v1 用 `sources(id, path UNIQUE, enabled, removed)`、`files(sourceID, relativePath, stamp, skipReason, successID, successStamp)`、`analysis(key, representation, kind, revision, rule, payload)`、`pairs(identity, target, members, status)`、`pending(slot, operation, placeholder)`。文件按前两列唯一，分析按前三列唯一，写入槽只允许 1。跳过原因不覆盖成功字段。同步维护建库与升级入口，比较空库两种建表结果。拒绝高版本，不读取旧库。
- [ ] `PhotoLibrary` 提供 `catalog() async throws -> [Asset]`、`lookup(_ id: String) async throws -> Asset?`、`resource(_ asset: Asset, part: Part) async throws -> Resource`、`playable(_ asset: Asset) async throws -> Bool`、`perform(_ change: Change, allowed: @escaping () -> Bool, bind: @escaping (String) throws -> Void) async -> Outcome`。模拟实现能挂起、返回失败和注入外部变化，业务规则只放产品侧。
- [ ] 先事务登记唯一操作，释放事务后提交并绑定占位 ID。系统成功后同一事务写入成功、待验证目标并结清请求。明确拒绝可重试，未知保留原操作并阻止新写入。同一图库查到预期创建目标才补记成功。删除不能靠目标缺席结清。阻止第二进程或 actor 重入绕过在途操作。
- [ ] 重跑 RecoveryTests，核对每个中断点的物理请求数及落库结果。
- [ ] 提交 `git commit -m "feat: serialize Photos writes and recover confirmed results"`。

### Task 4 · 先建立图库索引，变化时只更新受影响的资产

**文件**　`Sources/Sync/LibraryIndex.swift`、`Sources/Sync/Progress.swift`、`Tests/SyncTests/IndexTests.swift`、`Tests/SyncTests/ScaleTests.swift`。

**接口**　注入 `Store`、`PhotoLibrary`、`VisualEncoder`。提供 `LibraryIndex.refresh(_ assets: [Asset], report: (ProgressSnapshot) -> Void) async throws`、`duplicates(_ inputs: [Candidate]) -> [Bool]`、`members(of identity: String) -> [Asset]`、`include(_ asset: Asset, analysis: Analysis)`。`ProgressSnapshot` 是界面唯一的进度输入。

- [ ] 写 `testOneReadTwoResults`、`testResumeIndex`、`testFailedEditKeepsOriginal`、`testIncompleteCatalog`。模拟首轮一张未编辑照片、一次中断和一张原件成功但编辑版失败的照片。重启后只补失败项。验证修改日期缺失不能命中，变更后输入摘要相同可免推理。权限中断不撤下旧记录，模型整体失效不能算作单项跳过。

```swift
XCTAssertEqual(fake.originalReads["still"], 1)
XCTAssertEqual(first.checked, 2)
XCTAssertEqual(first.retryCount, 1)
XCTAssertEqual(retry.readParts, [.edit])
XCTAssertEqual(unchanged.inferenceCount, 0)
XCTAssertEqual(changed.reanalyzedIDs, ["changed"])
```

- [ ] 运行 `run_photosync_tests -only-testing:PhotoSyncTests/IndexTests`，确认重复读取、计数和错误复用断言失败。
- [ ] 定义 `Analysis` 保存各项成功版本及结果，`Candidate` 绑定文件、原名、媒体信息和可选指纹。按图库、资产 ID、原始或编辑版、成功修改时间和分析规则版本复用。共享原件读取，分别保存指纹与配对结果。区分无标识、未读到、不可比较。缺日期需复核。新导入资产直接关联已有分析。
- [ ] 清单未确定时进度总数为 nil。每个资产的必要表示都有本轮结果后加一，失败另计，已有结果计入初值。保留失败前的成功版本。完整清单才可移除当前候选，成功历史继续参与。全部必要项至少尝试过才能进入来源阶段。
- [ ] 写 `ScaleTests.testHundredThousandAssets`。合成 100,000 个资产和 1,024 维向量，含编辑版、历史与一项变化。用真实查询命中最后一个候选，核对 `XCTAssertEqual(warm.originalReads, 0)`、`XCTAssertEqual(warm.vectorWrites, 0)` 和 `XCTAssertEqual(delta.changedCount, 1)`。运行 `run_photosync_tests -only-testing:PhotoSyncTests/ScaleTests`，确认未实现的批量查询未通过。
- [ ] 采用分块精确点积，初始按 2,048 个候选和最多 8 个查询一批测量。每轮只装载一次有效候选，后续成功即时追加，结束时释放。记录冷启动、无变化、单项更新、批量查询用时和峰值内存。合成规模测试与实际模型样本分别报告。
- [ ] 重跑 IndexTests 与 ScaleTests，确认无变化时没有逐项回写。
- [ ] 提交 `git commit -m "feat: resume gallery analysis and reuse unchanged results"`。

### Task 5 · 先验证完整 Live Photo，再清理旧单项

**文件**　`Sources/Sync/LivePhoto.swift`、`Tests/SyncTests/LivePhotoTests.swift`。

**接口**　消费 `LibraryIndex`、`Store`、`PhotoLibrary` 和 `LibraryWriter`。`LivePhoto.resolve(_ inputs: [Candidate]) async throws -> PairDecision` 返回普通处理、直接成对、已有目标覆盖、留待补齐或冲突等待。`finish(_ groups: [PairGroup]) async throws -> CleanupSummary` 处理来源候选及图库内未完成的组。

- [ ] 写 `testPairFirst`、`testExistingTarget`、`testLaterHalfAfterRestart`、`testUnknownIdentity`、`testProtectOriginals`、`testChangeInsideDeleteBlock`。同一配对 ID 的 HEIC 与 JPEG 用作“身份相同、字节不同”的反例。覆盖完整来源对、同名无标识短片、两份可能目标、仅图库两半、外删和重启后继续验证。
- [ ] 让模拟图库在验证与实际提交之间分别注入编辑、额外资源、共享关系、撤权、版本变化、全局暂停。覆盖不可播放、丢音轨及带两份资源的非原生旧项。任一不能证实的内容都要保留。

```swift
XCTAssertEqual(completed.createdRoles, [[.photo, .pairedVideo]])
XCTAssertEqual(reused.createdIDs, [])
XCTAssertFalse(reused.recordedAsImport)
XCTAssertEqual(resumed.createCount, 0)
XCTAssertEqual(verified.deletedIDs, ["old-movie"])
XCTAssertTrue(protectedCase.deletedIDs.isEmpty)
XCTAssertTrue(unknownIdentity.pendingPairIDs.contains("pair"))
```

- [ ] 运行 `run_photosync_tests -only-testing:PhotoSyncTests/LivePhotoTests`，确认已有目标复用和删除保护断言失败。
- [ ] `PairGroup` 按精确身份收集来源与图库成员，再决定普通判重。已有完整目标时核对所有对应原件并记覆盖关系。多版本冲突不猜选。按建议处理未知身份，阻止可能冲突的完整对被拆成单项。缺半时仅保存实际拥有的媒体，后到可复用图库原件。
- [ ] 创建成功与验证分开。验证固定目标的原生类型、双资源身份、播放对象和原音轨。用有界缓冲逐字节比较每个待删旧项的全部原件。只交给写入入口确已覆盖的 ID 和要保留的目标。外删停止重建，验证失败只续验证，内容不安全则保留旧项，未知操作遵守任务 3。
- [ ] 重跑 LivePhotoTests 和 RecoveryTests，对照模拟图库实际收到的增删集合。
- [ ] 提交 `git commit -m "feat: complete Live Photos and remove only verified originals"`。

### Task 6 · 贯通三个阶段，慢来源不拖住健康来源

**文件**　`Sources/Sync/SyncRound.swift`、`Sources/Sync/SourceScan.swift`、`Tests/SyncTests/RoundTests.swift`。

**接口**　组合任务 1–5。`SyncRound.run(sources: [SourceFolder], report: (ProgressSnapshot) -> Void) async -> RoundResult` 持有一轮临时数据。`SourceScan.next() async throws -> FolderBatch?` 仅返回已完成直属枚举与身份识别的工作。

- [ ] 写 `testPhaseOrder`、`testBlockedNAS`、`testTwoBusyRoots`、`testSameRoundDuplicate`、`testLateDiscoveryAfterDisable`。让慢读保持未返回，断言另一来源真正提交后才释放慢读。模拟文件夹最后一个条目是配对 MOV，跨来源另一半后到，同轮两份改名副本，一处坏文件和一个离线根。分别注入完整清单中断、确定的单项下载失败、大量无关通知和模型不可用。

```swift
XCTAssertEqual(result.phases, [.library, .sources, .completion])
XCTAssertEqual(writesBeforeIndexFinished, 0)
XCTAssertEqual(whileNASBlocked.createdNames, ["healthy.jpg"])
XCTAssertEqual(twoCopies.createCount, 1)
XCTAssertEqual(disabled.lateWrites, 0)
XCTAssertEqual(offline.fileErrorCount, 0)
```

- [ ] 运行 `run_photosync_tests -only-testing:PhotoSyncTests/RoundTests`，确认未串联阶段、后到结果或来源饥饿测试失败。
- [ ] 读取可信图库清单，先核对未确认操作，再运行索引、来源、补齐与清理。相同身份在整轮共享，直接配对、已有覆盖和留待补齐的成员都不能被普通导入抢走。每次成功立即更新本轮候选。已跳过文件在依赖消失后重判，已成功路径变更只提示。
- [ ] 来源各自最多准备一个目录，小批轮流消费，初始每批 8 项。阻塞 I/O 离开 UI 和唯一写入路径。读取超时只停止等待，不释放实际占用，不让失效结果进入新轮。用可控时钟分别验证超时与底层真正结束。根失联仅暂停该来源，子目录错误独立展示。
- [ ] 逐个异步边界核对暂停、来源启用状态、权限和所需版本。模型不可用时只阻止依赖它的新导入。外部普通新增留至下轮，无关通知不能重启整轮或撤销其他成功项。清理所依赖的变化立即复核。
- [ ] 重跑 RoundTests，并运行 `run_photosync_tests` 验证整条模拟图库路径。
- [ ] 提交 `git commit -m "feat: run one fair incremental sync round"`。

### Task 7 · 接入系统照片图库

**文件**　`Sources/Mac/PhotoKitLibrary.swift`、`Tests/SyncTests/PhotoKitTests.swift`。

**接口**　`PhotoKitLibrary: PhotoLibrary` 完整实现任务 3 的五个方法。对外只返回值对象、受控临时资源和实际提交结果。

- [ ] 写 `testResourceRoles`、`testPhysicalCompletion`、`testFinalAdmission`。用实际资源角色枚举与可控回调验证角色选择、拒绝歧义、取消后迟到回调、未知错误、占位 ID 绑定失败和删除集合改变。普通测试不调用系统图库。

```swift
XCTAssertEqual(selectedRoles, [.photo, .pairedVideo])
XCTAssertFalse(creationMovesSource)
XCTAssertFalse(releasedBeforeTerminal)
XCTAssertEqual(interrupted, .unknown)
XCTAssertTrue(revoked.submittedIDs.isEmpty)
```

- [ ] 运行 `run_photosync_tests -only-testing:PhotoSyncTests/PhotoKitTests`，确认选错角色、过早释放或误报成功的断言失败。
- [ ] 完整读写授权下获取系统图库轻量清单，覆盖隐藏项和连拍。清单不可信或怀疑系统图库切换时停止写入。原件选择唯一的 `.photo` 或 `.video`，编辑图选 `.fullSizePhoto`，实况动态选 `.pairedVideo`。允许按需下载 iCloud 资源，临时文件只在实际消费者结束后清理。
- [ ] 创建时传原 URL、原名和 `shouldMoveFile = false`。完整对用一个创建请求，保留音轨，尽力复制旧项日期、位置、收藏、隐藏和普通相册关系。复用既有目标不改属性。实际变更块内重查授权、暂停、源文件和相关新旧版本，核对旧项编辑、额外资源、共享相簿及可删性。只删除已验证的旧 ID，不涉及“最近删除”。
- [ ] 重跑 PhotoKitTests、LivePhotoTests、RecoveryTests。只把适配规则和模拟回调记为通过，实际系统行为单列。
- [ ] 提交 `git commit -m "feat: connect PhotoKit originals and guarded mutations"`。

### Task 8 · 定时、暂停、离线恢复与诊断

**文件**　`Sources/Sync/SyncController.swift`、`Sources/Sync/SyncLog.swift`、`Tests/SyncTests/ControllerTests.swift`。

**接口**　控制器持有当前轮和下一次唤醒时间。提供 `SyncController.request(_ reason: Trigger)`、`pause()`、`resume()`、`setSources(_ folders: [SourceFolder]) throws` 和只读 `snapshot: ProgressSnapshot`。注入当前时间和启动一轮的闭包，测试可控制唤醒与完成顺序。

- [ ] 写 `testScheduleAndWake`、`testPauseDuringSave`、`testFirstSourceAndOfflineCleanup`、`testIdle`。模拟启动、30 分钟到期、休眠 3 小时、连续手动请求、根目录断开恢复。测试首次授权与首次启用来源的区别、停用全部来源后只有纯图库工作、暂停仍允许在途操作结算。空闲时统计读库、查询图库和启动轮次次数。

```swift
XCTAssertEqual(beforeFirstSource.photoWrites, 0)
XCTAssertEqual(afterRepeatedRequests.queuedRounds, 1)
XCTAssertEqual(afterWake.startedRounds, 1)
XCTAssertEqual(paused.newWrites, 0)
XCTAssertEqual(paused.confirmedReceipts, 1)
XCTAssertEqual(idle.catalogReads, 0)
```

- [ ] 运行 `run_photosync_tests -only-testing:PhotoSyncTests/ControllerTests`，确认重叠扫描、暂停漏写或空闲轮询的断言失败。
- [ ] 实现单轮调度和一个合并的手动请求。每分钟仅复查离线根目录，恢复后安排一轮，文件和云端失败下轮重试。持久化首次启用来源的事实，控制纯图库操作资格。区分全局暂停和停用单个来源。上轮迟到的结果只结算已发操作，不能覆盖当前进度。
- [ ] 诊断按 JSON 行记录时间、轮次、阶段、耗时、计数、判重依据与错误类别。滚动日志不含原片、凭据或向量。状态切换立即通知，进度最多每秒 4 次。检测 60 秒空闲期间的实际工作次数并记录 CPU。
- [ ] 重跑 ControllerTests 和 RoundTests，确认慢来源恢复不影响另一来源。
- [ ] 提交 `git commit -m "feat: schedule batch sync and expose progress and recovery"`。

### Task 9 · 原生菜单、设置和整体验收

**文件**　`Sources/Mac/PhotosYNCApp.swift`、`Sources/Mac/StatusMenu.swift`、`Sources/Mac/SettingsView.swift`、`Tests/SyncTests/PresentationTests.swift`。完成任务 1 的应用目标和资源成员。重写 `README.md`、`docs/README.md`、`docs/testing/README.md`、`docs/live-photo.md`，同步保留素材的说明与实际入口。

**接口**　主线程仅消费任务 8 的状态和命令。`StatusMenu` 与 `SettingsView` 共享一个控制器，`--demo` 在构造真实依赖之前分流，使用隔离设置、临时数据与固定画面。

- [ ] 写 `testVisibleProgress`、`testOfflineDuringImport`、`testUnconfirmedNeverComplete`、`testSettingsAndDemoIsolation`。覆盖未知总量、已知总量、失败另计、无变化重启、长路径、多错误、暂停与在途收尾。离屏渲染深浅色实际 SwiftUI 视图，检查文字方向、裁切、滚动和可复制详情。

```swift
XCTAssertNil(discovering.fraction)
XCTAssertEqual(indexing.checked, 3420)
XCTAssertEqual(indexing.total, 98761)
XCTAssertEqual(menu.progress, settings.progress)
XCTAssertTrue(syncing.offlineRoots.contains("NAS"))
XCTAssertNotEqual(unconfirmed.phase, .complete)
XCTAssertEqual(demo.productionAccessCount, 0)
```

- [ ] 运行 `run_photosync_tests -only-testing:PhotoSyncTests/PresentationTests`，确认首次进度、错误区分和隔离断言失败。
- [ ] 用原生菜单栏和设置窗口展示正在准备、正在同步、等待恢复、已暂停、需要处理、同步完成。读取清单期间显示“正在读取图库”，总量确定后显示“正在建立图库索引 · 已检查 3,420 / 98,761 项”和进度条。来源枚举中只显示已处理、已发现和分类数量。暂停保留进度，清理不闪回首次索引。
- [ ] 配置 `LSUIElement` 和 `NSPhotoLibraryUsageDescription`。接入来源增删启停、立即扫描、暂停继续、内存设置、默认关闭的登录启动、错误详情、打开日志和退出。说明自动清理范围、普通属性可能丢失与空库重导风险。演示模式不能注册登录项、申请权限、扫描实际来源或提交系统变更。
- [ ] 重跑 PresentationTests。检查所有 Swift 文件、模型、许可、图标和 schema 的目标成员。执行下面的集成验证，确认测试非零且全部通过、应用及模型资源存在、部署目标和两个架构正确。

```sh
run_photosync_tests
xcodebuild -project PhotoSync.xcodeproj -scheme PhotoSync -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath "$PWD/work/RewriteBuild" \
  ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO build
app="$PWD/work/RewriteBuild/Build/Products/Release/PhotosYNC.app"
plutil -p "$app/Contents/Info.plist"
lipo -archs "$app/Contents/MacOS/PhotosYNC"
test -d "$app/Contents/Resources/SSCDLarge.mlmodelc"
test -f "$app/Contents/Resources/LICENSE-SSCD.txt"
```

- [ ] 将开发命令、首次使用、故障恢复、验收边界和已知局限写入对应文档。已清理的旧脚本不能作为新验证入口。
- [ ] 提交 `git commit -m "feat: finish the macOS menu app and document acceptance"`。
- [ ] 按仓库要求由 tester 从集成结果验证自动测试。对最终代码做一次整体深度评审，重点检查删除、在途写入和并发。修复后只重查受影响范围和集成边界。记录实际通过的版本、命令、用时、未测项和阻断项。

## 交付判定

| 证据 | 能确认的范围 |
| --- | --- |
| 非宿主 XCTest、真实模型固定样本、临时 SQLite、模拟图库、离屏渲染 | 判重、恢复、调度、进度与关键失败路径。记录 33 组动作、十万资产测量和实际失败数。 |
| 隔离原生冒烟 | 获得本轮前台授权后，仅用隔离演示环境验证菜单、设置、暂停与重开。无授权就明确标为未测。 |
| 真实 PhotoKit 与 iCloud | 需另有明确授权和精确范围。用自制资产分别核对创建、播放、音轨、精确删除和云端读取。不切换图库、修改 TCC 或清空最近删除。 |
| 平台与发布 | Universal 编译不能证明 macOS 13 或 Intel 实机兼容。此计划不发布、不安装。将来发布仅按仓库要求使用 `scripts/package-release.sh` 和干净已提交归档，旧脚本不能直接证明新版可发布。 |

本计划的完成点是可构建、可验证的重写应用及分项验收记录。未做真实系统验证时，不把自动测试结果描述为可以直接用于生产图库。
