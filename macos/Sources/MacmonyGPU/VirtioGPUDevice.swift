import Darwin
import Foundation
import MacmonyDisplay
import Metal
import Virtualization

/// Abstracts a Virtio descriptor chain element so command processing can be unit-tested without a live VM.
public protocol VirtioGPUQueueElementTransport: AnyObject, Sendable {
    var readBuffersAvailableByteCount: Int { get }
    var writeBuffersAvailableByteCount: Int { get }
    func readExact(_ count: Int) throws -> Data
    func writeAll(_ data: Data) throws
    func complete()
}

/// Abstracts `VZVirtioSharedMemoryRegion` map/unmap operations for live VMs and unit tests.
public protocol VirtioGPUSharedMemoryTransport: AnyObject, Sendable {
    var size: UInt64 { get }
    func mapMemory(_ pointer: UnsafeMutableRawPointer, atOffset offset: UInt64, size: UInt64, completion: @escaping @Sendable (Error?) -> Void)
    func unmapMemory(atOffset offset: UInt64, size: UInt64, completion: @escaping @Sendable (Error?) -> Void)
}

/// Abstracts guest physical address translation (`VZCustomVirtioDevice.guestMemoryMapping`).
public protocol VirtioGPUGuestMemoryResolver: AnyObject {
    func resolveGuestMemory(physicalAddress: UInt64, length: Int) -> (pointer: UnsafeMutableRawPointer, retention: AnyObject)?
}

/// Concrete wrapper around `VZVirtioQueueElement`.
public final class VZVirtioQueueElementAdapter: VirtioGPUQueueElementTransport, @unchecked Sendable {
    private let element: VZVirtioQueueElement
    private var returned = false

    public init(_ element: VZVirtioQueueElement) {
        self.element = element
    }

    public var readBuffersAvailableByteCount: Int {
        Int(element.readBuffersAvailableByteCount)
    }

    public var writeBuffersAvailableByteCount: Int {
        Int(element.writeBuffersAvailableByteCount)
    }

    public func readExact(_ count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        var out = Data(count: count)
        try out.withUnsafeMutableBytes { raw in
            guard let base = raw.baseAddress else { return }
            try element.readBytes(intoBuffer: base, exactLength: count)
        }
        return out
    }

    public func writeAll(_ data: Data) throws {
        try element.write(data)
    }

    public func complete() {
        guard !returned else { return }
        returned = true
        element.returnToQueue()
    }
}

/// Concrete wrapper around `VZVirtioSharedMemoryRegion`.
public final class VZVirtioSharedMemoryAdapter: VirtioGPUSharedMemoryTransport, @unchecked Sendable {
    private let region: VZVirtioSharedMemoryRegion

    public init(_ region: VZVirtioSharedMemoryRegion) {
        self.region = region
    }

    public var size: UInt64 { region.size }

    public func mapMemory(_ pointer: UnsafeMutableRawPointer, atOffset offset: UInt64, size: UInt64, completion: @escaping @Sendable (Error?) -> Void) {
        region.mapMemory(pointer, atOffset: offset, size: size, completionHandler: completion)
    }

    public func unmapMemory(atOffset offset: UInt64, size: UInt64, completion: @escaping @Sendable (Error?) -> Void) {
        region.unmapMemory(atOffset: offset, size: size, completionHandler: completion)
    }
}

/// Concrete guest physical address resolver backed by `VZCustomVirtioDevice`.
public final class VZGuestMemoryResolverAdapter: VirtioGPUGuestMemoryResolver {
    private weak var device: VZCustomVirtioDevice?

    public init(_ device: VZCustomVirtioDevice) {
        self.device = device
    }

    public func resolveGuestMemory(physicalAddress: UInt64, length: Int) -> (pointer: UnsafeMutableRawPointer, retention: AnyObject)? {
        guard let dev = device,
              let mapping = dev.guestMemoryMapping(atPhysicalAddress: physicalAddress, length: length)
        else { return nil }
        return (mapping.mutableBytes, mapping)
    }
}

private struct FenceRingKey: Hashable {
    let ctxID: UInt32
    let ringIdx: UInt8
    let hasRingIdx: Bool
}

private struct PendingFenceCommand {
    let fenceID: UInt64
    let createdAtNs: UInt64
    let responseData: Data
    let element: VirtioGPUQueueElementTransport
}

private struct ActiveBlobMapping {
    let offset: UInt64
    let alignedSize: UInt64
}

private struct ScanoutState {
    var resourceID: UInt32 = 0
    var rect: VirtioGPURect = VirtioGPURect()
}

/// Core Virtio-GPU 3D/Venus command processor. All mutable state is strictly serialized on `deviceQueue`.
public final class VirtioGPUCommandProcessor: VirtioGPUFenceSink, @unchecked Sendable {
    public let deviceQueue: DispatchQueue
    public let backend: VirtioGPURendererBackend
    public let displayGeometry: DisplayGeometry

    public var sharedMemory: VirtioGPUSharedMemoryTransport?
    public var guestMemoryResolver: VirtioGPUGuestMemoryResolver?
    public var onScanoutFrame: (@Sendable (DisplayFrame) -> Void)?
    public var onScanoutTexture: (@Sendable (MTLTexture) -> Void)?
    public var metalDevice: MTLDevice?
    public var frameProfiler: FrameProfiler?

    private let statsLock = NSLock()
    private var _stats = VirtioGPUStats()

    // Owned strictly on `deviceQueue`:
    private var pendingQueueElements: [VirtioGPUQueueElementTransport] = []
    private var asyncShmInFlight = false
    private var resourceBackings: [UInt32: [AnyObject]] = [:]
    private var activeBlobMappings: [UInt32: ActiveBlobMapping] = [:]
    private var pendingFences: [FenceRingKey: [PendingFenceCommand]] = [:]
    private var scanouts: [UInt32: ScanoutState] = [:]
    private var frameSeq: UInt64 = 0
    private var pollSource: DispatchSourceRead?
    private var fallbackPollTimer: DispatchSourceTimer?
    private let hostPageSize: UInt64 = UInt64(sysconf(_SC_PAGESIZE))

    public init(
        deviceQueue: DispatchQueue,
        backend: VirtioGPURendererBackend,
        displayGeometry: DisplayGeometry = DisplayGeometry()
    ) {
        self.deviceQueue = deviceQueue
        self.backend = backend
        self.displayGeometry = displayGeometry
        backend.setFenceSink(self)
    }

    deinit {
        stopPollSources()
        backend.setFenceSink(nil)
    }

    public var stats: VirtioGPUStats {
        statsLock.lock(); defer { statsLock.unlock() }
        return _stats
    }

    private func mutateStats(_ body: (inout VirtioGPUStats) -> Void) {
        statsLock.lock()
        body(&_stats)
        statsLock.unlock()
    }

    /// Starts monitoring the backend's poll file descriptor on `deviceQueue`.
    public func startPolling() {
        stopPollSources()
        let fd = backend.pollFileDescriptor
        if fd >= 0 {
            let src = DispatchSource.makeReadSource(fileDescriptor: fd, queue: deviceQueue)
            src.setEventHandler { [weak self] in
                self?.backend.poll()
            }
            pollSource = src
            src.resume()
        } else if !backend.usesAsyncFenceCallbacks {
            let timer = DispatchSource.makeTimerSource(queue: deviceQueue)
            timer.schedule(deadline: .now() + .milliseconds(4), repeating: .milliseconds(4))
            timer.setEventHandler { [weak self] in
                guard let self, !self.pendingFences.isEmpty else { return }
                self.backend.poll()
            }
            fallbackPollTimer = timer
            timer.resume()
        }
    }

    public func stopPollSources() {
        pollSource?.cancel()
        pollSource = nil
        fallbackPollTimer?.cancel()
        fallbackPollTimer = nil
    }

    /// Resets all active guest mappings, pending fences, and backend state (called on device reset/stop).
    public func reset() {
        stopPollSources()
        for (_, list) in pendingFences {
            for pending in list {
                completeElement(pending.element, response: pending.responseData)
            }
        }
        pendingFences.removeAll()
        pendingQueueElements.removeAll()
        asyncShmInFlight = false
        activeBlobMappings.removeAll()
        scanouts.removeAll()
        backend.reset()
        resourceBackings.removeAll()
    }

    public func recordQueueNotification() {
        mutateStats { $0.queueNotifications += 1 }
    }

    /// Enqueues a newly popped `controlq` element and drains sequentially while respecting async SHM ordering.
    public func enqueueControlElement(_ element: VirtioGPUQueueElementTransport) {
        pendingQueueElements.append(element)
        drainPendingElements()
    }

    /// Immediately processes a `cursorq` element.
    public func processCursorElement(_ element: VirtioGPUQueueElementTransport) {
        guard let hdrData = try? element.readExact(VirtioGPUWire.ctrlHeaderSize),
              let hdr = VirtioGPUCtrlHeader.decode(from: hdrData)
        else {
            element.complete()
            return
        }
        // Cursor commands do not require response data when write buffer is empty.
        if element.writeBuffersAvailableByteCount >= VirtioGPUWire.ctrlHeaderSize {
            let resp = hdr.makeResponse(type: .respOkNoData).encode()
            try? element.writeAll(resp)
        }
        element.complete()
    }

    private func drainPendingElements() {
        while !asyncShmInFlight, !pendingQueueElements.isEmpty {
            let element = pendingQueueElements.removeFirst()
            processControlElement(element)
        }
    }

    private func processControlElement(_ element: VirtioGPUQueueElementTransport) {
        guard let hdrData = try? element.readExact(VirtioGPUWire.ctrlHeaderSize),
              let hdr = VirtioGPUCtrlHeader.decode(from: hdrData)
        else {
            element.complete()
            return
        }

        mutateStats { $0.commandsProcessed += 1 }

        guard let cmdType = VirtioGPUCtrlType(rawValue: hdr.type) else {
            finishCommand(hdr: hdr, element: element, response: makeErrorResponse(hdr: hdr, type: .respErrUnspec))
            return
        }

        switch cmdType {
        case .cmdGetDisplayInfo:
            finishCommand(hdr: hdr, element: element, response: handleGetDisplayInfo(hdr: hdr))

        case .cmdGetEDID:
            finishCommand(hdr: hdr, element: element, response: handleGetEDID(hdr: hdr, element: element))

        case .cmdGetCapsetInfo:
            finishCommand(hdr: hdr, element: element, response: handleGetCapsetInfo(hdr: hdr, element: element))

        case .cmdGetCapset:
            finishCommand(hdr: hdr, element: element, response: handleGetCapset(hdr: hdr, element: element))

        case .cmdResourceCreate2D:
            finishCommand(hdr: hdr, element: element, response: handleResourceCreate2D(hdr: hdr, element: element))

        case .cmdResourceCreate3D:
            finishCommand(hdr: hdr, element: element, response: handleResourceCreate3D(hdr: hdr, element: element))

        case .cmdResourceCreateBlob:
            finishCommand(hdr: hdr, element: element, response: handleResourceCreateBlob(hdr: hdr, element: element))

        case .cmdResourceUnref:
            finishCommand(hdr: hdr, element: element, response: handleResourceUnref(hdr: hdr, element: element))

        case .cmdResourceAttachBacking:
            finishCommand(hdr: hdr, element: element, response: handleResourceAttachBacking(hdr: hdr, element: element))

        case .cmdResourceDetachBacking:
            finishCommand(hdr: hdr, element: element, response: handleResourceDetachBacking(hdr: hdr, element: element))

        case .cmdResourceMapBlob:
            handleResourceMapBlob(hdr: hdr, element: element)

        case .cmdResourceUnmapBlob:
            handleResourceUnmapBlob(hdr: hdr, element: element)

        case .cmdCtxCreate:
            finishCommand(hdr: hdr, element: element, response: handleCtxCreate(hdr: hdr, element: element))

        case .cmdCtxDestroy:
            backend.destroyContext(ctxID: hdr.ctxID)
            finishCommand(hdr: hdr, element: element, response: hdr.makeResponse(type: .respOkNoData).encode())

        case .cmdCtxAttachResource:
            finishCommand(hdr: hdr, element: element, response: handleCtxAttachDetach(hdr: hdr, element: element, attach: true))

        case .cmdCtxDetachResource:
            finishCommand(hdr: hdr, element: element, response: handleCtxAttachDetach(hdr: hdr, element: element, attach: false))

        case .cmdSubmit3D:
            finishCommand(hdr: hdr, element: element, response: handleSubmit3D(hdr: hdr, element: element))

        case .cmdTransferToHost2D:
            finishCommand(hdr: hdr, element: element, response: handleTransferToHost2D(hdr: hdr, element: element))

        case .cmdTransferToHost3D:
            finishCommand(hdr: hdr, element: element, response: handleTransfer3D(hdr: hdr, element: element, toHost: true))

        case .cmdTransferFromHost3D:
            finishCommand(hdr: hdr, element: element, response: handleTransfer3D(hdr: hdr, element: element, toHost: false))

        case .cmdSetScanout:
            finishCommand(hdr: hdr, element: element, response: handleSetScanout(hdr: hdr, element: element))

        case .cmdSetScanoutBlob:
            finishCommand(hdr: hdr, element: element, response: handleSetScanoutBlob(hdr: hdr, element: element))

        case .cmdResourceFlush:
            finishCommand(hdr: hdr, element: element, response: handleResourceFlush(hdr: hdr, element: element))

        case .cmdResourceAssignUUID:
            finishCommand(hdr: hdr, element: element, response: handleAssignUUID(hdr: hdr, element: element))

        default:
            finishCommand(hdr: hdr, element: element, response: makeErrorResponse(hdr: hdr, type: .respErrUnspec))
        }
    }

    // MARK: - Command Handlers

    private func handleGetDisplayInfo(hdr: VirtioGPUCtrlHeader) -> Data {
        var out = hdr.makeResponse(type: .respOkDisplayInfo).encode()
        out.reserveCapacity(VirtioGPUWire.ctrlHeaderSize + VirtioGPUWire.maxScanouts * 24)
        for idx in 0..<VirtioGPUWire.maxScanouts {
            if idx == 0 {
                let rect = VirtioGPURect(x: 0, y: 0, width: displayGeometry.width, height: displayGeometry.height)
                out.append(rect.encode())
                out.appendLE(UInt32(1)) // enabled
                out.appendLE(UInt32(0)) // flags
            } else {
                out.append(contentsOf: repeatElement(UInt8(0), count: 24))
            }
        }
        return out
    }

    private func handleGetEDID(hdr: VirtioGPUCtrlHeader, element: VirtioGPUQueueElementTransport) -> Data {
        guard let body = try? element.readExact(8) else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter)
        }
        let scanout = body.readLEUInt32(at: 0)
        guard scanout == 0 else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidScanoutID)
        }
        let edid = VirtioGPUEDIDBuilder.buildEDID128(
            width: displayGeometry.width,
            height: displayGeometry.height,
            refreshHz: displayGeometry.refreshHz
        )
        var out = hdr.makeResponse(type: .respOkEDID).encode()
        out.appendLE(UInt32(edid.count))
        out.appendLE(UInt32(0))
        out.append(edid)
        if edid.count < 1024 {
            out.append(contentsOf: repeatElement(UInt8(0), count: 1024 - edid.count))
        }
        return out
    }

    private func handleGetCapsetInfo(hdr: VirtioGPUCtrlHeader, element: VirtioGPUQueueElementTransport) -> Data {
        guard let body = try? element.readExact(8) else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter)
        }
        let index = body.readLEUInt32(at: 0)
        guard let info = backend.capsetInfo(at: index) else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter)
        }
        var out = hdr.makeResponse(type: .respOkCapsetInfo).encode()
        out.appendLE(info.capsetID)
        out.appendLE(info.maxVersion)
        out.appendLE(info.maxSize)
        out.appendLE(UInt32(0))
        return out
    }

    private func handleGetCapset(hdr: VirtioGPUCtrlHeader, element: VirtioGPUQueueElementTransport) -> Data {
        guard let body = try? element.readExact(8) else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter)
        }
        let capsetID = body.readLEUInt32(at: 0)
        let capsetVersion = body.readLEUInt32(at: 4)
        let maxPayload = max(0, element.writeBuffersAvailableByteCount - VirtioGPUWire.ctrlHeaderSize)
        guard let caps = backend.fillCaps(capsetID: capsetID, version: capsetVersion, maxSize: maxPayload) else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter)
        }
        var out = hdr.makeResponse(type: .respOkCapset).encode()
        out.append(caps)
        return out
    }

    private func handleResourceCreate2D(hdr: VirtioGPUCtrlHeader, element: VirtioGPUQueueElementTransport) -> Data {
        guard let body = try? element.readExact(16) else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter)
        }
        let resID = body.readLEUInt32(at: 0)
        let format = body.readLEUInt32(at: 4)
        let width = body.readLEUInt32(at: 8)
        let height = body.readLEUInt32(at: 12)
        guard resID != 0, width > 0, height > 0 else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter)
        }
        let rc = backend.createResource2D(resourceID: resID, format: format, width: width, height: height)
        return rc == 0 ? hdr.makeResponse(type: .respOkNoData).encode() : makeErrorResponse(hdr: hdr, type: .respErrUnspec)
    }

    private func handleResourceCreate3D(hdr: VirtioGPUCtrlHeader, element: VirtioGPUQueueElementTransport) -> Data {
        guard let body = try? element.readExact(48) else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter)
        }
        let desc = VirtioGPUResource3DDesc(
            resourceID: body.readLEUInt32(at: 0),
            target: body.readLEUInt32(at: 4),
            format: body.readLEUInt32(at: 8),
            bind: body.readLEUInt32(at: 12),
            width: body.readLEUInt32(at: 16),
            height: body.readLEUInt32(at: 20),
            depth: body.readLEUInt32(at: 24),
            arraySize: body.readLEUInt32(at: 28),
            lastLevel: body.readLEUInt32(at: 32),
            nrSamples: body.readLEUInt32(at: 36),
            flags: body.readLEUInt32(at: 40)
        )
        guard desc.resourceID != 0 else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidResourceID)
        }
        let rc = backend.createResource3D(desc)
        return rc == 0 ? hdr.makeResponse(type: .respOkNoData).encode() : makeErrorResponse(hdr: hdr, type: .respErrUnspec)
    }

    private func handleResourceCreateBlob(hdr: VirtioGPUCtrlHeader, element: VirtioGPUQueueElementTransport) -> Data {
        guard let body = try? element.readExact(32) else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter)
        }
        let resID = body.readLEUInt32(at: 0)
        let blobMem = body.readLEUInt32(at: 4)
        let blobFlags = body.readLEUInt32(at: 8)
        let nrEntries = body.readLEUInt32(at: 12)
        let blobID = body.readLEUInt64(at: 16)
        let rawSize = body.readLEUInt64(at: 24)

        guard resID != 0, rawSize > 0, nrEntries <= VirtioGPUWire.maxMemEntries else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter)
        }

        var iovecs: [VirtioGPUHostIOVec] = []
        var retentions: [AnyObject] = []
        if nrEntries > 0 {
            guard let resolved = readAndResolveMemEntries(count: Int(nrEntries), element: element) else {
                return makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter)
            }
            iovecs = resolved.iovecs
            retentions = resolved.retentions
        }

        // Align mappable host blobs to host page size (16 KiB on Apple Silicon) so shm_open + VZ mapMemory never under-allocate.
        let alignedSize: UInt64
        if (blobFlags & VirtioGPUWire.blobFlagUseMappable) != 0 && blobMem != VirtioGPUWire.blobMemGuest {
            alignedSize = alignUp(rawSize, to: hostPageSize)
        } else {
            alignedSize = rawSize
        }

        let desc = VirtioGPUBlobCreateDesc(
            resourceID: resID,
            ctxID: hdr.ctxID,
            blobMem: blobMem,
            blobFlags: blobFlags,
            blobID: blobID,
            size: alignedSize
        )
        let rc = backend.createResourceBlob(desc, iovecs: iovecs)
        guard rc == 0 else {
            return makeErrorResponse(hdr: hdr, type: .respErrUnspec)
        }
        if !retentions.isEmpty {
            resourceBackings[resID] = retentions
        }
        mutateStats { $0.blobsCreated += 1 }
        return hdr.makeResponse(type: .respOkNoData).encode()
    }

    private func handleResourceUnref(hdr: VirtioGPUCtrlHeader, element: VirtioGPUQueueElementTransport) -> Data {
        guard let body = try? element.readExact(8) else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter)
        }
        let resID = body.readLEUInt32(at: 0)
        backend.unrefResource(resourceID: resID)
        resourceBackings.removeValue(forKey: resID)
        return hdr.makeResponse(type: .respOkNoData).encode()
    }

    private func handleResourceAttachBacking(hdr: VirtioGPUCtrlHeader, element: VirtioGPUQueueElementTransport) -> Data {
        guard let body = try? element.readExact(8) else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter)
        }
        let resID = body.readLEUInt32(at: 0)
        let nrEntries = body.readLEUInt32(at: 4)
        guard resID != 0, nrEntries <= VirtioGPUWire.maxMemEntries else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter)
        }
        guard let resolved = readAndResolveMemEntries(count: Int(nrEntries), element: element) else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter)
        }
        let rc = backend.attachBacking(resourceID: resID, iovecs: resolved.iovecs)
        guard rc == 0 else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidResourceID)
        }
        resourceBackings[resID] = resolved.retentions
        return hdr.makeResponse(type: .respOkNoData).encode()
    }

    private func handleResourceDetachBacking(hdr: VirtioGPUCtrlHeader, element: VirtioGPUQueueElementTransport) -> Data {
        guard let body = try? element.readExact(8) else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter)
        }
        let resID = body.readLEUInt32(at: 0)
        backend.detachBacking(resourceID: resID)
        resourceBackings.removeValue(forKey: resID)
        return hdr.makeResponse(type: .respOkNoData).encode()
    }

    private func handleResourceMapBlob(hdr: VirtioGPUCtrlHeader, element: VirtioGPUQueueElementTransport) {
        guard let body = try? element.readExact(16) else {
            finishCommand(hdr: hdr, element: element, response: makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter))
            return
        }
        let resID = body.readLEUInt32(at: 0)
        let offset = body.readLEUInt64(at: 8)

        guard let shm = sharedMemory else {
            finishCommand(hdr: hdr, element: element, response: makeErrorResponse(hdr: hdr, type: .respErrUnspec))
            return
        }
        guard offset % hostPageSize == 0 else {
            finishCommand(hdr: hdr, element: element, response: makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter))
            return
        }
        guard let mapped = backend.mapResourceBlob(resourceID: resID) else {
            finishCommand(hdr: hdr, element: element, response: makeErrorResponse(hdr: hdr, type: .respErrInvalidResourceID))
            return
        }
        let alignedSize = alignUp(mapped.size, to: hostPageSize)
        guard UInt(bitPattern: mapped.hostPointer) % UInt(hostPageSize) == 0,
              alignedSize > 0,
              offset <= shm.size,
              alignedSize <= shm.size - offset
        else {
            _ = backend.unmapResourceBlob(resourceID: resID)
            finishCommand(hdr: hdr, element: element, response: makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter))
            return
        }

        asyncShmInFlight = true
        let mapInfo = mapped.mapInfo
        shm.mapMemory(mapped.hostPointer, atOffset: offset, size: alignedSize) { [weak self] error in
            guard let self else { return }
            self.deviceQueue.async {
                self.asyncShmInFlight = false
                if error != nil {
                    _ = self.backend.unmapResourceBlob(resourceID: resID)
                    self.finishCommand(hdr: hdr, element: element, response: self.makeErrorResponse(hdr: hdr, type: .respErrUnspec))
                } else {
                    self.activeBlobMappings[resID] = ActiveBlobMapping(offset: offset, alignedSize: alignedSize)
                    self.mutateStats { $0.blobsMapped += 1 }
                    var resp = hdr.makeResponse(type: .respOkMapInfo).encode()
                    resp.appendLE(mapInfo)
                    resp.appendLE(UInt32(0))
                    self.finishCommand(hdr: hdr, element: element, response: resp)
                }
                self.drainPendingElements()
            }
        }
    }

    private func handleResourceUnmapBlob(hdr: VirtioGPUCtrlHeader, element: VirtioGPUQueueElementTransport) {
        guard let body = try? element.readExact(8) else {
            finishCommand(hdr: hdr, element: element, response: makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter))
            return
        }
        let resID = body.readLEUInt32(at: 0)
        guard let shm = sharedMemory, let mapping = activeBlobMappings.removeValue(forKey: resID) else {
            _ = backend.unmapResourceBlob(resourceID: resID)
            finishCommand(hdr: hdr, element: element, response: hdr.makeResponse(type: .respOkNoData).encode())
            return
        }

        asyncShmInFlight = true
        shm.unmapMemory(atOffset: mapping.offset, size: mapping.alignedSize) { [weak self] error in
            guard let self else { return }
            self.deviceQueue.async {
                self.asyncShmInFlight = false
                _ = self.backend.unmapResourceBlob(resourceID: resID)
                self.mutateStats { $0.blobsUnmapped += 1 }
                if error != nil {
                    self.finishCommand(hdr: hdr, element: element, response: self.makeErrorResponse(hdr: hdr, type: .respErrUnspec))
                } else {
                    self.finishCommand(hdr: hdr, element: element, response: hdr.makeResponse(type: .respOkNoData).encode())
                }
                self.drainPendingElements()
            }
        }
    }

    private func handleCtxCreate(hdr: VirtioGPUCtrlHeader, element: VirtioGPUQueueElementTransport) -> Data {
        guard let body = try? element.readExact(72) else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter)
        }
        let nlen = min(Int(body.readLEUInt32(at: 0)), 64)
        let contextInit = body.readLEUInt32(at: 4)
        let nameSlice = body.subdata(in: 8..<(8 + nlen))
        let name = String(decoding: nameSlice, as: UTF8.self)
        let rc = backend.createContext(ctxID: hdr.ctxID, contextInit: contextInit, name: name)
        return rc == 0 ? hdr.makeResponse(type: .respOkNoData).encode() : makeErrorResponse(hdr: hdr, type: .respErrInvalidContextID)
    }

    private func handleCtxAttachDetach(hdr: VirtioGPUCtrlHeader, element: VirtioGPUQueueElementTransport, attach: Bool) -> Data {
        guard let body = try? element.readExact(8) else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter)
        }
        let resID = body.readLEUInt32(at: 0)
        if attach {
            backend.attachResource(ctxID: hdr.ctxID, resourceID: resID)
        } else {
            backend.detachResource(ctxID: hdr.ctxID, resourceID: resID)
        }
        return hdr.makeResponse(type: .respOkNoData).encode()
    }

    private func handleSubmit3D(hdr: VirtioGPUCtrlHeader, element: VirtioGPUQueueElementTransport) -> Data {
        guard let sizeHdr = try? element.readExact(8) else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter)
        }
        let size = sizeHdr.readLEUInt32(at: 0)
        guard size <= VirtioGPUWire.maxSubmit3DBytes, size % 4 == 0 else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter)
        }
        let cmdBytes: Data
        if size > 0 {
            guard let bytes = try? element.readExact(Int(size)) else {
                return makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter)
            }
            cmdBytes = bytes
        } else {
            cmdBytes = Data()
        }
        let t0 = (frameProfiler?.isEnabled == true) ? FrameProfiler.nowNs() : 0
        let rc = backend.submit3D(ctxID: hdr.ctxID, commands: cmdBytes)
        if let prof = frameProfiler, prof.isEnabled, t0 > 0 {
            let t1 = FrameProfiler.nowNs()
            if t1 >= t0 {
                prof.recordStage("virtioGpuSubmit3D", ms: Double(t1 - t0) / 1_000_000.0)
            }
        }
        mutateStats { $0.submit3DCount += 1 }
        return rc == 0 ? hdr.makeResponse(type: .respOkNoData).encode() : makeErrorResponse(hdr: hdr, type: .respErrUnspec)
    }

    private func handleTransferToHost2D(hdr: VirtioGPUCtrlHeader, element: VirtioGPUQueueElementTransport) -> Data {
        guard let body = try? element.readExact(32),
              let rect = VirtioGPURect.decode(from: body, at: 0)
        else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter)
        }
        let offset = body.readLEUInt64(at: 16)
        let resID = body.readLEUInt32(at: 24)
        let rc = backend.transferToHost2D(resourceID: resID, rect: rect, offset: offset)
        return rc == 0 ? hdr.makeResponse(type: .respOkNoData).encode() : makeErrorResponse(hdr: hdr, type: .respErrUnspec)
    }

    private func handleTransfer3D(hdr: VirtioGPUCtrlHeader, element: VirtioGPUQueueElementTransport, toHost: Bool) -> Data {
        guard let body = try? element.readExact(48),
              let box = VirtioGPUBox.decode(from: body, at: 0)
        else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter)
        }
        let offset = body.readLEUInt64(at: 24)
        let resID = body.readLEUInt32(at: 32)
        let level = body.readLEUInt32(at: 36)
        let stride = body.readLEUInt32(at: 40)
        let layerStride = body.readLEUInt32(at: 44)
        let rc: Int32
        if toHost {
            rc = backend.transferToHost3D(
                resourceID: resID,
                ctxID: hdr.ctxID,
                box: box,
                offset: offset,
                level: level,
                stride: stride,
                layerStride: layerStride
            )
        } else {
            rc = backend.transferFromHost3D(
                resourceID: resID,
                ctxID: hdr.ctxID,
                box: box,
                offset: offset,
                level: level,
                stride: stride,
                layerStride: layerStride
            )
        }
        return rc == 0 ? hdr.makeResponse(type: .respOkNoData).encode() : makeErrorResponse(hdr: hdr, type: .respErrUnspec)
    }

    private func handleSetScanout(hdr: VirtioGPUCtrlHeader, element: VirtioGPUQueueElementTransport) -> Data {
        guard let body = try? element.readExact(24),
              let rect = VirtioGPURect.decode(from: body, at: 0)
        else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter)
        }
        let scanoutID = body.readLEUInt32(at: 16)
        let resID = body.readLEUInt32(at: 20)
        guard scanoutID == 0 else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidScanoutID)
        }
        scanouts[scanoutID] = ScanoutState(resourceID: resID, rect: rect)
        return hdr.makeResponse(type: .respOkNoData).encode()
    }

    private func handleSetScanoutBlob(hdr: VirtioGPUCtrlHeader, element: VirtioGPUQueueElementTransport) -> Data {
        guard let body = try? element.readExact(72),
              let rect = VirtioGPURect.decode(from: body, at: 0)
        else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter)
        }
        let scanoutID = body.readLEUInt32(at: 16)
        let resID = body.readLEUInt32(at: 20)
        guard scanoutID == 0 else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidScanoutID)
        }
        scanouts[scanoutID] = ScanoutState(resourceID: resID, rect: rect)
        if resID != 0 {
            let width = body.readLEUInt32(at: 24)
            let height = body.readLEUInt32(at: 28)
            let format = body.readLEUInt32(at: 32)
            let stride0 = body.readLEUInt32(at: 40)
            let offset0 = body.readLEUInt32(at: 56)
            backend.setScanoutInfo(
                resourceID: resID,
                width: width,
                height: height,
                format: format,
                stride: stride0,
                offset: offset0
            )
        }
        return hdr.makeResponse(type: .respOkNoData).encode()
    }

    private func handleResourceFlush(hdr: VirtioGPUCtrlHeader, element: VirtioGPUQueueElementTransport) -> Data {
        guard let body = try? element.readExact(24),
              let rect = VirtioGPURect.decode(from: body, at: 0)
        else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter)
        }
        let resID = body.readLEUInt32(at: 16)
        frameSeq += 1
        let seq = frameSeq
        mutateStats { $0.scanoutFlushes += 1 }
        if let textureCallback = onScanoutTexture,
           let texture = backend.exportScanoutTexture(resourceID: resID, device: metalDevice)
        {
            textureCallback(texture)
        }
        if let frameCallback = onScanoutFrame,
           let frame = backend.exportScanoutFrame(resourceID: resID, rect: rect, seq: seq)
        {
            frameCallback(frame)
        }
        return hdr.makeResponse(type: .respOkNoData).encode()
    }

    private func handleAssignUUID(hdr: VirtioGPUCtrlHeader, element: VirtioGPUQueueElementTransport) -> Data {
        guard let body = try? element.readExact(8) else {
            return makeErrorResponse(hdr: hdr, type: .respErrInvalidParameter)
        }
        let resID = body.readLEUInt32(at: 0)
        var out = hdr.makeResponse(type: .respOkResourceUUID).encode()
        // Deterministic RFC-4122-shaped 16-byte UUID keyed by resource ID
        var uuid = [UInt8](repeating: 0, count: 16)
        uuid[0] = 0x4D; uuid[1] = 0x43; uuid[2] = 0x4D; uuid[3] = 0x59 // "MCMY"
        uuid[6] = 0x40 // version 4
        uuid[8] = 0x80 // variant 1
        uuid[12] = UInt8((resID >> 24) & 0xFF)
        uuid[13] = UInt8((resID >> 16) & 0xFF)
        uuid[14] = UInt8((resID >> 8) & 0xFF)
        uuid[15] = UInt8(resID & 0xFF)
        out.append(contentsOf: uuid)
        return out
    }

    // MARK: - Helpers & Async Fence Completion

    private func readAndResolveMemEntries(
        count: Int,
        element: VirtioGPUQueueElementTransport
    ) -> (iovecs: [VirtioGPUHostIOVec], retentions: [AnyObject])? {
        guard let rawEntries = try? element.readExact(count * VirtioGPUWire.memEntrySize),
              let entries = VirtioGPUMemEntry.decodeArray(from: rawEntries, count: count)
        else { return nil }

        guard let resolver = guestMemoryResolver else { return nil }
        var iovecs: [VirtioGPUHostIOVec] = []
        var retentions: [AnyObject] = []
        iovecs.reserveCapacity(count)
        retentions.reserveCapacity(count)

        for entry in entries {
            guard entry.length > 0,
                  let mapped = resolver.resolveGuestMemory(physicalAddress: entry.address, length: Int(entry.length))
            else { return nil }
            iovecs.append(VirtioGPUHostIOVec(base: mapped.pointer, length: Int(entry.length)))
            retentions.append(mapped.retention)
        }
        return (iovecs, retentions)
    }

    private func makeErrorResponse(hdr: VirtioGPUCtrlHeader, type: VirtioGPUCtrlType) -> Data {
        mutateStats { $0.errorsReturned += 1 }
        return hdr.makeResponse(type: type).encode()
    }

    private func finishCommand(hdr: VirtioGPUCtrlHeader, element: VirtioGPUQueueElementTransport, response: Data) {
        if hdr.hasFence {
            let key = FenceRingKey(
                ctxID: hdr.hasRingIdx ? hdr.ctxID : 0,
                ringIdx: hdr.hasRingIdx ? hdr.ringIdx : 0,
                hasRingIdx: hdr.hasRingIdx
            )
            let createdNs = (frameProfiler?.isEnabled == true) ? FrameProfiler.nowNs() : 0
            pendingFences[key, default: []].append(
                PendingFenceCommand(fenceID: hdr.fenceID, createdAtNs: createdNs, responseData: response, element: element)
            )
            mutateStats { $0.fencesCreated += 1 }
            let rc = backend.createFence(
                fenceID: hdr.fenceID,
                ctxID: key.ctxID,
                ringIdx: key.ringIdx,
                hasRingIdx: key.hasRingIdx
            )
            if rc != 0 {
                // Backend failed to create fence; complete immediately rather than hanging guest virtqueue.
                completeFencesOnDeviceQueue(key: key, upTo: hdr.fenceID)
            }
            return
        }
        completeElement(element, response: response)
    }

    private func completeElement(_ element: VirtioGPUQueueElementTransport, response: Data) {
        let maxWrite = element.writeBuffersAvailableByteCount
        if maxWrite > 0 {
            let payload = response.count <= maxWrite ? response : response.prefix(maxWrite)
            try? element.writeAll(Data(payload))
        }
        element.complete()
    }

    private func completeFencesOnDeviceQueue(key: FenceRingKey, upTo fenceID: UInt64) {
        guard let queue = pendingFences[key], !queue.isEmpty else { return }
        var remaining: [PendingFenceCommand] = []
        var completedCount: UInt64 = 0
        let nowNs = (frameProfiler?.isEnabled == true) ? FrameProfiler.nowNs() : 0
        for item in queue {
            if item.fenceID <= fenceID {
                if let prof = frameProfiler, prof.isEnabled, item.createdAtNs > 0, nowNs >= item.createdAtNs {
                    prof.recordStage("virtioGpuFenceWait", ms: Double(nowNs - item.createdAtNs) / 1_000_000.0)
                }
                completeElement(item.element, response: item.responseData)
                completedCount += 1
            } else {
                remaining.append(item)
            }
        }
        if remaining.isEmpty {
            pendingFences.removeValue(forKey: key)
        } else {
            pendingFences[key] = remaining
        }
        if completedCount > 0 {
            mutateStats { $0.fencesCompleted += completedCount }
        }
    }

    public func rendererDidCompleteFence(fenceID: UInt64) {
        deviceQueue.async { [weak self] in
            self?.completeFencesOnDeviceQueue(
                key: FenceRingKey(ctxID: 0, ringIdx: 0, hasRingIdx: false),
                upTo: fenceID
            )
        }
    }

    public func rendererDidCompleteContextFence(ctxID: UInt32, ringIdx: UInt8, fenceID: UInt64) {
        deviceQueue.async { [weak self] in
            self?.completeFencesOnDeviceQueue(
                key: FenceRingKey(ctxID: ctxID, ringIdx: ringIdx, hasRingIdx: true),
                upTo: fenceID
            )
        }
    }

    private func alignUp(_ value: UInt64, to alignment: UInt64) -> UInt64 {
        guard alignment > 1 else { return value }
        return (value + alignment - 1) & ~(alignment - 1)
    }
}

/// Host `VZCustomVirtioDevice` delegate bridging macOS 27 Virtualization.framework into `VirtioGPUCommandProcessor`.
public final class VirtioGPUDeviceHost: NSObject, VZCustomVirtioDeviceConfigurationDelegate, VZCustomVirtioDeviceDelegate, @unchecked Sendable {
    public let deviceQueue: DispatchQueue
    public let processor: VirtioGPUCommandProcessor
    public let sharedMemoryBytes: UInt64

    private var device: VZCustomVirtioDevice?
    private var driverOK = false

    public var onScanoutFrame: (@Sendable (DisplayFrame) -> Void)? {
        get { processor.onScanoutFrame }
        set { processor.onScanoutFrame = newValue }
    }

    public var onScanoutTexture: (@Sendable (MTLTexture) -> Void)? {
        get { processor.onScanoutTexture }
        set { processor.onScanoutTexture = newValue }
    }

    public var metalDevice: MTLDevice? {
        get { processor.metalDevice }
        set { processor.metalDevice = newValue }
    }

    public var frameProfiler: FrameProfiler? {
        get { processor.frameProfiler }
        set { processor.frameProfiler = newValue }
    }

    public init(
        backend: VirtioGPURendererBackend,
        displayGeometry: DisplayGeometry = DisplayGeometry(),
        sharedMemoryBytes: UInt64 = VirtioGPUWire.defaultSharedMemoryBytes
    ) {
        let queue = DispatchQueue(label: "org.macmony.gpu.virtio-device", qos: .userInteractive)
        self.deviceQueue = queue
        self.sharedMemoryBytes = sharedMemoryBytes
        self.processor = VirtioGPUCommandProcessor(
            deviceQueue: queue,
            backend: backend,
            displayGeometry: displayGeometry
        )
        super.init()
    }

    /// Creates the `VZCustomVirtioDeviceConfiguration` exposing Virtio-GPU 3D/Venus + 1 GiB host-visible BAR.
    public func makeDeviceConfiguration() -> VZCustomVirtioDeviceConfiguration {
        let cfg = VZCustomVirtioDeviceConfiguration()
        cfg.deviceID = VirtioGPUWire.deviceID
        cfg.pciClassID = VirtioGPUWire.pciClassID
        cfg.pciSubclassID = VirtioGPUWire.pciSubclassID
        cfg.virtioQueueCount = VirtioGPUWire.queueCount
        cfg.supportsSaveRestore = true

        cfg.optionalFeatures.subset0 =
            VirtioGPUWire.featureVirgl
            | VirtioGPUWire.featureEDID
            | VirtioGPUWire.featureResourceUUID
            | VirtioGPUWire.featureResourceBlob
            | VirtioGPUWire.featureContextInit

        let gpuConfig = VirtioGPUDeviceConfig(
            eventsRead: 0,
            eventsClear: 0,
            numScanouts: 1,
            numCapsets: processor.backend.capsetCount
        )
        cfg.deviceSpecificConfiguration = VZVirtioDeviceSpecificConfiguration(configurationData: gpuConfig.encode())
        cfg.sharedMemoryRegions = [
            VZVirtioSharedMemoryRegionConfiguration(
                regionID: VirtioGPUWire.shmRegionIDHostVisible,
                size: sharedMemoryBytes
            )
        ]
        cfg.provider = VZCustomVirtioDeviceDelegateProvider(deviceQueue: deviceQueue, delegate: self)
        return cfg
    }

    public var stats: VirtioGPUStats {
        processor.stats
    }

    private static func virglFormat(for format: DisplayPixelFormat) -> UInt32 {
        switch format {
        case .rgba8888:    return 67           // VIRTIO_GPU_FORMAT_R8G8B8A8_UNORM
        case .rgbx8888:    return 134          // VIRTIO_GPU_FORMAT_R8G8B8X8_UNORM
        case .bgra8888:    return 1            // VIRTIO_GPU_FORMAT_B8G8R8A8_UNORM
        case .bgrx8888:    return 2            // VIRTIO_GPU_FORMAT_B8G8R8X8_UNORM
        case .rgba1010102: return 0x3033_4241  // DRM_FORMAT_ABGR2101010 ('AB30')
        case .rgba16Float: return 0x4834_4241  // DRM_FORMAT_ABGR16161616F ('AB4H')
        case .rgb565:      return 67
        }
    }

    /// Exports a cached zero-copy `MTLTexture` for a guest-presented Virtio-GPU `resourceID`
    /// without copying pixel bytes over AF_VSOCK or on the CPU.
    public func exportZeroCopyTexture(for resource: DisplayResourceFrameHeader, device: MTLDevice?) -> MTLTexture? {
        processor.backend.setScanoutInfo(
            resourceID: resource.resourceID,
            width: resource.width,
            height: resource.height,
            format: Self.virglFormat(for: resource.format),
            stride: resource.stride,
            offset: resource.offset
        )
        return processor.backend.exportScanoutTexture(resourceID: resource.resourceID, device: device)
    }

    /// Reads back a single RGBA8888 `DisplayFrame` on demand (used for headless PNG snapshot capture).
    public func captureZeroCopyFrame(for resource: DisplayResourceFrameHeader, seq: UInt64) -> DisplayFrame? {
        processor.backend.setScanoutInfo(
            resourceID: resource.resourceID,
            width: resource.width,
            height: resource.height,
            format: Self.virglFormat(for: resource.format),
            stride: resource.stride,
            offset: resource.offset
        )
        let rect = VirtioGPURect(x: 0, y: 0, width: resource.width, height: resource.height)
        return processor.backend.exportScanoutFrame(resourceID: resource.resourceID, rect: rect, seq: seq)
    }

    // MARK: - VZCustomVirtioDeviceConfigurationDelegate

    public func customVirtioConfiguration(
        _ deviceConfiguration: VZCustomVirtioDeviceConfiguration,
        didCreateDevice device: VZCustomVirtioDevice
    ) {
        self.device = device
        device.delegate = self
        processor.guestMemoryResolver = VZGuestMemoryResolverAdapter(device)
        if let shmRegion = device.sharedMemoryRegions.first {
            processor.sharedMemory = VZVirtioSharedMemoryAdapter(shmRegion)
        }
    }

    // MARK: - VZCustomVirtioDeviceDelegate

    public func customVirtioDeviceDidAcceptDriverOk(_ device: VZCustomVirtioDevice) {
        driverOK = true
        processor.startPolling()
        print("VIRTIO_GPU_VENUS_READY backend=\(processor.backend.backendName) capsets=\(processor.backend.capsetCount)")
        fflush(stdout)
    }

    public func customVirtioDevice(_ device: VZCustomVirtioDevice, didReceiveNotificationFor queue: VZVirtioQueue) {
        guard driverOK else { return }
        if queue.queueIndex == VirtioGPUWire.controlQueueIndex {
            let prof = processor.frameProfiler
            let t0 = (prof?.isEnabled == true) ? FrameProfiler.nowNs() : 0
            var popped = 0
            while let element = queue.nextElement() {
                popped += 1
                processor.enqueueControlElement(VZVirtioQueueElementAdapter(element))
            }
            if popped > 0 {
                processor.recordQueueNotification()
                if let prof, prof.isEnabled, t0 > 0 {
                    let t1 = FrameProfiler.nowNs()
                    if t1 >= t0 {
                        prof.recordStage("virtioGpuKickDrain", ms: Double(t1 - t0) / 1_000_000.0)
                    }
                }
            }
        } else if queue.queueIndex == VirtioGPUWire.cursorQueueIndex {
            while let element = queue.nextElement() {
                processor.processCursorElement(VZVirtioQueueElementAdapter(element))
            }
        }
    }

    public func customVirtioDeviceWillReset(_ device: VZCustomVirtioDevice) {
        driverOK = false
        processor.reset()
    }

    public func customVirtioDeviceWillStop(_ device: VZCustomVirtioDevice) {
        driverOK = false
        processor.reset()
    }

    public func customVirtioDeviceWillPause(_ device: VZCustomVirtioDevice) {
        processor.stopPollSources()
    }

    public func customVirtioDeviceWillResume(_ device: VZCustomVirtioDevice) {
        if driverOK {
            processor.startPolling()
        }
    }

    public func customVirtioDeviceSaveState(forRestore device: VZCustomVirtioDevice) -> Data? {
        // Persist lightweight versioned header so VZVirtualMachine save/restore succeeds cleanly.
        var payload = Data("MGPU".utf8)
        payload.appendLE(UInt32(1))
        payload.appendLE(processor.displayGeometry.width)
        payload.appendLE(processor.displayGeometry.height)
        return payload
    }

    public func customVirtioDeviceShouldRestore(_ device: VZCustomVirtioDevice, saveState: Data) -> Bool {
        guard saveState.count >= 8,
              saveState.prefix(4) == Data("MGPU".utf8)
        else { return false }
        driverOK = true
        return true
    }
}
