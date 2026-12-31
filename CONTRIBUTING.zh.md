# 参与贡献

[English](CONTRIBUTING.md)

Issue、Pull Request 与讨论区均欢迎使用简体中文或英文。

| 内容 | 提交位置 |
|---|---|
| 问题反馈 | [Issue：问题反馈](https://github.com/HongyuS/Macmony/issues/new?template=1-bug.yml)，请附诊断包或日志 |
| 功能建议 | [Issue：功能建议](https://github.com/HongyuS/Macmony/issues/new?template=2-request.yml) |
| 使用疑问 | [Discussions](https://github.com/HongyuS/Macmony/discussions) |
| 安全漏洞 | [私下报告](SECURITY.md#安全) |

## Issue 处理流程

1. **`needs triage`**：尚未审阅。
2. **`needs info`**：缺少必要信息或诊断日志，补充回复后将移除该标签；长期无回复可能会暂时关闭，随时可重新打开。
3. **`confirmed`**：已确认复现或采纳，并标注对应的 `area:` 标签（`macos`、`guest`、`runtime`、`drivers`、`security chip`、`build` 或 `documentation`）。
4. 修复合并后关闭；或标注为 **`duplicate`**（重复）、**`wontfix`**（不计划处理并说明原因）或 **`HarmonyOS`**（HarmonyOS 自身行为或依赖华为真机硬件）。

## Pull Request

- **较大改动**：请先通过 Issue 或 Discussions 沟通方案，避免重复投入；小型修复与文档改进可直接提交 PR。
- **构建与架构**：构建步骤见 [README.zh.md](README.zh.md#构建与打包)，整体架构与运行原理见 [docs/how-it-works.md](docs/how-it-works.md)（英文）。
- **单一主题**：每个 Pull Request 只解决一个明确问题，写清改动原因、效果以及测试所用的 Mac 机型 / macOS 版本 / HarmonyOS PC 固件（若仅运行单元测试也请如实说明）。
- **目标平台**：Macmony 专注于 **Apple Silicon（ARM64）上的 macOS 27+** 及桌面版 HarmonyOS 7 PC（`MateBook Pro` / `HAD-W24`）。
- **测试要求**：
  - 宿主机 Swift 改动请放在 `macos/Sources/` 下，并在 `macos/Tests/` 补充单元测试（运行 `cd macos && make test`）。
  - 确认 `cd macos && make app` 零警告编译通过且签名有效。
  - Guest 运行时、驱动或固件解包改动请同步补充或更新对应的 C/C++ 或 Python 测试。
- **界面本地化**：`MacmonyApp` 的用户可见文案均应写入 `macos/Sources/MacmonyApp/Resources/en.lproj/Localizable.strings` 与 `zh-Hans.lproj/Localizable.strings`，不要硬编码在 Swift 视图中。中英文键名与格式化占位符必须保持 100% 一致（由单元测试自动校验）。
- **保护用户现有容器**：改动不得破坏用户已部署的 `rootfs.ext4` 与个人数据；对现有容器的运行时更新应通过无损升级链路（`MaintenanceVMRunner.upgradeRuntime`）完成。

## 无法接受的内容

- 华为专有固件文件、镜像、系统二进制、密钥或反编译代码。欢迎提供行为分析与洁净室实现。
- 许可证与 [AGPL-3.0](LICENSE) 不兼容的代码。兼容的第三方组件必须同步登记到 [THIRD_PARTY.md](THIRD_PARTY.md) 与 `macos/Sources/MacmonyApp/Resources/Licenses/manifest.json`。
- 从华为真机提取的硬件密钥或证书，或伪造的华为证书。

所有贡献均与项目主体一致，采用 [AGPL-3.0](LICENSE) 许可证发布。参与社区交流时请遵守[行为准则](CODE_OF_CONDUCT.md)。
