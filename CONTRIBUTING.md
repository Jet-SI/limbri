# 参与 Limbri

欢迎用中文或英文反馈。提交问题前请先搜索已有 Issue。复现问题尽量从「文件 → 打开示例导图」开始，附上版本、步骤和实际结果。提出功能建议时，说明想完成的任务和遇到的困难。

请勿上传真实导图、恢复副本、API 密钥或含个人路径的日志。需要样例时，用虚构内容重建最小文件。

## 在本机运行

使用 Apple Silicon Mac、macOS 15 或更高版本、Xcode 命令行工具和 Python 3。在仓库根目录运行 `./scripts/blood run`。脚本会校验并安装项目固定的 Blood SDK，下载中断可续传。详见[首次安装](src/README.md#首次安装)。

## 提交改动

1. 从 `main` 新建分支。每个 PR 聚焦一项改动，修复问题时尽量附上回归测试。
2. 在已登录的 macOS 桌面会话中运行下面的检查。兼容性脚本自行生成临时样本。
3. 在 PR 中写明用户能看到的变化、验证步骤和未覆盖项。界面改动请对照 [DESIGN.md](DESIGN.md#6-提交前如何验收) 并附脱敏截图。涉及文件格式时说明旧文件如何打开和保存。

```sh
./scripts/blood lint
./scripts/blood verify
python3 scripts/verify-blood-compat.py
```

[源码导航](src/README.md) · [打包验证](docs/macos-packaging.md) · [更新日志](CHANGELOG.md)

## Contributing in English

Issues and pull requests in English are welcome. Describe the task, expected result, and steps to reproduce. Use synthetic examples and remove private paths, map content and API keys.

Start with the [English README](README.en.md#quick-start). Branch from `main` and keep each PR focused. Run the three checks above in a logged-in macOS desktop session with Python 3. Include test results, any gaps, and screenshots for UI changes. For file format changes, describe what happens to existing maps.
