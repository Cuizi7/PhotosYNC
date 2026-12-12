# 照片判重固定样本

[当前选择](active-suite.json) 包含 33 例和 42 张图。[原始清单](manifest.json) 保留 44 例底本，[预期结果](expected-results.json) 给出有方向的比较与导入动作。[MediaTests](../../SyncTests/MediaTests.swift) 运行实际模型，逐例检查内容及动作。当前选择应有 11 例跳过、22 例导入。测试方法见[构建与验证](../../../docs/testing/README.md)。

这些样本用于回归，不能据此推断总体误判率。禁止为通过测试更改预期标签。

Commons、自制图与六张用户提供照片的许可各不相同。请保留 [LICENSES](LICENSES.md)、[许可核对](LICENSE_REVIEW.md)、[公开测试用途授权](PUBLICATION_AUTHORIZATION.md)、[人工审核](human-review.json) 和来源记录。用户提供的图片只可用于本公开仓库中的 PhotosYNC 测试，不随应用打包。
