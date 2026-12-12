# 构建与验证

需要完整 Xcode 和已展开的 Git LFS 模型。当前工程用 Xcode 27.2 验证，应用部署目标为 macOS 13，测试目标为 macOS 14。请在仓库根目录运行。

## 离线自动测试

```sh
git lfs pull
xcodebuild -project PhotoSync.xcodeproj -scheme PhotoSync -configuration Debug \
  -destination 'platform=macOS' -derivedDataPath "$PWD/work/RewriteTests" test
```

Test 动作只运行非宿主 XCTest。读取[固定图片](../../Tests/Fixtures/AdvancedDedup/README.md)与[自制媒体](../../Tests/Fixtures/LivePhotoPortable/README.md)，使用临时 SQLite、可控回调和模拟图库。无需访问系统照片。可追加 `-only-testing:PhotoSyncTests/RoundTests` 等筛选条件。任何失败、零项执行或未说明的跳过都要检查。

- `ScaleTests` 写入 100,000 条合成资产和 1,024 维向量，报告准备、复用和单项更新耗时。实际模型另用 33 例验证。
- `RecoveryTests` 使用独立子进程模拟中断。`PresentationTests` 只对演示环境离屏绘制，在 `work/Rendered/` 生成菜单与设置的浅深色图片。
- 测试构建完成后可单独执行 60 秒空闲测量。CPU 时间包含 XCTest 进程开销。

```sh
PHOTOSYNC_MEASURE_IDLE=1 xcrun xctest -XCTest PhotoSyncTests.ControllerTests/testIdle \
  work/RewriteTests/Build/Products/Debug/PhotoSyncTests.xctest
```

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
