import Darwin
import Foundation
import MacmonyDisplay
import MacmonyVirgl
import Metal

/// Opt-in host virglrenderer Venus profiling snapshot (`MACMONY_FRAME_PROFILE=1`).
public struct VirglProfileStats: Sendable, Equatable {
    public let profilingEnabled: Bool
    public let submitCmdCount: UInt64
    public let submitCmdDwords: UInt64
    public let submitCmdTotalNs: UInt64
    public let submitCmdMaxNs: UInt64
    public let createFenceCount: UInt64
    public let exportTexCount: UInt64
    public let exportTexTotalNs: UInt64
    public let exportTexMaxNs: UInt64
    public let scanoutCacheHits: UInt64
    public let scanoutCacheMisses: UInt64
    public let metalHeapScanoutExports: UInt64
    public let nv12GpuBlitCount: UInt64
    public let nv12GpuBlitTotalNs: UInt64
    public let nv12GpuBlitMaxNs: UInt64

    public var submitCmdMeanMs: Double {
        guard submitCmdCount > 0 else { return 0 }
        return ((Double(submitCmdTotalNs) / Double(submitCmdCount)) / 1_000_000.0 * 100.0).rounded() / 100.0
    }

    public var submitCmdMaxMs: Double {
        ((Double(submitCmdMaxNs) / 1_000_000.0) * 100.0).rounded() / 100.0
    }

    public var exportTexMeanMs: Double {
        guard exportTexCount > 0 else { return 0 }
        return ((Double(exportTexTotalNs) / Double(exportTexCount)) / 1_000_000.0 * 100.0).rounded() / 100.0
    }

    public var exportTexMaxMs: Double {
        ((Double(exportTexMaxNs) / 1_000_000.0) * 100.0).rounded() / 100.0
    }

    public var nv12GpuBlitMeanMs: Double {
        guard nv12GpuBlitCount > 0 else { return 0 }
        return ((Double(nv12GpuBlitTotalNs) / Double(nv12GpuBlitCount)) / 1_000_000.0 * 100.0).rounded() / 100.0
    }

    public var nv12GpuBlitMaxMs: Double {
        ((Double(nv12GpuBlitMaxNs) / 1_000_000.0) * 100.0).rounded() / 100.0
    }

    public func toDictionary() -> [String: Any] {
        [
            "profilingEnabled": profilingEnabled,
            "submitCmdCount": submitCmdCount,
            "submitCmdDwords": submitCmdDwords,
            "submitCmdMeanMs": submitCmdMeanMs,
            "submitCmdMaxMs": submitCmdMaxMs,
            "createFenceCount": createFenceCount,
            "exportTexCount": exportTexCount,
            "exportTexMeanMs": exportTexMeanMs,
            "exportTexMaxMs": exportTexMaxMs,
            "scanoutCacheHits": scanoutCacheHits,
            "scanoutCacheMisses": scanoutCacheMisses,
            "metalHeapScanoutExports": metalHeapScanoutExports,
            "nv12GpuBlitCount": nv12GpuBlitCount,
            "nv12GpuBlitMeanMs": nv12GpuBlitMeanMs,
            "nv12GpuBlitMaxMs": nv12GpuBlitMaxMs,
        ]
    }
}

public enum VirglBackendError: Error, LocalizedError, Sendable {
    case initializationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .initializationFailed(let detail):
            return "Failed to initialize virglrenderer Venus backend: \(detail)"
        }
    }

    /// True when initialization failed while using KosmicKrisp, indicating that
    /// switching to the bundled MoltenVK fallback backend may recover.
    public var isKosmicKrispFailure: Bool {
        switch self {
        case .initializationFailed(let detail):
            return detail.localizedCaseInsensitiveContains("KosmicKrisp")
        }
    }

    /// Suggested alternative Vulkan backend identifier (`"moltenvk"`) when KosmicKrisp failed.
    public var suggestedFallbackBackend: String? {
        isKosmicKrispFailure ? "moltenvk" : nil
    }
}

/// Concrete `VirtioGPURendererBackend` backed by `MacmonyVirgl` (`virglrenderer` Venus -> KosmicKrisp / MoltenVK).
public final class VirglRendererBackend: VirtioGPURendererBackend, @unchecked Sendable {
    private let sinkLock = NSLock()
    private weak var fenceSink: VirtioGPUFenceSink?
    private let callbackBox: Unmanaged<VirglCallbackBox>
    private var destroyed = false

    public let backendName: String

    /// Initializes the global `virglrenderer` Venus context with the requested Vulkan backend (`kosmickrisp`, `moltenvk`, or `nil` for `MACMONY_VULKAN_BACKEND` / auto).
    public init(
        vulkanBackend: String? = nil,
        virglLibraryPath: String? = nil,
        enableValidation: Bool = false
    ) throws {
        let box = VirglCallbackBox()
        let unmanaged = Unmanaged.passRetained(box)
        self.callbackBox = unmanaged

        var cbs = macmony_virgl_callbacks_t(
            opaque: unmanaged.toOpaque(),
            write_fence: { opaque, fenceID in
                guard let opaque else { return }
                let b = Unmanaged<VirglCallbackBox>.fromOpaque(opaque).takeUnretainedValue()
                b.onFence?(fenceID)
            },
            write_context_fence: { opaque, ctxID, ringIdx, fenceID in
                guard let opaque else { return }
                let b = Unmanaged<VirglCallbackBox>.fromOpaque(opaque).takeUnretainedValue()
                b.onContextFence?(ctxID, UInt8(truncatingIfNeeded: ringIdx), fenceID)
            },
            log_message: { _, level, msg in
                guard let msg else { return }
                let text = String(cString: msg)
                if level >= 2 {
                    fputs("[MacmonyVirgl] \(text)\n", stderr)
                }
            }
        )

        let selectedBackend: macmony_vulkan_backend_t
        switch vulkanBackend?.lowercased() {
        case "kosmickrisp":
            selectedBackend = MACMONY_VULKAN_BACKEND_KOSMICKRISP
        case "moltenvk":
            selectedBackend = MACMONY_VULKAN_BACKEND_MOLTENVK
        default:
            selectedBackend = MACMONY_VULKAN_BACKEND_AUTO
        }

        let resolvedLibPath = virglLibraryPath ?? Self.discoverBundledVirglLibrary()
        let rc: Int32
        if let libPath = resolvedLibPath {
            rc = libPath.withCString { cPath in
                var opts = macmony_virgl_init_options_t(
                    backend: selectedBackend,
                    virgl_library_path: cPath,
                    enable_validation: enableValidation
                )
                return macmony_virgl_init(&cbs, &opts)
            }
        } else {
            var opts = macmony_virgl_init_options_t(
                backend: selectedBackend,
                virgl_library_path: nil,
                enable_validation: enableValidation
            )
            rc = macmony_virgl_init(&cbs, &opts)
        }

        guard rc == 0 else {
            let errCStr = macmony_virgl_last_error()
            let errText = errCStr != nil ? String(cString: errCStr!) : "rc=\(rc)"
            unmanaged.release()
            throw VirglBackendError.initializationFailed(errText)
        }

        switch macmony_virgl_active_backend() {
        case MACMONY_VULKAN_BACKEND_MOLTENVK:
            self.backendName = "moltenvk"
        default:
            self.backendName = "kosmickrisp"
        }

        box.onFence = { [weak self] fenceID in
            guard let self else { return }
            self.sinkLock.lock()
            let sink = self.fenceSink
            self.sinkLock.unlock()
            sink?.rendererDidCompleteFence(fenceID: fenceID)
        }
        box.onContextFence = { [weak self] ctxID, ringIdx, fenceID in
            guard let self else { return }
            self.sinkLock.lock()
            let sink = self.fenceSink
            self.sinkLock.unlock()
            sink?.rendererDidCompleteContextFence(ctxID: ctxID, ringIdx: ringIdx, fenceID: fenceID)
        }
    }

    deinit {
        shutdown()
    }

    public func shutdown() {
        sinkLock.lock()
        if destroyed {
            sinkLock.unlock()
            return
        }
        destroyed = true
        fenceSink = nil
        sinkLock.unlock()

        macmony_virgl_destroy()
        callbackBox.release()
    }

    public var capsetCount: UInt32 {
        macmony_virgl_get_num_capsets()
    }

    public var validationEnabled: Bool {
        macmony_virgl_validation_enabled()
    }

    public var validationErrorCount: UInt64 {
        macmony_virgl_validation_error_count()
    }

    public var scanoutCacheStats: (hits: UInt64, misses: UInt64) {
        var hits: UInt64 = 0
        var misses: UInt64 = 0
        macmony_virgl_scanout_cache_stats(&hits, &misses)
        return (hits, misses)
    }

    public func setProfilingEnabled(_ enabled: Bool) {
        macmony_virgl_set_profiling_enabled(enabled)
    }

    public func resetProfileStats() {
        macmony_virgl_reset_profile_stats()
    }

    public var profileStats: VirglProfileStats {
        var raw = macmony_virgl_profile_stats_t()
        macmony_virgl_get_profile_stats(&raw)
        return VirglProfileStats(
            profilingEnabled: raw.profiling_enabled,
            submitCmdCount: raw.submit_cmd_count,
            submitCmdDwords: raw.submit_cmd_dwords,
            submitCmdTotalNs: raw.submit_cmd_total_ns,
            submitCmdMaxNs: raw.submit_cmd_max_ns,
            createFenceCount: raw.create_fence_count,
            exportTexCount: raw.export_tex_count,
            exportTexTotalNs: raw.export_tex_total_ns,
            exportTexMaxNs: raw.export_tex_max_ns,
            scanoutCacheHits: raw.scanout_cache_hits,
            scanoutCacheMisses: raw.scanout_cache_misses,
            metalHeapScanoutExports: raw.metal_heap_scanout_exports,
            nv12GpuBlitCount: raw.nv12_gpu_blit_count,
            nv12GpuBlitTotalNs: raw.nv12_gpu_blit_total_ns,
            nv12GpuBlitMaxNs: raw.nv12_gpu_blit_max_ns
        )
    }

    public var pollFileDescriptor: Int32 {
        macmony_virgl_get_poll_fd()
    }

    public var usesAsyncFenceCallbacks: Bool {
        true
    }

    public func setFenceSink(_ sink: VirtioGPUFenceSink?) {
        sinkLock.lock()
        self.fenceSink = sink
        sinkLock.unlock()
    }

    public func poll() {
        macmony_virgl_poll()
    }

    public func reset() {
        macmony_virgl_reset()
    }

    public func capsetInfo(at index: UInt32) -> VirtioGPUCapsetInfo? {
        var capID: UInt32 = 0
        var maxVer: UInt32 = 0
        var maxSize: UInt32 = 0
        guard macmony_virgl_get_capset_info(index, &capID, &maxVer, &maxSize) == 0 else {
            return nil
        }
        return VirtioGPUCapsetInfo(capsetID: capID, maxVersion: maxVer, maxSize: maxSize)
    }

    public func fillCaps(capsetID: UInt32, version: UInt32, maxSize: Int) -> Data? {
        guard maxSize > 0 else { return Data() }
        var buf = Data(count: maxSize)
        let rc: Int32 = buf.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return -1 }
            return macmony_virgl_fill_caps(capsetID, version, base, UInt32(maxSize))
        }
        return rc == 0 ? buf : nil
    }

    public func createContext(ctxID: UInt32, contextInit: UInt32, name: String) -> Int32 {
        let utf8 = Array(name.utf8)
        return utf8.withUnsafeBufferPointer { buf in
            let ptr = buf.baseAddress.map { UnsafeRawPointer($0).assumingMemoryBound(to: CChar.self) }
            return macmony_virgl_context_create_with_flags(ctxID, contextInit, ptr, UInt32(utf8.count))
        }
    }

    public func destroyContext(ctxID: UInt32) {
        macmony_virgl_context_destroy(ctxID)
    }

    public func attachResource(ctxID: UInt32, resourceID: UInt32) {
        macmony_virgl_ctx_attach_resource(ctxID, resourceID)
    }

    public func detachResource(ctxID: UInt32, resourceID: UInt32) {
        macmony_virgl_ctx_detach_resource(ctxID, resourceID)
    }

    public func createResource2D(resourceID: UInt32, format: UInt32, width: UInt32, height: UInt32) -> Int32 {
        macmony_virgl_resource_create_2d(resourceID, format, width, height)
    }

    public func createResource3D(_ desc: VirtioGPUResource3DDesc) -> Int32 {
        var args = macmony_virgl_resource_create_args_t(
            handle: desc.resourceID,
            target: desc.target,
            format: desc.format,
            bind: desc.bind,
            width: desc.width,
            height: desc.height,
            depth: desc.depth,
            array_size: desc.arraySize,
            last_level: desc.lastLevel,
            nr_samples: desc.nrSamples,
            flags: desc.flags
        )
        return macmony_virgl_resource_create_3d(&args)
    }

    public func createResourceBlob(_ desc: VirtioGPUBlobCreateDesc, iovecs: [VirtioGPUHostIOVec]) -> Int32 {
        var cIovs = iovecs.map { iovec(iov_base: $0.base, iov_len: $0.length) }
        return cIovs.withUnsafeMutableBufferPointer { buf in
            var args = macmony_virgl_blob_args_t(
                res_id: desc.resourceID,
                ctx_id: desc.ctxID,
                blob_mem: desc.blobMem,
                blob_flags: desc.blobFlags,
                blob_id: desc.blobID,
                size: desc.size,
                iovecs: buf.count > 0 ? buf.baseAddress : nil,
                num_iovs: UInt32(buf.count)
            )
            return macmony_virgl_resource_create_blob(&args)
        }
    }

    public func unrefResource(resourceID: UInt32) {
        macmony_virgl_resource_unref(resourceID)
    }

    public func attachBacking(resourceID: UInt32, iovecs: [VirtioGPUHostIOVec]) -> Int32 {
        var cIovs = iovecs.map { iovec(iov_base: $0.base, iov_len: $0.length) }
        return cIovs.withUnsafeMutableBufferPointer { buf in
            macmony_virgl_resource_attach_iov(resourceID, buf.count > 0 ? buf.baseAddress : nil, UInt32(buf.count))
        }
    }

    public func detachBacking(resourceID: UInt32) {
        macmony_virgl_resource_detach_iov(resourceID)
    }

    public func mapResourceBlob(resourceID: UInt32) -> VirtioGPUMappedBlob? {
        var ptr: UnsafeMutableRawPointer?
        var size: UInt64 = 0
        var mapInfo: UInt32 = VirtioGPUWire.mapCacheCached
        guard macmony_virgl_resource_map(resourceID, &ptr, &size, &mapInfo) == 0,
              let mappedPtr = ptr
        else { return nil }
        return VirtioGPUMappedBlob(hostPointer: mappedPtr, size: size, mapInfo: mapInfo)
    }

    public func unmapResourceBlob(resourceID: UInt32) -> Int32 {
        macmony_virgl_resource_unmap(resourceID)
    }

    public func submit3D(ctxID: UInt32, commands: Data) -> Int32 {
        let ndw = UInt32(commands.count / 4)
        return commands.withUnsafeBytes { raw in
            macmony_virgl_submit_cmd(raw.baseAddress, ctxID, ndw)
        }
    }

    public func createFence(fenceID: UInt64, ctxID: UInt32, ringIdx: UInt8, hasRingIdx: Bool) -> Int32 {
        macmony_virgl_create_fence(fenceID, ctxID, UInt32(ringIdx), hasRingIdx)
    }

    public func transferToHost2D(resourceID: UInt32, rect: VirtioGPURect, offset: UInt64) -> Int32 {
        macmony_virgl_transfer_to_host_2d(resourceID, rect.x, rect.y, rect.width, rect.height, offset)
    }

    public func transferToHost3D(
        resourceID: UInt32,
        ctxID: UInt32,
        box: VirtioGPUBox,
        offset: UInt64,
        level: UInt32,
        stride: UInt32,
        layerStride: UInt32
    ) -> Int32 {
        var cBox = macmony_virgl_box_t(x: box.x, y: box.y, z: box.z, w: box.width, h: box.height, d: box.depth)
        return macmony_virgl_transfer_write_iov(resourceID, ctxID, level, stride, layerStride, &cBox, offset, nil, 0)
    }

    public func transferFromHost3D(
        resourceID: UInt32,
        ctxID: UInt32,
        box: VirtioGPUBox,
        offset: UInt64,
        level: UInt32,
        stride: UInt32,
        layerStride: UInt32
    ) -> Int32 {
        var cBox = macmony_virgl_box_t(x: box.x, y: box.y, z: box.z, w: box.width, h: box.height, d: box.depth)
        return macmony_virgl_transfer_read_iov(resourceID, ctxID, level, stride, layerStride, &cBox, offset, nil, 0)
    }

    public func setScanoutInfo(resourceID: UInt32, width: UInt32, height: UInt32, format: UInt32, stride: UInt32, offset: UInt32) {
        _ = macmony_virgl_set_scanout_info(resourceID, width, height, format, stride, offset)
    }

    public func exportScanoutFrame(resourceID: UInt32, rect: VirtioGPURect, seq: UInt64) -> DisplayFrame? {
        var width: UInt32 = 0
        var height: UInt32 = 0
        var stride: UInt32 = 0
        guard macmony_virgl_export_scanout_rgba(resourceID, nil, 0, &width, &height, &stride) == 0,
              width > 0, height > 0, stride >= width * 4
        else { return nil }

        let totalBytes = Int(stride) * Int(height)
        var pixels = Data(count: totalBytes)
        let rc: Int32 = pixels.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return -1 }
            return macmony_virgl_export_scanout_rgba(resourceID, base, totalBytes, &width, &height, &stride)
        }
        guard rc == 0 else { return nil }
        return DisplayFrame(
            seq: seq,
            width: Int(width),
            height: Int(height),
            stride: Int(stride),
            format: .rgba8888,
            pixels: pixels
        )
    }

    public func exportScanoutTexture(resourceID: UInt32, device: MTLDevice?) -> MTLTexture? {
        let devPtr = device.map { Unmanaged.passUnretained($0 as AnyObject).toOpaque() }
        guard let rawTex = macmony_virgl_export_scanout_mtl_texture(resourceID, devPtr) else {
            return nil
        }
        return Unmanaged<AnyObject>.fromOpaque(rawTex).takeRetainedValue() as? MTLTexture
    }

    public func blitNV12MetalTextures(
        yResourceID: UInt32,
        uvResourceID: UInt32,
        srcYTexture: UnsafeMutableRawPointer,
        srcUVTexture: UnsafeMutableRawPointer,
        width: UInt32,
        height: UInt32,
        is10Bit: Bool,
        swapUV: Bool = false
    ) -> Bool {
        macmony_virgl_blit_mtl_textures_to_nv12_resources_ex(
            yResourceID,
            uvResourceID,
            srcYTexture,
            srcUVTexture,
            width,
            height,
            is10Bit,
            swapUV
        ) == 0
    }

    public func blitNV12MetalTexturesAsync(
        yResourceID: UInt32,
        uvResourceID: UInt32,
        srcYTexture: UnsafeMutableRawPointer,
        srcUVTexture: UnsafeMutableRawPointer,
        width: UInt32,
        height: UInt32,
        is10Bit: Bool,
        swapUV: Bool = false,
        completion: @escaping @Sendable (Bool) -> Void
    ) -> Bool {
        let box = VirglBlitCompletionBox(completion)
        let unmanaged = Unmanaged.passRetained(box)
        let rc = macmony_virgl_blit_mtl_textures_to_nv12_resources_async(
            yResourceID,
            uvResourceID,
            srcYTexture,
            srcUVTexture,
            width,
            height,
            is10Bit,
            swapUV,
            { userData, status in
                guard let userData else { return }
                let b = Unmanaged<VirglBlitCompletionBox>.fromOpaque(userData).takeRetainedValue()
                b.fn(status == 0)
            },
            unmanaged.toOpaque()
        )
        if rc != 0 {
            unmanaged.release()
            return false
        }
        return true
    }

    private static func discoverBundledVirglLibrary() -> String? {
        let env = ProcessInfo.processInfo.environment
        let fm = FileManager.default
        if let envPath = env["MACMONY_VIRGL_LIB"],
           !envPath.isEmpty,
           fm.fileExists(atPath: envPath)
        {
            return envPath
        }
        if let envPrefix = env["MACMONY_VIRGL_PREFIX"], !envPrefix.isEmpty {
            let prefixCandidate = URL(fileURLWithPath: envPrefix)
                .appendingPathComponent("lib/libvirglrenderer.1.dylib")
                .path
            if fm.fileExists(atPath: prefixCandidate) {
                return prefixCandidate
            }
        }
        if let frameworksURL = Bundle.main.privateFrameworksURL {
            let bundled = frameworksURL.appendingPathComponent("libvirglrenderer.1.dylib").path
            if fm.fileExists(atPath: bundled) {
                return bundled
            }
        }
        if let execURL = Bundle.main.executableURL?.resolvingSymlinksInPath() {
            let siblingFrameworks = execURL
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Frameworks/libvirglrenderer.1.dylib")
                .path
            if fm.fileExists(atPath: siblingFrameworks) {
                return siblingFrameworks
            }
        }
        let anchors: [URL] = [
            URL(fileURLWithPath: CommandLine.arguments.first ?? "").standardizedFileURL,
            URL(fileURLWithPath: CommandLine.arguments.first ?? "").resolvingSymlinksInPath(),
            Bundle(for: VirglRendererBackend.self).bundleURL.resolvingSymlinksInPath(),
            URL(fileURLWithPath: fm.currentDirectoryPath),
        ]
        let relativeCandidates = [
            "vendor/virglrenderer/lib/libvirglrenderer.1.dylib",
            ".build/vendor/virglrenderer/lib/libvirglrenderer.1.dylib",
            "macos/.build/vendor/virglrenderer/lib/libvirglrenderer.1.dylib",
        ]
        for anchor in anchors {
            var dir = anchor.hasDirectoryPath ? anchor : anchor.deletingLastPathComponent()
            for _ in 0..<8 {
                for rel in relativeCandidates {
                    let candidate = dir.appendingPathComponent(rel).path
                    if fm.fileExists(atPath: candidate) {
                        return candidate
                    }
                }
                let parent = dir.deletingLastPathComponent()
                if parent.path == dir.path { break }
                dir = parent
            }
        }
        return nil
    }
}

private final class VirglCallbackBox: @unchecked Sendable {
    var onFence: (@Sendable (UInt64) -> Void)?
    var onContextFence: (@Sendable (UInt32, UInt8, UInt64) -> Void)?
}

private final class VirglBlitCompletionBox: @unchecked Sendable {
    let fn: @Sendable (Bool) -> Void
    init(_ fn: @escaping @Sendable (Bool) -> Void) {
        self.fn = fn
    }
}
