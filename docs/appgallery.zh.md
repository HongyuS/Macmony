# 为什么无法从 AppGallery 下载应用

[English](appgallery.md)

> 本文档以中文版为基准，英文版为精简译本；如有出入请以本页为准。

在 Macmony 运行的 HarmonyOS PC 容器中，系统设置里的 HUAWEI ID 与云空间通常可以正常登录，但内置的华为应用市场（AppGallery）仍会提示账号登录异常、无法获取登录账号，也无法下载或安装应用。

这不是漏改几个设备参数或缺少某个本地 Hook 实现的问题，而是 HarmonyOS 的官方应用分发链路在**设备硬件证明、下载请求签名、应用代码加密**三道关卡上，深度依赖华为真机的可信执行环境（TEE）与专属内核能力。本文整理了目前的技术原理、排查结论，以及为什么常见绕过构想无法落地。

**一句话总结：** AppGallery 需要一张只有华为真机出厂时才会写入安全芯片的证书，Macmony 没有、也不会去伪造这张证书，所以无法从 AppGallery 登录下载；要在容器中使用应用，请直接侧载未加密的 `.hap` / `.hsp` / `.app` 安装包。

## 现象对照：为什么系统账号能登，应用市场却不行？

在容器里最常见的困惑是：“既然设置里已经登录了 HUAWEI ID，为什么打开应用市场还是显示账号异常，或者点击安装后完全无法下载？”

两者的验证级别并不相同：

| 场景 | 容器内现状 | 原因简述 |
|---|---|---|
| 系统设置登录 HUAWEI ID、同步部分云端状态 | 通常可用 | 主要依赖标准账号认证流程（密码、验证码、扫码等），不强制要求端到端硬件证明 |
| 打开 AppGallery 浏览页面或搜索目录 | 部分可用 | 公开展示与目录查询接口门槛较低 |
| 在 AppGallery 内同步账号并获取原生 HarmonyOS 下载链接 | 不可用 | 需要 HUKS 匿名设备证明与 TSMS 硬件签名凭证，且绑定官方套件身份 |
| 安装并运行 AppGallery 上启用代码加密的商业应用 | 不可用 | 需要 TEE 端云密钥协商与华为专属内核在内存中按页解密执行 |

因此，即便系统账号页显示已登录，一旦进入 AppGallery 的原生下载或高权限账号校验流程，请求仍会在设备真实性校验环节被华为云端拦截。

## 背景：Macmony 的安全芯片软件实现边界

在华为真机上，密钥管理、设备真实性证明与部分安全服务运行在独立于普通操作系统的安全世界（TEE）中，并依托出厂时烧录在芯片里的根密钥与硬件证书。

Macmony 运行在 Apple Silicon 上的标准 4 KB 页 ARM64 Linux 6.12 微虚拟机内，不具备华为专属安全硬件，因此目前通过 `chip/` 目录以软件方式实现最基础的安全能力，确保系统本身能够正常启动、设置锁屏密码并运行未加密的原生应用：

- **软件 HUKS 引擎（[`guest/runtime/build_chip.sh`](../guest/runtime/build_chip.sh)、[`chip/root_key.c`](../chip/root_key.c)）**：基于 OpenHarmony 开源的 `security_huks` 编译 `libhuks_ca_hdi.z.so`，取代固件里原本调用 TEE 的厂商库。
- **容器独立自签证书链**：在首次创建容器时，Macmony 维护微虚拟机会在容器 `rootfs.ext4` 的 `/root/dev/msh_tee/huks/` 下生成独立的根密钥与自签证书链。这些证书的颁发者名称明确标注为 `msh software attestation (not a Huawei device)`，不会冒充华为真机，也不会复用其他设备的秘密材料。
- **最小化 TEE 接口（[`chip/teec.c`](../chip/teec.c)）**：`libteec.so` 是用户态进程通往 TEE 程序的入口。由于容器内不存在真正的安全芯片，除 `dsmm`（用于记住“开发者选项”开关状态）等极少数必要路径外，其余 TEE 调用都会直接返回 `NOBODY`。

这套设计满足了 HarmonyOS PC 正常开机与日常本地运行的需求，但同时也决定了容器天然无法通过“必须由华为工厂硬件背书”的云端校验。

## 第一道门槛：HUKS 匿名设备证明无法通过华为云端验证

HarmonyOS 提供的通用密钥库系统（HUKS）包含一项核心能力：**匿名密钥证明（`anonAttestKeyItem`）**，用来向服务端证明某个密钥确实产生于合法设备的 TEE 内，且未被篡改。

在真实设备上，AppGallery（及其内嵌的 `ucs-appauth` 等认证组件）触发匿名证明时，会走一条完整的端云协同链路：

1. 应用先在 HUKS 中生成一对新的非对称密钥，并携带服务端下发或本地生成的挑战值（challenge）调用 `huks.anonAttestKeyItem()`。
2. 底层 HUKS 引擎使用设备内预置的证明密钥，对新生成的公钥与套件属性（包含调用方包名、签名摘要、安全级别等信息）签发本地证明证书。
3. 系统的 `huks_service` 调用华为闭源设备证书管理库（DCM）的 `DcmAnonymousAttestKey()`，经由网络将本地证明材料上传至华为云端匿名证明服务器。
4. 华为云端验证该材料是否能追溯至**华为出厂烧录在真机 TEE / 硬件安全区中的设备根 CA**。只有校验通过，云端才会换发一份新的三层匿名证书链（`x5c`），在隐藏具体设备唯一标识的同时证明设备来自官方真机。

在 Macmony 容器中，第 2 步产出的本地证明链是由容器自己的 `msh software attestation (not a Huawei device)` CA 签发的，送到华为云端后会在第 4 步被直接拒绝，从而导致匿名设备证明失败。

除此之外，容器内还存在几处配套缺口会加剧 AppGallery 的异常表现：

- **厂商私有 HUKS 接口未实现**：在 [`chip/root_key.c`](../chip/root_key.c) 中，供部分 HMS 服务使用的封装/迁移接口（如 `HuksHdiWrapData`、`HuksHdiUnwrapData`、`HuksHdiMigrateKey`、`DistributeKeyHdi*` 等）目前统一返回 `HKS_ERROR_NOT_SUPPORTED`。
- **TEE 会话被拒**：部分系统账号权限与安全组件会通过 `libteec.so` 连接 TEE 内的安全应用（TA），在容器内同样无法建立会话。
- **部分启动期设备参数缺失**：容器内若缺少 `const.product.udid`、`ohos.boot.udid` 等参数，AppGallery 读取设备信息时会在日志中反复记录 `14700101`（System parameter not found）。

需要明确的是，即便补齐上述系统参数或本地接口，只要过不了华为云端对硬件根证书的校验，AppGallery 的核心认证链路依然无法打通。

## 第二道门槛：下载请求签名（TSMS）同时绑定真机硬件与官方套件身份

即使绕开了普通网页或旧版接口，原生 HarmonyOS 应用套件的下载接口（如 `store-drcn.hispace.dbankcloud.com` 下的 `client.fetchHarmonyFiles`）也有独立的强认证机制，而不是只检查型号、系统版本或 User-Agent。

根据公开的协议分析与真机验证结果，获取原生 `.hap` 下载地址需要完成以下签名流程：

1. **向 TSMS 申请临时凭证**：AppGallery 使用第一道门槛拿到的三层匿名证书链（`x5c`），连同新生成的解封装公钥，发送至华为 TSMS 凭证服务（`OUCS-ANON_CERT`）。
2. **安全导入会话密钥**：TSMS 服务器校验证书链合法性后，返回经设备公钥加密封装的 `secretKey`（用于 HMAC）与 `dataKey`（用于 AES），由客户端通过 HUKS 的 `importWrappedKeyItem()` 导入密钥库。
3. **对每次商店请求签名**：请求 `client.fetchHarmonyFiles` 时，必须在 HTTP 请求头附带 `x-msg-ak`（访问密钥标识）与 `x-msg-signature`（使用 `secretKey` 对 API 方法名与毫秒时间戳计算的 HMAC-SHA256 签名）。若缺少或伪造这些参数，服务端会直接拒绝返回下载地址。

这一机制最关键的限制在于：**TSMS 签发的凭证不仅绑定真机硬件，还绑定了调用方的套件名称与签名身份**。

这一点已经在未 root 的商业版 HarmonyOS 真机上得到验证：

- 在真机上自行编写并签名一个第三方辅助应用，确实可以走通真机 HUKS 的匿名证明流程、从 TSMS 拿到合法的封装密钥，并正确算出 32 字节的 HMAC-SHA256 签名；
- 但用这份凭证去请求 `client.fetchHarmonyFiles` 时，应用市场后端会直接返回 `HTTP 206` 与 `rtnCode=634001`（`TSMS identify verify failed.`），因为 HUKS 在签发证明证书时已把该辅助应用自己的包名与签名指纹写进证书扩展字段，商店服务端只放行华为官方签名的 `com.huawei.hmsapp.appgallery`；
- 如果尝试在真机上用第三方应用跨进程连接官方 AppGallery 的下载或安装服务，不可见组件会被系统直接拦截（`16000004`），而公开导出的服务接口也会校验调用方 UID 并以 `Untrusted Source` 拒绝。

也就是说，哪怕手边有一台正常的未 root 华为真机，也无法靠安装一个普通中继应用在局域网内替 Macmony 容器代签下载请求。

## 第三道门槛：上架应用的系统级代码加密（`codeProtect`）

前两道门槛阻挡的是“登录与获取安装包”，而第三道门槛则直接决定了**即便拿到官方应用市场的 `.hap` 文件，大多数商业应用依然无法在容器内运行**。

HarmonyOS 为上架 AppGallery 的开发者提供了可选的系统级应用代码加密能力，目前绝大多数主流商业应用都已开启：

1. **上架加密分发**：应用通过审核后，应用市场会使用标准 AES 算法，对套件内编译后的方舟字节码文件（`ets/modules.abc`，除文件头外）进行加密。下载和写入磁盘的 `.abc` 文件始终保持密文状态。
2. **安装期端云密钥协商**：安装加密应用时，AppGallery 不会在安装包里拿到明文密钥，而是先向应用市场请求 `client.getCloudChallenge` 与 `client.getNegotiationKey`，携带设备公钥、签名与设备证书链完成挑战应答；在本地则通过 `@hms:security.codeProtect` 系统服务（`libcode_protect_ca.z.so`）交由真机 TEE 内的 `code_protect` TA 完成解密密钥协商，并将密钥安全保存在 TEE 中。
3. **运行期内核按页解密**：当用户启动应用时，文件系统上仍是密文，由华为专属内核在加载执行的过程中，于**内存**中按页实时解密，明文不会落盘。

Macmony 将 HarmonyOS 用户态进程运行在标准 4 KB 页 ARM64 Linux 6.12 微虚拟机内核之上，既不包含华为真机 TEE 里的 `code_protect` TA，也不具备华为专属内核级的按页实时解密实现。

因此，就算通过抓包、第三方转发或其他途径取得了官方市场分发的 `.hap` 文件：

- **未开启代码加密的应用**：可以在容器内安装并运行；
- **已开启代码加密的应用**：因为无法完成 `codeProtect` 密钥协商与内核解密，在容器内无法启动。

## 如何确认自己遇到的就是这个限制

如果不确定 AppGallery 的异常是本文所述的限制，还是其他 Bug，可以先查看日志：

1. 在 Macmony 菜单栏选择 **帮助 › 导出诊断报告…**（或 **帮助 › 在访达中显示启动日志**）。
2. 在日志中搜索以下关键字：
   - `appgallery`、`huks`、`attest`、`dcm`：与匿名设备证明相关的报错，通常意味着卡在第一道门槛；
   - `teec`、`TEEC`：TEE 会话无法建立，属于容器内没有安全芯片的预期行为；
   - `14700101`：读取不到部分设备参数，单独出现时一般不影响使用，补齐也无法解决下载问题。

如果日志与上述描述一致，就属于已知限制，不需要再另开 Issue。如果 AppGallery 之外的功能（例如系统设置、HUAWEI ID 登录、未加密应用）也出现异常，欢迎导出诊断报告后在 [GitHub Issues](https://github.com/HongyuS/Macmony/issues/new?template=1-bug.yml) 提交反馈。

## 常见构想为何行不通

下表汇总了社区常见构想在当前架构下的实际限制：

| 构想 | 能否解决 | 限制说明 |
|---|---|---|
| 修改型号、序列号，或补齐 `const.product.udid` 等系统参数 | 否 | 可减少部分本地读取设备信息报错（如 `14700101`），但无法通过华为云端对硬件证书链的验签 |
| 从 DevEco Studio 官方模拟器提取 AppGallery 或设备证书 | 否 | 官方开发模拟器本身不内置 AppGallery，也不携带真机出厂硬件证书 |
| 用未 root 的华为真机做局域网中继代签 | 否 | TSMS 凭证同时绑定真机硬件与官方 AppGallery 套件签名，第三方中继应用会被后端以 `634001` 拒绝，也无法跨进程调用官方下载服务 |
| 在华为真机上对 AppGallery 进行 HTTPS 抓包提取 CDN 链接 | 极有限，不通用 | 系统应用对用户 CA 证书和网络安全配置有额外限制；即便对个别未加密应用抓到临时链接，也无法解决已启用代码加密的主流商业应用无法在容器内解密运行的问题 |
| 从华为真机导出硬件私钥/证书或伪造设备证书 | 否 | 华为真机硬件私钥锁在 TEE 内且商业机型不开放解锁 Bootloader；更重要的是，Macmony 明确不接受华为真机的密钥、证书或任何伪造证书（见 [`CONTRIBUTING.zh.md`](../CONTRIBUTING.zh.md)），而且即便具备硬件证书也依然解不开 `codeProtect` 代码加密 |
| 从华为真机备份或通过普通 `hdc` 直接提取已安装的商业应用 | 否 | 普通 shell（`uid 2000`）无权读取 `/data/app/el1/bundle/public/`；系统备份也不包含应用本体；且提取出的加密商业应用在容器内同样无法解密执行 |

## 目前如何在 Macmony 中安装与使用应用

目前在 Macmony 中安装应用，正确的方式是侧载**未加密**的原生 `.hap`、`.hsp`（共享包）或打包了多个模块的 `.app` 文件：

1. **直接从 macOS 或访达安装**：
   - 启动 HarmonyOS PC 后，在访达中双击或右键 **打开方式 → Macmony**，或直接将 `.hap` / `.hsp` / `.app` 文件拖入 Macmony 显示窗口，也可点击菜单栏 **虚拟机 → 安装应用…**（`⌘⇧I`）。
   - Macmony 会自动解包 `.app` 并将其中所有 `.hap` / `.hsp` 交由 HarmonyOS 套件管理器（`bm install`）安装。
2. **本机自动签名与信任**：
   - 对于未签名或签名未被系统信任的套件，Macmony 会通过 [`HAPSigner.swift`](../macos/Sources/MacmonySideload/HAPSigner.swift) 在您的 Mac 本地自动生成 HAP v3 签名与 fs-verity 哈希树，并将本机生成的根证书写入容器的 `trusted_root_ca.json` 与 `trusted_apps_sources.json`，使系统信任并正常安装。签名私钥只在本机生成和使用，不会冒充任何华为证书。
3. **未加密原生套件的常见来源**：
   - **自行编译**：使用 DevEco Studio 编译开发中的项目，导出未加密的 `.hap` 测试。
   - **开源社区应用**：许多面向 HarmonyOS 生态的开源应用与第三方客户端会在项目发布页提供未加密的原生 `.hap` 安装包，可直接交给 Macmony 安装体验。
   - 请只安装来源可信、您有权使用的应用包。

## 常见问题

**问：将来会支持从 AppGallery 下载吗？**

答：只要 AppGallery 仍要求华为真机出厂证书并启用 `codeProtect` 内核解密，Macmony 就无法自行解决。项目不会接受华为真机的密钥或证书，也不会伪造证书（见 [`CONTRIBUTING.zh.md`](../CONTRIBUTING.zh.md)）。除非华为日后提供面向非真机环境的官方分发方式，否则这一限制会一直存在。

**问：清除 AppGallery 数据、重新登录 HUAWEI ID 或重建容器有用吗？**

答：没有用。问题不在账号状态或本地缓存，而在于容器拿不出华为云端认可的设备证明。重建容器会生成一套新的本地证书，但同样标注为非华为设备，结果不会改变。

**问：网页版应用市场能下载 HarmonyOS 应用吗？**

答：不能直接下载。网页上的安装按钮只会尝试唤起设备上的 AppGallery（`store://` 等链接），并不会给出 `.hap` 下载地址，最终仍会回到 AppGallery 的下载流程。

**问：除了 AppGallery，还有哪些功能可能受影响？**

答：凡是依赖 HUKS 匿名密钥证明、华为设备安全服务或 TEE 安全应用的功能，在容器内都可能无法使用。部分对设备真实性有强校验的应用（例如部分支付、银行、数字证书类应用）即使能够安装，也可能在登录或交易时被服务端拒绝，这与 AppGallery 属于同一原因。

## 参考资料

- [Macmony 工作原理（英文）](how-it-works.md)
- [OpenHarmony `security_huks` 源代码](https://gitee.com/openharmony/security_huks)：软件 HUKS 引擎的基础
- [华为开发者文档：匿名密钥证明（ArkTS）](https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/huks-key-anon-attestation-arkts)
- [华为开发者文档：应用加密](https://developer.huawei.com/consumer/cn/doc/harmonyos-guides/code-protect)
