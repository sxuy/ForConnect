# 参与 ForConnect

欢迎通过 Issue 反馈使用问题或讨论功能。报告连接问题时，请注明客户端和 Mac 的系统版本、网关部署方式、网络类型，以及问题发生在配对、聊天还是远程桌面阶段。请先从日志中移除配对码、邀请链接、令牌和私人聊天内容。涉及安全问题时，请使用[私密报告渠道](SECURITY.md)。

提交改动时，从 main 创建分支，在 Pull Request 中说明改动目的、复现或验证步骤，以及实际测试过的平台。构建和真机配对步骤见 [README](README.md)。

- 修改网关后，在 Server 目录运行 `go test ./...`。
- 修改共享协议后，在 macOS 上运行 `swift test --package-path Packages/ForConnectCore`。
- 修改公共工程配置时，编辑 `project.yml` 并运行 `xcodegen generate` 验证。个人测试和打包文件写入根目录的 `.local/`，个人构建号写入 `Config/Version.local.xcconfig`。
- 首次贡献请运行 `git config --local core.hooksPath .githooks` 启用提交检查。已有自定义钩子时，将 `.githooks/pre-commit` 接入现有流程。公开提交范围见[项目 Skill](.agents/skills/forconnect-public-commit/SKILL.md)。
