# PhotosYNC 无人值守同步修复计划

> 2026-12-12 用户批准在开发分支实施。测试使用非宿主 XCTest、临时数据库和模拟图库。实机操作和发布仍须另行授权。

**目标**　来源中的 TIFF、PSD 和全部相机 RAW 均不导入。无人点击清理时，每轮正常导入和补齐。照片视觉判重无需额外比对原件字节。清理只发生在用户主动选择、全批复核通过之后。

**架构**　沿用一个控制器、一轮同步、一个实际图库写入槽。后台计算可清理项，前台点击才创建一次性删除请求。保留现有分析缓存和成功事实，不另设删除队列。

**技术栈**　Swift、SwiftUI、PhotoKit、ImageIO、Core ML、Accelerate、SQLite、XCTest。

**设计依据**　[无人值守同步与手动批量清理](../specs/2026-12-12-photosync-unattended-sync-design.md)与[原重写设计](../specs/2026-12-12-photosync-redesign-design.md)。本轮已确认来源格式排除规则和点击后批量清理。实施细节按评审结果调整。

## 全局约束

- 基于含 2 GiB 临时原件配额的 `9dd0a87` 规划。实施前核对基线。macOS 13 应用，macOS 14 测试。沿用系统框架和随包 SSCD Large，保留每 30 分钟调度与前台索引进度。
- 来源只读。普通导入仅新增。不得改动旧库、清空新版记录、以成功历史替代原件证明、删除受保护内容或清空最近删除。没有激活来源之前仍只建索引。
- 每个异步边界复核准入。60 秒超时只结束调用方等待。未确认写入仍阻止全部新图库写入，迟到回调只结算自己一次。暂停不取消真实请求的结算责任。
- 顺序建议先完成任务 0–3，单独验收来源过滤和无人值守同步。再做 4–6，最后统一复核。每项先在隔离测试复现，再做最小变更并复跑。测试只用临时库、模拟图库和授权样本，不使用生产库及其副本。

## 评审重点

0. 混合目录中 TIFF、PSD、全部 RAW 零导入，同名独立 JPEG、HEIC 及正常 Live Photo 不受影响。任务 0。
1. 多轮无人点击、重启、只剩纯图库工作时，零后台删除且无关导入照常进行。任务 1、3。
2. 界面列出候选后，保护关系、目标、版本或权限变化，不能扩大范围或部分误删。任务 2、3。
3. 点击两次、取消、暂停、进程中断、延迟回调和记账失败，必须能区分已提交和未提交。任务 2、3、5。
4. 视觉相同但原件不同，允许跳过来源照片，禁止据此证明精确覆盖或清理旧件。任务 4。
5. 只改变预算或限额规则时，不重算整个图库，不丢配对信息，临时错误仍有重试机会。任务 6。

## 验证命令

下文的“运行某测试类”使用[项目测试入口](../../testing/README.md)，按需替换或重复最后一行。全量验收移除最后一行的筛选参数。先确认测试执行数量大于零，再检查实际失败原因或通过结果。

```sh
xcodebuild -project PhotoSync.xcodeproj -scheme PhotoSync -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath "$PWD/work/RewriteTests" test \
  -only-testing:PhotoSyncTests/LivePhotoTests
```

### 0 · P0 来源排除 TIFF、PSD 和所有相机 RAW

改动 `Sources/Sync/SourceFolder.swift` 中的 `MediaKind.of(_:)`，核对 `Sources/Sync/{SourceScan,Media}.swift` 的来源检查和缓存复用。测试在 `Tests/SyncTests/{SourceFolderTests,RoundTests}.swift`。

- [x] 扩展 `testReadOnlyTree`，覆盖根目录和子目录里的 `.tif`、`.TIFF`、`.PsD`、`.raw`、`.DNG`（含 Apple ProRAW）、`.cr2`、`.CR3`、`.nef`、`.arw`、`.raf`、`.orf`、`.rw2`、`.pef` 及未知后缀。先运行 `SourceFolderTests`，确认两种 TIFF 后缀当前都会成为候选。
- [x] 从现有照片扩展名允许列表移除 `tif`、`tiff`，保留大小写归一化和未知格式默认跳过。PSD、RAW 继续排除，测试样例不作为穷举名单。复用已有来源图片类型识别，遇到实际为上述格式的改名文件也跳过。旧版无指纹的缓存不能作为导入许可，不增加全目录内容预读。
- [x] 增加 `testExcludedFormatsNeverReachPhotoLibrary`。用混合目录、已缓存候选、同名 RAW 与独立 JPEG、合格 HEIC 与 MOV 连续跑两轮。断言排除项零图库写入、无新增导入回执、不配对、不转码、不报重试。独立 JPEG 和 Live Photo 正常处理，来源内容、已有图库项目及成功历史保持原样。
- [x] 复跑 `SourceFolderTests`、`RoundTests`，确认过滤与同名文件共存场景均通过。更新开发导览中的支持格式说明。

### 1 · P0 后台核验止于候选列表

改动 `Sources/Sync/{LivePhoto,PhotoLibrary,SyncRound,Progress}.swift`。测试位于 `Tests/SyncTests/{LivePhotoTests,RoundTests,ControllerTests}.swift`。

- [x] 增加 `testUnattendedRoundsLeaveCleanupOptional`。构造完整目标、一个合格旧件和一个受保护旧件。第一次核验、第二次新增普通照片、重启再扫描，断言每次 `fake.deletedIDs.isEmpty`、候选数为 1、新照片成功一次、没有待写记录。先运行并确认旧代码会自动发起删除。
- [x] 把 `LivePhoto.verify` 中生成旧件集合与提交删除分离。新增值类型 `CleanupGroup`，包含 `target: Asset`、`old: [Asset]` 和待结算的 `pair: PairRecord`。由 `CleanupSummary`、`ProgressSnapshot` 提供 `cleanup: [CleanupGroup]`。后台 `finish` 不得调用 `writer.submit(.remove…)`。
- [x] 复用 `PairRecord` 的目标、版本和原件核验结果。以可选的 `candidateIDs: [String]?` 区分已核验候选与旧版成员，旧记录缺字段时需重新核验。未变且保护条件仍有效时重建展示列表，不反复下载。目标被外删则不重建，旧件单独消失时只撤回该候选并重核其余项目。未确认删除不走外删推断。
- [x] 更新 `testLaterHalfAfterRestart`、`testFirstSourceAndOfflineCleanup` 等原本期待自动删除的场景。保留所有保护检查，将实际删除断言移至任务 2 的显式点击路径。运行上述三个测试类，验证自动创建、音轨、编辑、共享、额外视频、保护兄弟项、纯图库工作和跨来源配对。

### 2 · P0 一次点击只提交审核过的一批

改动 `Sources/Sync/{LivePhoto,LibraryWriter,PhotoLibrary,Store}.swift` 与 `Sources/Mac/PhotoKitLibrary.swift`。测试在 `Tests/SyncTests/{FakeLibrary,RecoveryTests,LivePhotoTests,PhotoKitTests}.swift`。

- [x] 用 `testManualBatchChecksAllGroupsBeforeDeleting` 复现两个目标、三个合格旧件。预期一次物理写入只含三个旧件。另一组用例在最后一个组注入编辑、共享、目标替换、额外资源、失去权限、重复 ID 或暂停，预期整批零删除。先验证当前单组调用无法满足要求。
- [x] 由 `LivePhoto.clean(_ requested: [CleanupGroup]) async throws -> Int` 接收点击快照。用新清单核对连续性与唯一配对，逐组重取原件，验证播放、标识、音轨和所有应保留资源。逐项核对字节、版本与保护条件。任一变化或读失败都撤销本次提交，刷新后由用户重新选择。只保留必要标识和版本，逐组释放临时文件。
- [x] 将 `Change.remove` 改为一批 `[CleanupGroup]`。保留旧 `Intent.removal(PairRecord)` 解码，增加 `Intent.removals([PairRecord])`。新待写记录精确记载每组目标、获准旧件和版本，不含临时 URL。沿用 `pending` 唯一槽。变更块中先对全部组执行 `victims` 与交叉检查，再做最后一次准入检查，只调用一次 `deleteAssets`。
- [x] 成功时由 `Store.confirm` 在一笔事务内更新所有组、保留受保护项状态、维护连续性样本并清除待写。取消或明确拒绝只结清本次请求，保留候选。未知结果不清除、不再次提交。旧版待写删除不得转成新批次。恢复创建仍需同图库清单证明。
- [x] 运行 `RecoveryTests`、`LivePhotoTests`、`PhotoKitTests`。增加 `testLegacyRemovalCannotBeReplayed` 和 `testLateBatchCallbackSettlesOnce`，覆盖超时、重启、拒绝、数据库锁、迟到成功。断言 `maximumConcurrentWrites == 1`、未决期间第二次提交为零、任何组写账失败则整批回滚。

### 3 · P0 清理入口与等待期间的行为

改动 `Sources/Sync/{SyncController,SyncRound,Progress,LibraryWriter}.swift` 和 `Sources/Mac/{PhotosYNCApp,StatusMenu,SettingsView}.swift`。测试在 `Tests/SyncTests/{ControllerTests,PresentationTests,RecoveryTests}.swift`。

- [x] 先用 `testOnlyExplicitCleanupCanSubmit` 验证启动、定时、唤醒、来源恢复、立即扫描和恢复同步均不会删。两次点击只执行一次，忙时点击不会变成下一轮的删除授权。
- [x] 菜单显示唯一旧件数和“查看”，设置按保留目标列出旧件名称、类型与“清理 N 项”。替换授权页和来源设置中的自动删除文案。仅 `SyncController.clean(_ groups: [CleanupGroup])` 进入任务 2，沿用控制器互斥和暂停许可，不让普通触发器携带清理权限。
- [x] 在读取完整图库前识别在途或历史未决删除，单列“清理已提交，等待系统返回”。保留只读状态与来源可达性检查，不反复构建全库或把上次来源问题清空。明确结算后释放写入槽，未暂停时合并安排一次同步。未决创建继续走原有清单核实路径。
- [x] 运行以上测试类。增加 `testPendingRemovalDoesNotLookLikeEmptySuccess`，模拟两个周期无回调，断言状态可见、零额外物理提交、无忙轮询。模拟迟到取消后普通导入可继续，取消后不再弹出删除请求。模拟暂停后回调只结算。更新演示数据及浅深色离屏检查。

### 4 · P1 用现有视觉判重选择 Live Photo 的照片

改动 `Sources/Sync/{LivePhoto,SyncRound,LibraryIndex}.swift`，复用 `Matching.swift`。测试在 `Tests/SyncTests/{LivePhotoTests,RoundTests,MediaTests}.swift`。

- [x] 用 `testTwoSimilarStillsAndOneMotionCreateOnce` 构造同配对标识、原件字节不同、有效指纹相似的两张照片和一段合格 MOV。先复现现有输入数判断返回等待。断言创建 1 个目标、2 份实际创建输入、1 份视觉跳过、零清理，额外照片没有成功回执和精确覆盖记录。
- [x] 在 `resolve` 判断输入数及 `finish` 合并延后组时共用 `representativeStill(_ photos: [Candidate]) -> Candidate?`。同身份、单一合格动态资源下，选择能用 `Matching.covers` 直接覆盖其余每张的照片。单张沿用原逻辑。平局按来源列表顺序、相对路径选择。无需为判重重新读原图。多个 MOV、无法覆盖、缺少必要证据时保留并提示具体原因。
- [x] 在已有唯一合格 Live Photo 时复用该目标当前版本的照片指纹，避免拿全图库任意相似照片代替配对证明。精确证明动态原件与已保留资源时仍沿用原件比较。创建完成后只对未变化的额外照片写视觉跳过。若失败、暂停或重启，下轮按实际目标重判。未扫到的目录不阻塞当前创建。
- [x] 运行以上三类测试。覆盖恰好 0.98、低于阈值、尺寸交叉、相似度不传递、顺序颠倒、已有目标、晚到副本、不同配对标识与失败恢复。用模拟读取计数证明多余照片判重不新增原件读取，删除路径仍拒绝视觉相同但字节不同的旧件。复跑 33 例既有模型样本。

### 5 · P1 让计数、来源故障和用户状态可核对

改动 `Sources/Sync/{Progress,SyncLog,SyncRound,LivePhoto,LibraryWriter,SourceScan,LibraryIndex}.swift` 和 `Sources/Mac/{StatusMenu,SettingsView}.swift`。测试在 `Tests/SyncTests/{ControllerTests,RoundTests,PresentationTests,RecoveryTests}.swift`。

- [x] 在 `testInterruptedFinishKeepsSettledCounts` 中先创建一对，再让稍后的操作中断，验证当前累计值会随抛错丢失。用延迟回调模拟轮次结束后才成功的单个输入，验证既有轮次日志无法解释差额。
- [x] 将 `finish` 的已确认增量在每次结算时交给 `SyncRound`，避免只在函数正常返回时合并。迟到结算写独立的脱敏结果事件，不回改上一轮或再算入新一轮。轮次与事件区分输入数、不同目标数、已有成功、跳过、待核对和删除旧件数。计数不能由跨轮跳过数相加推算。
- [x] 给 `ProgressSnapshot` 增加受限、冲突、待确认操作与按来源汇总的独立字段。日志记录触发原因、阻断阶段、操作类型、匿名来源序号、进展及固定原因码。保持滚动与隐私约束，不写原始错误文本。无待恢复错误时单独提示可清理和预算受限项，未决操作绝不显示完成。
- [x] 扩展 `testDiagnostics`、`testBlockedNAS`、`testPhysicalReadRemainsOccupied`。模拟根离线、子目录失败、无进展超时、上次读取仍在执行、恢复及健康来源已扫完。区分原因并保持其他来源可推进。仅在复现误报后调整对应判定，不扩大读取并发。复跑上述四个测试类，核对日志无路径、标识或凭据。

### 6 · P1 大图预算与临时空间

改动 `Sources/Sync/{VisualEncoder,LibraryIndex,SourceScan,Media}.swift`，核对 `Sources/Mac/PhotoKitLibrary.swift`。测试在 `Tests/SyncTests/{MediaTests,IndexTests,PhotoKitTests,ScaleTests}.swift`。

- [x] 用本地合成的大幅 JPEG、HEIF、PNG 和异常尺寸样本复现预估拦截。在隔离进程分别记录缩略解码峰值、耗时和模型结果。测量覆盖普通与高位深图片，禁止尝试无上限的全尺寸解码。
- [x] 仅对能验证解码边界的格式调整 `VisualEncoder.tensor` 的预算检查。保留安全回退及整数溢出检查。若证据不足，仅改状态和诊断，保持限额并明确列为未解决。保持默认 2 GiB、选项 512 MiB 至 8 GiB 和现有视觉规则。
- [x] 同版同预算的固定超限项不重复解码。提高预算、原件变化或限额算法更新时仅重试相应受限项。若调整估算，单独区分 `limit` 规则版本，保留 `sscd320-v1` 已有指纹和配对身份。区分单件超过临时上限与其他资源暂占空间，暂占允许重试。
- [x] 运行以上四类测试。扩展 `testDecodeLimitPersistsWithoutSuppressingIdentity`，核实受限不增加临时重试数，提额后恢复，失败不清历史。复跑 `testTemporaryOriginalsShareTwoGiBAndReturnSpace`、`testPhysicalCompletion`、`testHundredThousandAssets`，验证配额独立、迟到回调释放资源、未变图库无整库重算。

## 交付检查

- [x] 按任务分别核对变更与验收记录。同步更新 `docs/README.md`、`docs/live-photo.md`、`docs/testing/README.md` 及 `CHANGELOG.md` 的未发布部分。记录自动清理触发条件已变更，旧设计只作为历史依据。
- [x] 由 tester 独立跑完整非宿主 XCTest。对最终整合结果做一次高风险评审，重点检查误删、重导、旧版未决操作和异步回调。修复后复验相关路径。核对实际测试数量、失败及跳过原因。
- [ ] 仅在另获对应授权后，用隔离演示验证界面，用本轮自建、可追踪的测试素材验证真实 Photos 的无点击、取消、批量提交和迟到响应。禁止触及其他资产。模拟结果不能代替系统验证。
- 此计划不授权合并、打包、替换应用、重启或处理当前删除请求。发布时另按项目入口验证归档、架构、签名和产物。旧请求未得到明确结果前不得靠升级清掉它。

## 实施记录

- **验收**　非宿主 XCTest 最终执行 95 项，0 失败、0 跳过。包括 33 例真实模型判定、十万项合成图库、延迟结算和浅深色离屏渲染。未签名 Release 编译通过 arm64 与 x86_64。未在真实系统图库上执行本轮清理，未安装或发布。

- 后台生成候选，手动清理时在实际变更块内再核查原生项目版本。未知旧请求与已收到系统提交信号的请求分别提示。等待期间可检查来源可读性，不发起新写入。
- 复用经当前版本确认的视觉结果。精确覆盖记录绑定保留目标版本，核验旧件的结果与目标播放验证分开处理。共享状态改变会使旧候选失效。
- 计数在创建回执结算时更新，恢复补记单列。单件临时配额限制按资产版本和资源类型复用，配套视频同样适用。
- **保留原内存估算。** 本机对 24 份合成样本各做三次隔离解码，并验证推理及复用。8,172 × 8,172 JPEG 若以每像素 8 字节估算会以 511.07 MiB 放行，实测进程物理峰值约 579 MiB。另有超大 JPEG 的实际占用远低于估算。现有证据不足以普遍放宽，部分大图仍可能被拦截。峰值包含框架与进程基线。
