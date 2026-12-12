# 开发导览

当前设计见[重写设计](superpowers/specs/2026-12-12-photosync-redesign-design.md)。所有系统写入都必须经同一入口。测试与构建命令在[验证文档](testing/README.md)。

| 问题 | 代码入口 |
| --- | --- |
| 何时执行、何时停止 | [SyncController](../Sources/Sync/SyncController.swift) 合并唤醒、传递停止信号并维护用户可见状态。 |
| 一次同步的顺序 | [SyncRound](../Sources/Sync/SyncRound.swift) 先核对图库，再轮流处理来源，最后补齐和清理。外部新增可能留到下一轮，本轮成功立刻参与判重。 |
| 来源读取 | [SourceFolder](../Sources/Sync/SourceFolder.swift) 处理路径与版本，[SourceScan](../Sources/Sync/SourceScan.swift) 做直属枚举、配对识别和限量准备。超时不等于底层读取已结束。 |
| 原件与视觉指纹 | [Media](../Sources/Sync/Media.swift)、[VisualEncoder](../Sources/Sync/VisualEncoder.swift) 与 [LibraryIndex](../Sources/Sync/LibraryIndex.swift)。同一图像的视觉结果和配对身份独立保存。 |
| 数据与恢复 | [Schema.sql](../Sources/Sync/Schema.sql) 既用于新库，也用于空库初始化。[Store](../Sources/Sync/Store.swift) 保存持久记录，[LibraryWriter](../Sources/Sync/LibraryWriter.swift) 结算唯一操作。 |
| 系统边界 | [PhotoKitLibrary](../Sources/Mac/PhotoKitLibrary.swift) 提供原件、权限检查和写入。[Live Photo](live-photo.md) 列出删除前提。 |
| 菜单与设置 | [PhotosYNCApp](../Sources/Mac/PhotosYNCApp.swift) 组装真实或演示环境。[菜单](../Sources/Mac/StatusMenu.swift)与[设置](../Sources/Mac/SettingsView.swift)观察同一个控制器。 |

## 判重

照片比较原始和实际存在的编辑表示。两端用同一套 ImageIO 方向处理、sRGB 全幅缩放和 320 × 320 输入，SSCD Large 生成 1,024 维归一化向量。点积至少为 0.98 且同一候选的长短边均覆盖来源才跳过。输入摘要用于复用推理结果。它不能证明原件相同。

视频按含扩展名且区分大小写的文件名比较。Photos 可能为内容相同的视频返回第一份文件的名字。成功导入后，来源原名和图库返回名都参与本轮及后续判重。超过 10 秒的图库普通视频在遇到同名来源时按需读取拍摄信息。可靠拍摄秒值或完整设备信息明确冲突才能排除同名项。缺字段时保守跳过。来源不转码，跳过 RAW、PSD、旁车、隐藏项、包和符号链接。

## 故障处理

- 首轮清单不完整时停止写入。某些原件暂时读不到会单列，并可能漏掉只能靠这些原件识别的重复。图像处理预算默认 2 GiB，调整范围为 512 MiB 到 8 GiB，不含整个进程和模型开销。
- 从图库取回的临时原件共用 2 GiB 磁盘配额。读取失败后等待实际回调结束，成功后等待最后一个使用者释放原件，再归还对应空间。此配额与图像处理内存预算相互独立。
- 图库连续性检查使用先前见过的资产 ID，无法代替稳定的图库标识。提示怀疑切换时先检查系统照片图库与权限。样本被全部删除也可能触发提示。
- 保留 `records.sqlite` 及其 WAL 和 SHM。写入等待超过 60 秒时提示未确认，仍由原请求接收回调并结算。仅凭占位 ID 或资产消失不能推断成功。删除回调丢失时可能需要人工核查，应用不提供强制清除未确认记录的操作。
- 运行日志在新版数据根的 `Logs/`，按轮次记录计数、耗时和问题类别。真实路径与具体原因在设置中查看。
