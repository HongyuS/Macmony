# Macmony

在搭载 **macOS 27+** 的 Apple Silicon Mac 上，通过轻量级 4 KB 页 ARM64 Linux 微虚拟机、Virtio-GPU Venus 硬件图形加速与原生 Metal 渲染，运行桌面版 HarmonyOS 7 PC。

<p>
  <a href="#主要特性">主要特性</a> ·
  <a href="#架构概览">架构概览</a> ·
  <a href="#环境要求">环境要求</a> ·
  <a href="#构建步骤">构建步骤</a> ·
  <a href="#致谢">致谢</a> ·
  <a href="README.md">English</a>
</p>

---

Macmony 利用 Apple Silicon 上的 `Virtualization.framework` 微虚拟机运行桌面版 HarmonyOS 7 PC（`MateBook Pro` / `HAD-W24`）。由于 Apple Silicon 宿主机采用 16 KB 内存页，而 HarmonyOS 用户态二进制依赖 4 KB 内存页，Macmony 通过轻量级 4 KB 页 ARM64 Linux 6.12 内核、用户态容器运行时（`msh`）以及原生 macOS 27 Virtio/Metal 宿主机桥接层，实现接近原生的桌面体验。

## 主要特性

- **硬件 GPU 加速与 120 Hz Metal 显示**：基于 `VZCustomVirtioDevice` 与 `VZVirtioSharedMemoryRegion` 的 Virtio-GPU Venus 方案，宿主机通过 `virglrenderer` + **KosmicKrisp**（Vulkan 1.4 on Metal，支持运行时切换 MoltenVK）实现零拷贝 `MTLHeap` 扫描输出、持久化宿主机 `VkPipelineCache`、支持 VSync 相位提前调度的 120 Hz `CAMetalDisplayLink`、窗口实时自适应缩放、原生 macOS 全屏幕与硬件光标叠加。
- **EDR 高动态范围与硬件视频解码**：支持 `.rgba16Float` Display P3 / Rec.2100 HLG 与 PQ 10-bit HDR 管线，配合 macOS VideoToolbox 硬件 H.264/HEVC 解码与异步零拷贝 NV12/P010 `MTLHeap` GPU Blit。
- **原生 macOS 桌面与生态同步**：
  - Mac ↔ 虚拟机系统状态实时同步（`AF_VSOCK` 5005 端口）：MacBook 电量与充电状态、自适应 Wi-Fi / 有线以太网状态、时区、深色模式以及按需定位服务（GNSS HAL）。
  - 1:1 原生鼠标指针、MacBook 多指触控板手势与滚动、中文输入法（IME）、双向剪贴板以及 VirtioFS 共享文件夹（`Docs/Shared`）。
  - CoreAudio Virtio-Sound 音频播放与可选麦克风采集。
  - 原生 macOS 27 USB 直通（`VZXHCIControllerConfiguration` + `VZUSBPassthroughDevice`），支持 FAT32（含 CP936 中文文件名）、exFAT 与 NTFS 外接 U 盘热插拔、安全移除及关机自动卸载。
  - 本地 `.hap` 签名与侧载安装、虚拟机挂起/恢复以及 APFS 稀疏磁盘在线扩容。
- **原生 SwiftUI 应用**：简洁的单机控制窗口、独立虚拟机显示窗口、四分页设置界面（显示 / 硬件 / 设备 / 存储）、完整中英文界面以及 Developer ID + Hardened Runtime 签名支持。

## 架构概览

| 层级 | 目录 | 职责 |
|---|---|---|
| **macOS 宿主机应用与 VMM** | `macos/` | Swift/Metal macOS 27 `Virtualization.framework` 宿主机、自定义 Virtio-GPU Venus 设备、120 Hz Metal 显示、VideoToolbox 解码器、USB 直通、系统状态同步、HAP 签名器、SwiftUI 应用与 CLI |
| **宿主机 `virglrenderer` Venus** | `macos/Vendor/`, `macos/Sources/MacmonyVirgl/` | macOS ARM64 `virglrenderer` 构建脚本、`MTLHeap` 导入导出与持久化管线缓存 / QoS 补丁、Objective-C++ 桥接层 |
| **Guest 4 KB Linux 内核** | `guest/kernel/` | ARM64 Linux 6.12（`CONFIG_ARM64_4K_PAGES=y`）配置、virtio/USB/文件系统补丁及 initramfs |
| **固件准备与根文件系统** | `guest/firmware/` | MateBook Pro HOTA 固件检查、SHA-256 校验、原生 EROFS/ext4 解包器（`image.cc`）与稀疏 ext4 构建脚本 |
| **Guest 运行时与 VDI 驱动** | `runtime/`, `drivers/`, `guest/runtime/`, `chip/`, `overlay/`, `guest/sideload/` | `msh` HarmonyOS 容器运行时、Venus Vulkan ICD 前端与 SPIR-V 清理器、`AF_VSOCK` 显示/光标/音频/视频/输入/剪贴板/系统同步/侧载桥接、GNSS HAL 与软件 TEE |

关于 HarmonyOS 用户态运行时与图形转换层原理，可进一步参考 [docs/how-it-works.md](docs/how-it-works.md)（英文）。

## 环境要求

- **Apple Silicon Mac**（M1 / M2 / M3 / M4 系列），运行 **macOS 27 或更高版本**
- **Xcode**（macOS 27 SDK）及 Homebrew 构建工具（`meson`、`ninja`、`pkg-config`、`python3`）
- **Vulkan SDK**（提供默认的 `libkosmickrisp_icd.json` 或备选的 `MoltenVK_icd.json`）
- Linux ARM64 容器环境（如 OrbStack 或 Docker），用于构建 Guest 内核、musl 运行时/驱动与 ext4 根文件系统
- Git 仓库外至少 **30 GiB** 可用磁盘空间，用于存放固件与容器镜像

> **关于 USB 直通签名**：原生 `VZUSBPassthroughDevice` 直通需要授权 `org.macmony.app` 使用 `com.apple.developer.accessory-access.usb` 的 macOS Developer Portal 描述文件（`.provisionprofile`）。`macos/Makefile` 会在本地存在匹配描述文件时自动嵌入；未配置描述文件时会自动跳过该权限，保证本地构建不会触发 AMFI 终止。

## 构建步骤

1. **构建宿主机 `virglrenderer`（Venus）**：
   ```bash
   ./macos/Vendor/build_virglrenderer.sh
   ```
   后端与 Vulkan SDK 配置说明见 [macos/Vendor/README.md](macos/Vendor/README.md)。

2. **构建 macOS 应用、CLI 并运行 Swift 单元测试**：
   ```bash
   cd macos
   make app && make test
   ```
   可选签名与公证环境变量：`MACMONY_CODESIGN_IDENTITY`、`MACMONY_PROVISIONING_PROFILE`，以及 `make notarize MACMONY_NOTARY_PROFILE=<profile>`。

3. **构建 4 KB Guest Linux 内核与 initramfs**：
   详见 [guest/kernel/README.md](guest/kernel/README.md)。

4. **准备 HarmonyOS PC 固件并部署 Guest 运行时与驱动**：
   详见 [guest/firmware/README.md](guest/firmware/README.md) 与 [guest/runtime/README.md](guest/runtime/README.md)。

## 当前局限

- **仅支持 Apple Silicon + macOS 27+**：不支持 Intel Mac 或 macOS 26 及更早版本。
- **AppGallery 应用下载**：应用市场依赖华为真机硬件证书（[原因说明](docs/appgallery.zh.md)）。HUAWEI ID 可正常登录，第三方与自签 `.hap` 可直接通过 Macmony 侧载安装。
- **摄像头直通与富媒体剪贴板**：计划在后续更新中支持（当前已支持双向纯文本剪贴板）。
- **不包含固件文件**：本仓库不包含任何 HUAWEI 固件镜像，需在本地自行下载与准备。

## 参与贡献与安全

贡献规范、提交格式与 Pull Request 指南请见 [CONTRIBUTING.zh.md](CONTRIBUTING.zh.md)（[English](CONTRIBUTING.md)）。如发现安全问题，请按 [SECURITY.md](SECURITY.md) 私下报告。

## 法律声明与许可证

Macmony 为独立开源项目，与华为（Huawei）及苹果（Apple）无任何关联或背书关系。HarmonyOS、HUAWEI、MateBook 与 AppGallery 为华为商标；macOS、Apple Silicon、Metal 与 VideoToolbox 为 Apple Inc. 商标。

本项目采用 [AGPL-3.0](LICENSE) 许可证发布，第三方组件沿用其各自许可证（[THIRD_PARTY.md](THIRD_PARTY.md)）。

## 致谢

Macmony 基于 **[NarYuki/Droidmony](https://github.com/NarYuki/Droidmony)** 分支构建，直接继承了其 HarmonyOS 容器运行时（`msh`）、VDI 驱动接口、HPS 毛玻璃 Vulkan 模糊、软件 TEE 与固件解包基础。衷心感谢 Droidmony 作者与全体贡献者，同时感谢 [iDroid](https://github.com/tiann/iDroid)、[Mesa](https://mesa3d.org/)（Venus、Zink、KosmicKrisp）与 [virglrenderer](https://gitlab.freedesktop.org/virgl/virglrenderer)。
