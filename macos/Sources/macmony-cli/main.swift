import AppKit
import Foundation
import MacmonyDisplay
import MacmonyGPU
import MacmonySideload
import MacmonyVMM
import MacmonyVideo
import Metal
import Virtualization

enum HeadlessInputAction: Sendable {
    case click(x: Int32, y: Int32, delaySec: Double)
    case move(x: Int32, y: Int32, delaySec: Double)
    case mouseClick(x: Int32, y: Int32, button: UInt16, delaySec: Double)
    case key(linuxCode: UInt16, delaySec: Double)
    case scroll(dx: Int32, dy: Int32, delaySec: Double)
    case text(utf8: String, delaySec: Double)
    case netToggle(connected: Bool, delaySec: Double)
    case attachUSBDisk(path: String, readOnly: Bool, delaySec: Double)
    case detachUSBDisk(delaySec: Double)
    case wait(seconds: Double)
    case capture(path: String, delaySec: Double)

    var description: String {
        switch self {
        case .click(let x, let y, let d): return "click:\(x),\(y)@\(d)"
        case .move(let x, let y, let d): return "move:\(x),\(y)@\(d)"
        case .mouseClick(let x, let y, let btn, let d):
            let name = btn == LinuxInputCode.btnRight ? "rightclick" : "mouseclick"
            return "\(name):\(x),\(y)@\(d)"
        case .key(let code, let d): return "key:\(code)@\(d)"
        case .scroll(let dx, let dy, let d): return "scroll:\(dx),\(dy)@\(d)"
        case .text(let s, let d): return "text:\(s.count)chars@\(d)"
        case .netToggle(let on, let d): return "net:\(on ? "on" : "off")@\(d)"
        case .attachUSBDisk(let p, let ro, let d): return "attach_usb:\(p)\(ro ? ":ro" : "")@\(d)"
        case .detachUSBDisk(let d): return "detach_usb@\(d)"
        case .wait(let s): return "wait:\(s)"
        case .capture(let p, let d): return "capture:\(p)@\(d)"
        }
    }
}

struct ResizeSpec: Sendable {
    let width: UInt32
    let height: UInt32
    let delaySec: Double
}

enum FrameDumpMode: String, Sendable {
    case full
    case thumb
    case traceOnly = "trace-only"
}

struct CLIConfig {
    var kernelPath: String?
    var initrdPath: String?
    var cmdline: String = "console=hvc0"
    var sharedDirs: [SharedDirectoryMount] = []
    var blockDevices: [BlockDeviceAttachment] = []
    var sideloadDirPath: String?
    var installHapPath: String?
    var launchAbility: String?
    var cpus: Int = min(6, VZVirtualMachineConfiguration.maximumAllowedCPUCount)
    var memoryMB: UInt64 = 6144
    var displayPort: UInt32 = DisplayWireProtocol.resolvedVsockPort()
    var inputPort: UInt32 = InputWireProtocol.resolvedVsockPort()
    var clipboardPort: UInt32 = ClipboardWireProtocol.resolvedVsockPort()
    var videoPort: UInt32 = 5003
    var sideloadPort: UInt32 = SideloadWire.defaultPort
    var sysdPort: UInt32 = SystemSyncWireProtocol.resolvedVsockPort()
    var cameraPort: UInt32 = CameraWireProtocol.resolvedVsockPort()
    var width: UInt32 = 1280
    var height: UInt32 = 800
    var refreshHz: UInt32 = 60
    var dpi: UInt32 = 160
    var headless: Bool = false
    var captureFramePath: String?
    var captureAfterInputPath: String?
    var dumpFramesDir: String?
    var dumpFramesStartSec: Double = 0.0
    var dumpFramesMax: Int = 120
    var dumpFramesMode: FrameDumpMode = .full
    var dumpFramesMaxWidth: Int = 320
    var dumpFramesMaxHeight: Int = 200
    var inputActions: [HeadlessInputAction] = []
    var resizeSpec: ResizeSpec?
    var clipboardTest: Bool = false
    var clipboardRichTest: Bool = false
    var saveStatePath: String?
    var restoreStatePath: String?
    var settleSeconds: Double = 2.0
    var postInputSettleSeconds: Double = 3.0
    var waitBootMarker: String?
    var serialLogPath: String?
    var hilogLogPath: String?
    var timeoutSec: Double = 90.0
    var timeoutExplicitlySet: Bool = false
    var enableCustomVirtioGPU: Bool = false
    var shmSizeMB: UInt64 = 1024
    var vulkanBackend: String? = ProcessInfo.processInfo.environment["MACMONY_VULKAN_BACKEND"]
    var enableVkValidation: Bool = false
    var useVirtioGPUScanout: Bool = false
    var enableNATNetwork: Bool = true
    var attachDisconnectedNetworkDevice: Bool = false
    var macAddress: String = MacmonyVMOptions.defaultMACAddress
    var enableAudio: Bool = true
    var enableMicrophone: Bool = false
    var enableCamera: Bool = false
    var useTestCamera: Bool = false
    var enableClipboard: Bool = true
    var enableVideoToolbox: Bool = true
    var enableSideload: Bool = true
    var enableSystemSync: Bool = true
    var vsyncLeadMs: Double = VsyncPhaseScheduler.resolvedPhaseLeadMs()
    var enableEDR: Bool = true
    var edrHeadroomOverride: Float? = nil
    var profileFrames: Bool = ProcessInfo.processInfo.environment["MACMONY_FRAME_PROFILE"] == "1"
    var quietSerial: Bool = false
}

func printUsage() {
    let usage = """
    Usage:
      macmony-cli --kernel <Image> [options]

    Options:
      --kernel <path>               Path to uncompressed ARM64 Linux kernel Image (required)
      --initrd <path>               Path to initramfs archive (.cpio.gz)
      --cmdline <str>               Kernel command line (default: "console=hvc0")
      --rootfs-dir <dir:tag[:ro]>   Mount host directory via Virtio-FS (repeatable)
      --disk <path[:ro]>            Attach raw disk image via Virtio-BLK (repeatable, RW by default)
      --sideload-dir <dir>          Expose host directory via Virtio-FS tag "sideload" (RW)
      --install-hap <path>          Stage and install a .hap/.hsp package into the guest
      --launch-ability <bundle/ab>  Launch a bundle/ability after installation
      --cpus <n>                    Guest vCPU count (default: min(6, host max))
      --memory-mb <mb>              Guest RAM in MiB (default: 6144)
      --display-port <port>         AF_VSOCK display port (default: $MACMONY_DISP_VSOCK_PORT or 5000)
      --input-port <port>           AF_VSOCK input port (default: $MACMONY_INPUT_VSOCK_PORT or 5001)
      --clipboard-port <port>       AF_VSOCK clipboard port (default: $MACMONY_CLIP_VSOCK_PORT or 5002)
      --video-port <port>           AF_VSOCK video decode port (default: 5003)
      --sideload-port <port>        AF_VSOCK sideload RPC port (default: 5004)
      --sysd-port <port>            AF_VSOCK system sync port (default: $MACMONY_SYS_VSOCK_PORT or 5005)
      --camera-port <port>          AF_VSOCK camera port (default: $MACMONY_CAM_VSOCK_PORT or 5006)
      --width <px>                  Virtual display width (default: 1280)
      --height <px>                 Virtual display height (default: 800)
      --hz <rate>                   Virtual display refresh rate, e.g. 60 or 120 (default: 60)
      --dpi <dpi>                   Virtual display DPI (default: 160)
      --headless                    Run without opening a window
      --capture-frame <png>         Save settled non-blank guest frame as PNG in headless mode
      --dump-frames-dir <dir>       Record consecutive guest frames and frames_trace.jsonl into <dir>
      --dump-frames-start <sec>     Delay in seconds after boot before dumping frames (default: 0)
      --dump-frames-max <n>         Maximum consecutive frames to record (default: 120)
      --dump-frames-mode <mode>     Frame PNG mode: full, thumb (compact 320x200), or trace-only (default: full)
      --dump-frames-max-dim <WxH>   Maximum thumbnail dimensions for thumb mode (default: 320x200)
      --input-action <spec>         Inject headless input after initial settle (repeatable):
                                      click:<x>,<y>[@<delay_s>] | move:<x>,<y>[@<delay_s>]
                                      mouseclick:<x>,<y>[@<delay_s>] | rightclick:<x>,<y>[@<delay_s>]
                                      key:<linux_code>[@<delay_s>] | scroll:<dx>,<dy>[@<delay_s>]
                                      text:<utf8>[@<delay_s>] | wait:<sec> | capture:<png>[@<delay_s>]
      --input-script <json>         Load a JSON list of input actions (strings or {type,x,y,code,delay} objects)
      --resize <WxH[@delay_s]>      Send dynamic MDISP_RESIZE after settle and wait for resized frame
      --clipboard-test              Run automated bidirectional clipboard round-trip check over port 5002
      --clipboard-rich-test         Run automated PNG image + HTML + text clipboard round-trip check over port 5002
      --save-state <path>           Pause, save VM state to <path> (+ .meta.json), and resume/verify
      --restore-state <path>        Restore VM from saved state file instead of cold booting
      --capture-after-input <png>   Save a second PNG after executing input/resize/sideload steps
      --settle-seconds <sec>        Wait window after goal is met to capture latest frame (default: 2.0)
      --post-input-settle <sec>     Wait window after final action before after-input capture (default: 3.0)
      --wait-boot-marker <str>      Require this marker string in guest serial output
      --serial-log <path>           Save raw guest hvc0 console output to file
      --hilog-log <path>            Tee structured [HILOG] / hilog guest lines to file
      --timeout <sec>               Headless timeout in seconds (default: 90)
      --custom-gpu                  Attach custom Virtio-GPU PCI device with host-visible shared memory BAR
      --shm-mb <mb>                 Virtio-GPU host-visible shared memory BAR size in MiB (default: 1024)
      --vulkan-backend <name>       Host Vulkan backend: kosmickrisp | moltenvk (default: $MACMONY_VULKAN_BACKEND or kosmickrisp)
      --vk-validation               Enable host Vulkan validation layers
      --virtio-gpu-scanout          Present/capture Virtio-GPU KMS scanout frames instead of AF_VSOCK frames
      --network <nat|unplugged|none> Guest networking mode: nat (default), unplugged (NIC without link), or none (omit NIC)
      --network-toggle <on|off>[@s] Hot-plug or unplug NAT link live after settle (repeatable)
      --attach-usb-disk <img[:ro]>[@s] Hot-plug a raw disk image as a USB Mass Storage device after settle (repeatable)
      --detach-usb-disk[@s]         Hot-unplug the most recently attached USB Mass Storage device (repeatable)
      --mac-address <addr>          Virtio-NET MAC address (default: 52:54:00:4d:43:01)
      --no-audio                    Disable Virtio-SND CoreAudio device
      --enable-mic                  Enable Virtio-SND CoreAudio microphone input stream
      --enable-camera               Enable on-demand AVFoundation host camera passthrough (port 5006)
      --test-camera                 Enable deterministic synthetic NV12 test camera stream (port 5006, no webcam LED)
      --no-clipboard                Disable AF_VSOCK clipboard/IME service (port 5002)
      --no-video                    Disable AF_VSOCK VideoToolbox hardware decode service (port 5003)
      --no-sideload                 Disable VirtioFS sideload share and AF_VSOCK sideload service (port 5004)
      --no-system-sync              Disable AF_VSOCK host system sync service (port 5005)
      --vsync-lead-ms <ms>          Guest VSync phase lead before CAMetalDisplayLink in ms (default: 5.0; 0 disables)
      --profile-frames              Record P50/P95/P99 frame-interval & drop metrics in JSON (or $MACMONY_FRAME_PROFILE=1)
      --quiet-serial                Do not echo guest serial output to stdout
      -h, --help                    Show this help
    """
    fputs(usage + "\n", stderr)
}

func parseSharedDir(_ spec: String) -> SharedDirectoryMount {
    let parts = spec.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
    guard parts.count == 2 || (parts.count == 3 && parts[2] == "ro") else {
        fputs("Invalid --rootfs-dir spec '\(spec)': expected <hostDir>:<tag>[:ro]\n", stderr)
        exit(2)
    }
    return SharedDirectoryMount(
        tag: parts[1],
        hostURL: URL(fileURLWithPath: parts[0]),
        readOnly: parts.count == 3
    )
}

func parseBlockDevice(_ spec: String) -> BlockDeviceAttachment {
    if spec.hasSuffix(":ro") {
        let path = String(spec.dropLast(3))
        return BlockDeviceAttachment(imageURL: URL(fileURLWithPath: path), readOnly: true)
    }
    return BlockDeviceAttachment(imageURL: URL(fileURLWithPath: spec), readOnly: false)
}

func parseResizeSpec(_ spec: String) -> ResizeSpec {
    let atParts = spec.split(separator: "@", maxSplits: 1).map(String.init)
    let dims = atParts[0].lowercased().split(separator: "x").map(String.init)
    guard dims.count == 2, let w = UInt32(dims[0]), let h = UInt32(dims[1]), w >= 64, h >= 64 else {
        fputs("Invalid --resize '\(spec)': expected <W>x<H>[@<delay_s>]\n", stderr)
        exit(2)
    }
    let delay = atParts.count == 2 ? (Double(atParts[1]) ?? 0.0) : 0.0
    return ResizeSpec(width: w, height: h, delaySec: max(0.0, delay))
}

func parseAttachUSBDiskSpec(_ spec: String) -> HeadlessInputAction {
    let atParts = spec.split(separator: "@", maxSplits: 1).map(String.init)
    var pathPart = atParts[0]
    var readOnly = false
    if pathPart.hasSuffix(":ro") {
        readOnly = true
        pathPart = String(pathPart.dropLast(3))
    }
    guard !pathPart.isEmpty else {
        fputs("Invalid --attach-usb-disk '\(spec)': expected <path[:ro]>[@<delay_s>]\n", stderr)
        exit(2)
    }
    let delay = atParts.count == 2 ? max(0.0, Double(atParts[1]) ?? 0.0) : 0.0
    return .attachUSBDisk(path: pathPart, readOnly: readOnly, delaySec: delay)
}

func parseInputAction(_ spec: String) -> HeadlessInputAction {
    if spec.hasPrefix("click:") {
        let body = String(spec.dropFirst("click:".count))
        let atParts = body.split(separator: "@", maxSplits: 1).map(String.init)
        let coords = atParts[0].split(separator: ",").map(String.init)
        guard coords.count == 2, let x = Int32(coords[0]), let y = Int32(coords[1]) else {
            fputs("Invalid click action '\(spec)': expected click:x,y[@delay_s]\n", stderr)
            exit(2)
        }
        let delay = atParts.count == 2 ? (Double(atParts[1]) ?? 0.0) : 0.0
        return .click(x: x, y: y, delaySec: max(0.0, delay))
    }
    if spec.hasPrefix("move:") {
        let body = String(spec.dropFirst("move:".count))
        let atParts = body.split(separator: "@", maxSplits: 1).map(String.init)
        let coords = atParts[0].split(separator: ",").map(String.init)
        guard coords.count == 2, let x = Int32(coords[0]), let y = Int32(coords[1]) else {
            fputs("Invalid move action '\(spec)': expected move:x,y[@delay_s]\n", stderr)
            exit(2)
        }
        let delay = atParts.count == 2 ? (Double(atParts[1]) ?? 0.0) : 0.0
        return .move(x: x, y: y, delaySec: max(0.0, delay))
    }
    if spec.hasPrefix("rightclick:") || spec.hasPrefix("mouseclick:") {
        let isRight = spec.hasPrefix("rightclick:")
        let prefix = isRight ? "rightclick:" : "mouseclick:"
        let body = String(spec.dropFirst(prefix.count))
        let atParts = body.split(separator: "@", maxSplits: 1).map(String.init)
        let coords = atParts[0].split(separator: ",").map(String.init)
        guard coords.count == 2, let x = Int32(coords[0]), let y = Int32(coords[1]) else {
            fputs("Invalid \(prefix) action '\(spec)': expected \(prefix)x,y[@delay_s]\n", stderr)
            exit(2)
        }
        let delay = atParts.count == 2 ? (Double(atParts[1]) ?? 0.0) : 0.0
        return .mouseClick(
            x: x,
            y: y,
            button: isRight ? LinuxInputCode.btnRight : LinuxInputCode.btnLeft,
            delaySec: max(0.0, delay)
        )
    }
    if spec.hasPrefix("scroll:") {
        let body = String(spec.dropFirst("scroll:".count))
        let atParts = body.split(separator: "@", maxSplits: 1).map(String.init)
        let coords = atParts[0].split(separator: ",").map(String.init)
        guard coords.count == 2, let dx = Int32(coords[0]), let dy = Int32(coords[1]) else {
            fputs("Invalid scroll action '\(spec)': expected scroll:dx,dy[@delay_s]\n", stderr)
            exit(2)
        }
        let delay = atParts.count == 2 ? (Double(atParts[1]) ?? 0.0) : 0.0
        return .scroll(dx: dx, dy: dy, delaySec: max(0.0, delay))
    }
    if spec.hasPrefix("text:") {
        let body = String(spec.dropFirst("text:".count))
        let atParts = body.split(separator: "@", maxSplits: 1).map(String.init)
        let delay = atParts.count == 2 ? (Double(atParts[1]) ?? 0.0) : 0.0
        return .text(utf8: atParts[0], delaySec: max(0.0, delay))
    }
    if spec.hasPrefix("key:") {
        let body = String(spec.dropFirst("key:".count))
        let atParts = body.split(separator: "@", maxSplits: 1).map(String.init)
        guard let code = UInt16(atParts[0]) else {
            fputs("Invalid key action '\(spec)': expected key:linux_code[@delay_s]\n", stderr)
            exit(2)
        }
        let delay = atParts.count == 2 ? (Double(atParts[1]) ?? 0.0) : 0.0
        return .key(linuxCode: code, delaySec: max(0.0, delay))
    }
    if spec.hasPrefix("wait:") || spec.hasPrefix("sleep:") {
        let body = spec.split(separator: ":", maxSplits: 1).last.map(String.init) ?? ""
        guard let sec = Double(body), sec >= 0 else {
            fputs("Invalid wait action '\(spec)': expected wait:<seconds>\n", stderr)
            exit(2)
        }
        return .wait(seconds: sec)
    }
    if spec.hasPrefix("capture:") {
        let body = String(spec.dropFirst("capture:".count))
        let atParts = body.split(separator: "@", maxSplits: 1).map(String.init)
        guard !atParts[0].isEmpty else {
            fputs("Invalid capture action '\(spec)': expected capture:<png>[@<delay_s>]\n", stderr)
            exit(2)
        }
        let delay = atParts.count == 2 ? (Double(atParts[1]) ?? 0.0) : 0.0
        return .capture(path: atParts[0], delaySec: max(0.0, delay))
    }
    if spec.hasPrefix("attach_usb:") {
        return parseAttachUSBDiskSpec(String(spec.dropFirst("attach_usb:".count)))
    }
    if spec == "detach_usb" || spec.hasPrefix("detach_usb@") {
        let atParts = spec.split(separator: "@", maxSplits: 1).map(String.init)
        let delay = atParts.count == 2 ? max(0.0, Double(atParts[1]) ?? 0.0) : 0.0
        return .detachUSBDisk(delaySec: delay)
    }
    fputs("Unknown --input-action '\(spec)'\n", stderr)
    exit(2)
}

func loadInputScript(_ path: String) -> [HeadlessInputAction] {
    let url = URL(fileURLWithPath: path)
    guard let data = try? Data(contentsOf: url),
          let raw = try? JSONSerialization.jsonObject(with: data)
    else {
        fputs("Failed to parse JSON --input-script at \(path)\n", stderr)
        exit(2)
    }
    let items: [Any]
    if let arr = raw as? [Any] {
        items = arr
    } else if let dict = raw as? [String: Any], let arr = dict["actions"] as? [Any] {
        items = arr
    } else {
        fputs("Invalid --input-script format at \(path): expected JSON array or {actions:[...]}\n", stderr)
        exit(2)
    }
    var actions: [HeadlessInputAction] = []
    for item in items {
        if let str = item as? String {
            actions.append(parseInputAction(str))
        } else if let obj = item as? [String: Any], let kind = (obj["type"] as? String)?.lowercased() {
            let delay = (obj["delay"] as? NSNumber)?.doubleValue ?? (obj["delay_s"] as? NSNumber)?.doubleValue ?? 0.0
            switch kind {
            case "click", "tap":
                guard let x = (obj["x"] as? NSNumber)?.int32Value,
                      let y = (obj["y"] as? NSNumber)?.int32Value
                else {
                    fputs("Invalid click entry in --input-script \(path)\n", stderr)
                    exit(2)
                }
                actions.append(.click(x: x, y: y, delaySec: max(0.0, delay)))
            case "move":
                guard let x = (obj["x"] as? NSNumber)?.int32Value,
                      let y = (obj["y"] as? NSNumber)?.int32Value
                else {
                    fputs("Invalid move entry in --input-script \(path)\n", stderr)
                    exit(2)
                }
                actions.append(.move(x: x, y: y, delaySec: max(0.0, delay)))
            case "mouseclick", "rightclick":
                guard let x = (obj["x"] as? NSNumber)?.int32Value,
                      let y = (obj["y"] as? NSNumber)?.int32Value
                else {
                    fputs("Invalid \(kind) entry in --input-script \(path)\n", stderr)
                    exit(2)
                }
                actions.append(.mouseClick(
                    x: x,
                    y: y,
                    button: kind == "rightclick" ? LinuxInputCode.btnRight : LinuxInputCode.btnLeft,
                    delaySec: max(0.0, delay)
                ))
            case "capture":
                guard let outPath = obj["path"] as? String, !outPath.isEmpty else {
                    fputs("Invalid capture entry in --input-script \(path)\n", stderr)
                    exit(2)
                }
                actions.append(.capture(path: outPath, delaySec: max(0.0, delay)))
            case "scroll":
                let dx = (obj["dx"] as? NSNumber)?.int32Value ?? 0
                let dy = (obj["dy"] as? NSNumber)?.int32Value ?? 0
                actions.append(.scroll(dx: dx, dy: dy, delaySec: max(0.0, delay)))
            case "text", "ime":
                let txt = obj["text"] as? String ?? ""
                actions.append(.text(utf8: txt, delaySec: max(0.0, delay)))
            case "key":
                guard let code = (obj["code"] as? NSNumber)?.uint16Value else {
                    fputs("Invalid key entry in --input-script \(path)\n", stderr)
                    exit(2)
                }
                actions.append(.key(linuxCode: code, delaySec: max(0.0, delay)))
            case "wait", "sleep":
                let sec = (obj["seconds"] as? NSNumber)?.doubleValue ?? delay
                actions.append(.wait(seconds: max(0.0, sec)))
            case "attach_usb", "attach_usb_disk":
                guard let imgPath = obj["path"] as? String, !imgPath.isEmpty else {
                    fputs("Invalid attach_usb entry in --input-script \(path)\n", stderr)
                    exit(2)
                }
                let ro = (obj["readOnly"] as? Bool) ?? (obj["read_only"] as? Bool) ?? false
                actions.append(.attachUSBDisk(path: imgPath, readOnly: ro, delaySec: max(0.0, delay)))
            case "detach_usb", "detach_usb_disk":
                actions.append(.detachUSBDisk(delaySec: max(0.0, delay)))
            default:
                fputs("Unknown action type '\(kind)' in --input-script \(path)\n", stderr)
                exit(2)
            }
        } else {
            fputs("Invalid action element in --input-script \(path)\n", stderr)
            exit(2)
        }
    }
    return actions
}

func parseArgs() -> CLIConfig {
    var cfg = CLIConfig()
    let args = CommandLine.arguments
    var i = 1
    while i < args.count {
        let arg = args[i]
        func nextValue(_ flag: String) -> String {
            guard i + 1 < args.count else {
                fputs("Missing value for \(flag)\n", stderr)
                exit(2)
            }
            i += 1
            return args[i]
        }
        switch arg {
        case "--kernel": cfg.kernelPath = nextValue(arg)
        case "--initrd": cfg.initrdPath = nextValue(arg)
        case "--cmdline": cfg.cmdline = nextValue(arg)
        case "--rootfs-dir": cfg.sharedDirs.append(parseSharedDir(nextValue(arg)))
        case "--disk": cfg.blockDevices.append(parseBlockDevice(nextValue(arg)))
        case "--sideload-dir": cfg.sideloadDirPath = nextValue(arg)
        case "--install-hap": cfg.installHapPath = nextValue(arg)
        case "--launch-ability": cfg.launchAbility = nextValue(arg)
        case "--cpus":
            guard let v = Int(nextValue(arg)), v >= 1 else { fputs("Invalid --cpus\n", stderr); exit(2) }
            cfg.cpus = v
        case "--memory-mb":
            guard let v = UInt64(nextValue(arg)), v >= 256 else { fputs("Invalid --memory-mb\n", stderr); exit(2) }
            cfg.memoryMB = v
        case "--display-port":
            guard let v = UInt32(nextValue(arg)), v > 0 else { fputs("Invalid --display-port\n", stderr); exit(2) }
            cfg.displayPort = v
        case "--input-port":
            guard let v = UInt32(nextValue(arg)), v > 0 else { fputs("Invalid --input-port\n", stderr); exit(2) }
            cfg.inputPort = v
        case "--clipboard-port":
            guard let v = UInt32(nextValue(arg)), v > 0 else { fputs("Invalid --clipboard-port\n", stderr); exit(2) }
            cfg.clipboardPort = v
        case "--video-port":
            guard let v = UInt32(nextValue(arg)), v > 0 else { fputs("Invalid --video-port\n", stderr); exit(2) }
            cfg.videoPort = v
        case "--sideload-port":
            guard let v = UInt32(nextValue(arg)), v > 0 else { fputs("Invalid --sideload-port\n", stderr); exit(2) }
            cfg.sideloadPort = v
        case "--sysd-port":
            guard let v = UInt32(nextValue(arg)), v > 0 else { fputs("Invalid --sysd-port\n", stderr); exit(2) }
            cfg.sysdPort = v
        case "--camera-port":
            guard let v = UInt32(nextValue(arg)), v > 0 else { fputs("Invalid --camera-port\n", stderr); exit(2) }
            cfg.cameraPort = v
        case "--width":
            guard let v = UInt32(nextValue(arg)), v > 0 else { fputs("Invalid --width\n", stderr); exit(2) }
            cfg.width = v
        case "--height":
            guard let v = UInt32(nextValue(arg)), v > 0 else { fputs("Invalid --height\n", stderr); exit(2) }
            cfg.height = v
        case "--hz":
            guard let v = UInt32(nextValue(arg)), v > 0 else { fputs("Invalid --hz\n", stderr); exit(2) }
            cfg.refreshHz = v
        case "--dpi":
            guard let v = UInt32(nextValue(arg)), v > 0 else { fputs("Invalid --dpi\n", stderr); exit(2) }
            cfg.dpi = v
        case "--headless": cfg.headless = true
        case "--capture-frame": cfg.captureFramePath = nextValue(arg)
        case "--dump-frames-dir": cfg.dumpFramesDir = nextValue(arg)
        case "--dump-frames-start":
            guard let v = Double(nextValue(arg)), v >= 0 else { fputs("Invalid --dump-frames-start\n", stderr); exit(2) }
            cfg.dumpFramesStartSec = v
        case "--dump-frames-max":
            guard let v = Int(nextValue(arg)), v > 0 else { fputs("Invalid --dump-frames-max\n", stderr); exit(2) }
            cfg.dumpFramesMax = v
        case "--dump-frames-mode":
            let raw = nextValue(arg)
            guard let mode = FrameDumpMode(rawValue: raw) else {
                fputs("Invalid --dump-frames-mode '\(raw)': expected full, thumb, or trace-only\n", stderr)
                exit(2)
            }
            cfg.dumpFramesMode = mode
        case "--dump-frames-max-dim":
            let raw = nextValue(arg)
            let parts = raw.lowercased().split(separator: "x").map(String.init)
            guard parts.count == 2,
                  let w = Int(parts[0]), let h = Int(parts[1]),
                  w >= 16, h >= 16
            else {
                fputs("Invalid --dump-frames-max-dim '\(raw)': expected WxH (min 16x16)\n", stderr)
                exit(2)
            }
            cfg.dumpFramesMaxWidth = w
            cfg.dumpFramesMaxHeight = h
        case "--input-action": cfg.inputActions.append(parseInputAction(nextValue(arg)))
        case "--input-script": cfg.inputActions.append(contentsOf: loadInputScript(nextValue(arg)))
        case "--resize": cfg.resizeSpec = parseResizeSpec(nextValue(arg))
        case "--clipboard-test": cfg.clipboardTest = true
        case "--clipboard-rich-test":
            cfg.clipboardTest = true
            cfg.clipboardRichTest = true
        case "--save-state": cfg.saveStatePath = nextValue(arg)
        case "--restore-state": cfg.restoreStatePath = nextValue(arg)
        case "--capture-after-input": cfg.captureAfterInputPath = nextValue(arg)
        case "--settle-seconds":
            guard let v = Double(nextValue(arg)), v >= 0 else { fputs("Invalid --settle-seconds\n", stderr); exit(2) }
            cfg.settleSeconds = v
        case "--post-input-settle":
            guard let v = Double(nextValue(arg)), v >= 0 else { fputs("Invalid --post-input-settle\n", stderr); exit(2) }
            cfg.postInputSettleSeconds = v
        case "--wait-boot-marker": cfg.waitBootMarker = nextValue(arg)
        case "--serial-log": cfg.serialLogPath = nextValue(arg)
        case "--hilog-log": cfg.hilogLogPath = nextValue(arg)
        case "--timeout":
            guard let v = Double(nextValue(arg)), v > 0 else { fputs("Invalid --timeout\n", stderr); exit(2) }
            cfg.timeoutSec = v
            cfg.timeoutExplicitlySet = true
        case "--custom-gpu": cfg.enableCustomVirtioGPU = true
        case "--shm-mb":
            guard let v = UInt64(nextValue(arg)), v >= 16 else { fputs("Invalid --shm-mb\n", stderr); exit(2) }
            cfg.shmSizeMB = v
        case "--vulkan-backend":
            cfg.vulkanBackend = nextValue(arg)
        case "--vk-validation":
            cfg.enableVkValidation = true
        case "--virtio-gpu-scanout":
            cfg.useVirtioGPUScanout = true
        case "--network":
            let mode = nextValue(arg).lowercased()
            if mode == "nat" {
                cfg.enableNATNetwork = true
                cfg.attachDisconnectedNetworkDevice = false
            } else if mode == "unplugged" {
                cfg.enableNATNetwork = false
                cfg.attachDisconnectedNetworkDevice = true
            } else if mode == "none" || mode == "disabled" || mode == "off" {
                cfg.enableNATNetwork = false
                cfg.attachDisconnectedNetworkDevice = false
            } else {
                fputs("Invalid --network '\(mode)': expected nat, unplugged, or none\n", stderr)
                exit(2)
            }
        case "--network-toggle":
            let raw = nextValue(arg)
            let parts = raw.split(separator: "@", maxSplits: 1).map(String.init)
            let stateStr = parts[0].lowercased()
            let delay = parts.count == 2 ? max(0.0, Double(parts[1]) ?? 0.0) : 0.0
            if stateStr == "on" || stateStr == "nat" || stateStr == "up" {
                cfg.inputActions.append(.netToggle(connected: true, delaySec: delay))
            } else if stateStr == "off" || stateStr == "none" || stateStr == "down" {
                cfg.inputActions.append(.netToggle(connected: false, delaySec: delay))
            } else {
                fputs("Invalid --network-toggle '\(raw)': expected on|off[@delay_s]\n", stderr)
                exit(2)
            }
        case "--attach-usb-disk":
            cfg.inputActions.append(parseAttachUSBDiskSpec(nextValue(arg)))
        case "--detach-usb-disk":
            var delay: Double = 0.0
            if i + 1 < args.count, !args[i + 1].hasPrefix("-") {
                let candidate = args[i + 1].hasPrefix("@") ? String(args[i + 1].dropFirst()) : args[i + 1]
                if let parsed = Double(candidate), parsed >= 0.0 {
                    delay = parsed
                    i += 1
                }
            }
            cfg.inputActions.append(.detachUSBDisk(delaySec: delay))
        case let s where s.hasPrefix("--detach-usb-disk@"):
            let delay = max(0.0, Double(s.dropFirst("--detach-usb-disk@".count)) ?? 0.0)
            cfg.inputActions.append(.detachUSBDisk(delaySec: delay))
        case "--mac-address":
            cfg.macAddress = nextValue(arg)
        case "--no-audio":
            cfg.enableAudio = false
        case "--enable-mic":
            cfg.enableMicrophone = true
        case "--enable-camera":
            cfg.enableCamera = true
        case "--test-camera":
            cfg.enableCamera = true
            cfg.useTestCamera = true
        case "--no-clipboard":
            cfg.enableClipboard = false
        case "--no-video":
            cfg.enableVideoToolbox = false
        case "--no-sideload":
            cfg.enableSideload = false
        case "--no-system-sync":
            cfg.enableSystemSync = false
        case "--vsync-lead-ms":
            guard let v = Double(nextValue(arg)), v.isFinite, v >= 0.0, v <= 20.0 else {
                fputs("Invalid --vsync-lead-ms (expected 0.0..20.0)\n", stderr)
                exit(2)
            }
            cfg.vsyncLeadMs = v
        case "--no-edr":
            cfg.enableEDR = false
        case "--edr-headroom":
            guard let v = Float(nextValue(arg)), v >= 1.0, v <= 16.0 else {
                fputs("Invalid --edr-headroom (expected 1.0..16.0)\n", stderr)
                exit(2)
            }
            cfg.edrHeadroomOverride = v
        case "--profile-frames":
            cfg.profileFrames = true
        case "--quiet-serial": cfg.quietSerial = true
        case "-h", "--help":
            printUsage()
            exit(0)
        default:
            fputs("Unknown argument: \(arg)\n", stderr)
            printUsage()
            exit(2)
        }
        i += 1
    }
    return cfg
}

final class HeadlessCaptureState: @unchecked Sendable {
    private let lock = NSLock()
    private let capturePath: String?
    private let afterInputCapturePath: String?
    private let inputActions: [HeadlessInputAction]
    private let resizeSpec: ResizeSpec?
    private let clipboardTest: Bool
    private let clipboardRichTest: Bool
    private let saveStatePath: String?
    private let sideloadCoordinator: SideloadCoordinator?
    private let installHapPath: String?
    private let launchAbility: String?
    private let bootMarker: String?
    private let settleSeconds: Double
    private let postInputSettleSeconds: Double
    private let refreshHz: UInt32
    private let dpi: UInt32
    private let bootDims: (width: UInt32, height: UInt32)
    private var currentFrameDims: (width: UInt32, height: UInt32)
    let frameProfiler: FrameProfiler
    private let settleQueue = DispatchQueue(label: "org.macmony.cli.settle")
    private var settleTimer: DispatchSourceTimer?
    private var postActionsStarted = false

    weak var vm: MacmonyVirtualMachine?
    let goalReachedSemaphore = DispatchSemaphore(value: 0)
    private var signaled = false

    private(set) var framesReceived: Int = 0
    private(set) var zeroCopyFramesReceived: Int = 0
    private(set) var vsockCopyFramesReceived: Int = 0
    private(set) var nonBlankFramesReceived: Int = 0
    private(set) var firstRenderFrameTime: Date?
    private(set) var lastRenderFrameTime: Date?
    private var postBootFrameTimes: [Date] = []
    private var preInputCutoffReached = false

    private(set) var capturedFrameNonBlank: Bool = false
    private(set) var capturedFrameWritten: Bool = false
    private(set) var capturedFrameStats: DisplayFrameStats?
    private(set) var capturedFrameSeq: UInt64 = 0

    private(set) var afterInputFrameNonBlank: Bool = false
    private(set) var afterInputFrameWritten: Bool = false
    private(set) var afterInputFrameStats: DisplayFrameStats?
    private(set) var afterInputFrameSeq: UInt64 = 0
    private(set) var inputActionsExecuted: Int = 0
    private(set) var usbDiskAttachCount: Int = 0
    private(set) var usbDiskDetachCount: Int = 0
    private var attachedUSBMassStorageDevices: [VZUSBMassStorageDevice] = []
    private(set) var resizeObservedDims: (UInt32, UInt32)?
    private(set) var clipboardH2GOk: Bool = false
    private(set) var clipboardG2HOk: Bool = false
    private(set) var clipboardImageH2GOk: Bool = false
    private(set) var clipboardImageG2HOk: Bool = false
    private(set) var clipboardHTMLH2GOk: Bool = false
    private(set) var clipboardHTMLG2HOk: Bool = false
    private(set) var suspendResumeOk: Bool = false
    private(set) var sideloadInstallOk: Bool = false
    private(set) var sideloadDumpOk: Bool = false
    private(set) var sideloadLaunchOk: Bool = false
    private(set) var sideloadBundleName: String = ""
    private(set) var sideloadError: String = ""

    private(set) var captureError: String = ""
    private(set) var bootMarkerSeen: Bool = false

    private var latestAnyFrame: DisplayFrame?
    private var latestNonBlankFrame: DisplayFrame?
    private var latestNonBlankStats: DisplayFrameStats?
    private var latestZeroCopyResource: (seq: UInt64, resource: DisplayResourceFrameHeader)?
    private var zeroCopyNonBlankObserved: Bool = false

    private let clipboardAckSem = DispatchSemaphore(value: 0)
    private let clipboardGuestTextSem = DispatchSemaphore(value: 0)
    private let clipboardGuestImageSem = DispatchSemaphore(value: 0)
    private let clipboardGuestHTMLSem = DispatchSemaphore(value: 0)
    private var lastGuestClipboardText: String?
    private var lastGuestClipboardImage: Data?
    private var lastGuestClipboardHTML: ClipboardHTMLPayload?

    init(
        capturePath: String?,
        afterInputCapturePath: String?,
        inputActions: [HeadlessInputAction],
        resizeSpec: ResizeSpec?,
        clipboardTest: Bool,
        clipboardRichTest: Bool,
        saveStatePath: String?,
        sideloadCoordinator: SideloadCoordinator?,
        installHapPath: String?,
        launchAbility: String?,
        bootMarker: String?,
        settleSeconds: Double,
        postInputSettleSeconds: Double,
        bootWidth: UInt32,
        bootHeight: UInt32,
        refreshHz: UInt32,
        dpi: UInt32,
        profileFrames: Bool
    ) {
        self.capturePath = capturePath
        self.afterInputCapturePath = afterInputCapturePath
        self.inputActions = inputActions
        self.resizeSpec = resizeSpec
        self.clipboardTest = clipboardTest
        self.clipboardRichTest = clipboardRichTest
        self.saveStatePath = saveStatePath
        self.sideloadCoordinator = sideloadCoordinator
        self.installHapPath = installHapPath
        self.launchAbility = launchAbility
        self.bootMarker = bootMarker
        self.settleSeconds = settleSeconds
        self.postInputSettleSeconds = postInputSettleSeconds
        self.bootDims = (bootWidth, bootHeight)
        self.currentFrameDims = (bootWidth, bootHeight)
        self.refreshHz = refreshHz
        self.dpi = dpi
        self.frameProfiler = FrameProfiler(enabled: profileFrames)
    }

    func recordClipboardAck(_ flags: UInt32) {
        if flags == 0 {
            clipboardAckSem.signal()
        }
    }

    func recordGuestClipboardText(_ text: String) {
        lock.lock()
        lastGuestClipboardText = text
        lock.unlock()
        clipboardGuestTextSem.signal()
    }

    func recordGuestClipboardImage(_ pngData: Data) {
        lock.lock()
        lastGuestClipboardImage = pngData
        lock.unlock()
        clipboardGuestImageSem.signal()
    }

    func recordGuestClipboardHTML(_ payload: ClipboardHTMLPayload) {
        lock.lock()
        lastGuestClipboardHTML = payload
        lock.unlock()
        clipboardGuestHTMLSem.signal()
    }

    func recordSerialOutput(_ accumulated: String) {
        guard let marker = bootMarker else { return }
        lock.lock()
        let wasSeen = bootMarkerSeen
        if !wasSeen && accumulated.contains(marker) {
            bootMarkerSeen = true
            frameProfiler.reset()
        }
        let ready = isReadyForSettleOrExitLocked()
        lock.unlock()

        if ready {
            scheduleSettleOrFinish()
        }
    }

    func recordFrame(_ frame: DisplayFrame) {
        let stats = frame.analyze()
        lock.lock()
        framesReceived += 1
        vsockCopyFramesReceived += 1
        latestAnyFrame = frame
        if frame.logicalWidth > 0 && frame.logicalHeight > 0 {
            currentFrameDims = (UInt32(frame.logicalWidth), UInt32(frame.logicalHeight))
        }
        if let target = resizeSpec,
           UInt32(frame.logicalWidth) == target.width,
           UInt32(frame.logicalHeight) == target.height
        {
            resizeObservedDims = (target.width, target.height)
        }
        if stats.isNonBlankAndNonUniform {
            let now = Date()
            if firstRenderFrameTime == nil { firstRenderFrameTime = now }
            lastRenderFrameTime = now
            nonBlankFramesReceived += 1
            if (bootMarker == nil || bootMarkerSeen) && !preInputCutoffReached {
                postBootFrameTimes.append(now)
                frameProfiler.recordFrame()
            }
            latestNonBlankFrame = frame
            latestNonBlankStats = stats
        }
        let ready = isReadyForSettleOrExitLocked()
        lock.unlock()

        if ready {
            scheduleSettleOrFinish()
        }
    }

    /// O(1) steady-state recording for zero-copy `MDISP_SHOW_RESOURCE` frames (no per-frame CPU readback).
    func recordZeroCopyResource(seq: UInt64, resource: DisplayResourceFrameHeader) {
        let now = Date()
        lock.lock()
        framesReceived += 1
        zeroCopyFramesReceived += 1
        if firstRenderFrameTime == nil { firstRenderFrameTime = now }
        lastRenderFrameTime = now
        if (bootMarker == nil || bootMarkerSeen) && !preInputCutoffReached {
            postBootFrameTimes.append(now)
            frameProfiler.recordFrame()
        }
        if resource.logicalWidth > 0 && resource.logicalHeight > 0 {
            currentFrameDims = (resource.logicalWidth, resource.logicalHeight)
        }
        if let target = resizeSpec,
           resource.logicalWidth == target.width,
           resource.logicalHeight == target.height
        {
            resizeObservedDims = (target.width, target.height)
        }
        latestZeroCopyResource = (seq, resource)
        let needProbe = !zeroCopyNonBlankObserved && (zeroCopyFramesReceived == 1 || zeroCopyFramesReceived % 15 == 0)
        lock.unlock()

        if needProbe, let frame = vm?.virtioGPUHost?.captureZeroCopyFrame(for: resource, seq: seq) {
            let stats = frame.analyze()
            if stats.isNonBlankAndNonUniform {
                lock.lock()
                zeroCopyNonBlankObserved = true
                nonBlankFramesReceived = zeroCopyFramesReceived
                latestNonBlankFrame = frame
                latestNonBlankStats = stats
                let ready = isReadyForSettleOrExitLocked()
                lock.unlock()
                if ready {
                    scheduleSettleOrFinish()
                }
                return
            }
        }

        lock.lock()
        if zeroCopyNonBlankObserved {
            nonBlankFramesReceived += 1
        }
        let ready = isReadyForSettleOrExitLocked()
        lock.unlock()
        if ready {
            scheduleSettleOrFinish()
        }
    }

    private func resolveCurrentFrameForSnapshot() -> (DisplayFrame, DisplayFrameStats)? {
        lock.lock()
        let zeroCopy = latestZeroCopyResource
        let cpuNonBlank = latestNonBlankFrame
        let cpuNonBlankStats = latestNonBlankStats
        let cpuAny = latestAnyFrame
        lock.unlock()

        if let zc = zeroCopy,
           let gpuHost = vm?.virtioGPUHost,
           let frame = gpuHost.captureZeroCopyFrame(for: zc.resource, seq: zc.seq)
        {
            let stats = frame.analyze()
            return (frame, stats)
        }
        if let frame = cpuNonBlank, let stats = cpuNonBlankStats {
            return (frame, stats)
        }
        if let frame = cpuAny {
            return (frame, frame.analyze())
        }
        return nil
    }

    func finalizeInitialCaptureIfNeeded() {
        lock.lock()
        guard let path = capturePath else {
            lock.unlock()
            return
        }
        if capturedFrameWritten && capturedFrameNonBlank {
            lock.unlock()
            return
        }
        lock.unlock()

        guard let (frame, stats) = resolveCurrentFrameForSnapshot() else { return }
        do {
            try frame.writePNG(to: URL(fileURLWithPath: path))
            lock.lock()
            capturedFrameWritten = true
            capturedFrameNonBlank = stats.isNonBlankAndNonUniform
            capturedFrameStats = stats
            capturedFrameSeq = frame.seq
            lock.unlock()
            print(
                "FRAME_CAPTURED width=\(stats.width) height=\(stats.height) "
                + "unique_colors=\(stats.uniqueColors) non_blank=\(stats.isNonBlankAndNonUniform ? "true" : "false") "
                + "seq=\(frame.seq)"
            )
            fflush(stdout)
        } catch {
            lock.lock()
            captureError = error.localizedDescription
            lock.unlock()
        }
    }

    private func captureInlineCompositedFrame(to path: String) -> Bool {
        guard let (frame, _) = resolveCurrentFrameForSnapshot() else { return false }
        let curSnap = snapshotCursor()
        let outFrame: DisplayFrame
        if let cs = curSnap.state, cs.isVisible {
            outFrame = frame.compositing(cursor: cs, cachedPixels: curSnap.pixels)
        } else {
            outFrame = frame
        }
        do {
            try outFrame.writePNG(to: URL(fileURLWithPath: path))
            return true
        } catch {
            return false
        }
    }

    private func finalizeAfterInputCapture() {
        guard let path = afterInputCapturePath else { return }
        guard let (frame, stats) = resolveCurrentFrameForSnapshot() else { return }
        do {
            try frame.writePNG(to: URL(fileURLWithPath: path))
            lock.lock()
            afterInputFrameWritten = true
            afterInputFrameNonBlank = stats.isNonBlankAndNonUniform
            afterInputFrameStats = stats
            afterInputFrameSeq = frame.seq
            lock.unlock()
            print(
                "AFTER_INPUT_FRAME_CAPTURED width=\(stats.width) height=\(stats.height) "
                + "unique_colors=\(stats.uniqueColors) non_blank=\(stats.isNonBlankAndNonUniform ? "true" : "false") "
                + "seq=\(frame.seq)"
            )
            fflush(stdout)
        } catch {
            lock.lock()
            captureError = error.localizedDescription
            lock.unlock()
        }
    }

    private func runPostSettleActionsAndFinish() {
        lock.lock()
        guard !postActionsStarted else {
            lock.unlock()
            return
        }
        postActionsStarted = true
        preInputCutoffReached = true
        let actions = inputActions
        let resize = resizeSpec
        let doClipboard = clipboardTest
        let savePath = saveStatePath
        let doSideload = (installHapPath != nil || launchAbility != nil)
        let postSettle = postInputSettleSeconds
        lock.unlock()

        finalizeInitialCaptureIfNeeded()

        let hasWork = !actions.isEmpty || resize != nil || doClipboard || savePath != nil || doSideload || afterInputCapturePath != nil
        if !hasWork {
            signalGoalOnce()
            return
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }

            // 1. Optional bidirectional clipboard round-trip check
            if doClipboard {
                self.runClipboardRoundTripTest()
            }

            // 2. Optional dynamic display resize check
            if let r = resize {
                if r.delaySec > 0 { Thread.sleep(forTimeInterval: r.delaySec) }
                let geo = DisplayGeometry(width: r.width, height: r.height, refreshHz: self.refreshHz, dpi: self.dpi)
                let sent = self.vm?.sendDisplayResize(geo) ?? false
                if sent {
                    let deadline = Date().addingTimeInterval(6.0)
                    while Date() < deadline {
                        self.lock.lock()
                        let obs = self.resizeObservedDims
                        self.lock.unlock()
                        if obs?.0 == r.width && obs?.1 == r.height { break }
                        Thread.sleep(forTimeInterval: 0.1)
                    }
                    self.lock.lock()
                    let obs = self.resizeObservedDims
                    self.lock.unlock()
                    if obs?.0 == r.width && obs?.1 == r.height {
                        print("DISPLAY_RESIZED=\(r.width)x\(r.height)")
                    } else {
                        print("RESIZE_APPLIED=FAIL")
                    }
                } else {
                    print("RESIZE_APPLIED=FAIL")
                }
                fflush(stdout)
            }

            // 3. Optional .hap/.hsp sideload install + bm dump verify + launch
            if doSideload {
                self.runSideloadFlow()
            }

            // 4. Optional input actions (click / key / scroll / IME text / wait)
            var trackingID: Int32 = 1
            for action in actions {
                switch action {
                case .click(let x, let y, let delay):
                    if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                    let tid = trackingID
                    trackingID = (trackingID % 65530) + 1
                    // HarmonyOS mmi_service caches boot-time EVIOCGABS [0, bootW-1] x [0, bootH-1]
                    // and linearly scales incoming touch events to the current display resolution.
                    // Map caller-supplied coordinates from current display dims into boot space.
                    self.lock.lock()
                    let curDims: (width: UInt32, height: UInt32) = self.resizeObservedDims.map {
                        (width: $0.0, height: $0.1)
                    } ?? self.currentFrameDims
                    let bDims = self.bootDims
                    self.lock.unlock()
                    let scaledX: Int32
                    let scaledY: Int32
                    if curDims.width > 1 && curDims.height > 1 && (curDims.width != bDims.width || curDims.height != bDims.height) {
                        let nx = min(max(Double(x) / Double(curDims.width - 1), 0.0), 1.0)
                        let ny = min(max(Double(y) / Double(curDims.height - 1), 0.0), 1.0)
                        scaledX = Int32((nx * Double(bDims.width - 1)).rounded())
                        scaledY = Int32((ny * Double(bDims.height - 1)).rounded())
                    } else {
                        scaledX = x
                        scaledY = y
                    }
                    let downOk = self.vm?.sendInputPackets(InputEventBuilder.touchDown(x: scaledX, y: scaledY, trackingID: tid)) ?? false
                    Thread.sleep(forTimeInterval: 0.06)
                    let upOk = self.vm?.sendInputPackets(InputEventBuilder.touchUp()) ?? false
                    if downOk && upOk {
                        self.lock.lock()
                        self.inputActionsExecuted += 1
                        self.lock.unlock()
                    }
                    print("INPUT_ACTION_SENT action=\(action.description) guest_xy=\(scaledX),\(scaledY) ok=\(downOk && upOk ? "true" : "false")")
                    fflush(stdout)

                case .move(let x, let y, let delay):
                    if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                    let ok = self.vm?.sendInputPackets(InputEventBuilder.pointerMove(x: x, y: y)) ?? false
                    if ok {
                        self.lock.lock()
                        self.inputActionsExecuted += 1
                        self.lock.unlock()
                    }
                    print("INPUT_ACTION_SENT action=\(action.description) ok=\(ok ? "true" : "false")")
                    fflush(stdout)

                case .mouseClick(let x, let y, let button, let delay):
                    if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                    let downOk = self.vm?.sendInputPackets(InputEventBuilder.pointerButton(x: x, y: y, code: button, pressed: true)) ?? false
                    Thread.sleep(forTimeInterval: 0.06)
                    let upOk = self.vm?.sendInputPackets(InputEventBuilder.pointerButton(x: x, y: y, code: button, pressed: false)) ?? false
                    if downOk && upOk {
                        self.lock.lock()
                        self.inputActionsExecuted += 1
                        self.lock.unlock()
                    }
                    print("INPUT_ACTION_SENT action=\(action.description) ok=\(downOk && upOk ? "true" : "false")")
                    fflush(stdout)

                case .scroll(let dx, let dy, let delay):
                    if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                    let ok = self.vm?.sendInputPackets(InputEventBuilder.mouseScroll(deltaY: dy, deltaX: dx, hiResY: dy * 120, hiResX: dx * 120)) ?? false
                    if ok {
                        self.lock.lock()
                        self.inputActionsExecuted += 1
                        self.lock.unlock()
                    }
                    print("INPUT_ACTION_SENT action=\(action.description) ok=\(ok ? "true" : "false")")
                    fflush(stdout)

                case .text(let utf8, let delay):
                    if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                    let ok = self.vm?.commitIMEText(utf8) ?? false
                    if ok {
                        self.lock.lock()
                        self.inputActionsExecuted += 1
                        self.lock.unlock()
                    }
                    print("INPUT_ACTION_SENT action=\(action.description) ok=\(ok ? "true" : "false")")
                    fflush(stdout)

                case .key(let code, let delay):
                    if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                    let downOk = self.vm?.sendInputPackets(InputEventBuilder.key(linuxCode: code, pressed: true)) ?? false
                    Thread.sleep(forTimeInterval: 0.04)
                    let upOk = self.vm?.sendInputPackets(InputEventBuilder.key(linuxCode: code, pressed: false)) ?? false
                    if downOk && upOk {
                        self.lock.lock()
                        self.inputActionsExecuted += 1
                        self.lock.unlock()
                    }
                    print("INPUT_ACTION_SENT action=\(action.description) ok=\(downOk && upOk ? "true" : "false")")
                    fflush(stdout)

                case .netToggle(let connected, let delay):
                    if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                    let ok = self.vm?.setNetworkConnected(connected) ?? false
                    if ok {
                        self.lock.lock()
                        self.inputActionsExecuted += 1
                        self.lock.unlock()
                    }
                    print("NETWORK_TOGGLED connected=\(connected ? "true" : "false") ok=\(ok ? "true" : "false")")
                    fflush(stdout)

                case .wait(let sec):
                    if sec > 0 { Thread.sleep(forTimeInterval: sec) }
                    self.lock.lock()
                    self.inputActionsExecuted += 1
                    self.lock.unlock()

                case .capture(let outPath, let delay):
                    if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                    let ok = self.captureInlineCompositedFrame(to: outPath)
                    if ok {
                        self.lock.lock()
                        self.inputActionsExecuted += 1
                        self.lock.unlock()
                    }
                    let curSnap = self.snapshotCursor()
                    let cx = curSnap.state?.x ?? -1
                    let cy = curSnap.state?.y ?? -1
                    print("INLINE_FRAME_CAPTURED path=\(outPath) cursor=(\(cx),\(cy)) ok=\(ok ? "true" : "false")")
                    fflush(stdout)

                case .attachUSBDisk(let imgPath, let readOnly, let delay):
                    if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                    if let vm = self.vm {
                        do {
                            let dev = try vm.attachUSBMassStorage(
                                imageURL: URL(fileURLWithPath: imgPath),
                                readOnly: readOnly
                            )
                            self.lock.lock()
                            self.attachedUSBMassStorageDevices.append(dev)
                            self.usbDiskAttachCount += 1
                            self.inputActionsExecuted += 1
                            self.lock.unlock()
                            print("USB_DISK_ATTACHED path=\(imgPath) read_only=\(readOnly ? "true" : "false")")
                        } catch {
                            print("USB_DISK_ATTACH_FAILED path=\(imgPath) error=\(error.localizedDescription)")
                        }
                        fflush(stdout)
                    }

                case .detachUSBDisk(let delay):
                    if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                    self.lock.lock()
                    let dev = self.attachedUSBMassStorageDevices.popLast()
                    self.lock.unlock()
                    if let vm = self.vm, let dev {
                        do {
                            try vm.detachUSBMassStorage(dev)
                            self.lock.lock()
                            self.usbDiskDetachCount += 1
                            self.inputActionsExecuted += 1
                            self.lock.unlock()
                            print("USB_DISK_DETACHED")
                        } catch {
                            print("USB_DISK_DETACH_FAILED error=\(error.localizedDescription)")
                        }
                        fflush(stdout)
                    } else {
                        print("USB_DISK_DETACH_FAILED error=no_attached_usb_disk")
                        fflush(stdout)
                    }
                }
            }

            // 4. Optional live Pause -> Save State -> Resume check
            if let savePath {
                self.runSaveResumeCheck(path: savePath)
            }

            if postSettle > 0 && self.afterInputCapturePath != nil {
                Thread.sleep(forTimeInterval: postSettle)
            }
            self.finalizeAfterInputCapture()
            self.signalGoalOnce()
        }
    }

    private func runClipboardRoundTripTest() {
        let token = "macmony-clip-token-\(ProcessInfo.processInfo.processIdentifier)"
        let deadline = Date().addingTimeInterval(5.0)
        while Date() < deadline && !(vm?.hasConnectedClipboardClient ?? false) {
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard vm?.hasConnectedClipboardClient == true else {
            print("CLIPBOARD_H2G=FAIL")
            print("CLIPBOARD_G2H=FAIL")
            fflush(stdout)
            return
        }
        let sentH2G = vm?.sendClipboardText(token) ?? false
        let ackOk = sentH2G && (clipboardAckSem.wait(timeout: .now() + 3.0) == .success)
        lock.lock()
        clipboardH2GOk = ackOk
        lock.unlock()
        print("CLIPBOARD_H2G=\(ackOk ? "PASS" : "FAIL")")

        let reqG2H = vm?.requestGuestClipboardText() ?? false
        let gotG2H = reqG2H && (clipboardGuestTextSem.wait(timeout: .now() + 3.0) == .success)
        lock.lock()
        let returned = lastGuestClipboardText ?? ""
        let g2hOk = gotG2H && !returned.isEmpty
        clipboardG2HOk = g2hOk
        lock.unlock()
        print("CLIPBOARD_G2H=\(g2hOk ? "PASS" : "FAIL")")
        fflush(stdout)

        guard clipboardRichTest else { return }

        // 2. HTML rich text round-trip (H2G setHTML -> G2H getHTML)
        let probeHTML = ClipboardHTMLPayload(
            html: "<p><b>Macmony</b> Rich <i>Clipboard</i> \(ProcessInfo.processInfo.processIdentifier)</p>",
            plainText: "Macmony Rich Clipboard \(ProcessInfo.processInfo.processIdentifier)"
        )
        let sentHTMLH2G = vm?.sendClipboardHTML(probeHTML) ?? false
        let htmlAckOk = sentHTMLH2G && (clipboardAckSem.wait(timeout: .now() + 3.0) == .success)
        lock.lock()
        clipboardHTMLH2GOk = htmlAckOk
        lock.unlock()
        print("CLIPBOARD_HTML_H2G=\(htmlAckOk ? "PASS" : "FAIL")")

        let reqHTMLG2H = vm?.requestGuestClipboardHTML() ?? false
        let gotHTMLG2H = reqHTMLG2H && (clipboardGuestHTMLSem.wait(timeout: .now() + 3.0) == .success)
        lock.lock()
        let returnedHTML = lastGuestClipboardHTML
        let htmlG2HOk = gotHTMLG2H && (returnedHTML?.html.contains("Macmony") == true)
        clipboardHTMLG2HOk = htmlG2HOk
        lock.unlock()
        print("CLIPBOARD_HTML_G2H=\(htmlG2HOk ? "PASS" : "FAIL")")

        // 3. PNG image round-trip (H2G setImage -> G2H getImage)
        let testFrame = DisplayFrame(
            seq: 1,
            width: 32,
            height: 32,
            stride: 32 * 4,
            format: .rgba8888,
            pixels: Data((0..<(32 * 32 * 4)).map { UInt8(($0 * 7) & 0xFF) })
        )
        let tmpPNGURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("macmony-clip-probe-\(ProcessInfo.processInfo.processIdentifier).png")
        defer { try? FileManager.default.removeItem(at: tmpPNGURL) }
        try? testFrame.writePNG(to: tmpPNGURL)
        let probePNG = (try? Data(contentsOf: tmpPNGURL)) ?? Data()
        let sentImgH2G = !probePNG.isEmpty && (vm?.sendClipboardImage(probePNG) ?? false)
        let imgAckOk = sentImgH2G && (clipboardAckSem.wait(timeout: .now() + 4.0) == .success)
        lock.lock()
        clipboardImageH2GOk = imgAckOk
        lock.unlock()
        print("CLIPBOARD_IMAGE_H2G=\(imgAckOk ? "PASS" : "FAIL") bytes=\(probePNG.count)")

        let reqImgG2H = vm?.requestGuestClipboardImage() ?? false
        let gotImgG2H = reqImgG2H && (clipboardGuestImageSem.wait(timeout: .now() + 4.0) == .success)
        lock.lock()
        let returnedPNG = lastGuestClipboardImage ?? Data()
        let pngSig: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        let imgG2HOk = gotImgG2H && returnedPNG.count >= 8 && Array(returnedPNG.prefix(8)) == pngSig
        clipboardImageG2HOk = imgG2HOk
        lock.unlock()
        print("CLIPBOARD_IMAGE_G2H=\(imgG2HOk ? "PASS" : "FAIL") bytes=\(returnedPNG.count)")
        fflush(stdout)
    }

    private func runSideloadFlow() {
        let connectDeadline = Date().addingTimeInterval(25.0)
        while Date() < connectDeadline && vm?.activeSideloadSession == nil {
            Thread.sleep(forTimeInterval: 0.1)
        }
        guard let session = vm?.activeSideloadSession else {
            lock.lock()
            sideloadError = "Timed out waiting for guest macmony_sideloadd connection on port 5004"
            lock.unlock()
            if installHapPath != nil {
                print("SIDELOAD_INSTALL=FAIL")
                print("SIDELOAD_DUMP=FAIL")
                print("SIDELOAD_LAUNCH=FAIL")
            } else {
                print("SIDELOAD_LAUNCH=FAIL")
            }
            fflush(stdout)
            return
        }

        do {
            _ = try session.waitUntilReady(timeoutSeconds: 20.0)
            if let hapPath = installHapPath, let coordinator = sideloadCoordinator {
                let res = try coordinator.installPackages(
                    urls: [URL(fileURLWithPath: hapPath)],
                    session: session,
                    autoLaunch: true,
                    explicitAbility: launchAbility
                ) { progress in
                    print("SIDELOAD_PROGRESS stage=\(progress.stage.rawValue) detail=\(progress.detail)")
                    fflush(stdout)
                }
                lock.lock()
                sideloadInstallOk = res.installed
                sideloadDumpOk = res.verified
                sideloadLaunchOk = res.launched
                sideloadBundleName = res.bundleName
                sideloadError = res.error
                lock.unlock()
                print("SIDELOAD_INSTALL=\(res.installed ? "PASS" : "FAIL")")
                print("SIDELOAD_DUMP=\(res.verified ? "PASS" : "FAIL")")
                print("SIDELOAD_LAUNCH=\(res.launched ? "PASS" : "FAIL")")
                if !res.ok {
                    fputs("Sideload failed: \(res.error.isEmpty ? res.bmOutput : res.error)\n", stderr)
                }
            } else if let spec = launchAbility {
                let parts = spec.split(separator: "/", maxSplits: 1).map(String.init)
                let bundle = parts[0]
                let ability = parts.count > 1 ? parts[1] : nil
                let res = try session.launch(bundleName: bundle, abilityName: ability)
                lock.lock()
                sideloadLaunchOk = res.ok
                sideloadBundleName = res.bundleName
                sideloadError = res.error
                lock.unlock()
                print("SIDELOAD_LAUNCH=\(res.ok ? "PASS" : "FAIL")")
            }
        } catch {
            lock.lock()
            sideloadError = error.localizedDescription
            lock.unlock()
            if installHapPath != nil {
                print("SIDELOAD_INSTALL=FAIL")
                print("SIDELOAD_DUMP=FAIL")
                print("SIDELOAD_LAUNCH=FAIL")
            } else {
                print("SIDELOAD_LAUNCH=FAIL")
            }
            fputs("Sideload error: \(error.localizedDescription)\n", stderr)
        }
        fflush(stdout)
    }

    private func runSaveResumeCheck(path: String) {
        guard let vm else {
            print("SUSPEND_RESUME=FAIL")
            fflush(stdout)
            return
        }
        if !vm.saveRestoreSupported {
            print("SUSPEND_RESUME=UNSUPPORTED: \(vm.saveRestoreValidationError)")
            fflush(stdout)
            return
        }
        do {
            try vm.pause()
            try vm.saveMachineState(to: URL(fileURLWithPath: path))
            try vm.resume()
            lock.lock()
            suspendResumeOk = true
            lock.unlock()
            print("SUSPEND_RESUME=PASS")
        } catch {
            print("SUSPEND_RESUME=FAIL")
            fputs("Save/resume error: \(error.localizedDescription)\n", stderr)
        }
        fflush(stdout)
    }

    var peakLinearEDR: LinearEDRMetrics?
    var lastLinearEDR: LinearEDRMetrics?
    var maxObservedEDRGain: Float = 1.0
    var maxObservedColorSpace: DisplayColorSpace = .sRGB
    var maxObservedP50LinearLuminance: Double = 0.0
    var maxObservedP90LinearLuminance: Double = 0.0
    private var lastTrackedResourceEDRGain: Float = 1.0
    private var edrTransitionEvalRemaining: Int = 0
    private var latestCursorPixels: DisplayCursorUpdate?
    private var latestCursorState: DisplayCursorUpdate?
    private var cursorBitmapUpdateCount: Int = 0

    func recordCursorUpdate(_ update: DisplayCursorUpdate) {
        lock.lock()
        latestCursorState = update
        if update.hasPixels {
            latestCursorPixels = update
            cursorBitmapUpdateCount += 1
        }
        lock.unlock()
    }

    func snapshotCursor() -> (state: DisplayCursorUpdate?, pixels: DisplayCursorUpdate?, bitmapUpdates: Int) {
        lock.lock(); defer { lock.unlock() }
        return (latestCursorState, latestCursorPixels, cursorBitmapUpdateCount)
    }

    func shouldEvaluateEDRForTransition(edrGain: Float) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if abs(edrGain - lastTrackedResourceEDRGain) > 0.02 {
            lastTrackedResourceEDRGain = edrGain
            edrTransitionEvalRemaining = 6
            return true
        }
        if edrTransitionEvalRemaining > 0 {
            edrTransitionEvalRemaining -= 1
            return true
        }
        return false
    }

    func recordLinearEDR(_ metrics: LinearEDRMetrics) {
        lock.lock()
        lastLinearEDR = metrics
        if metrics.edrGain > maxObservedEDRGain {
            maxObservedEDRGain = metrics.edrGain
        }
        if metrics.colorSpace != .sRGB {
            maxObservedColorSpace = metrics.colorSpace
        }
        if metrics.p50LinearLuminance > maxObservedP50LinearLuminance {
            maxObservedP50LinearLuminance = metrics.p50LinearLuminance
        }
        if metrics.p90LinearLuminance > maxObservedP90LinearLuminance {
            maxObservedP90LinearLuminance = metrics.p90LinearLuminance
        }
        if let cur = peakLinearEDR {
            if metrics.maxLinearLuminance > cur.maxLinearLuminance {
                peakLinearEDR = metrics
            }
        } else {
            peakLinearEDR = metrics
        }
        lock.unlock()
    }

    func snapshotLinearEDR() -> (
        peak: LinearEDRMetrics?,
        last: LinearEDRMetrics?,
        maxGain: Float,
        colorSpace: DisplayColorSpace,
        maxP50: Double,
        maxP90: Double
    ) {
        lock.lock(); defer { lock.unlock() }
        return (
            peakLinearEDR,
            lastLinearEDR,
            maxObservedEDRGain,
            maxObservedColorSpace,
            maxObservedP50LinearLuminance,
            maxObservedP90LinearLuminance
        )
    }

    var bootAverageFPS: Double {
        lock.lock(); defer { lock.unlock() }
        let counted = zeroCopyFramesReceived > 0 ? zeroCopyFramesReceived : nonBlankFramesReceived
        guard counted >= 2,
              let first = firstRenderFrameTime,
              let last = lastRenderFrameTime
        else { return 0.0 }
        let dt = last.timeIntervalSince(first)
        guard dt > 0.05 else { return 0.0 }
        return round((Double(counted - 1) / dt) * 100.0) / 100.0
    }

    var postBootFPS: Double {
        lock.lock(); defer { lock.unlock() }
        guard postBootFrameTimes.count >= 2,
              let first = postBootFrameTimes.first,
              let last = postBootFrameTimes.last
        else { return 0.0 }
        let dt = last.timeIntervalSince(first)
        guard dt >= 0.5 else { return 0.0 }
        return round((Double(postBootFrameTimes.count - 1) / dt) * 100.0) / 100.0
    }

    var steadyWindowFPS: Double {
        lock.lock(); defer { lock.unlock() }
        guard postBootFrameTimes.count >= 30, let end = postBootFrameTimes.last else { return 0.0 }
        let windowStartCutoff = end.addingTimeInterval(-5.0)
        let startIdx = postBootFrameTimes.firstIndex(where: { $0 >= windowStartCutoff }) ?? 0
        let count = postBootFrameTimes.count - startIdx
        guard count >= 30 else { return 0.0 }
        let dt = end.timeIntervalSince(postBootFrameTimes[startIdx])
        guard dt >= 2.0 else { return 0.0 }
        return round((Double(count - 1) / dt) * 100.0) / 100.0
    }

    var presentFPS: Double {
        let steady = steadyWindowFPS
        if steady > 0.0 { return steady }
        let postBoot = postBootFPS
        if postBoot > 0.0 { return postBoot }
        return bootAverageFPS
    }

    var hasActiveGoal: Bool {
        capturePath != nil || bootMarker != nil || !inputActions.isEmpty || afterInputCapturePath != nil
            || resizeSpec != nil || clipboardTest || saveStatePath != nil
            || installHapPath != nil || launchAbility != nil
    }

    private func isReadyForSettleOrExitLocked() -> Bool {
        guard hasActiveGoal, !signaled, !postActionsStarted else { return false }
        let markerOk = (bootMarker == nil) || bootMarkerSeen
        let hasFrame = (latestNonBlankFrame != nil) || zeroCopyNonBlankObserved
        let frameOk = (capturePath == nil && afterInputCapturePath == nil) || hasFrame
        return markerOk && frameOk
    }

    private func scheduleSettleOrFinish() {
        lock.lock()
        guard !signaled, !postActionsStarted else {
            lock.unlock()
            return
        }
        let needsSettle = (capturePath != nil || !inputActions.isEmpty || afterInputCapturePath != nil
            || resizeSpec != nil || clipboardTest || saveStatePath != nil
            || installHapPath != nil || launchAbility != nil) && settleSeconds > 0
        if !needsSettle {
            lock.unlock()
            runPostSettleActionsAndFinish()
            return
        }
        if settleTimer != nil {
            lock.unlock()
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: settleQueue)
        timer.schedule(deadline: .now() + settleSeconds)
        timer.setEventHandler { [weak self] in
            self?.runPostSettleActionsAndFinish()
        }
        settleTimer = timer
        lock.unlock()
        timer.resume()
    }

    private func signalGoalOnce() {
        lock.lock()
        settleTimer?.cancel()
        settleTimer = nil
        guard !signaled else {
            lock.unlock()
            return
        }
        signaled = true
        lock.unlock()
        goalReachedSemaphore.signal()
    }
}

final class HeadlessRunCoordinator: @unchecked Sendable {
    let doneSemaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var _stopReason: VMStopReason?
    private var _goalSatisfied = false

    func markStopped(_ reason: VMStopReason) {
        lock.lock()
        _stopReason = reason
        lock.unlock()
        doneSemaphore.signal()
    }

    func markGoalSatisfied() {
        lock.lock()
        _goalSatisfied = true
        lock.unlock()
        doneSemaphore.signal()
    }

    var snapshot: (goalSatisfied: Bool, stopReason: VMStopReason?) {
        lock.lock(); defer { lock.unlock() }
        return (_goalSatisfied, _stopReason)
    }
}

private final class FrameSequenceDumper: @unchecked Sendable {
    private let dirURL: URL
    private let startSec: Double
    private let maxFrames: Int
    private let dumpMode: FrameDumpMode
    private let maxThumbWidth: Int
    private let maxThumbHeight: Int
    private let bootTime = Date()
    private let lock = NSLock()
    private var capturedCount = 0
    private let ioQueue = DispatchQueue(label: "org.macmony.cli.framedump", qos: .utility)
    private var traceLines: [String] = []
    private var latestCursorState: DisplayCursorUpdate?
    private var latestCursorPixels: DisplayCursorUpdate?
    private var cursorDumpCount: Int = 0

    init(
        directoryPath: String,
        startSec: Double,
        maxFrames: Int,
        mode: FrameDumpMode = .full,
        maxThumbWidth: Int = 320,
        maxThumbHeight: Int = 200
    ) throws {
        self.dirURL = URL(fileURLWithPath: directoryPath)
        self.startSec = startSec
        self.maxFrames = maxFrames
        self.dumpMode = mode
        self.maxThumbWidth = maxThumbWidth
        self.maxThumbHeight = maxThumbHeight
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
    }

    func recordCursor(_ update: DisplayCursorUpdate) {
        lock.lock()
        latestCursorState = update
        if update.hasPixels {
            latestCursorPixels = update
            cursorDumpCount += 1
        }
        let dumpIdx = cursorDumpCount
        lock.unlock()
        if update.hasPixels, let cursorFrame = update.makeDisplayFrame() {
            ioQueue.async {
                let latestURL = self.dirURL.appendingPathComponent("cursor_latest.png")
                try? cursorFrame.writePNG(to: latestURL)
                if dumpIdx <= 8 {
                    let seqURL = self.dirURL.appendingPathComponent(String(format: "cursor_%02d.png", dumpIdx))
                    try? cursorFrame.writePNG(to: seqURL)
                }
                let rgba = cursorFrame.toTightRGBA8888()
                var nonZeroAlpha = 0
                var opaquePixels = 0
                rgba.withUnsafeBytes { raw in
                    guard let p = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                    let n = cursorFrame.width * cursorFrame.height
                    for i in 0..<n {
                        let a = p[i * 4 + 3]
                        if a > 0 { nonZeroAlpha += 1 }
                        if a >= 250 { opaquePixels += 1 }
                    }
                }
                let meta: [String: Any] = [
                    "x": update.x,
                    "y": update.y,
                    "width": update.width,
                    "height": update.height,
                    "stride": update.stride,
                    "format": update.format.rawValue,
                    "flags": update.flags,
                    "visible": update.isVisible,
                    "premultiplied": update.isPremultiplied,
                    "pixelBytes": update.pixels.count,
                    "nonZeroAlphaPixels": nonZeroAlpha,
                    "opaquePixels": opaquePixels,
                ]
                if let data = try? JSONSerialization.data(withJSONObject: meta, options: [.prettyPrinted, .sortedKeys]) {
                    try? data.write(to: self.dirURL.appendingPathComponent("cursor_meta.json"))
                }
            }
        }
    }

    private func currentCursorSnapshot() -> (state: DisplayCursorUpdate?, pixels: DisplayCursorUpdate?) {
        lock.lock(); defer { lock.unlock() }
        return (latestCursorState, latestCursorPixels)
    }

    func shouldCaptureNow() -> Int? {
        let elapsed = Date().timeIntervalSince(bootTime)
        guard elapsed >= startSec else { return nil }
        lock.lock()
        defer { lock.unlock() }
        guard capturedCount < maxFrames else { return nil }
        capturedCount += 1
        return capturedCount
    }

    func enqueue(
        index: Int,
        seq: UInt64,
        mode: String,
        resID: UInt32,
        frame: DisplayFrame,
        edrMetrics: LinearEDRMetrics? = nil
    ) {
        let elapsedMs = round(Date().timeIntervalSince(bootTime) * 10000.0) / 10.0
        let curSnap = currentCursorSnapshot()
        ioQueue.async {
            let stats = frame.analyze()
            let rgba = frame.toTightRGBA8888()
            var h: UInt64 = 14695981039346656037
            let rowBytes = frame.width * 4
            rgba.withUnsafeBytes { raw in
                guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
                var y = 0
                while y < frame.height {
                    let rowStart = y * rowBytes
                    var x = 0
                    while x < rowBytes {
                        h ^= UInt64(ptr[rowStart + x])
                        h = h &* 1099511628211
                        x += 4
                    }
                    y += 4
                }
            }
            var writtenPNGName: String? = nil
            if self.dumpMode != .traceOnly {
                let pngName = String(format: "frame_%04d_seq%llu_res%u.png", index, seq, resID)
                let pngURL = self.dirURL.appendingPathComponent(pngName)
                let composited: DisplayFrame
                if let cs = curSnap.state, cs.isVisible {
                    composited = frame.compositing(cursor: cs, cachedPixels: curSnap.pixels)
                } else {
                    composited = frame
                }
                let outFrame = (self.dumpMode == .thumb)
                    ? composited.downscaled(maxWidth: self.maxThumbWidth, maxHeight: self.maxThumbHeight)
                    : composited
                try? outFrame.writePNG(to: pngURL)
                writtenPNGName = pngName
            }
            var rec: [String: Any] = [
                "index": index,
                "seq": seq,
                "elapsedMs": elapsedMs,
                "mode": mode,
                "dumpMode": self.dumpMode.rawValue,
                "resId": resID,
                "format": frame.format.rawValue,
                "colorSpace": frame.colorSpace.rawValue,
                "edrGain": round(Double(frame.edrGain) * 1000.0) / 1000.0,
                "width": frame.width,
                "height": frame.height,
                "nonBlackPixels": stats.nonBlackPixels,
                "uniqueColors": stats.uniqueColors,
                "hash64": String(format: "%016llx", h),
            ]
            if let writtenPNGName {
                rec["png"] = writtenPNGName
            }
            if let edr = edrMetrics {
                rec["maxLinearLuminance"] = (edr.maxLinearLuminance * 1000.0).rounded() / 1000.0
                rec["p99LinearLuminance"] = (edr.p99LinearLuminance * 1000.0).rounded() / 1000.0
                rec["p90LinearLuminance"] = (edr.p90LinearLuminance * 1000.0).rounded() / 1000.0
                rec["p50LinearLuminance"] = (edr.p50LinearLuminance * 1000.0).rounded() / 1000.0
                rec["pctPixelsAbove1_0"] = (edr.pctPixelsAbove1_0 * 1000.0).rounded() / 1000.0
                rec["sdrWhiteReference"] = (edr.sdrWhiteReference * 1000.0).rounded() / 1000.0
            }
            if let data = try? JSONSerialization.data(withJSONObject: rec, options: [.sortedKeys]),
               let line = String(data: data, encoding: .utf8)
            {
                self.traceLines.append(line)
            }
        }
    }

    func finish() {
        ioQueue.sync {
            let traceURL = self.dirURL.appendingPathComponent("frames_trace.jsonl")
            let body = self.traceLines.joined(separator: "\n") + (self.traceLines.isEmpty ? "" : "\n")
            try? body.write(to: traceURL, atomically: true, encoding: .utf8)
        }
    }
}

func runHeadless(
    cfg: CLIConfig,
    vmOptions: MacmonyVMOptions,
    geometry: DisplayGeometry,
    sideloadCoordinator: SideloadCoordinator?
) -> Never {
    let state = HeadlessCaptureState(
        capturePath: cfg.captureFramePath,
        afterInputCapturePath: cfg.captureAfterInputPath,
        inputActions: cfg.inputActions,
        resizeSpec: cfg.resizeSpec,
        clipboardTest: cfg.clipboardTest,
        clipboardRichTest: cfg.clipboardRichTest,
        saveStatePath: cfg.saveStatePath,
        sideloadCoordinator: sideloadCoordinator,
        installHapPath: cfg.installHapPath,
        launchAbility: cfg.launchAbility,
        bootMarker: cfg.waitBootMarker,
        settleSeconds: cfg.settleSeconds,
        postInputSettleSeconds: cfg.postInputSettleSeconds,
        bootWidth: cfg.width,
        bootHeight: cfg.height,
        refreshHz: cfg.refreshHz,
        dpi: cfg.dpi,
        profileFrames: cfg.profileFrames
    )
    let serialLogURL = cfg.serialLogPath.map { URL(fileURLWithPath: $0) }
    let hilogLogURL = cfg.hilogLogPath.map { URL(fileURLWithPath: $0) }

    do {
        var virglBackend: VirglRendererBackend? = nil
        if cfg.enableCustomVirtioGPU {
            virglBackend = try VirglRendererBackend(
                vulkanBackend: cfg.vulkanBackend,
                enableValidation: cfg.enableVkValidation
            )
            if cfg.profileFrames {
                virglBackend?.setProfilingEnabled(true)
            }
        }
        defer { virglBackend?.shutdown() }

        let displayCaps = MainActor.assumeIsolated {
            DisplayCapabilities.capture(
                from: NSScreen.main,
                enableEDR: cfg.enableEDR,
                overrideHeadroom: cfg.edrHeadroomOverride
            )
        }
        let headlessMetalDevice = MTLCreateSystemDefaultDevice()

        let serialOutputCallback: (@Sendable (String) -> Void)? = (cfg.waitBootMarker != nil)
            ? { @Sendable text in state.recordSerialOutput(text) }
            : nil
        let vm = try MacmonyVirtualMachine(
            options: vmOptions,
            displayGeometry: geometry,
            displayCapabilities: displayCaps,
            virtioGPUBackend: virglBackend,
            serialLogURL: serialLogURL,
            hilogLogURL: hilogLogURL,
            echoSerialToStdout: !cfg.quietSerial,
            onSerialOutput: serialOutputCallback
        )
        if cfg.profileFrames {
            vm.videoService.profilingEnabled = true
            vm.frameProfiler = state.frameProfiler
        }
        state.vm = vm

        let coordinator = HeadlessRunCoordinator()

        vm.onDisplayClientConnected = { port in
            print("VSOCK_DISPLAY_CONNECTED port=\(port)")
            fflush(stdout)
        }
        vm.onDisplayHandshake = { geo in
            print("VSOCK_DISPLAY_HELLO width=\(geo.width) height=\(geo.height) hz=\(geo.refreshHz) dpi=\(geo.dpi)")
            fflush(stdout)
        }
        vm.onDisplayClientDisconnected = { err in
            if let err {
                print("VSOCK_DISPLAY_DISCONNECTED error=\(err.localizedDescription)")
            } else {
                print("VSOCK_DISPLAY_DISCONNECTED")
            }
            fflush(stdout)
        }
        vm.onInputClientConnected = { port in
            print("INPUT_CONNECTED port=\(port)")
            fflush(stdout)
        }
        vm.onClipboardClientConnected = { port in
            print("CLIPBOARD_CONNECTED port=\(port)")
            fflush(stdout)
        }
        vm.onClipboardAck = { flags in
            state.recordClipboardAck(flags)
        }
        vm.onGuestClipboardText = { text in
            state.recordGuestClipboardText(text)
        }
        vm.onHostClipboardRequested = {
            "macmony-host-clipboard"
        }
        vm.onGuestClipboardImage = { pngData in
            state.recordGuestClipboardImage(pngData)
        }
        vm.onGuestClipboardHTML = { payload in
            state.recordGuestClipboardHTML(payload)
        }
        vm.cameraService.onClientConnected = { port in
            print("CAMERA_CONNECTED port=\(port)")
            fflush(stdout)
        }
        vm.cameraService.onCaptureStateChanged = { active in
            print("CAMERA_CAPTURE=\(active ? "START" : "STOP")")
            fflush(stdout)
        }
        vm.onSideloadClientConnected = { port in
            print("SIDELOAD_CONNECTED port=\(port)")
            fflush(stdout)
        }
        vm.onSideloadClientReady = { info in
            print("SIDELOAD_READY version=\(info.protocolVersion) trust_applied=\(info.trustApplied ? "true" : "false")")
            fflush(stdout)
        }
        let sysMonitorHub: HostSystemMonitorHub? = {
            guard cfg.enableSystemSync else { return nil }
            let hub = HostSystemMonitorHub(
                policy: HostSystemSyncPolicy(syncBattery: true, syncNetwork: true, syncTimezoneAndAppearance: true, syncLocation: false),
                useCoreLocation: false
            )
            vm.onSystemSyncClientConnected = { port in
                print("SYSD_CONNECTED port=\(port)")
                fflush(stdout)
            }
            hub.attach(to: vm, vmNetworkAllowed: vmOptions.enableNATNetwork)
            return hub
        }()
        defer { sysMonitorHub?.stop() }
        let frameDumper: FrameSequenceDumper? = try cfg.dumpFramesDir.map {
            try FrameSequenceDumper(
                directoryPath: $0,
                startSec: cfg.dumpFramesStartSec,
                maxFrames: cfg.dumpFramesMax,
                mode: cfg.dumpFramesMode,
                maxThumbWidth: cfg.dumpFramesMaxWidth,
                maxThumbHeight: cfg.dumpFramesMaxHeight
            )
        }
        vm.onCursorUpdate = { update in
            state.recordCursorUpdate(update)
            frameDumper?.recordCursor(update)
        }
        vm.onFrame = { frame in
            state.recordFrame(frame)
            let edrMetrics = (frame.edrGain > 1.001 || frame.colorSpace != .sRGB || frameDumper != nil)
                ? frame.analyzeLinearEDR(maxEDRHeadroom: displayCaps.effectiveEDRHeadroom, sdrWhiteNits: displayCaps.sdrWhiteNits)
                : nil
            if let edrMetrics {
                state.recordLinearEDR(edrMetrics)
            }
            if let frameDumper, let idx = frameDumper.shouldCaptureNow() {
                frameDumper.enqueue(index: idx, seq: frame.seq, mode: "cpu", resID: 0, frame: frame, edrMetrics: edrMetrics)
            }
        }
        vm.onResourceFrame = { [weak vm] seq, resource in
            state.recordZeroCopyResource(seq: seq, resource: resource)
            let dumpIdx = frameDumper?.shouldCaptureNow()
            let transitionEval = state.shouldEvaluateEDRForTransition(edrGain: resource.edrGain)
            let shouldEvalEDR = (dumpIdx != nil) || transitionEval
                || ((seq % 15 == 0) && (resource.edrGain > 1.001 || resource.colorSpace != .sRGB || resource.format == .rgba1010102 || resource.format == .rgba16Float))
            var edrMetrics: LinearEDRMetrics? = nil
            if shouldEvalEDR, let gpuHost = vm?.virtioGPUHost,
               let tex = gpuHost.exportZeroCopyTexture(for: resource, device: headlessMetalDevice)
            {
                edrMetrics = LinearEDRMetrics.evaluate(
                    texture: tex,
                    edrGain: resource.edrGain,
                    colorSpace: resource.colorSpace,
                    maxEDRHeadroom: displayCaps.effectiveEDRHeadroom,
                    sdrWhiteNits: displayCaps.sdrWhiteNits
                )
                if let edrMetrics {
                    state.recordLinearEDR(edrMetrics)
                }
            }
            if let frameDumper, let idx = dumpIdx,
               let rawFrame = vm?.virtioGPUHost?.captureZeroCopyFrame(for: resource, seq: seq)
            {
                let enriched = DisplayFrame(
                    seq: rawFrame.seq,
                    width: rawFrame.width,
                    height: rawFrame.height,
                    stride: rawFrame.stride,
                    format: rawFrame.format,
                    flags: resource.flags,
                    edrGain: resource.edrGain,
                    pixels: rawFrame.pixels
                )
                frameDumper.enqueue(index: idx, seq: seq, mode: "resource", resID: resource.resourceID, frame: enriched, edrMetrics: edrMetrics)
            }
        }
        if cfg.useVirtioGPUScanout {
            vm.onVirtioGPUScanoutFrame = { frame in
                state.recordFrame(frame)
            }
        }
        vm.onVMStopped = { reason in
            coordinator.markStopped(reason)
        }

        if state.hasActiveGoal {
            DispatchQueue.global(qos: .userInitiated).async {
                state.goalReachedSemaphore.wait()
                coordinator.markGoalSatisfied()
            }
        }

        let startTime = Date()
        if let restorePath = cfg.restoreStatePath {
            try vm.restoreMachineState(from: URL(fileURLWithPath: restorePath))
            try vm.resume()
        } else {
            try vm.start()
        }

        let waitResult = coordinator.doneSemaphore.wait(timeout: .now() + cfg.timeoutSec)
        let timedOut = (waitResult == .timedOut)

        let (satisfied, existingStopReason) = coordinator.snapshot

        if existingStopReason == nil {
            vm.stopGracefully(graceSeconds: 3.0)
        } else {
            _ = vm.waitForStop(timeoutSeconds: 1.0)
        }

        state.recordSerialOutput(vm.serialLogText)
        state.finalizeInitialCaptureIfNeeded()
        frameDumper?.finish()

        let elapsed = round(Date().timeIntervalSince(startTime) * 100.0) / 100.0
        var vmError = ""
        var guestStoppedCleanly = false
        switch existingStopReason {
        case .guestStoppedCleanly:
            guestStoppedCleanly = true
        case .stoppedWithError(let err):
            vmError = err
        case nil:
            guestStoppedCleanly = satisfied
        }

        let stats = vm.displayTransportStats
        let gpuStats = vm.virtioGPUHost?.stats
        let videoStats = vm.videoDecoderStats
        let camStats = vm.cameraTransportStats
        let frameStats = state.capturedFrameStats
        let afterStats = state.afterInputFrameStats
        let presentFPS = state.presentFPS
        if presentFPS > 0.0 {
            print(String(format: "PRESENT_FPS=%.2f", presentFPS))
        }
        print("ZERO_COPY_FRAMES=\(state.zeroCopyFramesReceived)")
        print("VSOCK_COPY_FRAMES=\(state.vsockCopyFramesReceived)")
        if videoStats.framesDecoded > 0 {
            print("VIDEOTOOLBOX_FRAMES_DECODED=\(videoStats.framesDecoded)")
        }
        fflush(stdout)

        let cacheStats = virglBackend?.scanoutCacheStats ?? (hits: 0, misses: 0)
        let validationErrors = virglBackend?.validationErrorCount ?? 0
        let stopOutcome = GuestLifecycleClassifier.classify(
            serialLog: vm.serialLogText,
            elapsedSeconds: elapsed,
            userRequestedStop: false,
            framesRendered: state.framesReceived
        )
        let guestPowerAction: String
        switch stopOutcome {
        case .guestPoweroff: guestPowerAction = "poweroff"
        case .guestReboot: guestPowerAction = "reboot"
        case .cleanStop: guestPowerAction = "none"
        case .bootFailure: guestPowerAction = "error"
        }
        var summary: [String: Any] = [
            "mode": "headless",
            "elapsedSeconds": elapsed,
            "timedOut": timedOut,
            "guestStoppedCleanly": guestStoppedCleanly,
            "guestPowerAction": guestPowerAction,
            "vmError": vmError,
            "networkEnabled": vmOptions.enableNATNetwork,
            "audioEnabled": vmOptions.enableAudio,
            "microphoneEnabled": vmOptions.enableMicrophone,
            "cameraEnabled": vmOptions.enableCamera,
            "testCameraEnabled": vmOptions.useTestCamera,
            "cameraConnectCount": camStats.connectCount,
            "cameraListRequests": camStats.listRequests,
            "cameraOpenRequests": camStats.openRequests,
            "cameraStartCount": camStats.startCount,
            "cameraStopCount": camStats.stopCount,
            "cameraFramesSent": camStats.framesSent,
            "cameraShotsSent": camStats.shotsSent,
            "cameraCapturing": camStats.isCapturing,
            "clipboardEnabled": vmOptions.enableClipboard,
            "videoToolboxEnabled": vmOptions.enableVideoToolbox,
            "sideloadEnabled": vmOptions.enableSideload,
            "systemSyncEnabled": vmOptions.enableSystemSync,
            "sysdConnectCount": stats.sysdConnectCount,
            "sysdMessagesSent": stats.sysdMessagesSent,
            "displayDPI": geometry.dpi,
            "framesReceived": state.framesReceived,
            "zeroCopyFramesReceived": state.zeroCopyFramesReceived,
            "vsockCopyFramesReceived": state.vsockCopyFramesReceived,
            "nonBlankFramesReceived": state.nonBlankFramesReceived,
            "presentFPS": presentFPS,
            "steadyWindowFPS": state.steadyWindowFPS,
            "postBootFPS": state.postBootFPS,
            "bootAverageFPS": state.bootAverageFPS,
            "capturedFramePath": cfg.captureFramePath ?? "",
            "capturedFrameWritten": state.capturedFrameWritten,
            "capturedFrameNonBlank": state.capturedFrameNonBlank,
            "capturedFrameWidth": frameStats?.width ?? 0,
            "capturedFrameHeight": frameStats?.height ?? 0,
            "capturedFrameUniqueColors": frameStats?.uniqueColors ?? 0,
            "capturedFrameSeq": state.capturedFrameSeq,
            "afterInputFramePath": cfg.captureAfterInputPath ?? "",
            "afterInputFrameWritten": state.afterInputFrameWritten,
            "afterInputFrameNonBlank": state.afterInputFrameNonBlank,
            "afterInputFrameWidth": afterStats?.width ?? 0,
            "afterInputFrameHeight": afterStats?.height ?? 0,
            "afterInputFrameUniqueColors": afterStats?.uniqueColors ?? 0,
            "afterInputFrameSeq": state.afterInputFrameSeq,
            "inputActionsExecuted": state.inputActionsExecuted,
            "usbDiskAttachCount": state.usbDiskAttachCount,
            "usbDiskDetachCount": state.usbDiskDetachCount,
            "inputConnectCount": stats.inputConnectCount,
            "inputPacketsSent": stats.inputPacketsSent,
            "clipboardConnectCount": stats.clipboardConnectCount,
            "clipboardH2GOk": state.clipboardH2GOk,
            "clipboardG2HOk": state.clipboardG2HOk,
            "clipboardImageH2GOk": state.clipboardImageH2GOk,
            "clipboardImageG2HOk": state.clipboardImageG2HOk,
            "clipboardHTMLH2GOk": state.clipboardHTMLH2GOk,
            "clipboardHTMLG2HOk": state.clipboardHTMLG2HOk,
            "suspendResumeOk": state.suspendResumeOk,
            "sideloadConnectCount": stats.sideloadConnectCount,
            "sideloadInstallOk": state.sideloadInstallOk,
            "sideloadDumpOk": state.sideloadDumpOk,
            "sideloadLaunchOk": state.sideloadLaunchOk,
            "sideloadBundleName": state.sideloadBundleName,
            "sideloadError": state.sideloadError,
            "videoSessionsOpened": videoStats.sessionsOpened,
            "videoFramesDecoded": videoStats.framesDecoded,
            "videoFramesDelivered": videoStats.framesDelivered,
            "videoDecodeErrors": videoStats.decodeErrors,
            "videoHardwareAcceleratedSessions": videoStats.hardwareAcceleratedSessions,
            "captureError": state.captureError,
            "bootMarker": cfg.waitBootMarker ?? "",
            "bootMarkerSeen": state.bootMarkerSeen,
            "vsockConnectCount": stats.connectCount,
            "vsockHelloCount": stats.helloCount,
            "vsockShowCount": stats.showCount,
            "vsockZeroCopyShowCount": stats.zeroCopyShowCount,
            "vsockCopyShowCount": stats.vsockCopyShowCount,
            "vsockResizeCount": stats.resizeCount,
            "vsockCursorCount": stats.cursorUpdateCount,
            "vsockDoneCount": stats.doneCount,
            "vsockVsyncCount": stats.vsyncCount,
            "vsockDisconnectCount": stats.disconnectCount,
            "vsockLastDisconnectError": stats.lastDisconnectError,
            "gpuBackend": virglBackend?.backendName ?? "",
            "gpuValidationEnabled": virglBackend?.validationEnabled ?? false,
            "gpuValidationErrorCount": validationErrors,
            "gpuScanoutCacheHits": cacheStats.hits,
            "gpuScanoutCacheMisses": cacheStats.misses,
            "gpuCommandsProcessed": gpuStats?.commandsProcessed ?? 0,
            "gpuSubmit3DCount": gpuStats?.submit3DCount ?? 0,
            "gpuBlobsCreated": gpuStats?.blobsCreated ?? 0,
            "gpuBlobsMapped": gpuStats?.blobsMapped ?? 0,
            "gpuFencesCompleted": gpuStats?.fencesCompleted ?? 0,
            "gpuScanoutFlushes": gpuStats?.scanoutFlushes ?? 0,
            "gpuErrorsReturned": gpuStats?.errorsReturned ?? 0,
            "displayCapabilities": [
                "edrEnabled": displayCaps.edrEnabled,
                "supportsP3": displayCaps.supportsP3,
                "supportsEDR": displayCaps.supportsEDR,
                "currentEDRHeadroom": round(Double(displayCaps.currentEDRHeadroom) * 1000.0) / 1000.0,
                "potentialEDRHeadroom": round(Double(displayCaps.potentialEDRHeadroom) * 1000.0) / 1000.0,
                "sdrWhiteNits": round(Double(displayCaps.sdrWhiteNits) * 10.0) / 10.0,
                "peakLuminanceNits": round(Double(displayCaps.peakLuminanceNits) * 10.0) / 10.0,
                "physicalWidthMM": displayCaps.physicalWidthMM,
                "physicalHeightMM": displayCaps.physicalHeightMM,
                "maxRefreshHz": displayCaps.maxRefreshHz,
            ],
        ]
        let cursorSnap = state.snapshotCursor()
        if let cs = cursorSnap.state {
            var curSummary: [String: Any] = [
                "x": cs.x,
                "y": cs.y,
                "visible": cs.isVisible,
                "bitmapUpdates": cursorSnap.bitmapUpdates,
            ]
            if let cp = cursorSnap.pixels {
                curSummary["width"] = cp.width
                curSummary["height"] = cp.height
                curSummary["stride"] = cp.stride
                curSummary["format"] = cp.format.rawValue
                curSummary["premultiplied"] = cp.isPremultiplied
                curSummary["pixelBytes"] = cp.pixels.count
            }
            summary["cursor"] = curSummary
        }
        let edrSnap = state.snapshotLinearEDR()
        if let peak = edrSnap.peak {
            var edrSummary = peak.toDictionary()
            edrSummary["maxObservedEDRGain"] = round(Double(edrSnap.maxGain) * 1000.0) / 1000.0
            edrSummary["maxObservedColorSpace"] = edrSnap.colorSpace.rawValue
            edrSummary["maxP50LinearLuminance"] = (edrSnap.maxP50 * 1000.0).rounded() / 1000.0
            edrSummary["maxP90LinearLuminance"] = (edrSnap.maxP90 * 1000.0).rounded() / 1000.0
            summary["linearEDR"] = edrSummary
        }
        if cfg.profileFrames {
            let prof = state.frameProfiler.snapshot()
            var profDict = prof.toDictionary()
            let totalFrames = max(1, state.framesReceived)
            let submit3D = gpuStats?.submit3DCount ?? 0
            let cmds = gpuStats?.commandsProcessed ?? 0
            profDict["submit3DPerFrame"] = round((Double(submit3D) / Double(totalFrames)) * 100.0) / 100.0
            profDict["gpuCommandsPerFrame"] = round((Double(cmds) / Double(totalFrames)) * 100.0) / 100.0
            if let virglProf = virglBackend?.profileStats {
                profDict["virgl"] = virglProf.toDictionary()
            }
            profDict["video"] = [
                "profilingEnabled": videoStats.profilingEnabled,
                "peakConcurrentSessions": videoStats.peakConcurrentSessions,
                "directFramesDelivered": videoStats.directFramesDelivered,
                "directBlitSampleCount": videoStats.directBlitSampleCount,
                "directBlitP50Ms": videoStats.directBlitP50Ms,
                "directBlitP95Ms": videoStats.directBlitP95Ms,
                "directBlitP99Ms": videoStats.directBlitP99Ms,
                "decodeSampleCount": videoStats.decodeSampleCount,
                "decodeP50Ms": videoStats.decodeP50Ms,
                "decodeP95Ms": videoStats.decodeP95Ms,
                "decodeP99Ms": videoStats.decodeP99Ms,
                "pixelExtractSampleCount": videoStats.pixelExtractSampleCount,
                "pixelExtractP50Ms": videoStats.pixelExtractP50Ms,
                "pixelExtractP95Ms": videoStats.pixelExtractP95Ms,
                "pixelExtractP99Ms": videoStats.pixelExtractP99Ms,
                "vsockSendSampleCount": videoStats.vsockSendSampleCount,
                "vsockSendBytes": videoStats.vsockSendBytes,
                "vsockSendP50Ms": videoStats.vsockSendP50Ms,
                "vsockSendP95Ms": videoStats.vsockSendP95Ms,
                "vsockSendP99Ms": videoStats.vsockSendP99Ms,
            ]
            summary["frameProfiler"] = profDict
        }
        if let jsonData = try? JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys]),
           let jsonStr = String(data: jsonData, encoding: .utf8)
        {
            print("\n" + jsonStr)
            fflush(stdout)
        }

        let framePass = (cfg.captureFramePath == nil) || (state.capturedFrameWritten && state.capturedFrameNonBlank)
        let afterFramePass = (cfg.captureAfterInputPath == nil) || (state.afterInputFrameWritten && state.afterInputFrameNonBlank)
        let markerPass = (cfg.waitBootMarker == nil) || state.bootMarkerSeen
        let resizePass = (cfg.resizeSpec == nil) || (state.resizeObservedDims != nil)
        let clipboardPass = (!cfg.clipboardTest) || (
            state.clipboardH2GOk && state.clipboardG2HOk
            && (!cfg.clipboardRichTest || (
                state.clipboardImageH2GOk && state.clipboardImageG2HOk
                && state.clipboardHTMLH2GOk && state.clipboardHTMLG2HOk
            ))
        )
        let savePass = (cfg.saveStatePath == nil) || state.suspendResumeOk
        let sideloadPass: Bool
        if cfg.installHapPath != nil {
            sideloadPass = state.sideloadInstallOk && state.sideloadDumpOk && state.sideloadLaunchOk
        } else if cfg.launchAbility != nil {
            sideloadPass = state.sideloadLaunchOk
        } else {
            sideloadPass = true
        }
        let overallPass = !timedOut && vmError.isEmpty && framePass && afterFramePass && markerPass
            && resizePass && clipboardPass && savePass && sideloadPass
        exit(overallPass ? 0 : 1)
    } catch {
        fputs("macmony-cli error: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

private final class MainActorDisplayPresenter: @unchecked Sendable {
    private let metalView: DisplayMetalView

    @MainActor
    init(_ controller: DisplayWindowController) {
        self.metalView = controller.metalView
    }

    func setBootGeometry(_ geometry: DisplayGeometry) {
        let view = metalView
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                view.setBootGeometry(geometry)
            }
        }
    }

    func present(_ frame: DisplayFrame) {
        metalView.submitCPUFrame(frame)
    }

    func present(
        texture: MTLTexture,
        logicalWidth: Int? = nil,
        logicalHeight: Int? = nil,
        forceOpaqueAlpha: Bool = false,
        edrGain: Float = 1.0,
        colorSpace: DisplayColorSpace = .sRGB,
        onSnapshotCompleted: (@Sendable () -> Void)? = nil
    ) {
        metalView.submitTexture(
            texture,
            logicalWidth: logicalWidth,
            logicalHeight: logicalHeight,
            forceOpaqueAlpha: forceOpaqueAlpha,
            edrGain: edrGain,
            colorSpace: colorSpace,
            onSnapshotCompleted: onSnapshotCompleted
        )
    }

    func presentCursor(_ update: DisplayCursorUpdate) {
        metalView.submitCursor(update)
    }

    func stopDisplayLink() {
        let view = metalView
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                view.stopDisplayLink()
            }
        }
    }
}

@MainActor
func runWindowed(cfg: CLIConfig, vmOptions: MacmonyVMOptions, geometry: DisplayGeometry) -> Never {
    let app = NSApplication.shared
    app.setActivationPolicy(.regular)

    do {
        let windowController = try DisplayWindowController(title: "Macmony", geometry: geometry)
        let presenter = MainActorDisplayPresenter(windowController)
        let metalDevice = windowController.metalView.device
        let serialLogURL = cfg.serialLogPath.map { URL(fileURLWithPath: $0) }
        let hilogLogURL = cfg.hilogLogPath.map { URL(fileURLWithPath: $0) }
        let virglBackend = cfg.enableCustomVirtioGPU
            ? try VirglRendererBackend(
                vulkanBackend: cfg.vulkanBackend,
                enableValidation: cfg.enableVkValidation
            )
            : nil
        if cfg.profileFrames {
            virglBackend?.setProfilingEnabled(true)
        }
        windowController.metalView.enableEDR = cfg.enableEDR
        windowController.metalView.vsyncPhaseLeadMs = cfg.vsyncLeadMs
        let initialCaps = DisplayCapabilities.capture(
            from: windowController.window?.screen ?? NSScreen.main,
            enableEDR: cfg.enableEDR,
            overrideHeadroom: cfg.edrHeadroomOverride
        )
        let vm = try MacmonyVirtualMachine(
            options: vmOptions,
            displayGeometry: geometry,
            displayCapabilities: initialCaps,
            virtioGPUBackend: virglBackend,
            serialLogURL: serialLogURL,
            hilogLogURL: hilogLogURL,
            echoSerialToStdout: !cfg.quietSerial
        )
        windowController.metalView.onDisplayCapabilitiesChanged = { [weak vm] caps in
            _ = vm?.updateDisplayCapabilities(caps)
        }
        let windowedProfiler: FrameProfiler? = cfg.profileFrames ? FrameProfiler(enabled: true) : nil
        if let windowedProfiler {
            windowController.metalView.frameProfiler = windowedProfiler
            vm.frameProfiler = windowedProfiler
            vm.videoService.profilingEnabled = true
        }
        final class WindowedCounters: @unchecked Sendable {
            private let lock = NSLock()
            var vsyncTicks: UInt64 = 0
            var zeroCopySubmits: UInt64 = 0
            var cpuSubmits: UInt64 = 0
            var latestResource: (seq: UInt64, resource: DisplayResourceFrameHeader)?
            var latestCPUFrame: DisplayFrame?
            var latestCursorState: DisplayCursorUpdate?
            var latestCursorPixels: DisplayCursorUpdate?
            func incVsync() { lock.lock(); vsyncTicks += 1; lock.unlock() }
            func incZeroCopy() { lock.lock(); zeroCopySubmits += 1; lock.unlock() }
            func incCPU() { lock.lock(); cpuSubmits += 1; lock.unlock() }
            func recordResource(seq: UInt64, resource: DisplayResourceFrameHeader) {
                lock.lock(); latestResource = (seq, resource); lock.unlock()
            }
            func recordCPU(_ frame: DisplayFrame) {
                lock.lock(); latestCPUFrame = frame; lock.unlock()
            }
            func recordCursor(_ update: DisplayCursorUpdate) {
                lock.lock()
                latestCursorState = update
                if update.hasPixels { latestCursorPixels = update }
                lock.unlock()
            }
            func captureComposited(vm: MacmonyVirtualMachine, to path: String) -> (ok: Bool, cx: Int32, cy: Int32) {
                lock.lock()
                let zc = latestResource
                let cpu = latestCPUFrame
                let cs = latestCursorState
                let cp = latestCursorPixels
                lock.unlock()
                let baseFrame: DisplayFrame?
                if let zc, let captured = vm.virtioGPUHost?.captureZeroCopyFrame(for: zc.resource, seq: zc.seq) {
                    baseFrame = captured
                } else {
                    baseFrame = cpu
                }
                guard let baseFrame else { return (false, cs?.x ?? -1, cs?.y ?? -1) }
                let outFrame: DisplayFrame
                if let cs, cs.isVisible {
                    outFrame = baseFrame.compositing(cursor: cs, cachedPixels: cp)
                } else {
                    outFrame = baseFrame
                }
                do {
                    try outFrame.writePNG(to: URL(fileURLWithPath: path))
                    return (true, cs?.x ?? -1, cs?.y ?? -1)
                } catch {
                    return (false, cs?.x ?? -1, cs?.y ?? -1)
                }
            }
            func snapshot() -> (UInt64, UInt64, UInt64) {
                lock.lock(); defer { lock.unlock() }
                return (vsyncTicks, zeroCopySubmits, cpuSubmits)
            }
        }
        let counters = WindowedCounters()

        if let gpuHost = vm.virtioGPUHost, cfg.useVirtioGPUScanout {
            gpuHost.metalDevice = metalDevice
            gpuHost.onScanoutTexture = { texture in
                counters.incZeroCopy()
                presenter.present(texture: texture)
            }
        }

        let frameDumper: FrameSequenceDumper? = try cfg.dumpFramesDir.map {
            try FrameSequenceDumper(
                directoryPath: $0,
                startSec: cfg.dumpFramesStartSec,
                maxFrames: cfg.dumpFramesMax,
                mode: cfg.dumpFramesMode,
                maxThumbWidth: cfg.dumpFramesMaxWidth,
                maxThumbHeight: cfg.dumpFramesMaxHeight
            )
        }
        vm.onDisplayHandshake = { geo in
            presenter.setBootGeometry(geo)
        }
        vm.setExternalVsyncEnabled(true)
        windowController.metalView.onDisplayLinkVsync = { [weak vm] tsNs in
            counters.incVsync()
            vm?.emitExternalVsync(timestampNs: tsNs)
        }
        vm.onFrame = { frame in
            counters.incCPU()
            counters.recordCPU(frame)
            presenter.present(frame)
            if let frameDumper, let idx = frameDumper.shouldCaptureNow() {
                frameDumper.enqueue(index: idx, seq: frame.seq, mode: "cpu", resID: 0, frame: frame)
            }
        }
        vm.onResourceFrameAsync = { [weak vm] seq, resource, done in
            guard let gpuHost = vm?.virtioGPUHost else {
                done()
                return
            }
            counters.recordResource(seq: seq, resource: resource)
            let opaque = resource.format.isOpaqueFormat
                || (resource.flags & DisplayWireProtocol.frameFlagOpaque) != 0
            if let texture = gpuHost.exportZeroCopyTexture(for: resource, device: metalDevice) {
                counters.incZeroCopy()
                if let frameDumper, let idx = frameDumper.shouldCaptureNow(),
                   let frame = gpuHost.captureZeroCopyFrame(for: resource, seq: seq)
                {
                    frameDumper.enqueue(index: idx, seq: seq, mode: "resource", resID: resource.resourceID, frame: frame)
                }
                presenter.present(
                    texture: texture,
                    logicalWidth: Int(resource.logicalWidth),
                    logicalHeight: Int(resource.logicalHeight),
                    forceOpaqueAlpha: opaque,
                    edrGain: resource.edrGain,
                    colorSpace: resource.colorSpace,
                    onSnapshotCompleted: done
                )
            } else if let frame = gpuHost.captureZeroCopyFrame(for: resource, seq: seq) {
                counters.incCPU()
                counters.recordCPU(frame)
                presenter.present(frame)
                if let frameDumper, let idx = frameDumper.shouldCaptureNow() {
                    frameDumper.enqueue(index: idx, seq: seq, mode: "cpu_fallback", resID: resource.resourceID, frame: frame)
                }
                done()
            } else {
                done()
            }
        }
        vm.onCursorUpdate = { update in
            counters.recordCursor(update)
            presenter.presentCursor(update)
            frameDumper?.recordCursor(update)
        }
        windowController.onInputPackets = { [weak vm] packets in
            vm?.sendInputPacketsAsync(packets)
        }
        windowController.metalView.onCommitText = { [weak vm] text in
            vm?.commitIMEText(text)
        }
        windowController.metalView.onDisplayResizeRequested = { [weak vm] newGeo in
            vm?.sendDisplayResize(newGeo)
        }

        let pasteboardSync = HostPasteboardSynchronizer { [weak vm] content in
            _ = vm?.sendClipboardContent(content)
        }
        pasteboardSync.start()
        let sysMonitorHub: HostSystemMonitorHub? = {
            guard cfg.enableSystemSync else { return nil }
            let hub = HostSystemMonitorHub(
                policy: HostSystemSyncPolicy(syncBattery: true, syncNetwork: true, syncTimezoneAndAppearance: true, syncLocation: false),
                useCoreLocation: false
            )
            hub.attach(to: vm, vmNetworkAllowed: vmOptions.enableNATNetwork)
            return hub
        }()
        vm.onGuestClipboardText = { text in
            Task { @MainActor in
                pasteboardSync.applyGuestText(text)
            }
        }
        vm.onHostClipboardRequested = {
            NSPasteboard.general.string(forType: .string)
        }
        vm.onGuestClipboardImage = { pngData in
            Task { @MainActor in
                pasteboardSync.applyGuestImagePNG(pngData)
            }
        }
        vm.onHostClipboardImageRequested = {
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    HostPasteboardSynchronizer.readPasteboardPNG(from: .general)
                }
            }
        }
        vm.onGuestClipboardHTML = { htmlPayload in
            Task { @MainActor in
                pasteboardSync.applyGuestHTML(htmlPayload)
            }
        }
        vm.onHostClipboardHTMLRequested = {
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    HostPasteboardSynchronizer.readPasteboardHTML(from: .general)
                }
            }
        }

        vm.onVMStopped = { reason in
            if case .stoppedWithError(let err) = reason {
                fputs("VM stopped with error: \(err)\n", stderr)
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    pasteboardSync.stop()
                    sysMonitorHub?.stop()
                    NSApplication.shared.terminate(nil)
                }
            }
        }

        windowController.onWindowWillClose = {
            pasteboardSync.stop()
            sysMonitorHub?.stop()
            DispatchQueue.global(qos: .userInitiated).async {
                vm.stopGracefully(graceSeconds: 3.0)
                DispatchQueue.main.async {
                    app.terminate(nil)
                }
            }
        }

        if !cfg.inputActions.isEmpty {
            let actions = cfg.inputActions
            let settleDelay = max(14.0, cfg.settleSeconds)
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + settleDelay) { [weak vm] in
                var attachedUSBDisks: [VZUSBMassStorageDevice] = []
                for action in actions {
                    guard let vm else { break }
                    switch action {
                    case .move(let x, let y, let delay):
                        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                        vm.sendInputPacketsAsync(InputEventBuilder.pointerMove(x: x, y: y))
                    case .mouseClick(let x, let y, let button, let delay):
                        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                        vm.sendInputPacketsAsync(InputEventBuilder.pointerButton(x: x, y: y, code: button, pressed: true))
                        Thread.sleep(forTimeInterval: 0.06)
                        vm.sendInputPacketsAsync(InputEventBuilder.pointerButton(x: x, y: y, code: button, pressed: false))
                    case .click(let x, let y, let delay):
                        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                        vm.sendInputPacketsAsync(InputEventBuilder.touchDown(x: x, y: y, trackingID: 1))
                        Thread.sleep(forTimeInterval: 0.06)
                        vm.sendInputPacketsAsync(InputEventBuilder.touchUp())
                    case .scroll(let dx, let dy, let delay):
                        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                        vm.sendInputPacketsAsync(InputEventBuilder.mouseScroll(deltaY: dy, deltaX: dx, hiResY: dy * 120, hiResX: dx * 120))
                    case .key(let code, let delay):
                        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                        vm.sendInputPacketsAsync(InputEventBuilder.key(linuxCode: code, pressed: true))
                        Thread.sleep(forTimeInterval: 0.04)
                        vm.sendInputPacketsAsync(InputEventBuilder.key(linuxCode: code, pressed: false))
                    case .text(let utf8, let delay):
                        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                        _ = vm.commitIMEText(utf8)
                    case .netToggle(let connected, let delay):
                        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                        _ = vm.setNetworkConnected(connected)
                        sysMonitorHub?.setVMNetworkAllowed(connected)
                    case .wait(let sec):
                        if sec > 0 { Thread.sleep(forTimeInterval: sec) }
                    case .capture(let outPath, let delay):
                        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                        let res = counters.captureComposited(vm: vm, to: outPath)
                        print("INLINE_FRAME_CAPTURED path=\(outPath) cursor=(\(res.cx),\(res.cy)) ok=\(res.ok ? "true" : "false")")
                        fflush(stdout)
                    case .attachUSBDisk(let imgPath, let readOnly, let delay):
                        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                        do {
                            let dev = try vm.attachUSBMassStorage(
                                imageURL: URL(fileURLWithPath: imgPath),
                                readOnly: readOnly
                            )
                            attachedUSBDisks.append(dev)
                            print("USB_DISK_ATTACHED path=\(imgPath) read_only=\(readOnly ? "true" : "false")")
                        } catch {
                            print("USB_DISK_ATTACH_FAILED path=\(imgPath) error=\(error.localizedDescription)")
                        }
                        fflush(stdout)
                    case .detachUSBDisk(let delay):
                        if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                        if let dev = attachedUSBDisks.popLast() {
                            do {
                                try vm.detachUSBMassStorage(dev)
                                print("USB_DISK_DETACHED")
                            } catch {
                                print("USB_DISK_DETACH_FAILED error=\(error.localizedDescription)")
                            }
                        } else {
                            print("USB_DISK_DETACH_FAILED error=no_attached_usb_disk")
                        }
                        fflush(stdout)
                    }
                }
                print("WINDOWED_INPUT_ACTIONS_DONE count=\(actions.count)")
                fflush(stdout)
            }
        }

        if cfg.timeoutExplicitlySet {
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + cfg.timeoutSec) {
                let (vsyncs, zc, cpu) = counters.snapshot()
                let tStats = vm.displayTransportStats
                let gpuStats = vm.virtioGPUHost?.stats
                let inStats = vm.inputSessionStats
                if let windowedProfiler {
                    let fp = windowedProfiler.snapshot()
                    var profDict = fp.toDictionary()
                    profDict["windowedDisplayLink"] = true
                    profDict["vsyncLeadMs"] = cfg.vsyncLeadMs
                    profDict["sysdConnectCount"] = tStats.sysdConnectCount
                    profDict["sysdMessagesSent"] = tStats.sysdMessagesSent
                    profDict["displayLinkVsyncTicks"] = vsyncs
                    profDict["zeroCopySubmits"] = zc
                    profDict["cpuSubmits"] = cpu
                    profDict["vsockShowCount"] = tStats.showCount
                    profDict["vsockDoneCount"] = tStats.doneCount
                    profDict["vsockVsyncCount"] = tStats.vsyncCount
                    profDict["vsockCursorCount"] = tStats.cursorUpdateCount
                    profDict["inputPacketsSent"] = tStats.inputPacketsSent
                    profDict["inputCoalescedMoves"] = inStats.coalescedMoves
                    profDict["inputBatchesWritten"] = inStats.batchesWritten
                    profDict["gpuQueueNotifications"] = gpuStats?.queueNotifications ?? 0
                    profDict["gpuCommandsProcessed"] = gpuStats?.commandsProcessed ?? 0
                    profDict["gpuSubmit3DCount"] = gpuStats?.submit3DCount ?? 0
                    profDict["gpuFencesCompleted"] = gpuStats?.fencesCompleted ?? 0
                    let kicks = max(UInt64(1), gpuStats?.queueNotifications ?? 0)
                    profDict["gpuCommandsPerKick"] = round((Double(gpuStats?.commandsProcessed ?? 0) / Double(kicks)) * 100.0) / 100.0
                    if let virglProf = virglBackend?.profileStats {
                        profDict["virgl"] = virglProf.toDictionary()
                    }
                    let videoStats = vm.videoDecoderStats
                    profDict["video"] = [
                        "profilingEnabled": videoStats.profilingEnabled,
                        "peakConcurrentSessions": videoStats.peakConcurrentSessions,
                        "directFramesDelivered": videoStats.directFramesDelivered,
                        "directBlitSampleCount": videoStats.directBlitSampleCount,
                        "directBlitP50Ms": videoStats.directBlitP50Ms,
                        "directBlitP95Ms": videoStats.directBlitP95Ms,
                        "directBlitP99Ms": videoStats.directBlitP99Ms,
                        "decodeSampleCount": videoStats.decodeSampleCount,
                        "decodeP50Ms": videoStats.decodeP50Ms,
                        "decodeP95Ms": videoStats.decodeP95Ms,
                        "decodeP99Ms": videoStats.decodeP99Ms,
                        "vsockSendSampleCount": videoStats.vsockSendSampleCount,
                        "vsockSendBytes": videoStats.vsockSendBytes,
                        "vsockSendP50Ms": videoStats.vsockSendP50Ms,
                        "vsockSendP95Ms": videoStats.vsockSendP95Ms,
                        "vsockSendP99Ms": videoStats.vsockSendP99Ms,
                    ]
                    if let data = try? JSONSerialization.data(withJSONObject: ["frameProfiler": profDict], options: [.prettyPrinted, .sortedKeys]),
                       let json = String(data: data, encoding: .utf8)
                    {
                        print("\n" + json)
                        fflush(stdout)
                    }
                }
                vm.stopGracefully(graceSeconds: 3.0)
                frameDumper?.finish()
                presenter.stopDisplayLink()
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        pasteboardSync.stop()
                        NSApplication.shared.terminate(nil)
                    }
                }
            }
        }

        windowController.showWindow(nil)
        app.activate(ignoringOtherApps: true)
        if let restorePath = cfg.restoreStatePath {
            try vm.restoreMachineState(from: URL(fileURLWithPath: restorePath))
            try vm.resume()
        } else {
            try vm.start()
        }
        app.run()
        exit(0)
    } catch {
        fputs("macmony-cli error: \(error.localizedDescription)\n", stderr)
        exit(1)
    }
}

let cfg = parseArgs()
guard let kernelPath = cfg.kernelPath else {
    fputs("Missing required --kernel argument\n", stderr)
    printUsage()
    exit(2)
}

var restoredMachineID: Data? = nil
var effectiveMAC = cfg.macAddress
if let restorePath = cfg.restoreStatePath {
    let sidecar = VMSavedStateMetadata.sidecarURL(for: URL(fileURLWithPath: restorePath))
    if let data = try? Data(contentsOf: sidecar),
       let meta = try? JSONDecoder().decode(VMSavedStateMetadata.self, from: data),
       let id = meta.makeMachineIdentifier()
    {
        restoredMachineID = id.dataRepresentation
        effectiveMAC = meta.macAddress
    }
}

var effectiveSideloadDirURL: URL? = cfg.enableSideload ? cfg.sideloadDirPath.map { URL(fileURLWithPath: $0) } : nil
if cfg.enableSideload && effectiveSideloadDirURL == nil && (cfg.installHapPath != nil || cfg.launchAbility != nil) {
    effectiveSideloadDirURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("macmony-sideload-\(ProcessInfo.processInfo.processIdentifier)")
}
var sideloadCoordinator: SideloadCoordinator? = nil
if cfg.enableSideload, let dirURL = effectiveSideloadDirURL {
    let coordinator = SideloadCoordinator(sideloadDirectory: dirURL)
    do {
        try coordinator.prepareTrustBeforeBoot()
    } catch {
        fputs("Failed to prepare sideload trust bundle in \(dirURL.path): \(error.localizedDescription)\n", stderr)
        exit(1)
    }
    sideloadCoordinator = coordinator
}

var effectiveCmdline = cfg.cmdline
if !effectiveCmdline.contains("macmony.display_size=") {
    effectiveCmdline += " macmony.display_size=\(cfg.width)x\(cfg.height)"
}
if !effectiveCmdline.contains("macmony.dpi=") {
    effectiveCmdline += " macmony.dpi=\(cfg.dpi)"
}
if cfg.sharedDirs.contains(where: { $0.tag == "shared" && $0.readOnly }),
   !effectiveCmdline.contains("macmony.shared_ro=")
{
    effectiveCmdline += " macmony.shared_ro=1"
}
if (cfg.hilogLogPath != nil || ProcessInfo.processInfo.environment["MACMONY_HILOG_SERIAL"] == "1"),
   !effectiveCmdline.contains("macmony.hilog_serial=")
{
    effectiveCmdline += " macmony.hilog_serial=1"
}
if !effectiveCmdline.contains("virtio_snd.pcm_buffer_ms=") {
    effectiveCmdline += " virtio_snd.pcm_buffer_ms=320"
}

let vmOptions = MacmonyVMOptions(
    kernelURL: URL(fileURLWithPath: kernelPath),
    initrdURL: cfg.initrdPath.map { URL(fileURLWithPath: $0) },
    commandLine: effectiveCmdline,
    cpuCount: cfg.cpus,
    memorySizeBytes: cfg.memoryMB * 1024 * 1024,
    sharedDirectories: cfg.sharedDirs,
    blockDevices: cfg.blockDevices,
    sideloadDirectoryURL: effectiveSideloadDirURL,
    enableNATNetwork: cfg.enableNATNetwork,
    attachDisconnectedNetworkDevice: cfg.attachDisconnectedNetworkDevice,
    macAddress: effectiveMAC,
    machineIdentifierData: restoredMachineID,
    enableAudio: cfg.enableAudio,
    enableMicrophone: cfg.enableMicrophone,
    enableCamera: cfg.enableCamera,
    useTestCamera: cfg.useTestCamera,
    enableClipboard: cfg.enableClipboard,
    enableVideoToolbox: cfg.enableVideoToolbox,
    enableSideload: cfg.enableSideload,
    enableSystemSync: cfg.enableSystemSync,
    enableCustomVirtioGPU: cfg.enableCustomVirtioGPU,
    customVirtioGPUSharedMemoryBytes: cfg.shmSizeMB * 1024 * 1024,
    displayVsockPort: cfg.displayPort,
    inputVsockPort: cfg.inputPort,
    clipboardVsockPort: cfg.clipboardPort,
    videoVsockPort: cfg.videoPort,
    sideloadVsockPort: cfg.sideloadPort,
    systemSyncVsockPort: cfg.sysdPort,
    cameraVsockPort: cfg.cameraPort
)

let geometry = DisplayGeometry(
    width: cfg.width,
    height: cfg.height,
    refreshHz: cfg.refreshHz,
    dpi: cfg.dpi
)

if cfg.headless {
    runHeadless(cfg: cfg, vmOptions: vmOptions, geometry: geometry, sideloadCoordinator: sideloadCoordinator)
} else {
    MainActor.assumeIsolated {
        runWindowed(cfg: cfg, vmOptions: vmOptions, geometry: geometry)
    }
}
