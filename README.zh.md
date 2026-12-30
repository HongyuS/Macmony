# Macmony

在搭载 **macOS 27+** 的 Apple Silicon Mac 上，通过轻量级 4 KB 页 ARM64 Linux 微虚拟机、Virtio-GPU Venus 硬件图形加速与原生 Metal 渲染，运行桌面版 HarmonyOS 7 PC。

<p>
  <a href="#主要特性">主要特性</a> ·
  <a href="#快速开始">快速开始</a> ·
  <a href="#架构概览">架构概览</a> ·
  <a href="#构建与打包">构建与打包</a> ·
  <a href="#致谢">致谢</a> ·
  <a href="README.md">English</a>
</p>

---

Macmony 利用 Apple Silicon 上的 `Virtualization.framework` 微虚拟机运行桌面版 HarmonyOS 7 PC（`MateBook Pro` / `HAD-W24`）。由于 Apple Silicon 宿主机采用 16 KB 内存页，而 HarmonyOS 用户态二进制依赖 4 KB 内存页，Macmony 通过轻量级 4 KB 页 ARM64 Linux 6.12 内核、用户态容器运行时（`msh`）以及原生 macOS 27 Virtio/Metal 宿主机桥接层，实现接近原生的桌面体验。

## 主要特性

- **开箱即用的独立 `.app` 应用包**：内置 `virglrenderer`、纯 `arm64` 裁剪版 Khronos Vulkan Loader（`libvulkan.1.dylib`）、**KosmicKrisp**（默认 Vulkan 1.4 on Metal）、**MoltenVK**（可运行时切换的备用后端）、相对路径 Vulkan ICD 清单，以及可选内置的 Guest 运行时（`GuestRuntime/`），普通用户无需安装 Xcode、Homebrew、Vulkan SDK 或 Docker。
- **硬件 GPU 加速与 120 Hz Metal 显示**：基于 `VZCustomVirtioDevice` 与 `VZVirtioSharedMemoryRegion` 的 Virtio-GPU Venus 方案，支持零拷贝 `MTLHeap` 扫描输出、持久化宿主机 `VkPipelineCache`、支持 VSync 相位提前调度的 120 Hz `CAMetalDisplayLink`、Retina HiDPI 缩放、窗口实时自适应缩放、原生 macOS 全屏幕与硬件光标叠加。
- **EDR 高动态范围与硬件视频解码**：支持 `.rgba16Float` Display P3 / Rec.2100 HLG 与 PQ 10-bit HDR 管线，配合 macOS VideoToolbox 硬件 H.264/HEVC 解码与异步零拷贝 NV12/P010 `MTLHeap` GPU Blit。
- **原生 macOS 桌面与生态同步**：
  - Mac ↔ 虚拟机系统状态实时同步（`AF_VSOCK` 5005 端口）：MacBook 电量与充电状态、自适应 Wi-Fi / 有线以太网状态、时区、深色模式以及按需定位服务（GNSS HAL）。
  - 1:1 原生鼠标指针、MacBook 多指触控板手势与滚动、中文输入法（IME）、双向纯文本 / PNG 图片 / HTML 剪贴板以及 VirtioFS 共享文件夹（`Docs/Shared`）。
  - CoreAudio Virtio-Sound 音频播放、可选麦克风采集以及按需 macOS 摄像头直通。
  - 原生 macOS 27 USB 直通（`VZXHCIControllerConfiguration` + `VZUSBPassthroughDevice`），支持 FAT32（含 CP936 中文文件名）、exFAT 与 NTFS 外接 U 盘热插拔、安全移除及关机自动卸载。
  - 支持从 macOS 应用内或访达右键（`打开方式 → Macmony`）本地签名并侧载 `.hap` / `.hsp` 应用包，支持虚拟机暂停/恢复以及 APFS 稀疏磁盘扩容与修复。
- **首次引导向导与原生 SwiftUI 应用**：内置首次启动固件引导（默认官方 MateBook Pro HOTA 下载，同时完整支持本地 `update_full_base.zip` 导入）、免 Docker 自动安装与运行时升级、硬件自适应默认配置、实时启动/关机进度遮罩、四分页设置界面（显示 / 硬件 / 设备 / 存储）、完整中英文界面以及应用内 **开源许可证…** 查看器。

## 快速开始

1. **安装 Macmony**：打开 `Macmony.dmg` 并将 `Macmony.app` 拖入 `/Applications`（或按下方步骤本地运行 `make app` / `make dmg` 构建）。
2. **首次启动固件准备**：
   - Macmony **不包含**任何华为专有固件。
   - 首次启动时，安装向导提供两种并列的固件获取方式：
     - **下载官方 MateBook Pro（`HAD-W24`，`7.0.0.105 SP10`）HOTA 固件**：直接从华为官方服务器下载（约 11.1 GiB，支持自定义官方 HOTA 链接，并可勾选安装完成后自动清理压缩包）。
     - **导入本地固件包（`update_full_base.zip`）**：支持文件选择或拖放导入（与上游本地固件导入体验保持一致）。
   - 向导会自动校验各分区 SHA-256 摘要，并在隔离的 Linux 维护微虚拟机内完成稀疏大小写敏感 ext4 磁盘格式化、HarmonyOS 固件解包及驱动与图形栈安装（全程无需 Docker）。建议预留约 25 GiB 峰值可用空间（安装完成并清理固件压缩包后约占 13 GiB）。
3. **侧载 `.hap` / `.hsp` 应用**：HarmonyOS PC 启动后，在访达中双击或右键 **打开方式 → Macmony** 即可直接签名安装 `.hap` / `.hsp`，也可使用菜单栏 **虚拟机 → 安装应用…**（`⌘⇧I`）。

## 架构概览

| 层级 | 目录 | 职责 |
|---|---|---|
| **macOS 宿主机应用与 VMM** | `macos/` | Swift/Metal macOS 27 `Virtualization.framework` 宿主机、自定义 Virtio-GPU Venus 设备、120 Hz Metal 显示、VideoToolbox 解码器、摄像头/音频/USB 直通、系统状态同步、HAP 签名器、SwiftUI 应用与 CLI |
| **宿主机 `virglrenderer` Venus** | `macos/Vendor/`, `macos/Sources/MacmonyVirgl/` | macOS ARM64 `virglrenderer` 构建脚本（可重定位 `@rpath` / `@loader_path`）、`MTLHeap` 导入导出与持久化管线缓存 / QoS 补丁、优先从应用包发现 Vulkan/ICD 的 Objective-C++ 桥接层 |
| **Guest 4 KB Linux 内核与维护环境** | `guest/kernel/` | ARM64 Linux 6.12（`CONFIG_ARM64_4K_PAGES=y`）配置、virtio/USB/文件系统补丁、启动 initramfs 与免 Docker 维护 initramfs |
| **固件准备与根文件系统** | `guest/firmware/` | MateBook Pro HOTA 固件检查、SHA-256 校验、原生 EROFS/ext4 解包器（`image.cc`）与稀疏 ext4 工具 |
| **Guest 运行时与 VDI 驱动** | `runtime/`, `drivers/`, `guest/runtime/`, `chip/`, `overlay/`, `guest/sideload/` | `msh` HarmonyOS 容器运行时、Venus Vulkan ICD 前端与 SPIR-V 清理器、`AF_VSOCK` 显示/光标/音频/视频/摄像头/输入/剪贴板/系统同步/侧载桥接、GNSS HAL 与软件 TEE |

关于 HarmonyOS 用户态运行时与图形转换层原理，可进一步参考 [docs/how-it-works.md](docs/how-it-works.md)（英文）。

## 环境要求

- **终端用户（运行打包后的 `Macmony.app` / `Macmony.dmg`）**：
  - **Apple Silicon Mac**（M1 / M2 / M3 / M4 系列），运行 **macOS 27 或更高版本**
  - 至少 **25–30 GiB** 可用磁盘空间用于首次 HarmonyOS PC 固件部署（清理下载的 `.zip` 后常驻约 13 GiB）
- **从源码构建**：
  - **Xcode**（macOS 27 SDK）及 Homebrew 构建工具（`meson`、`ninja`、`pkg-config`、`python3`）
  - **Vulkan SDK**（提供 `libvulkan.1.dylib`、KosmicKrisp `libvulkan_kosmickrisp.dylib` 与 MoltenVK `libMoltenVK.dylib`，构建 `Macmony.app` 时自动裁剪并打包）
  - 仅在重新编译 Guest Linux 内核、initramfs、musl 运行时/驱动或 Mesa 载荷时，才需要 Linux ARM64 容器环境（如 OrbStack 或 Docker）

> **关于 USB 直通描述文件（Provisioning Profile）**：原生 `VZUSBPassthroughDevice` 直通需要授权 `org.macmony.app` 使用 `com.apple.developer.accessory-access.usb` 的 macOS Developer Portal 描述文件，并使用匹配的 Developer ID 或 Apple Development 证书签名。执行 `make app` 时，`macos/Makefile` 会自动检测并嵌入匹配的本地 `.provisionprofile`（亦可通过 `MACMONY_PROVISIONING_PROFILE=/path/to/profile.provisionprofile` 显式指定）。若本机未配置匹配描述文件或使用 ad-hoc 签名，构建脚本会自动省略该权限，确保 `Macmony.app` 正常启动且不触发 AMFI 终止；此时除 USB 直通外其余所有功能均可正常使用。

## 构建与打包

1. **构建宿主机 `virglrenderer`（Venus）**：
   ```bash
   ./macos/Vendor/build_virglrenderer.sh
   ```
   构建产物以可重定位的 `@rpath/libvirglrenderer.1.dylib`（仅保留 `@loader_path` rpath）安装到 `macos/.build/vendor/virglrenderer/lib/`。详细选项见 [macos/Vendor/README.md](macos/Vendor/README.md)。

2. **构建独立 `.app`、运行测试并生成本地 `.dmg`**：
   ```bash
   cd macos
   make app && make test && make dmg
   ```
   - `make app` 会编译 `MacmonyApp` 与 `macmony-cli`，自动发现并将纯 `arm64` 的 `libvirglrenderer.1.dylib`、`libvulkan.1.dylib`、`libvulkan_kosmickrisp.dylib` 与 `libMoltenVK.dylib` 打包进 `Contents/Frameworks/`（清理所有非可移植的宿主机/SDK/Homebrew 路径），生成 `Contents/Resources/vulkan/icd.d/` 相对路径 ICD 清单，写入应用图标 `AppIcon.icns`、`.hap`/`.hsp` 文件关联以及 `Contents/Resources/Licenses/`，并对所有嵌套二进制执行 Hardened Runtime 签名。
   - 若需一并内置 Guest 内核、initramfs、维护 initramfs 与运行时载荷到 `Contents/Resources/GuestRuntime/`，可在运行 `make app` / `make dmg` 前设置 `MACMONY_GUEST_RUNTIME_DIR=/path/to/GuestRuntime`（或放置于 `macos/.build/vendor/guest-runtime`）。
   - `make dmg` 会生成包含 `Macmony.app` 与 `Applications` 快捷方式的签名 `Macmony.dmg`。
   - 可选环境变量覆盖：`MACMONY_BUNDLE_ID`、`MACMONY_CODESIGN_IDENTITY`、`MACMONY_PROVISIONING_PROFILE`、`MACMONY_VULKAN_LIB_DIR`、`MACMONY_VIRGL_LIB`、`MACMONY_GUEST_RUNTIME_DIR`、`MACMONY_CODESIGN_OFFLINE=1`。

3. **本地 Apple 公证（支持 `.app` 与 `.dmg`）**：
   考虑到托管 macOS Runner 资源稀缺，发布签名与公证支持在本地具备 Developer ID 证书的 Mac 上一键完成：
   ```bash
   # 首次在钥匙串中保存 notarytool 凭据：
   xcrun notarytool store-credentials "macmony-notary" \
     --apple-id "<apple-id>" --team-id "<team-id>" --password "<app-specific-password>"

   # 仅公证并装订 Macmony.app：
   cd macos && make notarize MACMONY_NOTARY_PROFILE=macmony-notary

   # 同时公证并装订 Macmony.app 与 Macmony.dmg（装订 .app 后再封装并公证 .dmg）：
   cd macos && make notarize-dmg MACMONY_NOTARY_PROFILE=macmony-notary
   ```

4. **重新构建 Guest Linux 内核、initramfs 与运行时载荷（开发者可选）**：
   详见 [guest/kernel/README.md](guest/kernel/README.md)、[guest/firmware/README.md](guest/firmware/README.md) 与 [guest/runtime/README.md](guest/runtime/README.md)。

## 当前局限

- **仅支持 Apple Silicon + macOS 27+**：不支持 Intel Mac 或 macOS 26 及更早版本。
- **AppGallery 应用下载**：应用市场依赖华为真机硬件证书（[原因说明](docs/appgallery.zh.md)）。HUAWEI ID 可正常登录，第三方与自签 `.hap` / `.hsp` 可直接通过 Macmony 或访达侧载安装。
- **不包含固件文件**：本仓库及分发的 `Macmony.app` / `Macmony.dmg` 均不包含任何 HUAWEI 固件镜像，固件均在用户本机下载或导入。

## 参与贡献与安全

贡献规范、提交格式与 Pull Request 指南请见 [CONTRIBUTING.zh.md](CONTRIBUTING.zh.md)（[English](CONTRIBUTING.md)）。如发现安全问题，请按 [SECURITY.md](SECURITY.md) 私下报告。

## 法律声明与许可证

Macmony 为独立开源项目，与华为（Huawei）及苹果（Apple）无任何关联或背书关系。HarmonyOS、HUAWEI、MateBook 与 AppGallery 为华为商标；macOS、Apple Silicon、Metal 与 VideoToolbox 为 Apple Inc. 商标。

本项目采用 [AGPL-3.0](LICENSE) 许可证发布。所有随附与构建使用的第三方开源组件——包括 Linux 内核、BusyBox、e2fsprogs、Mesa/KosmicKrisp、virglrenderer、Vulkan-Loader、MoltenVK、OpenHarmony 头文件与驱动、LLVM `libc++`、musl、zlib、zstd 及 OpenSSL——均沿用各自开源协议，详见 [THIRD_PARTY.md](THIRD_PARTY.md)，完整许可证原文同时随 `Macmony.app` 内置（可在应用内通过 **Macmony › 开源许可证…** 查阅）。

## 致谢

Macmony 基于 **[NarYuki/Droidmony](https://github.com/NarYuki/Droidmony)** 分支构建，直接继承了其 HarmonyOS 容器运行时（`msh`）、VDI 驱动接口、HPS 毛玻璃 Vulkan 模糊、软件 TEE 与固件解包基础。衷心感谢 Droidmony 作者与全体贡献者，同时感谢 [iDroid](https://github.com/tiann/iDroid)、[Mesa](https://mesa3d.org/)（Venus、Zink、KosmicKrisp）与 [virglrenderer](https://gitlab.freedesktop.org/virgl/virglrenderer)。
