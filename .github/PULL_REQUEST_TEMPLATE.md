## What and why / 修改内容与原因

<!-- Closes #123 -->

## Tested on / 测试环境

<!-- Mac model & Apple Silicon chip, macOS version, HarmonyOS PC firmware version. Note if only unit tests were run. / 请填写 Mac 机型与芯片、macOS 版本、HarmonyOS PC 固件版本；如果仅运行了单元测试，也请如实说明。 -->

## Checklist / 自查清单

- [ ] `cd macos && make test` passes, and `make app` builds cleanly with zero warnings (or relevant guest/driver tests pass). / `cd macos && make test` 全部通过，`make app` 无警告构建通过（或对应的 Guest/驱动测试通过）
- [ ] New user-facing app strings are added to both `en.lproj/Localizable.strings` and `zh-Hans.lproj/Localizable.strings` (verified by the localization parity test). / 新增的应用界面文案已同步写入中英文 `Localizable.strings`（并通过本地化一致性测试）
- [ ] No proprietary HUAWEI firmware files, keys, certificates, or decompiled code are included. / 不包含任何华为专有固件、密钥、证书或反编译代码
- [ ] Any third-party code or library is listed in `THIRD_PARTY.md` and `macos/Sources/MacmonyApp/Resources/Licenses/manifest.json` with an AGPL-3.0-compatible license. / 引入的第三方代码或库已登记至 `THIRD_PARTY.md` 和 `manifest.json`，且许可证与 AGPL-3.0 兼容
- [ ] Existing user containers and rootfs data remain intact across updates. / 改动不会破坏用户现有的容器与 rootfs 数据
