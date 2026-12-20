# 构建与验证

需要完整 Xcode 和已展开的 Git LFS 模型。当前工程用 Xcode 27.2 验证，应用部署目标为 macOS 13，测试目标为 macOS 14。请在仓库根目录运行。

## 离线自动测试

```sh
git lfs pull
xcodebuild -project PhotoSync.xcodeproj -scheme PhotoSync -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath "$PWD/work/RewriteTests" test
```

Test 动作只运行非宿主 XCTest。读取[固定图片](../../Tests/Fixtures/AdvancedDedup/README.md)与[自制媒体](../../Tests/Fixtures/LivePhotoPortable/README.md)，使用临时 SQLite、可控回调和模拟图库。无需访问系统照片。可追加 `-only-testing:PhotoSyncTests/RoundTests` 等筛选条件。任何失败、零项执行或未说明的跳过都要检查。

### 测试边界

- 组件测试通过接口给出输入，核对返回结果、错误和外部副作用。改变目录遍历顺序、批次大小、内部队列或缓存布局时，用例应保持有效。
- 同步测试用 [SyncTestCase](../../Tests/SyncTests/FixtureDirectory.swift) 准备隔离来源和 [FakeLibrary](../../Tests/SyncTests/FakeLibrary.swift)。通过同步进度、实际读写请求、图库内容和重启后的结果验收。只有会影响下载、重导或误删的外部调用才检查次数。
- [LibraryChangeTests](../../Tests/SyncTests/LibraryChangeTests.swift) 在取得清单后模拟编辑和删除。检查进度、错误、关联及实际新增，覆盖视频按需核对、实况配对、改名副本和稳定候选替补。另由 `MigrationFileTests` 验证尚有暂缓项时不能通过完整核验。
- `RecoveryTests`、`RelationshipStoreTests` 和 `RelationshipTests` 验证当前格式的回执、两端存在性、历史判重及清理转移。`MigrationTests` 与 `MigrationFileTests` 使用[合成旧库](../../Tests/Fixtures/LegacySync-v1.sql)验证转换、WAL、未决阻断、模拟新增和独立切换。对已移除的实况另查两份回执和缺失的原件指纹，防止把来源副本当成图库原件。
- `ScaleTests` 用 100,000 条合成资产检查复用和增量读取，并报告耗时。`MediaTests` 用测试包中预编译的 SSCD 模型验证 33 组实际判重结果。
- `PresentationTests` 只对演示环境离屏绘制，在 `work/Rendered/` 生成菜单、设置和清理清单的浅深色图片。
- 测试构建完成后可单独执行 60 秒空闲测量。CPU 时间包含 XCTest 进程开销。

```sh
PHOTOSYNC_MEASURE_IDLE=1 xcrun xctest -XCTest PhotoSyncTests.ControllerTests/testIdle \
  work/RewriteTests/Build/Products/Debug/PhotoSyncTests.xctest
```

### 编辑输出回归

运行 `ExactContentTests`、`LivePhotoTests`、`RecoveryTests`、`IndexTests` 和 `ScaleTests`。确认跨扩展名视频、配对标识变化、跨来源拆分与纯图库补齐均核对同版资源。不同 MOV、分属两个目标的资源和冲突不能产生整组编辑命中。重启或切换根目录后检查实际写入和历史，已关联保留项消失时仍能阻止同一副本重导，撤销编辑后按当前内容重核。无来源和原件命中的轮次不额外读取编辑视频。

### 迁移的专项验收

按[迁移工具说明](../../Tools/Migrate/README.md)分别验证数据库离线转换、清单核对与完整媒体预演。旧版编辑副本的一次性修复仅保留在[归档工具](../../Tools/EditedCopyRepair/README.md)，不再编入当前测试目标。

完整预演还要覆盖无关通知、真实版本变化、同名视频与编辑实况的关系恢复、无效来源和不可读来源的区别。用合成库完成切换后，删除模拟图库目标并改名重扫，确认不重导。复核时改变无版本目标的原件，即使视觉仍相同也必须重新核对。

常规测试不得使用生产数据。仅在已授权的专项验收中，使用 SQLite 在线备份取得独立副本，校验输入摘要，按路径和版本对账回执、关系和未决状态。对副本只做离线或清单核验，禁止按副本中的路径扫描真实媒体。切换测试使用合成库。真实 Photos 测试另建来源、数据库和测试回执，只清理当批经 ID、原件及保护状态核实的项目。

### 无人值守同步回归

- 新增目录时验证单轮范围、追加合并、全量截止时间和未扫描来源的提示。区分全部离线、部分离线、根目录读取超时、待系统确认和已保存待回读。旧问题仍可查，不能改变新增目录成功的标题。上一轮已保存、本轮才确认的输入只记入日志的补确认数。
- 查看 `live-counts` 的浅深色预览，132 个文件组成 67 个新项目、跳过 24 个时，摘要和来源行均不应出现 108。对照 `settings` 与 `settings-unauthorized` 的两组模拟版本，确认版本号在“打开日志”旁，随包信息变化。
- 模拟普通视频创建返回 3302，重开同一临时库，验证自动扫描不再提交、显式点击或文件变更可以重试。检查迟到回调、连续请求、未知写入阻断、同内容副本与后续实况配对。日志需区分实际拒绝和沿用拒绝记录。
- 视频分别从只有元数据和已有完整哈希的缓存开始。验证同一原件的配对证明优先于时长估算、同长度配对候选暂时不可读时仍检查来源、比对中断时保留已完成计数。

- 同批普通照片交换枚举顺序后都只应写入最佳版本。分别验证写入拒绝、结果未知、暂停恢复、相似链两端保留，以及清理部分旧件后重启仍可复核其余项目。
- `ExactContentTests` 使用双帧 GIF、同长度不同内容的影片、普通照片和实况组合，覆盖精确优先、大小预筛、旧库补算、成功回执、版本变更、编辑优先级、手动清理与重启。`PhotoKitTests` 验证流式哈希在临时空间已满时仍能工作，以及取消或错误回调不会生成有效指纹。`ControllerTests` 和 `PresentationTests` 检查编辑损失确认及混合清单。

- `SourceFolderTests`、`RoundTests` 验证格式过滤、来源并发、视频别名、统计与中断。`LivePhotoTests` 验证配对、组内判重和迟到副本。固定超限、临时占用和重新准入见 `IndexTests`、`PhotoKitTests`。
- `MediaTests` 将[自制 MPG 样本](../../Tests/Fixtures/PreciseTiming.mpg.lzfse)解压到临时目录，核对直接读取和带进度回调的音轨及配对信息。样本为 10 秒黑画面和 689.0625 Hz 合成音，使用 FFmpeg 9.0.2 编码为 MPEG-1 视频和 MP2 音轨，按 CC0 1.0 提供。macOS 27.2.1 默认读取该文件会报 `-12979`。测试以最终读取结果为准，允许其他系统直接成功。
- `RoundTests`、`PresentationTests` 和 `ControllerTests` 分别核对根目录缺失、权限错误和超时。单纯离线只记录来源状态，菜单、设置和复制详情无离线诊断，匿名日志的错误统计为空。局部扫描保留未扫描来源的离线状态，停用后迟到的结果不能恢复其提示。
- `LivePhotoTests` 在 22 组独立配对中途移走临时来源。断线前后的新增合计 22 项，再扫新增 0，清理 0。另测即时和轮末核验、5 分钟后恢复、同名文件和坏文件等待。`RecoveryTests` 验证最终校验失败时无提交，保存后断线时保留回执并阻断跨来源重导。
- 慢读测试分别推进清醒时间和包含睡眠的时间。核对 30 秒、120 秒无进展时限，30 至 240 分钟等待期间跨过睡眠的重试，以及仍未返回的读取继续占用原路径和名额。另需检查同目录继续处理、跨轮不重开、已知配对不会缩组，以及文件替换后的重试。实况视频比较时临时移走原件，再恢复原版本，检验元数据缓存命中不会重置连续失败的间隔。用 `MediaTests` 核对有无进度回调的视频元数据与取消行为、超宽 JPEG 视觉结果和并发解码预算。`IndexTests` 验证旧内存上限记录升级后会重试。
- `CleanupTests`、`RecoveryTests` 和 `ControllerTests` 验证无人点击时零删除、整批变更、复核失败、暂停和迟到回调。手动提交与定时扫描必须分开验证。恢复测试让一次扫描在定时点前一秒结束，保持时钟不动，检查只有离线根目录恢复才会启动新一轮。同时模拟已恢复根目录中的慢属性读取，验证离线提示按来源立即清除。测试拒绝、超时和回调丢失时使用模拟图库。
- `LivePhotoTests` 和 `CleanupTests` 还覆盖多套来源的配对边界、像素与总字节排序、动作差异、独立视频精确比较、未标记版本的变更、暂停与提交前变更，以及清理后的下一轮。`PresentationTests` 离屏绘制同名实况的尺寸、体积及风险提示。
- 真实系统验证须单独获得授权。仅用明确标记的测试项目验证未点击不删除、取消后不重发、复核变更后不提交、批量成功只删除所列旧件。不可对用户图库已有项目开展清理测试。

## 未签名 Universal 编译

```sh
xcodebuild -project PhotoSync.xcodeproj -scheme PhotoSync -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath "$PWD/work/RewriteBuild" \
  ARCHS='arm64 x86_64' ONLY_ACTIVE_ARCH=NO CODE_SIGNING_ALLOWED=NO build
app="$PWD/work/RewriteBuild/Build/Products/Release/PhotosYNC.app"
lipo -archs "$app/Contents/MacOS/PhotosYNC"
plutil -p "$app/Contents/Info.plist"
ls "$app/Contents/Resources"
```

核对两个架构、LSUIElement、图库权限文案、图标、Schema.sql、SSCDLarge.mlmodelc 和 LICENSE-SSCD.txt。该命令不启动应用，也不产生可分发的签名包。

## 本地打包

在已提交且干净的工作区运行 [`scripts/package-release.sh`](../../scripts/package-release.sh)。脚本从同一提交的 Git 归档验收并构建，核对模型权重和随包资源，生成 ad-hoc 签名的 Universal 应用与只读 DMG。打包不安装、不启动、不公证，也不对外发布。

产物、测试报告 `tests.json`、`PhotosYNC.provenance` 和 `SHA256SUMS` 位于 `outputs/releases/<版本号>/`。可在该目录运行 `shasum -a 256 -c SHA256SUMS`。已有发布目录或同版本锁会阻止打包，构建日志保留在终端输出的 `work/release-*` 目录中。

## 需要单独验证的场景

- 原生交互须有当次前台授权。仅用开发构建的 `--demo` 验证菜单开合、暂停继续、来源列表滚动、设置重开和复制。演示环境不应提示图库权限、访问生产数据或注册登录项。
- 普通启动可能自动同步。真实 PhotoKit、iCloud、创建、播放、外部权限变化与清理只在明确授权的环境和资产范围内测试。不能切换图库、修改 TCC、触碰其他资产或清空最近删除。
- macOS 13、Intel、签名、公证与实际分发均需单独证据。编译、模拟回调和离屏渲染不能代替实机验收。
