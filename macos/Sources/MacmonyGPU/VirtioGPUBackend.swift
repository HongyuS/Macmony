import Foundation
import MacmonyDisplay
import Metal

/// Descriptor for a `RESOURCE_CREATE_3D` call.
public struct VirtioGPUResource3DDesc: Sendable, Equatable {
    public var resourceID: UInt32
    public var target: UInt32
    public var format: UInt32
    public var bind: UInt32
    public var width: UInt32
    public var height: UInt32
    public var depth: UInt32
    public var arraySize: UInt32
    public var lastLevel: UInt32
    public var nrSamples: UInt32
    public var flags: UInt32

    public init(
        resourceID: UInt32,
        target: UInt32,
        format: UInt32,
        bind: UInt32,
        width: UInt32,
        height: UInt32,
        depth: UInt32,
        arraySize: UInt32,
        lastLevel: UInt32,
        nrSamples: UInt32,
        flags: UInt32
    ) {
        self.resourceID = resourceID
        self.target = target
        self.format = format
        self.bind = bind
        self.width = width
        self.height = height
        self.depth = depth
        self.arraySize = arraySize
        self.lastLevel = lastLevel
        self.nrSamples = nrSamples
        self.flags = flags
    }
}

/// Descriptor for a `RESOURCE_CREATE_BLOB` call.
public struct VirtioGPUBlobCreateDesc: Sendable {
    public var resourceID: UInt32
    public var ctxID: UInt32
    public var blobMem: UInt32
    public var blobFlags: UInt32
    public var blobID: UInt64
    public var size: UInt64

    public init(
        resourceID: UInt32,
        ctxID: UInt32,
        blobMem: UInt32,
        blobFlags: UInt32,
        blobID: UInt64,
        size: UInt64
    ) {
        self.resourceID = resourceID
        self.ctxID = ctxID
        self.blobMem = blobMem
        self.blobFlags = blobFlags
        self.blobID = blobID
        self.size = size
    }
}

/// Capset descriptor returned by `GET_CAPSET_INFO`.
public struct VirtioGPUCapsetInfo: Sendable, Equatable {
    public var capsetID: UInt32
    public var maxVersion: UInt32
    public var maxSize: UInt32

    public init(capsetID: UInt32, maxVersion: UInt32, maxSize: UInt32) {
        self.capsetID = capsetID
        self.maxVersion = maxVersion
        self.maxSize = maxSize
    }
}

/// Host memory mapping returned by `resourceMap(resourceID:)` for `VZVirtioSharedMemoryRegion.mapMemory`.
public struct VirtioGPUMappedBlob: @unchecked Sendable {
    public var hostPointer: UnsafeMutableRawPointer
    public var size: UInt64
    public var mapInfo: UInt32

    public init(hostPointer: UnsafeMutableRawPointer, size: UInt64, mapInfo: UInt32 = VirtioGPUWire.mapCacheCached) {
        self.hostPointer = hostPointer
        self.size = size
        self.mapInfo = mapInfo
    }
}

/// Host scatter-gather slice backed by a retained `VZGuestMemoryMapping`.
public struct VirtioGPUHostIOVec: @unchecked Sendable {
    public var base: UnsafeMutableRawPointer
    public var length: Int

    public init(base: UnsafeMutableRawPointer, length: Int) {
        self.base = base
        self.length = length
    }
}

/// Fence completion sink invoked by the renderer backend (on any thread; dispatched onto `deviceQueue` by `VirtioGPUDevice`).
public protocol VirtioGPUFenceSink: AnyObject, Sendable {
    func rendererDidCompleteFence(fenceID: UInt64)
    func rendererDidCompleteContextFence(ctxID: UInt32, ringIdx: UInt8, fenceID: UInt64)
}

/// Renderer backend abstraction consumed by `VirtioGPUDevice` (implemented by `MacmonyVirgl` or unit-test mocks).
public protocol VirtioGPURendererBackend: AnyObject, Sendable {
    /// Human-readable backend identifier (e.g. `"kosmickrisp"` or `"moltenvk"`).
    var backendName: String { get }
    /// Number of advertised capsets for `virtio_gpu_config.num_capsets`.
    var capsetCount: UInt32 { get }
    /// Optional poll file descriptor monitored with `DispatchSourceRead` on `deviceQueue` (`-1` if unused).
    var pollFileDescriptor: Int32 { get }
    /// `true` when fences are retired asynchronously via callbacks and periodic `poll()` is unnecessary.
    var usesAsyncFenceCallbacks: Bool { get }

    func setFenceSink(_ sink: VirtioGPUFenceSink?)
    func poll()
    func reset()

    func capsetInfo(at index: UInt32) -> VirtioGPUCapsetInfo?
    func fillCaps(capsetID: UInt32, version: UInt32, maxSize: Int) -> Data?

    func createContext(ctxID: UInt32, contextInit: UInt32, name: String) -> Int32
    func destroyContext(ctxID: UInt32)
    func attachResource(ctxID: UInt32, resourceID: UInt32)
    func detachResource(ctxID: UInt32, resourceID: UInt32)

    func createResource2D(resourceID: UInt32, format: UInt32, width: UInt32, height: UInt32) -> Int32
    func createResource3D(_ desc: VirtioGPUResource3DDesc) -> Int32
    func createResourceBlob(_ desc: VirtioGPUBlobCreateDesc, iovecs: [VirtioGPUHostIOVec]) -> Int32
    func unrefResource(resourceID: UInt32)
    func attachBacking(resourceID: UInt32, iovecs: [VirtioGPUHostIOVec]) -> Int32
    func detachBacking(resourceID: UInt32)

    func mapResourceBlob(resourceID: UInt32) -> VirtioGPUMappedBlob?
    func unmapResourceBlob(resourceID: UInt32) -> Int32

    func submit3D(ctxID: UInt32, commands: Data) -> Int32
    func createFence(fenceID: UInt64, ctxID: UInt32, ringIdx: UInt8, hasRingIdx: Bool) -> Int32

    func transferToHost2D(resourceID: UInt32, rect: VirtioGPURect, offset: UInt64) -> Int32
    func transferToHost3D(
        resourceID: UInt32,
        ctxID: UInt32,
        box: VirtioGPUBox,
        offset: UInt64,
        level: UInt32,
        stride: UInt32,
        layerStride: UInt32
    ) -> Int32
    func transferFromHost3D(
        resourceID: UInt32,
        ctxID: UInt32,
        box: VirtioGPUBox,
        offset: UInt64,
        level: UInt32,
        stride: UInt32,
        layerStride: UInt32
    ) -> Int32

    /// Records scanout geometry and format metadata for `SET_SCANOUT` / `SET_SCANOUT_BLOB`.
    func setScanoutInfo(resourceID: UInt32, width: UInt32, height: UInt32, format: UInt32, stride: UInt32, offset: UInt32)

    /// Exports the current scanout resource as a `DisplayFrame` for presentation or headless PNG capture.
    func exportScanoutFrame(resourceID: UInt32, rect: VirtioGPURect, seq: UInt64) -> DisplayFrame?

    /// Exports a zero-copy `MTLTexture` for Metal window presentation when supported.
    func exportScanoutTexture(resourceID: UInt32, device: MTLDevice?) -> MTLTexture?

    /// Performs a GPU-to-GPU blit from two unretained Metal textures (Y + interleaved UV) directly
    /// into two exported `MTLHeap`-backed Venus resources (`yResourceID`, `uvResourceID`).
    /// When `swapUV` is `true`, swaps U/V chroma order on GPU for NV21 / YCRCB_P010 targets.
    func blitNV12MetalTextures(
        yResourceID: UInt32,
        uvResourceID: UInt32,
        srcYTexture: UnsafeMutableRawPointer,
        srcUVTexture: UnsafeMutableRawPointer,
        width: UInt32,
        height: UInt32,
        is10Bit: Bool,
        swapUV: Bool
    ) -> Bool

    /// Asynchronous variant of `blitNV12MetalTextures` that commits the Metal blit without
    /// waiting for GPU completion and invokes `completion(succeeded)` from Metal's completion handler.
    func blitNV12MetalTexturesAsync(
        yResourceID: UInt32,
        uvResourceID: UInt32,
        srcYTexture: UnsafeMutableRawPointer,
        srcUVTexture: UnsafeMutableRawPointer,
        width: UInt32,
        height: UInt32,
        is10Bit: Bool,
        swapUV: Bool,
        completion: @escaping @Sendable (Bool) -> Void
    ) -> Bool
}

public extension VirtioGPURendererBackend {
    var usesAsyncFenceCallbacks: Bool { false }
    func setScanoutInfo(resourceID: UInt32, width: UInt32, height: UInt32, format: UInt32, stride: UInt32, offset: UInt32) {}
    func exportScanoutTexture(resourceID: UInt32, device: MTLDevice?) -> MTLTexture? { nil }
    func blitNV12MetalTextures(
        yResourceID: UInt32,
        uvResourceID: UInt32,
        srcYTexture: UnsafeMutableRawPointer,
        srcUVTexture: UnsafeMutableRawPointer,
        width: UInt32,
        height: UInt32,
        is10Bit: Bool,
        swapUV: Bool
    ) -> Bool { false }
    func blitNV12MetalTexturesAsync(
        yResourceID: UInt32,
        uvResourceID: UInt32,
        srcYTexture: UnsafeMutableRawPointer,
        srcUVTexture: UnsafeMutableRawPointer,
        width: UInt32,
        height: UInt32,
        is10Bit: Bool,
        swapUV: Bool,
        completion: @escaping @Sendable (Bool) -> Void
    ) -> Bool { false }
}

/// Runtime telemetry counters for Virtio-GPU command processing and scanout presentation.
public struct VirtioGPUStats: Sendable, Equatable {
    public var queueNotifications: UInt64 = 0
    public var commandsProcessed: UInt64 = 0
    public var submit3DCount: UInt64 = 0
    public var blobsCreated: UInt64 = 0
    public var blobsMapped: UInt64 = 0
    public var blobsUnmapped: UInt64 = 0
    public var fencesCreated: UInt64 = 0
    public var fencesCompleted: UInt64 = 0
    public var scanoutFlushes: UInt64 = 0
    public var errorsReturned: UInt64 = 0

    public init() {}
}
