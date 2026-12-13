import Darwin
import Foundation
import OSLog

struct WidgetLog: Codable, Equatable {
    enum Level: String, Codable { case debug, info, warning, error }

    let date: Date
    let level: Level
    let message: String
    let file: String
    let function: String
    let line: UInt

    static func write(
        _ level: Level, _ message: String,
        file: String = #fileID, function: String = #function, line: UInt = #line
    ) {
        let entry = WidgetLog(
            date: Date(), level: level, message: message,
            file: (file as NSString).lastPathComponent, function: function, line: line
        )
        #if DEBUG
            os_log("[Widget] %{private}@", message)
        #endif
        // Each target supplies its own destination. Only the app links Pulse.
        entry.emit()
    }

    // Never include request URLs, OAuth payloads or NSError.userInfo in the shared file.
    static func reason(_ error: Error) -> String {
        if let auth = error as? WidgetAuthorizationError { return String(describing: auth) }
        let nsError = error as NSError
        return "\(nsError.domain) \(nsError.code)"
    }
}

/// The extension can be suspended as soon as it returns a timeline. Append
/// synchronously and release the file lock before decoding or calling Pulse.
struct WidgetLogBuffer {
    static let shared = WidgetLogBuffer(url: FileManager.default
        .containerURL(forSecurityApplicationGroupIdentifier: WidgetStore.appGroup)?
        .appendingPathComponent("WidgetLogs.jsonl"))

    let url: URL?
    private static let lock = NSLock()
    static let byteLimit = 256 * 1024

    private func withFile<T>(_ operation: (FileHandle) throws -> T) throws -> T {
        guard let url else { throw CocoaError(.fileNoSuchFile) }
        return try Self.lock.withLock {
            let fd = open(url.path, O_RDWR | O_CREAT, S_IRUSR | S_IWUSR)
            guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            // Allow a short concurrent read/write to finish, but never wait
            // indefinitely if iOS suspends the other process holding the lock.
            var retries = 5
            while flock(fd, LOCK_EX | LOCK_NB) != 0 {
                guard errno == EWOULDBLOCK, retries > 0 else { throw CocoaError(.fileLocking) }
                retries -= 1
                usleep(1000)
            }
            return try operation(file)
        }
    }

    func append(_ entry: WidgetLog) throws {
        var line = try JSONEncoder().encode(entry)
        line.append(0x0A)
        guard line.count <= Self.byteLimit / 2 else { throw CocoaError(.fileWriteUnknown) }
        try withFile { file in
            let size = try file.seekToEnd()
            if size + UInt64(line.count) > Self.byteLimit {
                // Keep the newest half, dropping the partial line at the cut.
                try file.seek(toOffset: size - UInt64(Self.byteLimit / 2))
                let tail = try file.readToEnd() ?? Data()
                try file.truncate(atOffset: 0)
                try file.seek(toOffset: 0)
                if let newline = tail.firstIndex(of: 0x0A) {
                    try file.write(contentsOf: tail.suffix(from: newline + 1))
                }
            }
            try file.write(contentsOf: line)
        }
    }

    func drain(now: Date = Date()) throws -> [WidgetLog] {
        let data = try withFile { file in
            let data = try file.readToEnd() ?? Data()
            if !data.isEmpty { try file.truncate(atOffset: 0) }
            return data
        }
        let decoder = JSONDecoder()
        let cutoff = now.addingTimeInterval(-86400)
        return data.split(separator: 0x0A).compactMap { line in
            guard let entry = try? decoder.decode(WidgetLog.self, from: line),
                  entry.date >= cutoff, entry.line <= Int32.max else { return nil }
            return entry
        }
    }
}
