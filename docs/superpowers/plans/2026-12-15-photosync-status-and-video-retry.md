# 同步结果与视频重试 Implementation Plan

> **For agentic workers:** Use superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal** 按照[已确认设计](../specs/2026-12-15-photosync-status-and-video-retry-design.md)解决 051-01 至 051-04。

**Architecture** 轮次结束决定状态，控制器保留旧问题。PhotoKit 返回明确的拒绝类型，写入端用既有事务记录普通视频拒绝。

**Tech Stack** Swift、SwiftUI、SQLite v1、PhotoKit、XCTest。

## Global Constraints

应用支持 macOS 13，测试目标 macOS 14。来源只读，不迁移数据库，不更改判重、配对、删除和读取退避。保留单一写入槽和未知结果阻断。

## Review Focus

关注局部扫描仅新增目录离线、保存后读回失败、连续点击和内部复查合并、超时后才收到拒绝、已拒 MOV 后来组成实况这五类边界。

## 1. 同步状态与摘要

- [x] 在 ControllerTests、RoundTests、RecoveryTests、PresentationTests 先复现历史问题污染标题，确认混合离线为 `.partial`、全部离线为「等待来源恢复」、未决操作为「等待 Photos 确认」。更新相关实况和精确判重的状态断言，保留对副作用的核验。
- [x] 在 Progress、SyncRound、SyncController 只结算一次主状态。StatusMenu 和 SettingsView 使用同一标题。仅展示 `targets` 作为导入结果，设置底部读包内版本。用 132 个输入、67 个目标和下一轮无新增核对浅深色。
- [x] 跑相关 XCTest，核对状态、界面和回读失败的成功回执，再提交。

## 2. 拒绝记录和显式重试

- [x] 在 ControllerTests、RecoveryTests、ExactContentTests 和 LivePhotoTests 通过 PhotoKit 的错误映射注入 3302。重启自动扫描后断言 `XCTAssertEqual(fake.physicalWrites, 1)`，手动重试后应为 2。核对版本变化、迟到结算、精确副本、配对和非视频例外。
- [x] PhotoKitLibrary、PhotoLibrary 保留结构化拒绝。LibraryWriter 在提交前检查，在最终回调和补确认时结算。SyncController 和 RunPermit 仅传递真实点击，合并后保留一次。Progress、SyncLog 区分真实拒绝与沿用记录。
- [x] 核对日志不含原始路径，更新现行说明及更新日志。按[验证入口](../../testing/README.md)运行 `xcodebuild -project PhotoSync.xcodeproj -scheme PhotoSync -configuration Debug -destination 'platform=macOS,arch=arm64' -derivedDataPath "$PWD/work/RewriteTests" test` 和未签名通用构建。要求测试全部通过、无跳过，程序包含 arm64 和 x86_64。独立评审、核验后提交。
