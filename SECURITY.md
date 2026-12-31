# Security

[简体中文](#安全)

**Reporting.** Please use [Report a vulnerability](https://github.com/HongyuS/Macmony/security/advisories/new) on GitHub rather than opening a public issue. Include the Macmony version, reproduction steps, and security impact. We will acknowledge your report, coordinate a fix, and credit you in the published advisory unless you prefer to remain anonymous. Please allow up to 90 days for coordinated disclosure before publishing details.

**Supported versions.** Only the latest release on `main` receives security fixes.

**In scope**
- Guest-to-host escapes: a HarmonyOS app, `.hap`/`.hsp` package, or guest process breaks out of the `Virtualization.framework` microVM or accesses host files outside explicitly configured VirtioFS shared folders (`Docs/Shared`).
- Host VMM, Virtio-GPU (`virglrenderer`), `AF_VSOCK` service, clipboard, camera, audio, or sideload parser memory corruption or command injection triggered by untrusted guest data or crafted `.hap`/`.hsp` packages.
- Firmware download, catalog validation, or archive extraction flaws allowing path traversal, host allowlist bypass, or tampered payloads to be accepted.
- Build, signing, or release pipeline tampering.

**Out of scope**
- Root privileges inside the guest HarmonyOS microVM container (provided intentionally inside the isolated VM).
- Vulnerabilities inside Huawei's HarmonyOS software itself (please report those to Huawei).

**Security model notes before using Macmony**
- HarmonyOS runs inside an Apple `Virtualization.framework` ARM64 Linux microVM, which isolates the guest kernel and processes from macOS at the hypervisor level. Inside the guest container itself, HarmonyOS permissions and SELinux are emulated in userspace by `msh` and do not strictly isolate apps from each other—only install `.hap` packages you trust.
- Any host folder you explicitly share with the VM (such as `Docs/Shared`) is exposed to the guest according to the read-only / read-write toggle in Settings.
- The container's security chip (`chip/`) is a software implementation. Its keys live inside the container's `rootfs.ext4` under `/root/dev/msh_tee/` and are protected by macOS file permissions rather than dedicated secure hardware.

**Verifying a release build**
- Verify the app bundle signature and notarization ticket:
  ```bash
  codesign --verify --deep --strict --verbose=2 /Applications/Macmony.app
  spctl -a -vvv /Applications/Macmony.app
  ```
- When official GitHub release attestations are published, you can also inspect provenance with `gh attestation verify Macmony.dmg --repo HongyuS/Macmony`.

---

# 安全

**报告方式。** 请不要提交公开 Issue，而是通过 GitHub 的 [Report a vulnerability](https://github.com/HongyuS/Macmony/security/advisories/new) 私下提交（仅项目维护者可见）。请提供 Macmony 版本、复现步骤与潜在影响。我们会及时确认受理并在发布修复时在安全公告中致谢（若希望匿名请提前说明）。在修复发布前请协助保密，最长不超过 90 天。

**支持的版本。** 仅对 `main` 分支最新正式版本提供安全修复。

**属于安全漏洞的范围**
- 虚拟机逃逸：HarmonyOS 应用、`.hap`/`.hsp` 包或 Guest 进程突破 `Virtualization.framework` 微虚拟机边界，或越权读写未授权的 macOS 宿主机文件（超出显式配置的 `Docs/Shared` 共享目录范围）。
- 宿主机 VMM、Virtio-GPU（`virglrenderer`）、`AF_VSOCK` 桥接服务、剪贴板、摄像头、音频或 `.hap`/`.hsp` 侧载解析器因不可信 Guest 数据或恶意安装包触发的内存安全问题或命令注入。
- 固件下载、目录校验或解包流程中的路径穿越、域名白名单绕过或篡改包接受缺陷。
- 构建、签名或发布流程可被篡改。

**不属于安全漏洞的范围**
- Guest 微虚拟机容器内部的 root 权限（该权限仅限于隔离的虚拟机内部，属于预期功能）。
- 华为 HarmonyOS 系统自身的漏洞（请直接向华为安全响应中心报告）。

**使用前须知**
- HarmonyOS 运行在 Apple `Virtualization.framework` 提供的 ARM64 Linux 微虚拟机中，宿主机与虚拟机之间具备硬件虚拟化隔离。但在容器内部，HarmonyOS 权限与 SELinux 由用户态 `msh` 模拟，无法在容器内实现应用间强隔离，请勿安装不可信的 `.hap` 应用包。
- 您在设置中主动挂载的共享文件夹（`Docs/Shared`）会按您选择的只读/读写权限暴露给虚拟机。
- 容器内的安全芯片（`chip/`）为软件实现，其密钥存放在容器 `rootfs.ext4` 的 `/root/dev/msh_tee/` 中，依托 macOS 文件系统权限保护，而非专用硬件安全芯片。

**校验发布包签名**
- 可在终端校验应用包签名与 Apple 公证票据：
  ```bash
  codesign --verify --deep --strict --verbose=2 /Applications/Macmony.app
  spctl -a -vvv /Applications/Macmony.app
  ```
- 若发布了 GitHub 构建溯源证明，还可使用 `gh attestation verify Macmony.dmg --repo HongyuS/Macmony` 核验构建来源。
