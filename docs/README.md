# 开发文档

这里记录当前有效规则和已知缺口，不含未来方案。先读与你的改动有关的一篇；无需遍历历史设计。接口和执行细节沿文末链接进入代码与测试。

| 要改什么 | 读哪里 |
| --- | --- |
| 模块边界、启动、并发、数据库恢复 | [架构](architecture.md) |
| 来源扫描、视频判重、导入和重试 | [同步](sync.md) |
| 照片判重、模型、索引复用、内存 | [视觉索引](visual-index.md) |
| Live Photo 识别、补齐、旧单项清理 | [Live Photo](live-photo.md) |
| 菜单、设置、状态、进度、hover | [界面](interface.md) |
| 测试命令、时间预算、UI 验收、打包 | [验证与发布](testing/README.md) |
| 某版本改了什么 | [Changelog](../CHANGELOG.md) |

## 当前未解决

- **设置页错误文字偶发倒置：** 尚未复现、未修复。原生 UI 矩阵通过不代表该现场问题已解决。

## 文档维护

当前规则只在对应主题页维护一份；修改行为时同步更新规则与回归测试。已完成的 spec、计划、研究和验收流水不再另存 Markdown，历史用 Git 查询；发布变化只写 changelog。尚未实现的提议不能混入当前契约。

`docs/research/` 保留被构建和测试直接使用的 JSON、样本结果等机器输入；素材许可留在 [fixtures](../Tests/Fixtures/AdvancedDedup/README.md)，不能当作冗余文档删除。
