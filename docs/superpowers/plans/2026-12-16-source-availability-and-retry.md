# 来源离线、恢复与重试 Implementation Plan

> **For agentic workers** — Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal** 完成 052-01 至 052-04。来源缺失时只显示来源状态，断开后能可靠恢复，真正的失败有正确的重试期限。

**Architecture** 沿用 `SourceProgress`、`RoundResult` 和 `ProgressSnapshot`。由来源访问层识别根目录可用性，扫描轮负责处理来源进度和跨阶段断线，控制器负责跨轮保留与恢复调度。文件重试和在途读取分别计时。

**Tech Stack** Swift、SwiftUI、Foundation、PhotoKit、SQLite v1、XCTest。

**Spec** [来源离线、恢复与重试设计](../specs/2026-12-16-source-availability-and-retry-design.md)。用户已确认本方案。

## Global Constraints

- 应用支持 macOS 13，测试目标 macOS 14。不新增依赖、数据库表、常驻监控服务或后台定时器。来源只读，不自动挂载。
- 每轮独立统计，新增数仍为实际保存的 Photos 目标数。保留部分与全部离线的区别。空闲时约 60 秒探测已确认离线的根目录，全量周期仍为 30 分钟。
- 保留单一写入槽、未知结果阻断、用户手动清理、普通视频 3302 记忆、原件精确判重和实况证据要求。延迟返回的读取必须继续占用路径及名额。
- 先用隔离来源、临时库和模拟图库复现。断言用户看到的状态、日志及读写副作用，不检查内部队列、字典、批次大小或后台任务对象。

## Review Focus

1. 目录缺失与权限错误同时出现，诊断只保留权限错误。
2. 局部扫描、清理待确认、暂停或停用与恢复探测交错时，旧回调不能让已停用的目录重新出现。
3. 机器休眠跨过重试期限，而同一文件上一次物理读取仍未结束。
4. 一个来源在实况核验后段断开，其他来源和图库故障的归属仍准确。
5. Photos 已保存但未完成回读时断线，同一原件也在另一个来源。

## 验证入口

在仓库根目录执行下列命令。每个任务先加上对应的 `-only-testing:PhotoSyncTests/测试类` 参数运行失败用例，再跑同组回归。最终移除筛选参数。

```sh
xcodebuild -project PhotoSync.xcodeproj -scheme PhotoSync -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath "$PWD/work/RewriteTests" test
```

## 1. 分离文件重试和无进展超时 · 052-02

**文件**　[SourceReads.swift](../../../Sources/Sync/SourceReads.swift)、[RoundTests.swift](../../../Tests/SyncTests/RoundTests.swift)、[LivePhotoTests.swift](../../../Tests/SyncTests/LivePhotoTests.swift)。

- [x] 新增 `testRetryDeadlineIncludesSleepButReadTimeoutDoesNot`。以两个独立可控时间源模拟休眠。实际经过 1,799 秒时仍为 `.fileBackoff`，到 1,800 秒后原版本可再次读取。只推进含睡眠的时间，阻塞中的读取不能产生 `.fileTimeout`。再推进清醒时间，验证普通 30 秒和精确解析 120 秒时限。
- [x] 新增 `testExpiredRetryCannotOverlapAnOutstandingRead`。到期时保留同路径占用，确认不会重开或写入，另一路径可继续。核对连续失败间隔为 30、60、120、240、240 分钟，文件版本改变可提前重试。运行 RoundTests 和 LivePhotoTests，记录现版本失败。
- [x] 将 `SourceReads` 的计时输入拆为 `awakeNow: () -> TimeInterval` 与 `retryNow: () -> ContinuousClock.Instant`，默认分别使用 `ProcessInfo.processInfo.systemUptime` 和 `ContinuousClock().now`。前者用于 `Activity`，后者用于 `Failure.retry`、到期判断及剩余分钟。迁移已有测试的时钟注入，保留失效版本与操作类型的规则。
- [x] 重跑上述测试和 ControllerTests 的拒绝重试场景，确认无真实分钟级等待、无漏跑，按变更文件提交。

## 2. 用来源状态驱动展示和恢复 · 052-04、052-01

**文件**　`Sources/Sync/` 中的 `SourceFolder.swift`、`SourceReads.swift`、`SourceScan.swift`、`SyncRound.swift`、`Progress.swift`、`SyncController.swift`、`SyncLog.swift`，以及 `Sources/Mac/` 中的 `PhotosYNCApp.swift`、`SettingsView.swift`、`StatusMenu.swift`。测试位于 `Tests/SyncTests/`。

- [x] 先在 SourceFolderTests、RoundTests 用真实缺失的临时目录、根目录访问被拒、读取超时、子目录缺失、坏文件分别复现。只缺根目录时，断言 `XCTAssertEqual(result.phase, .offline)`、`XCTAssertTrue(result.issues.isEmpty)`，同时核对日志来源状态和空的错误计数。混合离线为 `.partial`。替换旧测试中必须出现 `.root` 错误的断言。
- [x] 在 ControllerTests、PresentationTests 固化局部扫描保留离线、恢复后其他来源尚未结束就清除该行、停用后迟到回调无效、全部离线不显示问题入口，以及真实错误仍可复制。先运行这四组测试，确认失败与旧行为一致。
- [x] 根目录读取与探测统一使用 `RootAccess<Value>` 的三个结果 `.ready(Value)`、`.offline`、`.failed(Issue)`。根目录或必要父路径的 `ENOENT` 及等效 Foundation 文件缺失错误归入离线。保留取消与全局中断。首次列举使用已返回的条目，避免重复读目录。
- [x] 在 `SourceProgress` 记录来源状态。`RoundResult.finishScan` 显式判断本轮有无离线以及其他启用来源是否均已离线。删除 `SyncIssues.offlineRoots` 和用于表达缺失的错误构造。日志复用 `sources[].state`。在场景测试中确认真实权限与超时问题的阶段、原因和来源未丢失。
- [x] 在 `ProgressSnapshot` 以来源 ID 合并未复查的离线状态。区分保留状态与当前可探测集合。`SyncController` 继续用现有定时器，依据状态派生恢复名单，更新状态后以 `.recovered` 触发合并扫描。复查后重新验证暂停、任务有效性、启用来源及待确认写入。恢复不能绕过待确认写入，也不能授予手动重试 3302 的资格。
- [x] 由 `SourceLabel` 读取离线状态，显示普通文件夹和「离线，等待恢复」。菜单、设置、复制详情继续共用真实诊断。删除设置中两行说明及专属间距，更新演示来源。检查浅深色离屏渲染以及实际问题和清理入口的可达性。
- [x] 重跑四组测试和 RecoveryTests，确认现有标题、恢复、空闲与待确认行为后提交。

## 3. 统一处理中途断线 · 052-03、052-04

**文件**　`Sources/Sync/` 中的 `SourceReads.swift`、`SourceScan.swift`、`SyncRound.swift`、`LivePhoto.swift`、`LibraryWriter.swift`。提交前最后一次来源复核还涉及 `PhotoLibrary.swift`、`Sources/Mac/PhotoKitLibrary.swift` 及写入结果的接收方。测试使用 RoundTests、LivePhotoTests、ControllerTests、RecoveryTests 及现有模拟图库。沿用前两步的来源状态与两种计时。

- [x] 增加 `testDisconnectDuringLiveComparisonRecoversWithoutReimport`。在已确认的导入进度后移走合成目录，按测试实际收到的成功 ID 核对断线前后各保存一次。再用 22 组、前 8 组完成后的固定场景做隔离回归。实际写入总数应为 22，恢复后重扫新增 0，自动删除 0。
- [x] 增加 `testQuickRemountRetriesOnlyInterruptedFiles`。同一来源中先有坏文件，随后另一组在读取 MOV 时断线。5 分钟后恢复扫描只补齐中断的实况，断线前的坏文件仍为 `.fileBackoff`，其他来源同名文件不受影响。
- [x] 分别覆盖即时配对、轮末延迟配对、提交前来源复核、单文件缺失但根目录可用、单纯读取图库失败。确认断线判为离线，未决组不被拆分，其他来源继续。用恢复触发的自动扫描核对之前被 Photos 拒绝的普通视频不会重新提交。
- [x] 用 `testDisconnectAfterSaveStopsBeforeDuplicateWrite` 在实际保存回调后、完整复核前移走来源。确认 `XCTAssertEqual(fake.physicalWrites, 1)`，成功回执保留，下一轮核实后另一来源不再写入。对未知回调继续检查创建和清理都受阻。先运行以上用例取得失败证据。
- [x] 将来源读失败统一交给扫描轮按来源复查。记录原始错误种类与所属文件。根目录缺失时，停止本轮该来源，避免末尾用 `.finished` 覆写离线。仅对本次断线造成的失败免除新增等待期。其他根目录和单文件故障沿用各自的处理。正常读路径不增加根目录探测。
- [x] 让 `LivePhoto.resolve` 和 `finish` 保留来源与图库的区分。失联组合本轮整体暂缓。写入前文件校验失败归属到具体来源，写入后复查失败保留 `.libraryChanged` 和成功数，不能恢复本轮写入。验证跨轮仅靠图库已有完整证据仍能正常补齐。
- [x] 重跑本组、既有清理与判重测试。更新 [开发导览](../../README.md)、[产品需求](../../product-requirements.md)、[验证文档](../../testing/README.md) 及 [更新记录](../../../CHANGELOG.md) 的未发布部分，提交本组变更。

## 完成条件

- [x] 按[验证文档](../../testing/README.md)运行全量非宿主 XCTest，核对实际执行数、零失败、零跳过，再运行未签名 Universal 编译。确认应用包含 arm64 和 x86_64。
- [x] 核对离屏截图、匿名日志和隔离断线实验，分别报告验证范围。未经独立授权不启动正式应用、不操作系统图库、不打包或部署。

## 验收结果

2026-12-16 在代码提交 `57544c5` 上运行全量非宿主 XCTest。macOS arm64 上 236 项通过，0 失败，0 跳过。未签名 Release 编译含 arm64 和 x86_64，已核对菜单栏标记、照片权限文案、图标、数据库定义、模型权重和许可。浅色和深色离屏设置预览已检查。

独立重放 22 组合成实况，模拟图库断线前新增 8 项，5 分钟后恢复扫描新增 14 项，此后三轮分别新增 0 项。五轮均无待确认写入、清理候选和删除，断线轮匿名日志记录离线状态，错误和原因统计为空。另验证已发生的 MOV 解析错误仍保留，图库临时副本故障不会让来源等待重试，已知配对成员失联时跨来源的另一半本轮暂缓。

本次未启动正式应用，未在真实 Photos、真实 NAS 或 Intel 硬件上运行，未打包或部署。
