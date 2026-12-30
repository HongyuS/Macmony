import Darwin
import Foundation

/// Captures guest `hvc0` serial output from a `Pipe` in real time, optionally mirroring to stdout,
/// saving raw output to a serial log file, and teeing `[HILOG]` / HarmonyOS hilog lines to a separate file.
public final class SerialConsoleCapture: @unchecked Sendable {
    private static let maxInMemoryBytes = 512 * 1024

    private let lock = NSLock()
    private var buffer = Data()
    private var pendingLineBuffer = Data()
    private var logHandle: FileHandle?
    private var hilogHandle: FileHandle?
    private let readFD: Int32
    private let echoToStdout: Bool
    private let onOutput: (@Sendable (String) -> Void)?
    private let drainSemaphore = DispatchSemaphore(value: 0)
    private var started = false

    public init(
        readHandle: FileHandle,
        logFileURL: URL? = nil,
        hilogFileURL: URL? = nil,
        echoToStdout: Bool = true,
        onOutput: (@Sendable (String) -> Void)? = nil
    ) throws {
        self.readFD = readHandle.fileDescriptor
        self.echoToStdout = echoToStdout
        self.onOutput = onOutput

        if let logFileURL {
            try FileManager.default.createDirectory(
                at: logFileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            FileManager.default.createFile(atPath: logFileURL.path, contents: nil)
            self.logHandle = try FileHandle(forWritingTo: logFileURL)
        }
        if let hilogFileURL {
            try FileManager.default.createDirectory(
                at: hilogFileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            FileManager.default.createFile(atPath: hilogFileURL.path, contents: nil)
            self.hilogHandle = try FileHandle(forWritingTo: hilogFileURL)
        }
    }

    /// Starts the background reader loop. Safe to call once.
    public func start() {
        lock.lock()
        guard !started else {
            lock.unlock()
            return
        }
        started = true
        lock.unlock()

        let fd = self.readFD
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer { self?.drainSemaphore.signal() }
            var chunk = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.read(fd, &chunk, chunk.count)
                if n > 0 {
                    self?.handleChunk(Data(chunk[0..<n]))
                } else if n == 0 {
                    break
                } else {
                    if errno == EINTR { continue }
                    break
                }
            }
        }
    }

    private func handleChunk(_ data: Data) {
        let needsCallback = (onOutput != nil)
        lock.lock()
        buffer.append(data)
        if buffer.count > Self.maxInMemoryBytes {
            buffer.removeFirst(buffer.count - Self.maxInMemoryBytes)
        }
        if let lh = logHandle {
            try? lh.write(contentsOf: data)
        }
        if hilogHandle != nil {
            processHilogLinesLocked(data)
        }
        let accumulated: String? = needsCallback ? String(decoding: buffer, as: UTF8.self) : nil
        lock.unlock()

        if echoToStdout {
            let chunkText = String(decoding: data, as: UTF8.self)
            fputs(chunkText, stdout)
            fflush(stdout)
        }
        if let accumulated {
            onOutput?(accumulated)
        }
    }

    private func processHilogLinesLocked(_ data: Data) {
        guard let hh = hilogHandle else { return }
        pendingLineBuffer.append(data)
        while let nlIndex = pendingLineBuffer.firstIndex(of: 0x0A) {
            let end = pendingLineBuffer.index(after: nlIndex)
            let lineData = pendingLineBuffer.subdata(in: pendingLineBuffer.startIndex..<end)
            pendingLineBuffer.removeSubrange(pendingLineBuffer.startIndex..<end)
            let line = String(decoding: lineData, as: UTF8.self)
            if Self.isHilogLine(line) {
                try? hh.write(contentsOf: lineData)
            }
        }
    }

    /// Recognizes explicit `[HILOG]` prefixes and standard HarmonyOS hilog lines (`MM-DD HH:MM:SS.mmm ...`).
    public static func isHilogLine(_ line: String) -> Bool {
        if line.contains("[HILOG]") || line.hasPrefix("HILOG:") {
            return true
        }
        // Standard HarmonyOS hilog format: "MM-DD HH:MM:SS.mmm  PID  TID L domain/tag: msg"
        let trimmed = line.drop(while: { $0 == "\r" || $0 == " " })
        let bytes = Array(trimmed.utf8)
        if bytes.count >= 18,
           bytes[0] >= 48 && bytes[0] <= 57,
           bytes[1] >= 48 && bytes[1] <= 57,
           bytes[2] == 45, // '-'
           bytes[3] >= 48 && bytes[3] <= 57,
           bytes[4] >= 48 && bytes[4] <= 57,
           bytes[5] == 32, // ' '
           bytes[8] == 58, // ':'
           bytes[11] == 58, // ':'
           bytes[14] == 46 // '.'
        {
            return true
        }
        return false
    }

    /// Waits for the reader loop to observe EOF after the write side of the pipe closes, then flushes log files.
    public func waitForDrain(timeoutSeconds: Double = 2.0) {
        lock.lock()
        let wasStarted = started
        lock.unlock()
        if wasStarted {
            _ = drainSemaphore.wait(timeout: .now() + timeoutSeconds)
        }
        lock.lock()
        if let hh = hilogHandle, !pendingLineBuffer.isEmpty {
            let line = String(decoding: pendingLineBuffer, as: UTF8.self)
            if Self.isHilogLine(line) {
                try? hh.write(contentsOf: pendingLineBuffer)
            }
            pendingLineBuffer.removeAll()
        }
        try? logHandle?.synchronize()
        try? logHandle?.close()
        logHandle = nil
        try? hilogHandle?.synchronize()
        try? hilogHandle?.close()
        hilogHandle = nil
        lock.unlock()
    }

    /// Full accumulated UTF-8 decoded serial output captured so far.
    public var capturedText: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: buffer, as: UTF8.self)
    }
}
