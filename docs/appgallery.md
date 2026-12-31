# Why AppGallery Cannot Download Apps

[简体中文](appgallery.zh.md)

> Note: The [Chinese version](appgallery.zh.md) is the authoritative reference for this document and contains additional technical detail.

Inside Macmony, signing in with a HUAWEI ID and using Cloud in HarmonyOS Settings generally works, but the built-in AppGallery reports an account or authentication error and cannot download or install commercial apps.

This is not caused by missing device properties or local hooks. HarmonyOS's official app distribution pipeline relies on HUAWEI factory-provisioned hardware security (TEE) and proprietary kernel capabilities across three layers: **device attestation**, **download request signing**, and **application code encryption**.

## 1. HUKS Anonymous Attestation Fails Huawei's Cloud Check

Macmony implements HarmonyOS's keystore engine (HUKS) in software under `chip/`. When a container is provisioned, the Maintenance MicroVM generates a local self-signed certificate chain whose issuer is explicitly named `msh software attestation (not a Huawei device)`, stored inside the container's `rootfs.ext4` under `/root/dev/msh_tee/huks/`.

When AppGallery or HMS components verify device authenticity, they invoke HUKS anonymous key attestation (`anonAttestKeyItem`), which contacts Huawei's cloud attestation service via DCM to exchange the local chain for a three-certificate anonymous chain. Huawei's servers only trust device keys and root CAs burned into genuine HUAWEI TEE hardware at the factory, so the container's self-signed chain is rejected.

In addition, vendor-specific HUKS interfaces used by HMS (such as `HuksHdiWrapData` and `HuksHdiUnwrapData` in `chip/root_key.c`) and most TEE calls (`chip/teec.c`, which only handles developer-mode state) have no hardware backing in the container, further breaking AppGallery's local initialization and account sync.

## 2. Download Request Signing (TSMS) Binds Hardware and Official Package Identity

Native HarmonyOS download endpoints (such as `client.fetchHarmonyFiles`) do not return package URLs based on model strings or User-Agent headers alone. Each request requires a TSMS access credential and an HMAC-SHA256 signature (`x-msg-ak`, `x-msg-signature`):

1. The client uses the cloud-issued HUKS anonymous attestation chain to request a credential and wrapped signing keys from TSMS.
2. TSMS binds the caller's attested package name and signing identity into the issued credential.
3. The store backend verifies both the signature and that the caller is Huawei's officially signed `com.huawei.hmsapp.appgallery`.

Because of this binding, even a helper app running on an unrooted genuine HUAWEI device cannot relay or sign downloads for Macmony: while the helper can obtain a valid TSMS key on the real device, the store rejects its download requests for identity mismatch (`rtnCode=634001`), and cross-process calls to AppGallery's own download services are blocked by component visibility and UID checks.

## 3. System-Level Application Code Encryption (`codeProtect`)

Developers publishing to AppGallery can enable HarmonyOS application encryption (used by most mainstream commercial apps). AppGallery encrypts the package's Ark bytecode (`.abc`) with AES before distribution:

- **At install time**: AppGallery negotiates the decryption key with Huawei's servers through `@hms:security.codeProtect` and a Trusted Application (TA) inside the device's TEE, where the key remains stored.
- **At runtime**: The `.abc` file stays encrypted on disk and is decrypted on demand, page by page in memory, by Huawei's proprietary kernel.

Macmony runs HarmonyOS processes inside a standard 4 KB-page ARM64 Linux 6.12 microVM with neither Huawei's `codeProtect` TEE TA nor kernel-level page decryption. Even if an encrypted `.hap` file is obtained through another channel, it cannot be decrypted or launched inside the container.

## Why Common Workarounds Do Not Work

| Idea | Works? | Why |
|---|---|---|
| Spoofing model, serial number, or adding UDID system parameters | No | May silence some local device-info errors, but cannot pass Huawei cloud verification of the hardware certificate chain |
| Copying AppGallery or certificates from the DevEco Studio emulator | No | The official emulator neither ships AppGallery nor carries genuine device attestation certificates |
| Relaying signing requests over LAN through an unrooted HUAWEI device | No | TSMS binds credentials to AppGallery's official package signature; third-party helpers are rejected (`634001`) and cannot invoke AppGallery's download services |
| Importing genuine HUAWEI device keys or forging certificates | No | Hardware private keys are protected inside TEE; Macmony does not accept genuine device keys or forged certificates ([`CONTRIBUTING.md`](../CONTRIBUTING.md)); and encrypted apps still could not be decrypted |

## How to Install Apps Today

Use **unencrypted** native `.hap`, `.hsp`, or `.app` packages:

- **Directly from macOS or Finder**: While HarmonyOS PC is running in Macmony, double-click or right-click → **Open With → Macmony** on any `.hap` / `.hsp` / `.app` file in Finder, drag-and-drop it onto the Macmony Display window, or choose **VM → Install App…** (`⌘⇧I`).
- **Automatic local signing**: Unsigned packages (or packages whose signature is untrusted) are signed locally on your Mac by [`HAPSigner.swift`](../macos/Sources/MacmonySideload/HAPSigner.swift) (HAP v3 + fs-verity Merkle tree) using a per-host certificate added automatically to the container's trusted publisher list.
- **Developer & community packages**: Developers can build unencrypted `.hap` packages with DevEco Studio, and users can install unencrypted open-source HarmonyOS packages published by the community.

## Checking Diagnostics & Common Questions

- **How can I confirm this is the known limitation?** Use **Help › Export Diagnostics…** (or **Help › Show Boot Log in Finder**) and search the HarmonyOS logs for `appgallery`, `huks`, `attest`, `dcm`, or `teec`. Errors there are the expected result described above and do not need a new issue. If unrelated parts of HarmonyOS fail, please attach the sanitized diagnostics zip in a [bug report](https://github.com/HongyuS/Macmony/issues/new?template=1-bug.yml).
- **Will AppGallery work in the future?** Not while AppGallery requires factory-provisioned Huawei hardware attestation certificates and proprietary `codeProtect` kernel decryption. Clearing AppGallery's data, signing in again, or recreating the container will not change this.
- **Is anything else affected?** Services and apps that strictly require HUKS anonymous attestation, Huawei device-integrity checks, or TEE Trusted Applications (for example some banking or payment apps) may fail for the same reason.

For additional technical details and references, see the [Chinese version](appgallery.zh.md).
