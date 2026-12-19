# 编辑版判重与误导入记录修复 Implementation Plan

> **For agentic workers** — Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal**　拦住已编辑实况和视频输出的重导，再提供一次性工具，将已定位的 129 组修复到与新版正常跳过一致的状态。

**Architecture**　原件索引保持独立。图库适配层提供编辑资源，同一份匹配逻辑供正常同步和一次性工具调用。工具通过现有写入槽协调 Photos 与 SQLite，两者的结果分别核对。私有清单不进入应用或仓库。

**Tech Stack**　Swift、PhotoKit、CryptoKit、SQLite v1、XCTest。

**Spec**　[编辑版判重与历史误导入修复](../specs/2026-12-19-edited-output-dedup-design.md)。用户已确认执行方案。开发顺序为程序修复、回归验证、一次性脚本。脚本验收与用户授权实际清理分开。

## Global Constraints

- 应用支持 macOS 13，测试目标 macOS 14。保留现有依赖、数据库表和旧版记录可读性。不重建库。
- 每个任务先用外部行为测试复现，观察预期失败后再改动。普通自动测试只使用临时数据库、合成来源与模拟图库。
- 来源只读，不按生产记录的路径扫描媒体。禁止针对真实库运行自动测试、自动删除、恢复时重发删除或编写双向同步。
- 一次只有一个实际写入槽，未决请求阻断新写入。已有真实导入历史与用户主动删除的处理保持不变。
- 每项通过后独立检查改动范围。新增 Swift 文件核对 Xcode 成员。实际工具和测试代码隔离，任何个人清单、日志、回执、媒体、备份均不提交。

## Review Focus

1. 两份来源分别命中两个不同编辑目标，或者一个目标在两次读取间变版。
2. 轮末才凑齐的两半、同组其他版本、纯图库补齐，以及可播放性或模型暂时不可用。
3. 未知资源长度、受限的 iCloud 读取和首次补哈希的成本。
4. 旧根已移除，按新根重扫同一绝对路径。其他真实成功回执和已删历史不应被重写。
5. 系统已删除但进程未完成本地提交。未决期间不能把副本消失解释为用户要求删除磁盘文件。

## 验证入口

从仓库根目录执行，按任务追加 `-only-testing:PhotoSyncTests/测试类` 筛选。最终整套执行一次，不接受零用例或未解释的跳过。

```sh
xcodebuild -project PhotoSync.xcodeproj -scheme PhotoSync -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$PWD/work/RewriteTests" test
```

## 1. 暴露编辑资源并修复普通视频重导

**文件**　[PhotoLibrary.swift](../../../Sources/Sync/PhotoLibrary.swift)、[PhotoKitLibrary.swift](../../../Sources/Mac/PhotoKitLibrary.swift)、[LibraryIndex.swift](../../../Sources/Sync/LibraryIndex.swift)、[SyncRound.swift](../../../Sources/Sync/SyncRound.swift)。新建 `Sources/Sync/EditedOutputs.swift`。测试用 [PhotoKitTests](../../../Tests/SyncTests/PhotoKitTests.swift)、[ExactContentTests](../../../Tests/SyncTests/ExactContentTests.swift)、[FakeLibrary](../../../Tests/SyncTests/FakeLibrary.swift)。

- [x] 在 `testEditedVideoRenamedAcrossExtensions` 用 `above.mov` 充当旧原件，旧项目名为 `clip.mp4`，编辑输出及来源分别用相同的 `below.mov`，来源名为 `backup.mov`。首轮和重启后均断言 `targets == 0`、`previous == 0`、`skipped == 1`、`fake.physicalWrites == 0`，不产生成功回执。确认 0.5.3 首轮确实发出一次创建。
- [x] 覆盖 PhotoKit 的唯一角色、缺失、重复和未知大小。增加 `Part.editMotion` 对应 `.fullSizePairedVideo`。编辑视频和静态图继续用 `.edit`。只为存在且唯一的角色暴露大小，区分缺少角色与存在歧义。旧版 `.original`、`.motion` 的读写含义不变。
- [x] 在 `EditedOutputs` 中用 `enum EditedInput { case video(ContentID); case live(identity: String, photo: ContentID, motion: ContentID) }` 表示完整输入。提供 `func match(_ input: EditedInput, among candidates: [Asset], read: (Asset, Part) async throws -> ContentID) async throws -> Asset?`。匹配返回当前保留项，不匹配返回 nil，有可能命中但无法核实则抛出可定位的图库问题。共享跳过原因常量“与图库编辑版内容相同”。匹配方法不持有可写 Store，不建立成功关联或清理依据。普通扫描传入带缓存的读取方法，脚本传入强制重新读取的方法。
- [x] 复用 `PhotoLibrary.contentID(_:part:)`、`Store.cached`、`Store.saveContent`。严格核对同一角色、版本与长度。只在确认完整读取和版本一致后保存普通内容摘要。独立维护候选，不能调用登记到原件索引的 `LibraryIndex.remember`。普通视频按已知字节数筛选，未知长度按需逐个消费并按测得长度复用。
- [x] 在 `SyncRound.importReady` 真正准备创建普通视频、已取得来源哈希之后调用匹配。此时已完成原件、可能的实况配对和已有跳过判断。命中后重新验证来源，调用正常的 `skip`。失败不记成功，不绕过 3302 拒绝策略。
- [x] 跑两组测试。补同长度不同字节仍可保存、已有原件无需读编辑版、改名不依赖拍摄时间、未知长度、读取失败、无版本、变版以及共享相簿。断言没有无关下载或配对分类变化。通过后提交本任务。

## 2. 在所有实况创建入口应用整组判断

**文件**　[LivePhoto.swift](../../../Sources/Sync/LivePhoto.swift)、[LibraryIndex.swift](../../../Sources/Sync/LibraryIndex.swift)、[SyncRound.swift](../../../Sources/Sync/SyncRound.swift)、`EditedOutputs.swift`。测试用 [LivePhotoTests](../../../Tests/SyncTests/LivePhotoTests.swift)、[FixtureDirectory](../../../Tests/SyncTests/FixtureDirectory.swift)。

- [x] `testEditedLiveWithNewPairIdentifier` 使用 `paired.jpg/mov` 创建旧原件 A，用 `disk.secondPair` 创建合法的另一标识 B，分别复制到编辑资源和来源。断言两轮都是 2 个跳过、0 个新增、0 个历史导入、0 个清理项、0 次写入。先确认旧流程在编辑画面完全相同的情况下仍新增。
- [x] 优先保留原件整套命中路径。按有效编辑标识定位候选，已有同长度时先比静态哈希，再比动态哈希。不能通过提早向 `SourceScan` 或 `VideoOriginals` 注册编辑哈希来跳过单半。已知编辑标识缺失时使用可核对的角色与长度缩小候选，不把原件身份替换为编辑标识。
- [x] 在 `LivePhoto.resolve`、`review` 和 `compareSources` 共享同一匹配方法。完整来源先按套检查，命中项不参加余下版本的择优。轮末使用已有独立原件补齐时，对最终将使用的两份资源再次适用同一规则。明确区分已跳过和已创建，跳过后调用者不能继续查找刚创建的目标。
- [x] 仅暂留有对应编辑实况候选的单半到现有轮末队列。跨目录唯一两半都命中同一目标才一起跳过。证明不足而没有新读取故障时，返回原有补齐或普通处理，单半不被吞掉。多份输入保持目录归属、冲突判定和逐项计数。
- [x] `testEditedLiveRequiresOneCurrentPlayableTarget` 覆盖两个资产各命中一半、MOV 不同、相同原始标识、不可播放、变版、读失败、模型不可用及缺少编辑动态资源。后两种资源不足情况与临时故障分开断言，任何情况下都不因静态图命中而丢弃不同的 MOV。
- [x] `testDeferredEditedPairAndUnrelatedSources` 覆盖跨来源、只到一半、完整多套、同目录多个 MOV、轮末已有独立件和纯图库补齐。检查来源总计不重复、不误变离线，其他独立来源可继续。断言没有新建错误的配对、自动删除或清理关系。跑实况、原件和清理回归后提交。

## 3. 核对修复版重扫行为与成本

**文件**　[RecoveryTests](../../../Tests/SyncTests/RecoveryTests.swift)、[ScaleTests](../../../Tests/SyncTests/ScaleTests.swift)、[IndexTests](../../../Tests/SyncTests/IndexTests.swift)、[产品需求](../../product-requirements.md)、[同步规则](../../README.md)、[实况核验](../../live-photo.md)、[变更记录](../../../CHANGELOG.md)。

- [x] `testEditedSkipDoesNotClaimOwnership` 从空库正常扫描，再移除子目录来源、启用父目录、重启重扫。来源不变时仍为跳过，历史成功数为 0。撤销编辑或删除保留项后，可重新按原规则导入。另设一个真实成功且由用户删除的对照项目，必须不重导。
- [x] `testEditedResourceReadsAreDemandDriven` 在十万项隔离样本中加入编辑实况和视频。验证无来源、已有原件和长度不兼容时无新增编辑视频读取；稳定版本第二轮无需重读；失败、取消和变版后不使用旧证据。记录未知长度首轮额外读取量。
- [x] 更新现行规则、测试入口和变更说明。执行完整非宿主 XCTest，检查旧数据库样本、暂停、迟到回调、清理回归及目标架构编译。仅在另获授权的隔离合成素材范围验证原生 PhotoKit 是否确实提供编辑动态资源。公开接口若拿不到完整证据，暂停一次性处理并报告缺口，不能用私有库指纹代替。
- [x] 将这组正常扫描结果作为下一任务的对照。程序修复通过验收后再开始编写可执行清理工具。不要启动生产同步或重扫真实来源。

隔离验收通过。首次整套执行 255 个测试，arm64 和 x86_64 编译成功。未调用真实图库，真实编辑输出可用性仍需执行前核对。

## 4. 编写一次性清理与记录修复脚本

**执行范围更新**　用户要求写完脚本后暂不执行。交付[脚本和说明](../../../Tools/EditedCopyRepair/README.md)，沿用设计阶段的本机只读清单。仅编译、静态复核和合成数据测试，不运行命令入口，包括预览模式。

**文件**　新增 `Tools/EditedCopyRepair/` 下的独立 Swift 命令和启动脚本，复用任务 1 的匹配器。在 [LibraryWriter.swift](../../../Sources/Sync/LibraryWriter.swift) 和 [Store.swift](../../../Sources/Sync/Store.swift) 补齐专用未决意图与事务结算所需的最小接口，[SyncLog.swift](../../../Sources/Sync/SyncLog.swift) 显式区分该意图，不计入普通同步。测试增加 `Tests/SyncTests/EditedCopyRepairTests.swift`。真实清单和工具产物只留在忽略目录。

- [x] 先做对照测试 `testRepairedStateMatchesCleanScan`。相同合成图库与来源分别走修复版首次跳过、旧版误导入后再修复。按有效字段比较两边的文件状态、来源哈希、配对关系、保留项、跳过计数与重启重扫结果。模拟仅以成功导入记录查找消失目标，删除副本或保留项都不得选中这批来源。保留一条有效成功记录作阳性对照。
- [x] 默认预览必须零写入，数据库只读打开，不初始化可写 Store。清单锁定 258 个互异资产 ID、分组、版本、257 个文件键与版本、内容摘要和配对标识。检查旧来源与当前根的路径重叠、全部引用、保护状态和其他 15 组排除范围。先区分首次执行、本批未决、已完成和范围变化。仅首次执行依赖原来的重复分组。已满足、发现变化和可执行三种结果分开报告。
- [x] 使用 `EditedInput` 从回执还原当时版本，逐份校验副本原件与来源证据。对保留项重新计算当前输出哈希，不使用旧缓存作为删除证明。预览及第一次核验均不调用 `Store.saveContent`，临时证据只保留在内存中。调用 `match`，只允许既定保留项命中。实况同时核验完整性和播放。对照正常跳过生成同一个结果，不以污染的成功历史或错误配对来证明重复。
- [x] 首次显式执行前确认下次启动的是含任务 1 至 4 的修复版，或全局保持暂停直至切换。若仍可能由 0.5.3 自动重扫，拒绝执行。确认应用退出，同一独占锁获取成功且没有其他未决写入。核对系统图库和清单、生成并验证一致备份，调用现有写入槽记录 `Intent.editedCopyRepair`，绑定清单摘要和阶段。兼容旧意图，普通回读不得将此意图当成已完成的删除。仅复用互斥和持久化机制，新意图不伪装成 `CleanupGroup`，不进入会直接清空未决槽的普通 `submit`、`confirm` 和 `reject` 分支。系统请求前再次确认版本、保护条件、双方集合和变更令牌，整批只提交一次。
- [x] 明确成功后持久化成功阶段，再回读。满足设计中的全部后置条件才开启单个结算事务。以原键、旧值和版本为条件，把 257 条回执改成普通跳过、还原 257 条来源内容标记、移除 128 条错误配对和 514 条副本缓存，按正常规则保存最多 257 条有效的保留项编辑摘要，仅清除本次未决意图。保持其他记录不变。逐项回查无悬空引用、无错误反向删除依据。
- [x] 恢复时仅允许本批摘要一致且已持久化明确成功的意图进入补结算。按锁定 ID 回读保留项及副本移出状态，检查原数据库行，从保留项重算需要的摘要。无需重新取得已移除副本或匹配原分组。已完成时走只读后置条件检查。其他未决状态一律不重发。
- [x] `testRefusesChangedScopeAndProtectedCopies` 覆盖少一项、多一项、角色重复、版本变化、已加入相簿、共享、收藏、新编辑、已有其他成功引用、来源归属变化、旧版仍会自动运行和图库切换。全部要求零系统请求且业务记录不变。
- [x] `testRepairRecoveryDoesNotResubmit` 注入明确拒绝、超时、丢失回调、系统成功但回读不一致、SQLite 结算失败及事务前后崩溃。重启时让全部副本和原重复组消失。成功回执已落盘才允许只补本地结算。未知结果保持阻断。二次运行无新增、无重复删除、无附加数据修改。
- [x] 完整回归后对最终工具和集成改动做独立高风险审查。脚本默认提供只读差异预览，列出媒体和数据库两侧的影响以及定位和时间差。**本计划不授权提交真实删除或改写生产库。**

### 执行结果

完成程序修复、独立命令和静态审查。最后一次非宿主 XCTest 执行 269 项，0 失败。应用通过 arm64、x86_64 Release 编译。工具通过 Swift 独立编译和链接，使用本机 macOS 27 的元数据接口核对受保护字段。为遵守用户要求，未启动工具、未更新真实清单、未请求 PhotoKit 授权、未发起任何实际删除或生产记录修复。测试使用临时 SQLite 与模拟图库，真实编辑资源角色和图库路径仍需正式核对。
