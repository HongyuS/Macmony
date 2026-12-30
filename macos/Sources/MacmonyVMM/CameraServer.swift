import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import ImageIO
import MacmonyDisplay
import os
import UniformTypeIdentifiers
import Virtualization

/// Cumulative diagnostic telemetry for the AF_VSOCK `MCAM` camera passthrough service.
public struct CameraTransportStats: Sendable, Equatable {
    public var connectCount: Int = 0
    public var listRequests: Int = 0
    public var openRequests: Int = 0
    public var startCount: Int = 0
    public var stopCount: Int = 0
    public var framesSent: UInt64 = 0
    public var framesDropped: UInt64 = 0
    public var shotsSent: UInt64 = 0
    public var isCapturing: Bool = false

    public init() {}
}

/// Deterministic animated NV12 color-bar generator implementing `CameraCaptureBackend`
/// for headless CI (`macmony-cli --test-camera`) and unit tests without touching physical webcams.
public final class SyntheticTestCameraBackend: CameraCaptureBackend, @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "org.macmony.vmm.camera.synthetic", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private var width: UInt32 = 1280
    private var height: UInt32 = 720
    private var fps: UInt32 = 30
    private var pixelFormat: CameraPixelFormat = .nv12
    private var frameIndex: UInt32 = 0
    private var isOpen = false
    public private(set) var isRunning = false
    public private(set) var startCallCount = 0
    public private(set) var stopCallCount = 0

    public init() {}

    deinit {
        close()
    }

    public func listDevices() -> [CameraDeviceInfo] {
        [
            CameraDeviceInfo(
                id: 0,
                facing: .front,
                maxWidth: 1280,
                maxHeight: 720,
                maxFps: 30,
                rotationDeg: 0,
                flags: 1,
                name: "Macmony Test Camera"
            )
        ]
    }

    public func open(request: CameraOpenRequest) -> CameraOpenResponse {
        guard request.camId == 0 else {
            return CameraOpenResponse(status: -ENOENT)
        }
        let w = max(160, min(1920, (request.width > 0 ? request.width : 1280) & ~1))
        let h = max(120, min(1080, (request.height > 0 ? request.height : 720) & ~1))
        let targetFps = max(10, min(60, request.fps > 0 ? request.fps : 30))
        lock.lock()
        width = w
        height = h
        fps = targetFps
        pixelFormat = (request.pixelFormat == .nv21) ? .nv21 : .nv12
        isOpen = true
        lock.unlock()
        return CameraOpenResponse(
            status: 0,
            width: w,
            height: h,
            stride: w,
            fps: targetFps,
            pixelFormat: pixelFormat
        )
    }

    public func startCapture(onFrame: @escaping @Sendable (CameraCapturedFrame) -> Void) -> Bool {
        lock.lock()
        guard isOpen else {
            lock.unlock()
            return false
        }
        if isRunning {
            lock.unlock()
            return true
        }
        isRunning = true
        startCallCount += 1
        let intervalNs = UInt64(1_000_000_000 / max(1, fps))
        let src = DispatchSource.makeTimerSource(queue: queue)
        src.schedule(deadline: .now(), repeating: .nanoseconds(Int(intervalNs)))
        src.setEventHandler { [weak self] in
            guard let self else { return }
            self.lock.lock()
            guard self.isRunning else {
                self.lock.unlock()
                return
            }
            let w = self.width
            let h = self.height
            let fmt = self.pixelFormat
            let idx = self.frameIndex
            self.frameIndex &+= 1
            self.lock.unlock()

            let frame = Self.makeColorBarFrame(width: w, height: h, format: fmt, frameIndex: idx)
            onFrame(frame)
        }
        timer = src
        lock.unlock()
        src.resume()
        return true
    }

    public func stopCapture() {
        lock.lock()
        let wasRunning = isRunning
        isRunning = false
        if wasRunning { stopCallCount += 1 }
        let t = timer
        timer = nil
        lock.unlock()
        t?.cancel()
    }

    public func close() {
        stopCapture()
        lock.lock()
        isOpen = false
        lock.unlock()
    }

    public func captureStillShot(
        request: CameraShotRequest,
        latestFrame: CameraCapturedFrame?
    ) -> (CameraShotResponseHeader, Data) {
        let w = request.width > 0 ? (request.width & ~1) : width
        let h = request.height > 0 ? (request.height & ~1) : height
        let source = latestFrame ?? Self.makeColorBarFrame(width: w, height: h, format: .nv12, frameIndex: frameIndex)
        if let jpeg = CameraJPEGHelper.encodeNV12ToJPEG(frame: source, quality: request.quality) {
            return (
                CameraShotResponseHeader(
                    shotId: request.shotId,
                    status: 0,
                    width: source.width,
                    height: source.height,
                    format: .jpeg,
                    stride: 0
                ),
                jpeg
            )
        }
        return (
            CameraShotResponseHeader(
                shotId: request.shotId,
                status: 0,
                width: source.width,
                height: source.height,
                format: source.pixelFormat,
                stride: source.stride
            ),
            source.data
        )
    }

    public static func makeColorBarFrame(
        width: UInt32,
        height: UInt32,
        format: CameraPixelFormat,
        frameIndex: UInt32
    ) -> CameraCapturedFrame {
        let w = Int(width)
        let h = Int(height)
        let ySize = w * h
        let uvSize = w * (h / 2)
        var buf = Data(count: ySize + uvSize)
        // 8 SMPTE-style YUV bars (Y, U, V) with an animated horizontal sweep band so live frames vary cleanly.
        let bars: [(UInt8, UInt8, UInt8)] = [
            (235, 128, 128), // White
            (210, 16, 146),  // Yellow
            (170, 166, 16),  // Cyan
            (145, 54, 34),   // Green
            (106, 202, 222), // Magenta
            (81, 90, 240),   // Red
            (41, 240, 110),  // Blue
            (16, 128, 128),  // Black
        ]
        let sweepY = Int((frameIndex * 12) % UInt32(max(1, h)))
        buf.withUnsafeMutableBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let uvBase = ptr.advanced(by: ySize)
            let isNV21 = (format == .nv21)
            for y in 0..<h {
                let row = ptr.advanced(by: y * w)
                let inSweep = (y >= sweepY && y < sweepY + 16)
                for x in 0..<w {
                    let barIdx = min(bars.count - 1, (x * bars.count) / max(1, w))
                    row[x] = inSweep ? 235 : bars[barIdx].0
                }
                if (y & 1) == 0 {
                    let uvRow = uvBase.advanced(by: (y / 2) * w)
                    for x in stride(from: 0, to: w - 1, by: 2) {
                        let barIdx = min(bars.count - 1, (x * bars.count) / max(1, w))
                        let u = inSweep ? UInt8(128) : bars[barIdx].1
                        let v = inSweep ? UInt8(128) : bars[barIdx].2
                        uvRow[x] = isNV21 ? v : u
                        uvRow[x + 1] = isNV21 ? u : v
                    }
                }
            }
        }
        return CameraCapturedFrame(
            width: width,
            height: height,
            stride: width,
            pixelFormat: format,
            timestampNs: FrameProfiler.nowNs(),
            data: buf
        )
    }
}

/// Serializes physical `AVCaptureSession` ownership across sequential `MCAM` socket sessions so
/// rapid mode switches (`MCAM_CLOSE` on socket N -> `MCAM_OPEN` on socket N+1) never run two
/// `AVCaptureSession`s concurrently on the same camera hardware or allow a closing socket's late
/// teardown to kill a newly opened capture session.
private final class AVFoundationHardwareCoordinator: @unchecked Sendable {
    static let shared = AVFoundationHardwareCoordinator()

    let queue = DispatchQueue(label: "org.macmony.vmm.camera.avf.hardware", qos: .userInitiated)
    private let lock = NSLock()
    private var activeOwnerID: UUID?
    private var activeSession: AVCaptureSession?
    private var activeRuntimeErrorObserver: NSObjectProtocol?

    func claimAndInstall(
        ownerID: UUID,
        session: AVCaptureSession,
        runtimeErrorObserver: NSObjectProtocol
    ) {
        teardownAnyActiveLocked()
        lock.lock()
        activeOwnerID = ownerID
        activeSession = session
        activeRuntimeErrorObserver = runtimeErrorObserver
        lock.unlock()
    }

    func sessionIfOwner(_ ownerID: UUID) -> AVCaptureSession? {
        lock.lock(); defer { lock.unlock() }
        guard activeOwnerID == ownerID else { return nil }
        return activeSession
    }

    func stopRunningIfOwner(_ ownerID: UUID, onStop: () -> Void) {
        lock.lock()
        let isOwner = (activeOwnerID == ownerID)
        let session = isOwner ? activeSession : nil
        lock.unlock()
        if let session, session.isRunning {
            onStop()
            session.stopRunning()
        }
    }

    func teardownIfOwner(_ ownerID: UUID, onTeardown: () -> Void) {
        lock.lock()
        guard activeOwnerID == ownerID else {
            lock.unlock()
            return
        }
        let session = activeSession
        let observer = activeRuntimeErrorObserver
        activeOwnerID = nil
        activeSession = nil
        activeRuntimeErrorObserver = nil
        lock.unlock()

        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
        if let session {
            if session.isRunning {
                onTeardown()
                session.stopRunning()
            }
            session.beginConfiguration()
            for input in session.inputs { session.removeInput(input) }
            for output in session.outputs { session.removeOutput(output) }
            session.commitConfiguration()
        }
    }

    func teardownAnyActiveLocked() {
        lock.lock()
        let session = activeSession
        let observer = activeRuntimeErrorObserver
        activeOwnerID = nil
        activeSession = nil
        activeRuntimeErrorObserver = nil
        lock.unlock()

        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
        if let session {
            if session.isRunning {
                session.stopRunning()
            }
            session.beginConfiguration()
            for input in session.inputs { session.removeInput(input) }
            for output in session.outputs { session.removeOutput(output) }
            session.commitConfiguration()
        }
    }
}

/// Real macOS `AVFoundation` camera capture backend.
///
/// Strictly lazy on-demand:
/// - `listDevices()` only runs `AVCaptureDevice.DiscoverySession` (hardware stays closed, LED OFF).
/// - `open(request:)` configures `AVCaptureSession` without calling `startRunning()`.
/// - `startCapture(onFrame:)` calls `startRunning()` (LED turns ON only here).
/// - `stopCapture()` / `close()` immediately calls `stopRunning()` and detaches inputs/outputs (LED OFF).
public final class AVFoundationCameraBackend: NSObject, CameraCaptureBackend, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private static let logger = Logger(subsystem: "org.macmony.app", category: "camera")
    private static let stderrLoggingEnabled: Bool = {
        ProcessInfo.processInfo.environment["MACMONY_CAM_LOG"] == "1"
    }()

    private let ownerID = UUID()
    private let hardware = AVFoundationHardwareCoordinator.shared
    private let sampleQueue = DispatchQueue(label: "org.macmony.vmm.camera.avf.sample", qos: .userInteractive)
    private let lock = NSLock()

    private var discoveredUniqueIDs: [UInt32: String] = [:]
    private var activeFormat: CameraPixelFormat = .nv12
    private var frameCallback: (@Sendable (CameraCapturedFrame) -> Void)?
    private var isRunning = false
    private var loggedFirstFrame = false

    public override init() {
        super.init()
    }

    deinit {
        close()
    }

    private static func logDiagnostic(_ message: String, isError: Bool = false) {
        if isError {
            logger.error("\(message, privacy: .public)")
        } else {
            logger.info("\(message, privacy: .public)")
        }
        if stderrLoggingEnabled {
            fputs("[macmony-camera] \(message)\n", stderr)
            fflush(stderr)
        }
    }

    private static func authStatusLabel(_ status: AVAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "notDetermined"
        case .restricted: return "restricted"
        case .denied: return "denied"
        case .authorized: return "authorized"
        @unknown default: return "unknown(\(status.rawValue))"
        }
    }

    /// Requests macOS video capture access on demand if status is `.notDetermined`,
    /// waiting cleanly for the user's TCC decision.
    @discardableResult
    public static func ensureVideoAuthorizationSync(timeoutSeconds: Double = 25.0) -> Bool {
        let authStatus = AVCaptureDevice.authorizationStatus(for: .video)
        switch authStatus {
        case .authorized:
            return true
        case .denied, .restricted:
            logDiagnostic("Camera permission \(authStatusLabel(authStatus))", isError: true)
            return false
        case .notDetermined:
            logDiagnostic("Requesting macOS camera permission (status=notDetermined)")
            let sem = DispatchSemaphore(value: 0)
            let box = BoolBox()
            AVCaptureDevice.requestAccess(for: .video) { granted in
                box.set(granted)
                sem.signal()
            }
            let waitResult = sem.wait(timeout: .now() + timeoutSeconds)
            let granted = (waitResult == .success) && box.get()
            logDiagnostic("Camera permission prompt completed granted=\(granted) timedOut=\(waitResult == .timedOut)", isError: !granted)
            return granted
        @unknown default:
            return false
        }
    }

    public func listDevices() -> [CameraDeviceInfo] {
        let authStatus = AVCaptureDevice.authorizationStatus(for: .video)
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external],
            mediaType: .video,
            position: .unspecified
        )
        // Exclude wireless iPhone Continuity Cameras so HarmonyOS Camera never defaults to a
        // nearby locked iPhone (which reports black 0 fps frames and stalls mode switches).
        let localDevices = discovery.devices.filter { !$0.isContinuityCamera && !$0.isSuspended }
        let filteredContinuity = discovery.devices.count - localDevices.count

        // Prefer built-in FaceTime HD camera as camId 0 ahead of wired USB webcams.
        let devices = localDevices.sorted { lhs, rhs in
            let lBuiltIn = (lhs.deviceType == .builtInWideAngleCamera)
            let rBuiltIn = (rhs.deviceType == .builtInWideAngleCamera)
            if lBuiltIn != rBuiltIn { return lBuiltIn }
            return lhs.localizedName < rhs.localizedName
        }
        var result: [CameraDeviceInfo] = []
        var map: [UInt32: String] = [:]
        result.reserveCapacity(devices.count)

        for (index, dev) in devices.enumerated() {
            let id = UInt32(index)
            map[id] = dev.uniqueID
            // Expose local Mac / wired USB webcams as front-facing PC cameras (matching MateBook Pro
            // single-front-camera hardware) so HarmonyOS Camera opens the real webcam reliably.
            let facing: CameraFacing = (dev.position == .back) ? .back : .front

            var maxW: UInt32 = 1280
            var maxH: UInt32 = 720
            var maxFps: UInt32 = 30
            for fmt in dev.formats {
                let dims = CMVideoFormatDescriptionGetDimensions(fmt.formatDescription)
                let w = UInt32(max(0, dims.width))
                let h = UInt32(max(0, dims.height))
                if w <= 1920 && h <= 1080 && (UInt64(w) * UInt64(h) >= UInt64(maxW) * UInt64(maxH)) {
                    maxW = w
                    maxH = h
                }
                for range in fmt.videoSupportedFrameRateRanges {
                    let rate = UInt32(min(60.0, range.maxFrameRate.rounded()))
                    if rate > maxFps { maxFps = rate }
                }
            }
            result.append(CameraDeviceInfo(
                id: id,
                facing: facing,
                maxWidth: maxW,
                maxHeight: maxH,
                maxFps: maxFps,
                rotationDeg: 0,
                flags: 1,
                name: dev.localizedName
            ))
        }

        lock.lock()
        discoveredUniqueIDs = map
        lock.unlock()
        Self.logDiagnostic("listDevices authStatus=\(Self.authStatusLabel(authStatus)) localCount=\(result.count) filteredContinuity=\(filteredContinuity)")
        return result
    }

    public func open(request: CameraOpenRequest) -> CameraOpenResponse {
        // Ensure camera TCC permission before opening hardware.
        guard Self.ensureVideoAuthorizationSync(timeoutSeconds: 25.0) else {
            return CameraOpenResponse(status: -EACCES)
        }

        return hardware.queue.sync {
            hardware.teardownAnyActiveLocked()

            lock.lock()
            var uniqueID = discoveredUniqueIDs[request.camId]
            lock.unlock()
            if uniqueID == nil {
                _ = listDevices()
                lock.lock()
                uniqueID = discoveredUniqueIDs[request.camId]
                lock.unlock()
            }

            guard let uniqueID, let device = AVCaptureDevice(uniqueID: uniqueID) else {
                Self.logDiagnostic("open failed: camera id=\(request.camId) not found", isError: true)
                return CameraOpenResponse(status: -ENOENT)
            }

            let session = AVCaptureSession()
            session.beginConfiguration()

            // Attach the input BEFORE negotiating sessionPreset so canSetSessionPreset
            // validates against the actual camera device capabilities on macOS 27.
            do {
                let input = try AVCaptureDeviceInput(device: device)
                guard session.canAddInput(input) else {
                    Self.logDiagnostic("open failed: session.canAddInput returned false for \(device.localizedName)", isError: true)
                    session.commitConfiguration()
                    return CameraOpenResponse(status: -EIO)
                }
                session.addInput(input)
            } catch {
                Self.logDiagnostic("open failed: AVCaptureDeviceInput error=\(error.localizedDescription)", isError: true)
                session.commitConfiguration()
                return CameraOpenResponse(status: -EACCES)
            }

            let preset: AVCaptureSession.Preset
            let reqPixels = UInt64(request.width) * UInt64(request.height)
            if reqPixels >= 1920 * 1080
                && device.supportsSessionPreset(.hd1920x1080)
                && session.canSetSessionPreset(.hd1920x1080)
            {
                preset = .hd1920x1080
            } else if reqPixels > 0 && reqPixels <= 640 * 480
                && device.supportsSessionPreset(.vga640x480)
                && session.canSetSessionPreset(.vga640x480)
            {
                preset = .vga640x480
            } else if device.supportsSessionPreset(.hd1280x720)
                && session.canSetSessionPreset(.hd1280x720)
            {
                preset = .hd1280x720
            } else {
                preset = .high
            }
            session.sessionPreset = preset

            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            ]
            output.setSampleBufferDelegate(self, queue: sampleQueue)
            guard session.canAddOutput(output) else {
                Self.logDiagnostic("open failed: session.canAddOutput returned false", isError: true)
                session.commitConfiguration()
                return CameraOpenResponse(status: -EIO)
            }
            session.addOutput(output)
            session.commitConfiguration()

            let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
            let effW: UInt32
            let effH: UInt32
            if dims.width >= 160 && dims.height >= 120 {
                effW = UInt32(dims.width) & ~1
                effH = UInt32(dims.height) & ~1
            } else {
                switch preset {
                case .hd1920x1080: (effW, effH) = (1920, 1080)
                case .vga640x480: (effW, effH) = (640, 480)
                case .hd1280x720: (effW, effH) = (1280, 720)
                default: (effW, effH) = (1280, 720)
                }
            }

            let errObserver = NotificationCenter.default.addObserver(
                forName: AVCaptureSession.runtimeErrorNotification,
                object: session,
                queue: nil
            ) { note in
                let err = note.userInfo?[AVCaptureSessionErrorKey] as? NSError
                Self.logDiagnostic(
                    "AVCaptureSessionRuntimeError: \(err?.localizedDescription ?? "unknown") (code=\(err?.code ?? -1))",
                    isError: true
                )
            }

            hardware.claimAndInstall(ownerID: ownerID, session: session, runtimeErrorObserver: errObserver)

            lock.lock()
            activeFormat = (request.pixelFormat == .nv21) ? .nv21 : .nv12
            isRunning = false
            loggedFirstFrame = false
            lock.unlock()

            Self.logDiagnostic("open ok device=\"\(device.localizedName)\" req=\(request.width)x\(request.height) eff=\(effW)x\(effH) preset=\(preset.rawValue)")
            return CameraOpenResponse(
                status: 0,
                width: effW,
                height: effH,
                stride: effW,
                fps: max(15, min(30, request.fps > 0 ? request.fps : 30)),
                pixelFormat: activeFormat
            )
        }
    }

    public func startCapture(onFrame: @escaping @Sendable (CameraCapturedFrame) -> Void) -> Bool {
        guard Self.ensureVideoAuthorizationSync(timeoutSeconds: 25.0) else {
            return false
        }
        return hardware.queue.sync {
            guard let session = hardware.sessionIfOwner(ownerID) else {
                Self.logDiagnostic("startCapture failed: no active AVCaptureSession for owner", isError: true)
                return false
            }
            lock.lock()
            frameCallback = onFrame
            let alreadyRunning = isRunning
            isRunning = true
            lock.unlock()
            if !alreadyRunning && !session.isRunning {
                Self.logDiagnostic("Starting AVCaptureSession (on-demand guest capture)")
                session.startRunning()
            }
            let running = session.isRunning
            if !running {
                Self.logDiagnostic("AVCaptureSession failed to enter running state", isError: true)
                lock.lock()
                isRunning = false
                lock.unlock()
            }
            return running
        }
    }

    public func stopCapture() {
        hardware.queue.sync {
            lock.lock()
            frameCallback = nil
            isRunning = false
            lock.unlock()
            hardware.stopRunningIfOwner(ownerID) {
                Self.logDiagnostic("Stopping AVCaptureSession (camera LED OFF)")
            }
        }
    }

    public func close() {
        hardware.queue.sync {
            lock.lock()
            frameCallback = nil
            isRunning = false
            loggedFirstFrame = false
            lock.unlock()
            hardware.teardownIfOwner(ownerID) {
                Self.logDiagnostic("Tearing down AVCaptureSession (camera LED OFF)")
            }
        }
    }

    public func captureStillShot(
        request: CameraShotRequest,
        latestFrame: CameraCapturedFrame?
    ) -> (CameraShotResponseHeader, Data) {
        guard let frame = latestFrame else {
            return (CameraShotResponseHeader(shotId: request.shotId, status: -EAGAIN), Data())
        }
        if let jpeg = CameraJPEGHelper.encodeNV12ToJPEG(frame: frame, quality: request.quality) {
            return (
                CameraShotResponseHeader(
                    shotId: request.shotId,
                    status: 0,
                    width: frame.width,
                    height: frame.height,
                    format: .jpeg,
                    stride: 0
                ),
                jpeg
            )
        }
        return (
            CameraShotResponseHeader(
                shotId: request.shotId,
                status: 0,
                width: frame.width,
                height: frame.height,
                format: frame.pixelFormat,
                stride: frame.stride
            ),
            frame.data
        )
    }

    // MARK: - AVCaptureVideoDataOutputSampleBufferDelegate

    public func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        lock.lock()
        let cb = frameCallback
        let targetFmt = activeFormat
        lock.unlock()
        guard let cb, let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard CVPixelBufferGetPlaneCount(pixelBuffer) >= 2,
              let yBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)?.assumingMemoryBound(to: UInt8.self),
              let uvBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1)?.assumingMemoryBound(to: UInt8.self)
        else { return }

        let w = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0) & ~1
        let h = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0) & ~1
        let ySrcStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let uvSrcStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
        let uvHeight = min(h / 2, CVPixelBufferGetHeightOfPlane(pixelBuffer, 1))
        let tightStride = w
        guard w > 0, h > 0, uvHeight > 0, ySrcStride >= tightStride, uvSrcStride >= tightStride else { return }

        let yTotal = tightStride * h
        let uvTotal = tightStride * (h / 2)
        var out = Data(count: yTotal + uvTotal)
        out.withUnsafeMutableBytes { raw in
            guard let dst = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for row in 0..<h {
                memcpy(dst.advanced(by: row * tightStride), yBase.advanced(by: row * ySrcStride), tightStride)
            }
            let dstUV = dst.advanced(by: yTotal)
            if targetFmt == .nv21 {
                for row in 0..<uvHeight {
                    let sRow = uvBase.advanced(by: row * uvSrcStride)
                    let dRow = dstUV.advanced(by: row * tightStride)
                    for x in stride(from: 0, to: tightStride - 1, by: 2) {
                        dRow[x] = sRow[x + 1]
                        dRow[x + 1] = sRow[x]
                    }
                }
            } else {
                for row in 0..<uvHeight {
                    memcpy(dstUV.advanced(by: row * tightStride), uvBase.advanced(by: row * uvSrcStride), tightStride)
                }
            }
        }

        lock.lock()
        let shouldLogFirst = !loggedFirstFrame
        if shouldLogFirst { loggedFirstFrame = true }
        lock.unlock()
        if shouldLogFirst {
            let pf = CVPixelBufferGetPixelFormatType(pixelBuffer)
            Self.logDiagnostic("firstFrame \(w)x\(h) yStride=\(ySrcStride) uvStride=\(uvSrcStride) tightStride=\(tightStride) srcPixFmt=0x\(String(pf, radix: 16)) dstFmt=\(targetFmt)")
        }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let tsNs: UInt64 = pts.isValid && pts.seconds.isFinite && pts.seconds >= 0
            ? UInt64((pts.seconds * 1_000_000_000.0).rounded())
            : FrameProfiler.nowNs()

        cb(CameraCapturedFrame(
            width: UInt32(w),
            height: UInt32(h),
            stride: UInt32(tightStride),
            pixelFormat: targetFmt,
            timestampNs: tsNs,
            data: out
        ))
    }
}

/// Encodes a tightly-packed NV12/NV21 camera frame to JPEG for `MCAM_SHOT`.
public enum CameraJPEGHelper {
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    public static func encodeNV12ToJPEG(frame: CameraCapturedFrame, quality: UInt32) -> Data? {
        let w = Int(frame.width)
        let h = Int(frame.height)
        let st = Int(frame.stride)
        guard w > 0, h > 0, st >= w, frame.data.count >= st * h + st * (h / 2) else { return nil }

        var pb: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            w,
            h,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            nil,
            &pb
        )
        guard status == kCVReturnSuccess, let pixelBuffer = pb else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        frame.data.withUnsafeBytes { raw in
            guard let src = raw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                  let yDst = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)?.assumingMemoryBound(to: UInt8.self),
                  let uvDst = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1)?.assumingMemoryBound(to: UInt8.self)
            else { return }
            let yDstStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
            let uvDstStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)
            for row in 0..<h {
                memcpy(yDst.advanced(by: row * yDstStride), src.advanced(by: row * st), w)
            }
            let srcUV = src.advanced(by: st * h)
            for row in 0..<(h / 2) {
                let sRow = srcUV.advanced(by: row * st)
                let dRow = uvDst.advanced(by: row * uvDstStride)
                if frame.pixelFormat == .nv21 {
                    for x in stride(from: 0, to: w - 1, by: 2) {
                        dRow[x] = sRow[x + 1]
                        dRow[x + 1] = sRow[x]
                    }
                } else {
                    memcpy(dRow, sRow, w)
                }
            }
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let q = min(1.0, max(0.2, Double(quality > 0 ? quality : 90) / 100.0))
        return ciContext.jpegRepresentation(
            of: ciImage,
            colorSpace: colorSpace,
            options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: q]
        )
    }
}

/// Manages one AF_VSOCK (or Unix socketpair) `MCAM` camera session with drop-stale-frame
/// backpressure (`queue depth = 1`) and guaranteed hardware release on STOP/CLOSE/EOF.
public final class CameraSession: @unchecked Sendable {
    private let fd: Int32
    private let backend: any CameraCaptureBackend
    private let ownerRetention: AnyObject?
    private let closeFileDescriptorOnStop: Bool
    private let isEnabledProvider: @Sendable () -> Bool

    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private var stopped = false
    private var capturing = false
    private var nextSeq: UInt64 = 1
    private var pendingFrame: CameraCapturedFrame?
    private var latestFrame: CameraCapturedFrame?
    private var senderScheduled = false
    private let frameSendQueue = DispatchQueue(label: "org.macmony.vmm.camera.tx", qos: .userInteractive)

    public var onListRequest: (@Sendable () -> Void)?
    public var onOpenRequest: (@Sendable () -> Void)?
    public var onCaptureStateChanged: (@Sendable (Bool) -> Void)?
    public var onFrameSent: (@Sendable () -> Void)?
    public var onFrameDropped: (@Sendable () -> Void)?
    public var onShotSent: (@Sendable () -> Void)?
    public var onDisconnect: (@Sendable (Error?) -> Void)?

    public init(
        fileDescriptor: Int32,
        backend: any CameraCaptureBackend,
        ownerRetention: AnyObject? = nil,
        closeFileDescriptorOnStop: Bool = true,
        isEnabledProvider: @escaping @Sendable () -> Bool = { true }
    ) {
        self.fd = fileDescriptor
        self.backend = backend
        self.ownerRetention = ownerRetention
        self.closeFileDescriptorOnStop = closeFileDescriptorOnStop
        self.isEnabledProvider = isEnabledProvider

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
    }

    deinit {
        stop()
    }

    public func start() {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.runLoop()
        }
    }

    /// Immediately halts active camera capture without tearing down the control socket
    /// (called when user toggles Camera Passthrough OFF live in Settings).
    public func forceStopCapture() {
        stateLock.lock()
        let wasCapturing = capturing
        capturing = false
        pendingFrame = nil
        stateLock.unlock()
        backend.stopCapture()
        if wasCapturing {
            onCaptureStateChanged?(false)
        }
    }

    public func stop() {
        stateLock.lock()
        if stopped {
            stateLock.unlock()
            return
        }
        stopped = true
        let wasCapturing = capturing
        capturing = false
        pendingFrame = nil
        stateLock.unlock()

        backend.close()
        if wasCapturing {
            onCaptureStateChanged?(false)
        }
        _ = Darwin.shutdown(fd, SHUT_RDWR)
        if closeFileDescriptorOnStop {
            _ = Darwin.close(fd)
        }
    }

    private func sendPacket(type: CameraMessageType, flags: UInt32 = 0, payload: Data = Data()) throws {
        stateLock.lock()
        let seq = nextSeq
        nextSeq &+= 1
        stateLock.unlock()

        let header = CameraPacketHeader(
            type: type,
            payloadLength: UInt32(payload.count),
            flags: flags,
            seq: seq
        ).encode()

        writeLock.lock()
        defer { writeLock.unlock() }
        try DisplaySession.writeFully(fd: fd, data: header)
        if !payload.isEmpty {
            try DisplaySession.writeFully(fd: fd, data: payload)
        }
    }

    private func enqueueCapturedFrame(_ frame: CameraCapturedFrame) {
        stateLock.lock()
        guard !stopped && capturing && isEnabledProvider() else {
            stateLock.unlock()
            return
        }
        let dropped = (pendingFrame != nil)
        pendingFrame = frame
        latestFrame = frame
        let shouldSchedule = !senderScheduled
        if shouldSchedule { senderScheduled = true }
        stateLock.unlock()

        if dropped {
            onFrameDropped?()
        }
        if shouldSchedule {
            frameSendQueue.async { [weak self] in
                self?.drainPendingFrames()
            }
        }
    }

    private func drainPendingFrames() {
        while true {
            stateLock.lock()
            guard !stopped && capturing && isEnabledProvider(), let frame = pendingFrame else {
                senderScheduled = false
                stateLock.unlock()
                return
            }
            pendingFrame = nil
            stateLock.unlock()

            let fHdr = CameraFrameHeader(
                width: frame.width,
                height: frame.height,
                stride: frame.stride,
                pixelFormat: frame.pixelFormat,
                timestampNs: frame.timestampNs
            ).encode()
            var payload = Data()
            payload.reserveCapacity(fHdr.count + frame.data.count)
            payload.append(fHdr)
            payload.append(frame.data)
            do {
                try sendPacket(type: .frame, flags: 0, payload: payload)
                onFrameSent?()
            } catch {
                stop()
                return
            }
        }
    }

    private func runLoop() {
        var disconnectError: Error? = nil
        defer {
            stop()
            _ = ownerRetention
            onDisconnect?(disconnectError)
        }

        while true {
            do {
                let hdrData = try DisplaySession.readFully(fd: fd, count: CameraWireProtocol.headerSize)
                let hdr = try CameraPacketHeader.decode(from: hdrData)
                let payload = hdr.payloadLength > 0
                    ? try DisplaySession.readFully(fd: fd, count: Int(hdr.payloadLength))
                    : Data()

                switch hdr.type {
                case .listReq:
                    onListRequest?()
                    let devices = isEnabledProvider() ? backend.listDevices() : []
                    var body = Data()
                    body.reserveCapacity(devices.count * CameraWireProtocol.deviceInfoSize)
                    for dev in devices {
                        body.append(dev.encode())
                    }
                    try sendPacket(type: .listResp, flags: UInt32(devices.count), payload: body)

                case .open:
                    onOpenRequest?()
                    let req = try CameraOpenRequest.decode(from: payload)
                    let resp: CameraOpenResponse
                    if !isEnabledProvider() {
                        resp = CameraOpenResponse(status: -EPERM)
                    } else {
                        resp = backend.open(request: req)
                    }
                    try sendPacket(type: .openResp, flags: resp.status == 0 ? 0 : 1, payload: resp.encode())

                case .start:
                    guard isEnabledProvider() else {
                        try sendPacket(type: .ack, flags: UInt32(EPERM))
                        continue
                    }
                    let ok = backend.startCapture { [weak self] frame in
                        self?.enqueueCapturedFrame(frame)
                    }
                    if ok {
                        stateLock.lock()
                        let changed = !capturing
                        capturing = true
                        stateLock.unlock()
                        if changed { onCaptureStateChanged?(true) }
                    }
                    try sendPacket(type: .ack, flags: ok ? 0 : UInt32(EIO))

                case .stop:
                    forceStopCapture()
                    try sendPacket(type: .ack, flags: 0)

                case .close:
                    stateLock.lock()
                    let wasCapturing = capturing
                    capturing = false
                    pendingFrame = nil
                    latestFrame = nil
                    stateLock.unlock()
                    backend.close()
                    if wasCapturing { onCaptureStateChanged?(false) }
                    try sendPacket(type: .ack, flags: 0)

                case .shot:
                    let req = try CameraShotRequest.decode(from: payload)
                    stateLock.lock()
                    let snap = latestFrame
                    stateLock.unlock()
                    let (respHdr, bytes) = backend.captureStillShot(request: req, latestFrame: snap)
                    var body = respHdr.encode()
                    body.append(bytes)
                    try sendPacket(type: .shotResp, flags: respHdr.status == 0 ? 0 : 1, payload: body)
                    if respHdr.status == 0 {
                        onShotSent?()
                    }

                case .listResp, .openResp, .frame, .shotResp, .ack:
                    break
                }
            } catch DisplayProtocolError.unexpectedEOF {
                disconnectError = nil
                break
            } catch {
                stateLock.lock()
                let wasStopped = stopped
                stateLock.unlock()
                disconnectError = wasStopped ? nil : error
                break
            }
        }
    }
}

/// Host AF_VSOCK listener service managing on-demand `MCAM` camera sessions (default port 5006).
public final class CameraSocketService: NSObject, VZVirtioSocketListenerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let backendFactory: @Sendable () -> any CameraCaptureBackend
    private var _isEnabled: Bool
    private var activeSessions: [ObjectIdentifier: CameraSession] = [:]
    private var capturingSessionIDs: Set<ObjectIdentifier> = []
    private var _stats = CameraTransportStats()

    public var onCaptureStateChanged: (@Sendable (Bool) -> Void)?
    public var onClientConnected: (@Sendable (UInt32) -> Void)?

    public init(
        isEnabled: Bool = false,
        useSyntheticTestCamera: Bool = false
    ) {
        self._isEnabled = isEnabled
        if useSyntheticTestCamera {
            self.backendFactory = { SyntheticTestCameraBackend() }
        } else {
            self.backendFactory = { AVFoundationCameraBackend() }
        }
        super.init()
    }

    public var isEnabled: Bool {
        get {
            lock.lock(); defer { lock.unlock() }
            return _isEnabled
        }
        set {
            lock.lock()
            _isEnabled = newValue
            let sessions = newValue ? [] : Array(activeSessions.values)
            lock.unlock()
            for session in sessions {
                session.forceStopCapture()
            }
        }
    }

    public var stats: CameraTransportStats {
        lock.lock(); defer { lock.unlock() }
        return _stats
    }

    public func stopAll() {
        lock.lock()
        let sessions = Array(activeSessions.values)
        activeSessions.removeAll()
        let wasCapturing = !capturingSessionIDs.isEmpty
        capturingSessionIDs.removeAll()
        _stats.isCapturing = false
        let cb = onCaptureStateChanged
        lock.unlock()
        for session in sessions {
            session.stop()
        }
        if wasCapturing {
            cb?(false)
        }
    }

    public func listener(
        _ listener: VZVirtioSocketListener,
        shouldAcceptNewConnection connection: VZVirtioSocketConnection,
        from socketDevice: VZVirtioSocketDevice
    ) -> Bool {
        let destPort = connection.destinationPort
        let connBox = CameraSocketConnectionBox(connection)
        let session = CameraSession(
            fileDescriptor: connection.fileDescriptor,
            backend: backendFactory(),
            ownerRetention: connBox,
            closeFileDescriptorOnStop: false,
            isEnabledProvider: { [weak self] in self?.isEnabled ?? false }
        )
        let sessionID = ObjectIdentifier(session)

        session.onListRequest = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self._stats.listRequests += 1
            self.lock.unlock()
        }
        session.onOpenRequest = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self._stats.openRequests += 1
            self.lock.unlock()
        }
        session.onCaptureStateChanged = { [weak self] active in
            guard let self else { return }
            self.lock.lock()
            let prevAny = !self.capturingSessionIDs.isEmpty
            if active {
                self.capturingSessionIDs.insert(sessionID)
                self._stats.startCount += 1
            } else {
                self.capturingSessionIDs.remove(sessionID)
                self._stats.stopCount += 1
            }
            let nowAny = !self.capturingSessionIDs.isEmpty
            self._stats.isCapturing = nowAny
            let cb = self.onCaptureStateChanged
            self.lock.unlock()
            if prevAny != nowAny {
                cb?(nowAny)
            }
        }
        session.onFrameSent = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self._stats.framesSent += 1
            self.lock.unlock()
        }
        session.onFrameDropped = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self._stats.framesDropped += 1
            self.lock.unlock()
        }
        session.onShotSent = { [weak self] in
            guard let self else { return }
            self.lock.lock()
            self._stats.shotsSent += 1
            self.lock.unlock()
        }
        session.onDisconnect = { [weak self] _ in
            connBox.closeOnBackground()
            guard let self else { return }
            self.lock.lock()
            self.activeSessions.removeValue(forKey: sessionID)
            let prevAny = !self.capturingSessionIDs.isEmpty
            self.capturingSessionIDs.remove(sessionID)
            let nowAny = !self.capturingSessionIDs.isEmpty
            self._stats.isCapturing = nowAny
            let cb = self.onCaptureStateChanged
            self.lock.unlock()
            if prevAny != nowAny {
                cb?(nowAny)
            }
        }

        lock.lock()
        activeSessions[sessionID] = session
        _stats.connectCount += 1
        let connectCB = onClientConnected
        lock.unlock()

        connectCB?(destPort)
        session.start()
        return true
    }
}

private final class CameraSocketConnectionBox: @unchecked Sendable {
    private let connection: VZVirtioSocketConnection
    init(_ connection: VZVirtioSocketConnection) {
        self.connection = connection
    }
    func closeOnBackground() {
        DispatchQueue.global(qos: .utility).async {
            self.connection.close()
        }
    }
}

private final class BoolBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set(_ newValue: Bool) { lock.lock(); value = newValue; lock.unlock() }
    func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
}
