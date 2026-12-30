import Darwin
import Foundation
import MacmonyDisplay
import Testing
@testable import MacmonyGPU

private final class FakeQueueElement: VirtioGPUQueueElementTransport, @unchecked Sendable {
    private var readBuf: Data
    private var readOffset = 0
    let maxWriteBytes: Int
    private(set) var written = Data()
    private(set) var completed = false
    var onComplete: (() -> Void)?

    init(request: Data, maxWriteBytes: Int = 4096) {
        self.readBuf = request
        self.maxWriteBytes = maxWriteBytes
    }

    var readBuffersAvailableByteCount: Int { readBuf.count - readOffset }
    var writeBuffersAvailableByteCount: Int { maxWriteBytes - written.count }

    func readExact(_ count: Int) throws -> Data {
        guard readOffset + count <= readBuf.count else {
            throw NSError(domain: "FakeQueueElement", code: 1)
        }
        let slice = readBuf.subdata(in: readOffset..<(readOffset + count))
        readOffset += count
        return slice
    }

    func writeAll(_ data: Data) throws {
        guard written.count + data.count <= maxWriteBytes else {
            throw NSError(domain: "FakeQueueElement", code: 2)
        }
        written.append(data)
    }

    func complete() {
        completed = true
        onComplete?()
    }
}

private final class FakeSharedMemory: VirtioGPUSharedMemoryTransport, @unchecked Sendable {
    let size: UInt64
    var deferMapCompletions = false
    var pendingMapCompletion: (@Sendable (Error?) -> Void)?
    var mappedRanges: [(offset: UInt64, size: UInt64)] = []
    var unmappedRanges: [(offset: UInt64, size: UInt64)] = []

    init(size: UInt64 = 1024 * 1024 * 1024) {
        self.size = size
    }

    func mapMemory(_ pointer: UnsafeMutableRawPointer, atOffset offset: UInt64, size: UInt64, completion: @escaping @Sendable (Error?) -> Void) {
        mappedRanges.append((offset, size))
        if deferMapCompletions {
            pendingMapCompletion = completion
        } else {
            completion(nil)
        }
    }

    func unmapMemory(atOffset offset: UInt64, size: UInt64, completion: @escaping @Sendable (Error?) -> Void) {
        unmappedRanges.append((offset, size))
        completion(nil)
    }
}

private final class FakeGuestMemoryResolver: VirtioGPUGuestMemoryResolver {
    let backing = NSMutableData(length: 65536)!

    func resolveGuestMemory(physicalAddress: UInt64, length: Int) -> (pointer: UnsafeMutableRawPointer, retention: AnyObject)? {
        guard physicalAddress + UInt64(length) <= UInt64(backing.length) else { return nil }
        return (backing.mutableBytes.advanced(by: Int(physicalAddress)), backing)
    }
}

private final class MockVirglBackend: VirtioGPURendererBackend, @unchecked Sendable {
    let backendName = "mock-kosmickrisp"
    let capsetCount: UInt32 = 1
    let pollFileDescriptor: Int32 = -1

    private weak var sink: VirtioGPUFenceSink?
    var lastBlobDesc: VirtioGPUBlobCreateDesc?
    var submittedCommands: [Data] = []
    var createdContexts: [(UInt32, UInt32, String)] = []
    var createdFences: [(UInt64, UInt32, UInt8, Bool)] = []
    var blobAllocation: UnsafeMutableRawPointer?
    var blobAllocSize: Int = 0
    var scanoutFrameToReturn: DisplayFrame?

    init() {
        let pageSize = Int(sysconf(_SC_PAGESIZE))
        blobAllocSize = pageSize * 2
        let ptr = mmap(nil, blobAllocSize, PROT_READ | PROT_WRITE, MAP_ANON | MAP_SHARED, -1, 0)
        if ptr != MAP_FAILED {
            blobAllocation = ptr
        }
    }

    deinit {
        if let p = blobAllocation {
            munmap(p, blobAllocSize)
        }
    }

    func setFenceSink(_ sink: VirtioGPUFenceSink?) { self.sink = sink }
    func poll() {}
    func reset() {}

    func capsetInfo(at index: UInt32) -> VirtioGPUCapsetInfo? {
        guard index == 0 else { return nil }
        return VirtioGPUCapsetInfo(capsetID: 4, maxVersion: 0, maxSize: 128)
    }

    func fillCaps(capsetID: UInt32, version: UInt32, maxSize: Int) -> Data? {
        guard capsetID == 4 else { return nil }
        var d = Data(repeating: 0, count: min(128, maxSize))
        if d.count >= 4 { d[0] = 1 } // wire_format_version = 1
        return d
    }

    func createContext(ctxID: UInt32, contextInit: UInt32, name: String) -> Int32 {
        createdContexts.append((ctxID, contextInit, name))
        return 0
    }
    func destroyContext(ctxID: UInt32) {}
    func attachResource(ctxID: UInt32, resourceID: UInt32) {}
    func detachResource(ctxID: UInt32, resourceID: UInt32) {}

    func createResource2D(resourceID: UInt32, format: UInt32, width: UInt32, height: UInt32) -> Int32 { 0 }
    func createResource3D(_ desc: VirtioGPUResource3DDesc) -> Int32 { 0 }
    func createResourceBlob(_ desc: VirtioGPUBlobCreateDesc, iovecs: [VirtioGPUHostIOVec]) -> Int32 {
        lastBlobDesc = desc
        return 0
    }
    func unrefResource(resourceID: UInt32) {}
    func attachBacking(resourceID: UInt32, iovecs: [VirtioGPUHostIOVec]) -> Int32 { 0 }
    func detachBacking(resourceID: UInt32) {}

    func mapResourceBlob(resourceID: UInt32) -> VirtioGPUMappedBlob? {
        guard let ptr = blobAllocation else { return nil }
        return VirtioGPUMappedBlob(hostPointer: ptr, size: UInt64(blobAllocSize), mapInfo: VirtioGPUWire.mapCacheCached)
    }
    func unmapResourceBlob(resourceID: UInt32) -> Int32 { 0 }

    func submit3D(ctxID: UInt32, commands: Data) -> Int32 {
        submittedCommands.append(commands)
        return 0
    }

    func createFence(fenceID: UInt64, ctxID: UInt32, ringIdx: UInt8, hasRingIdx: Bool) -> Int32 {
        createdFences.append((fenceID, ctxID, ringIdx, hasRingIdx))
        return 0
    }

    func transferToHost2D(resourceID: UInt32, rect: VirtioGPURect, offset: UInt64) -> Int32 { 0 }
    func transferToHost3D(resourceID: UInt32, ctxID: UInt32, box: VirtioGPUBox, offset: UInt64, level: UInt32, stride: UInt32, layerStride: UInt32) -> Int32 { 0 }
    func transferFromHost3D(resourceID: UInt32, ctxID: UInt32, box: VirtioGPUBox, offset: UInt64, level: UInt32, stride: UInt32, layerStride: UInt32) -> Int32 { 0 }

    func exportScanoutFrame(resourceID: UInt32, rect: VirtioGPURect, seq: UInt64) -> DisplayFrame? {
        scanoutFrameToReturn
    }

    func signalContextFence(ctxID: UInt32, ringIdx: UInt8, fenceID: UInt64) {
        sink?.rendererDidCompleteContextFence(ctxID: ctxID, ringIdx: ringIdx, fenceID: fenceID)
    }
}

private func appendU32(_ data: inout Data, _ value: UInt32) {
    var le = value.littleEndian
    Swift.withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
}

private func appendU64(_ data: inout Data, _ value: UInt64) {
    var le = value.littleEndian
    Swift.withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
}

@Suite("MacmonyGPU Virtio-GPU 3D/Venus Protocol & State Machine Tests")
struct VirtioGPUTests {
    @Test("EDID 1.4 builder emits valid 128-byte block with zero checksum")
    func edidChecksumValid() {
        let edid = VirtioGPUEDIDBuilder.buildEDID128(width: 1280, height: 800, refreshHz: 60)
        #expect(edid.count == 128)
        let sum = edid.reduce(0) { ($0 + Int($1)) & 0xFF }
        #expect(sum == 0)
        #expect(Array(edid[0..<8]) == [0x00, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x00])
    }

    @Test("GET_DISPLAY_INFO, GET_CAPSET_INFO, GET_CAPSET, and GET_EDID return valid responses")
    func discoveryCommands() {
        let queue = DispatchQueue(label: "test.gpu.discovery")
        let backend = MockVirglBackend()
        let proc = VirtioGPUCommandProcessor(
            deviceQueue: queue,
            backend: backend,
            displayGeometry: DisplayGeometry(width: 1280, height: 800, refreshHz: 60, dpi: 160)
        )

        queue.sync {
            // GET_DISPLAY_INFO
            let dispEl = FakeQueueElement(request: VirtioGPUCtrlHeader(type: VirtioGPUCtrlType.cmdGetDisplayInfo.rawValue).encode())
            proc.enqueueControlElement(dispEl)
            #expect(dispEl.completed)
            #expect(dispEl.written.count == 24 + 16 * 24)
            let dispHdr = VirtioGPUCtrlHeader.decode(from: dispEl.written)
            #expect(dispHdr?.type == VirtioGPUCtrlType.respOkDisplayInfo.rawValue)

            // GET_CAPSET_INFO (index 0)
            var capInfoReq = VirtioGPUCtrlHeader(type: VirtioGPUCtrlType.cmdGetCapsetInfo.rawValue).encode()
            appendU32(&capInfoReq, 0)
            appendU32(&capInfoReq, 0)
            let capInfoEl = FakeQueueElement(request: capInfoReq)
            proc.enqueueControlElement(capInfoEl)
            #expect(capInfoEl.completed)
            #expect(capInfoEl.written.count == 40)
            #expect(VirtioGPUCtrlHeader.decode(from: capInfoEl.written)?.type == VirtioGPUCtrlType.respOkCapsetInfo.rawValue)

            // GET_CAPSET (id 4, ver 0)
            var capReq = VirtioGPUCtrlHeader(type: VirtioGPUCtrlType.cmdGetCapset.rawValue).encode()
            appendU32(&capReq, 4)
            appendU32(&capReq, 0)
            let capEl = FakeQueueElement(request: capReq, maxWriteBytes: 24 + 128)
            proc.enqueueControlElement(capEl)
            #expect(capEl.completed)
            #expect(capEl.written.count == 24 + 128)
            #expect(VirtioGPUCtrlHeader.decode(from: capEl.written)?.type == VirtioGPUCtrlType.respOkCapset.rawValue)

            // GET_EDID (scanout 0)
            var edidReq = VirtioGPUCtrlHeader(type: VirtioGPUCtrlType.cmdGetEDID.rawValue).encode()
            appendU32(&edidReq, 0)
            appendU32(&edidReq, 0)
            let edidEl = FakeQueueElement(request: edidReq, maxWriteBytes: 1056)
            proc.enqueueControlElement(edidEl)
            #expect(edidEl.completed)
            #expect(edidEl.written.count == 1056)
            #expect(VirtioGPUCtrlHeader.decode(from: edidEl.written)?.type == VirtioGPUCtrlType.respOkEDID.rawValue)
        }
    }

    @Test("RESOURCE_CREATE_BLOB aligns 4 KiB mappable host blobs to 16 KiB and MAP_BLOB enforces FIFO ordering")
    func blobAlignmentAndAsyncMapFIFO() {
        let queue = DispatchQueue(label: "test.gpu.blob")
        let backend = MockVirglBackend()
        let shm = FakeSharedMemory()
        shm.deferMapCompletions = true
        let proc = VirtioGPUCommandProcessor(deviceQueue: queue, backend: backend)
        proc.sharedMemory = shm
        proc.guestMemoryResolver = FakeGuestMemoryResolver()

        // 1. Create a 4096-byte mappable host3d blob -> must be rounded up to 16384 (host page size)
        var createBlob = VirtioGPUCtrlHeader(type: VirtioGPUCtrlType.cmdResourceCreateBlob.rawValue, ctxID: 7).encode()
        appendU32(&createBlob, 100) // res_id
        appendU32(&createBlob, VirtioGPUWire.blobMemHost3D)
        appendU32(&createBlob, VirtioGPUWire.blobFlagUseMappable)
        appendU32(&createBlob, 0)   // nr_entries
        appendU64(&createBlob, 0)   // blob_id
        appendU64(&createBlob, 4096) // 4 KiB guest request
        let createEl = FakeQueueElement(request: createBlob)

        // 2. Reject misaligned MAP_BLOB offset (0x1000)
        var badMap = VirtioGPUCtrlHeader(type: VirtioGPUCtrlType.cmdResourceMapBlob.rawValue).encode()
        appendU32(&badMap, 100)
        appendU32(&badMap, 0)
        appendU64(&badMap, 0x1000)
        let badMapEl = FakeQueueElement(request: badMap)

        // 3. Valid 16 KiB-aligned MAP_BLOB (0x10000) followed immediately by GET_DISPLAY_INFO
        var goodMap = VirtioGPUCtrlHeader(type: VirtioGPUCtrlType.cmdResourceMapBlob.rawValue).encode()
        appendU32(&goodMap, 100)
        appendU32(&goodMap, 0)
        appendU64(&goodMap, 0x10000)
        let goodMapEl = FakeQueueElement(request: goodMap)
        let trailingEl = FakeQueueElement(request: VirtioGPUCtrlHeader(type: VirtioGPUCtrlType.cmdGetDisplayInfo.rawValue).encode())

        let fifoSem = DispatchSemaphore(value: 0)
        trailingEl.onComplete = { fifoSem.signal() }

        queue.sync {
            proc.enqueueControlElement(createEl)
            #expect(createEl.completed)
            #expect(backend.lastBlobDesc?.size == UInt64(sysconf(_SC_PAGESIZE)))

            proc.enqueueControlElement(badMapEl)
            #expect(badMapEl.completed)
            #expect(VirtioGPUCtrlHeader.decode(from: badMapEl.written)?.type == VirtioGPUCtrlType.respErrInvalidParameter.rawValue)

            proc.enqueueControlElement(goodMapEl)
            proc.enqueueControlElement(trailingEl)

            // While async mapMemory is in flight, neither goodMapEl nor trailingEl may complete!
            #expect(!goodMapEl.completed)
            #expect(!trailingEl.completed)
        }

        // Complete mapMemory -> both goodMapEl (with MAP_CACHE_CACHED) and trailingEl complete in order
        shm.pendingMapCompletion?(nil)
        #expect(fifoSem.wait(timeout: .now() + 2.0) == .success)

        queue.sync {
            #expect(goodMapEl.completed)
            #expect(trailingEl.completed)
            #expect(VirtioGPUCtrlHeader.decode(from: goodMapEl.written)?.type == VirtioGPUCtrlType.respOkMapInfo.rawValue)
            #expect(goodMapEl.written.count == 32)
            // Verify map_info == VIRTIO_GPU_MAP_CACHE_CACHED (1)
            let mapInfo = UInt32(goodMapEl.written[24]) | (UInt32(goodMapEl.written[25]) << 8)
            #expect(mapInfo == VirtioGPUWire.mapCacheCached)
            #expect(proc.stats.blobsMapped == 1)
        }
    }

    @Test("SUBMIT_3D with context ring fence defers completion until renderer signals fence")
    func asyncContextRingFence() {
        let queue = DispatchQueue(label: "test.gpu.fence")
        let backend = MockVirglBackend()
        let proc = VirtioGPUCommandProcessor(deviceQueue: queue, backend: backend)

        let flags = VirtioGPUWire.flagFence | VirtioGPUWire.flagInfoRingIdx
        var submit = VirtioGPUCtrlHeader(
            type: VirtioGPUCtrlType.cmdSubmit3D.rawValue,
            flags: flags,
            fenceID: 99,
            ctxID: 3,
            ringIdx: 2
        ).encode()
        let cmdPayload = Data([0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08])
        appendU32(&submit, UInt32(cmdPayload.count))
        appendU32(&submit, 0)
        submit.append(cmdPayload)

        let sem = DispatchSemaphore(value: 0)
        let submitEl = FakeQueueElement(request: submit)
        submitEl.onComplete = { sem.signal() }

        queue.sync {
            proc.enqueueControlElement(submitEl)
            #expect(!submitEl.completed)
            #expect(backend.submittedCommands == [cmdPayload])
            #expect(backend.createdFences.count == 1)
            #expect(backend.createdFences[0] == (99, 3, 2, true))
        }

        // Signaling a different ring must NOT complete this element
        backend.signalContextFence(ctxID: 3, ringIdx: 1, fenceID: 99)
        queue.sync { #expect(!submitEl.completed) }

        // Signaling matching ring completes it and echoes fence metadata
        backend.signalContextFence(ctxID: 3, ringIdx: 2, fenceID: 99)
        #expect(sem.wait(timeout: .now() + 2.0) == .success)

        queue.sync {
            #expect(submitEl.completed)
            let respHdr = VirtioGPUCtrlHeader.decode(from: submitEl.written)
            #expect(respHdr?.type == VirtioGPUCtrlType.respOkNoData.rawValue)
            #expect(respHdr?.fenceID == 99)
            #expect(respHdr?.ctxID == 3)
            #expect(respHdr?.ringIdx == 2)
            #expect(proc.stats.fencesCompleted == 1)
        }
    }

    @Test("VirglRendererBackend initializes Venus capset on KosmicKrisp and answers GET_CAPSET")
    func virglRendererBackendVenusCapset() throws {
        let backend = try VirglRendererBackend(vulkanBackend: "kosmickrisp")
        defer { backend.shutdown() }

        #expect(backend.backendName == "kosmickrisp")
        #expect(backend.capsetCount >= 1)

        let queue = DispatchQueue(label: "test.gpu.virgl")
        let proc = VirtioGPUCommandProcessor(deviceQueue: queue, backend: backend)

        queue.sync {
            var capInfoReq = VirtioGPUCtrlHeader(type: VirtioGPUCtrlType.cmdGetCapsetInfo.rawValue).encode()
            appendU32(&capInfoReq, 0)
            appendU32(&capInfoReq, 0)
            let capInfoEl = FakeQueueElement(request: capInfoReq)
            proc.enqueueControlElement(capInfoEl)
            #expect(capInfoEl.completed)
            #expect(VirtioGPUCtrlHeader.decode(from: capInfoEl.written)?.type == VirtioGPUCtrlType.respOkCapsetInfo.rawValue)
            let capsetID = UInt32(capInfoEl.written[24]) | (UInt32(capInfoEl.written[25]) << 8)
            #expect(capsetID == 4) // VIRTIO_GPU_CAPSET_VENUS

            var capReq = VirtioGPUCtrlHeader(type: VirtioGPUCtrlType.cmdGetCapset.rawValue).encode()
            appendU32(&capReq, 4)
            appendU32(&capReq, 0)
            let capEl = FakeQueueElement(request: capReq, maxWriteBytes: 24 + 256)
            proc.enqueueControlElement(capEl)
            #expect(capEl.completed)
            #expect(VirtioGPUCtrlHeader.decode(from: capEl.written)?.type == VirtioGPUCtrlType.respOkCapset.rawValue)
            // wire_format_version at caps[0..3] must be non-zero
            let wireVer = UInt32(capEl.written[24])
                | (UInt32(capEl.written[25]) << 8)
                | (UInt32(capEl.written[26]) << 16)
                | (UInt32(capEl.written[27]) << 24)
            #expect(wireVer >= 1)
        }

        // Verify in-process shutdown -> re-init works cleanly (Stop -> Start in Macmony.app)
        backend.shutdown()
        let restarted = try VirglRendererBackend(vulkanBackend: "kosmickrisp")
        defer { restarted.shutdown() }
        #expect(restarted.backendName == "kosmickrisp")
        #expect(restarted.capsetCount >= 1)
    }
}
