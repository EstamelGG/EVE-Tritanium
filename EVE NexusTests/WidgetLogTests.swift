import Combine
import Darwin
@testable import EVE_Nexus
import Foundation
import XCTest

final class WidgetLogTests: XCTestCase {
    private func buffer() -> WidgetLogBuffer {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return WidgetLogBuffer(url: url)
    }

    private func entry(_ message: String, date: Date = Date()) -> WidgetLog {
        WidgetLog(date: date, level: .warning, message: message, file: "Example.swift", function: "refresh()", line: 42)
    }

    func testAppAndExtensionUseTheSamePulseStore() throws {
        let buffer = buffer()
        let marker = UUID().uuidString
        let original = entry(marker, date: Date(timeIntervalSinceNow: -600))
        try buffer.append(original)
        let app = expectation(description: "App")
        let widget = expectation(description: "Extension")
        let subscription = Logger.shared.loggerStore.events.sink { event in
            guard case let .messageStored(value) = event, value.message.hasSuffix(marker) else { return }
            XCTAssertEqual(value.label, "com.eve.nexus.widget")
            if value.message == "[Widget][App] \(marker)" {
                XCTAssertEqual(value.level, .info)
                app.fulfill()
            } else {
                XCTAssertEqual(value.message, "[Widget][Extension] \(marker)")
                XCTAssertEqual(value.level, .warning)
                XCTAssertEqual(value.createdAt, original.date)
                XCTAssertEqual(value.file, original.file)
                XCTAssertEqual(value.line, original.line)
                widget.fulfill()
            }
        }
        defer { subscription.cancel() }
        WidgetLog.write(.info, marker)
        Logger.importWidgetLogs(from: buffer)
        wait(for: [app, widget], timeout: 3)
        XCTAssertTrue(try buffer.drain().isEmpty)
    }

    func testDrainSkipsCorruptAndExpiredLinesWithoutReplayingEntries() throws {
        let buffer = buffer()
        try Data("not json\n".utf8).write(to: XCTUnwrap(buffer.url))
        let now = Date()
        try buffer.append(entry("expired", date: now.addingTimeInterval(-86401)))
        let recent = entry("刷新\n失败", date: now)
        try buffer.append(recent)
        XCTAssertEqual(try buffer.drain(now: now), [recent])
        XCTAssertTrue(try buffer.drain(now: now).isEmpty)
        try buffer.append(recent)
        XCTAssertEqual(try buffer.drain(now: now), [recent])
    }

    func testContendedFileIsNotTruncatedOrOverwritten() throws {
        let buffer = buffer()
        let pending = entry("pending")
        try buffer.append(pending)
        let other = try FileHandle(forUpdating: XCTUnwrap(buffer.url))
        defer { try? other.close() }
        XCTAssertEqual(flock(other.fileDescriptor, LOCK_EX | LOCK_NB), 0)
        XCTAssertThrowsError(try buffer.drain())
        XCTAssertThrowsError(try buffer.append(entry("blocked")))
        XCTAssertEqual(flock(other.fileDescriptor, LOCK_UN), 0)
        XCTAssertEqual(try buffer.drain(), [pending])
    }

    func testConcurrentWritersAndBoundedRollover() throws {
        let buffer = buffer()
        let records = (0 ..< 100).map { entry(String($0)) }
        DispatchQueue.concurrentPerform(iterations: records.count) { index in
            do { try buffer.append(records[index]) } catch { XCTFail("\(error)") }
        }
        XCTAssertEqual(Set(try buffer.drain().map(\.message)), Set(records.map(\.message)))
        let large = entry(String(repeating: "x", count: 8192))
        for _ in 0 ..< 40 { try buffer.append(large) }
        let last = entry("last")
        try buffer.append(last)
        XCTAssertLessThanOrEqual(try Data(contentsOf: XCTUnwrap(buffer.url)).count, WidgetLogBuffer.byteLimit)
        let result = try buffer.drain()
        XCTAssertEqual(result.last, last)
        XCTAssertGreaterThan(result.count, 1)
        XCTAssertLessThan(result.count, 41)
    }

    func testErrorReasonExcludesRequestAndCredentialDetails() {
        let error = NSError(domain: NSURLErrorDomain, code: -1001, userInfo: [
            NSLocalizedDescriptionKey: "Bearer secret",
            NSURLErrorFailingURLStringErrorKey: "https://example.org/?token=secret",
        ])
        XCTAssertEqual(WidgetLog.reason(error), "\(NSURLErrorDomain) -1001")
    }
}
