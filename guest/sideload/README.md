# HarmonyOS PC `.hap` Sideloading (`guest/sideload`)

Guest-side sideload daemon (`macmony_sideloadd`) and verification helpers for installing
and launching HarmonyOS PC (`.hap` / `.hsp` / `.app`) packages from the macOS host.

## Architecture

1. **VirtioFS Share (`tag = "sideload"`, mounted at `/mnt/sideload`)**:
   - `trust/sideload_trust.json`: Written by the macOS host (`MacmonySideload`) before VM boot.
     Contains the per-host P-256 sideload Root CA certificate and publisher entry.
   - `staged/<job_id>/`: Temporary host-staged `.hap` / `.hsp` files copied into
     `/data/local/tmp/macmony-*` inside the HarmonyOS rootfs during installation.
2. **Pre-Boot CA Registration (`--apply-trust`)**:
   - Invoked by `macmony-boot.sh` before `msh` and HarmonyOS `init` start so `libhapverify.z.so`
     loads the host's per-machine sideload CA alongside stock Huawei and OpenHarmony publishers:
     ```sh
     /mnt/rootfs/macmony_sideloadd --apply-trust /mnt/rootfs/root /mnt/sideload/trust/sideload_trust.json
     ```
3. **Runtime Control Daemon (`AF_VSOCK` port `5004`)**:
   - Connects to the macOS host's `VZVirtioSocketListener` on port `5004` and speaks
     newline-delimited JSON RPC (`ping`, `install`, `launch`, `list`, `dump`, `uninstall`).
   - Invokes HarmonyOS `/system/bin/bm` and `/system/bin/aa` through `/mnt/rootfs/msh`
     without shell interpolation, verifies installation with `bm dump -n <bundle>`, and
     launches the package's main ability with `aa start -b <bundle> -a <ability>`.

## Local Testing

Run the standalone C build and unit test suite inside any Linux container with `clang`/`gcc` and `python3`:

```sh
sh guest/sideload/test_sideloadd.sh
```
