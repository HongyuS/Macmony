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
    private let onLine: (@Sendable (String) -> Void)?
    private let drainSemaphore = DispatchSemaphore(value: 0)
    private var started = false
    private var readerExited = false

    public init(
        readHandle: FileHandle,
        logFileURL: URL? = nil,
        hilogFileURL: URL? = nil,
        echoToStdout: Bool = true,
        onOutput: (@Sendable (String) -> Void)? = nil,
        onLine: (@Sendable (String) -> Void)? = nil
    ) throws {
        self.readFD = readHandle.fileDescriptor
        self.echoToStdout = echoToStdout
        self.onOutput = onOutput
        self.onLine = onLine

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
            defer {
                if let self {
                    self.lock.lock()
                    self.readerExited = true
                    self.lock.unlock()
                    self.drainSemaphore.signal()
                }
            }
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
        let needsFullOutput = (onOutput != nil)
        let needsLineCallback = (onLine != nil)
        var completedLines: [String] = []

        lock.lock()
        buffer.append(data)
        if buffer.count > Self.maxInMemoryBytes {
            buffer.removeFirst(buffer.count - Self.maxInMemoryBytes)
        }
        if let lh = logHandle {
            try? lh.write(contentsOf: data)
        }
        if hilogHandle != nil || needsLineCallback {
            completedLines = processLinesLocked(data, captureLines: needsLineCallback)
        }
        let accumulated: String? = needsFullOutput ? String(decoding: buffer, as: UTF8.self) : nil
        lock.unlock()

        if echoToStdout {
            let chunkText = String(decoding: data, as: UTF8.self)
            fputs(chunkText, stdout)
            fflush(stdout)
        }
        if let onLine, !completedLines.isEmpty {
            for line in completedLines {
                onLine(line)
            }
        }
        if let accumulated {
            onOutput?(accumulated)
        }
    }

    /// Single-pass O(N) newline splitter for both hilog teeing and `onLine` streaming.
    private func processLinesLocked(_ data: Data, captureLines: Bool) -> [String] {
        pendingLineBuffer.append(data)
        var extracted: [String] = []
        var lineStart = pendingLineBuffer.startIndex

        while let nlIndex = pendingLineBuffer[lineStart...].firstIndex(of: 0x0A) {
            let nextStart = pendingLineBuffer.index(after: nlIndex)
            if let hh = hilogHandle {
                let rawSlice = pendingLineBuffer[lineStart..<nextStart]
                let lineWithNL = String(decoding: rawSlice, as: UTF8.self)
                if Self.isHilogLine(lineWithNL) {
                    try? hh.write(contentsOf: Data(rawSlice))
                }
            }
            if captureLines {
                var contentEnd = nlIndex
                if contentEnd > lineStart {
                    let beforeNL = pendingLineBuffer.index(before: contentEnd)
                    if pendingLineBuffer[beforeNL] == 0x0D {
                        contentEnd = beforeNL
                    }
                }
                extracted.append(String(decoding: pendingLineBuffer[lineStart..<contentEnd], as: UTF8.self))
            }
            lineStart = nextStart
        }

        if lineStart > pendingLineBuffer.startIndex {
            if lineStart == pendingLineBuffer.endIndex {
                pendingLineBuffer.removeAll(keepingCapacity: true)
            } else {
                pendingLineBuffer = Data(pendingLineBuffer[lineStart...])
            }
        }
        return extracted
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
    /// Idempotent: subsequent calls after EOF return immediately without stalling.
    public func waitForDrain(timeoutSeconds: Double = 2.0) {
        lock.lock()
        let shouldWait = started && !readerExited
        lock.unlock()
        if shouldWait {
            let result = drainSemaphore.wait(timeout: .now() + timeoutSeconds)
            if result == .success {
                lock.lock()
                let exited = readerExited
                lock.unlock()
                if exited {
                    drainSemaphore.signal()
                }
            }
        }

        var trailingLine: String?
        lock.lock()
        if !pendingLineBuffer.isEmpty {
            let rawPending = pendingLineBuffer
            pendingLineBuffer.removeAll()
            if let hh = hilogHandle {
                let line = String(decoding: rawPending, as: UTF8.self)
                if Self.isHilogLine(line) {
                    try? hh.write(contentsOf: rawPending)
                }
            }
            if onLine != nil {
                var contentEnd = rawPending.endIndex
                if contentEnd > rawPending.startIndex {
                    let prev = rawPending.index(before: contentEnd)
                    if rawPending[prev] == 0x0D {
                        contentEnd = prev
                    }
                }
                trailingLine = String(decoding: rawPending[rawPending.startIndex..<contentEnd], as: UTF8.self)
            }
        }
        try? logHandle?.synchronize()
        try? logHandle?.close()
        logHandle = nil
        try? hilogHandle?.synchronize()
        try? hilogHandle?.close()
        hilogHandle = nil
        lock.unlock()

        if let trailingLine, let onLine {
            onLine(trailingLine)
        }
    }

    /// Full accumulated UTF-8 decoded serial output captured so far.
    public var capturedText: String {
        lock.lock(); defer { lock.unlock() }
        return String(decoding: buffer, as: UTF8.self)
    }
}
