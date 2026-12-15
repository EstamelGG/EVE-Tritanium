import XCTest
@testable import EVE_Nexus

final class StorageChartCacheTests: XCTestCase {
    func testChangedVolumesRefreshWithUnchangedSampleTimes() {
        var cache = StorageChartCache()
        cache.update(StorageChartInput(pinId: 1, capacity: 1_000, volumes: [60: 10, 0: 5]))
        let oldMax = cache.maxVolume

        XCTAssertTrue(cache.update(StorageChartInput(pinId: 1, capacity: 1_000, volumes: [60: 800, 0: 500])))
        XCTAssertEqual(cache.samples.map(\.hour), [0, 60])
        XCTAssertEqual(cache.samples.map(\.volume), [500, 800])
        XCTAssertGreaterThan(cache.maxVolume, oldMax)
    }

    func testCapacityChangeRefreshesScale() {
        var cache = StorageChartCache()
        cache.update(StorageChartInput(pinId: 1, capacity: 1_000, volumes: [0: 500]))
        XCTAssertEqual(cache.maxVolume, 1_200)
        cache.update(StorageChartInput(pinId: 1, capacity: 2_000, volumes: [0: 500]))
        XCTAssertEqual(cache.maxVolume, 2_400)
    }

    func testClearingDataRemovesOldSamples() {
        var cache = StorageChartCache()
        cache.update(StorageChartInput(pinId: 1, capacity: 1_000, volumes: [0: 500]))
        XCTAssertTrue(cache.update(StorageChartInput(pinId: 1, capacity: 1_000, volumes: [:])))
        XCTAssertTrue(cache.samples.isEmpty)
        XCTAssertGreaterThan(cache.maxVolume, 0)
    }

    func testUnchangedInputReusesCache() {
        var cache = StorageChartCache()
        let input = StorageChartInput(pinId: 1, capacity: 1_000, volumes: [0: 10])
        XCTAssertTrue(cache.update(input))
        XCTAssertFalse(cache.update(input))
    }

    func testEmptyAndZeroCapacityHaveFinitePositiveRanges() {
        for volumes in [[:], [0: 0.0], [0: 50.0]] {
            var cache = StorageChartCache()
            cache.update(StorageChartInput(pinId: 1, capacity: 0, volumes: volumes))
            XCTAssertTrue(cache.maxVolume.isFinite)
            XCTAssertGreaterThan(cache.maxVolume, 0)
        }
    }
}

extension StorageChartCacheTests {
    private func storagePin() -> Pin.Storage {
        Pin.Storage(
            id: 42, type: .init(id: 1, name: "Storage", volume: 0),
            name: "", designator: "", lastRunTime: nil,
            contents: [.init(id: 2, name: "Product", volume: 0.5): 10],
            capacityUsed: 5, isActive: false, latitude: 0, longitude: 0, status: .static
        )
    }

    func testHistorySamplesAfterAllTransfersAtSameTime() {
        let now = Date()
        let history = StorageVolumeHistory(start: now.addingTimeInterval(-180), now: now)
        let pin = storagePin()
        let transfer = now.addingTimeInterval(-120)
        history.sample(before: transfer, pins: [pin])
        pin.contents.removeAll()
        history.sample(before: transfer, pins: [pin])
        pin.contents = [.init(id: 3, name: "Product", volume: 2): 4]
        history.sample(before: now, pins: [pin])
        XCTAssertEqual(history.volumes[42], [-3: 5, -2: 8, -1: 8])
    }

    func testStoppedStorageHistoryIsBoundedAndExcludesNow() {
        let now = Date()
        let history = StorageVolumeHistory(start: now.addingTimeInterval(-86400 * 31), now: now)
        history.sample(before: now, pins: [storagePin()])
        let samples = history.volumes[42] ?? [:]
        XCTAssertEqual(samples[-31 * 1440], 5)
        XCTAssertLessThanOrEqual(samples.count, 180)
        XCTAssertNil(samples[0])
    }

    func testChartUsesElapsedTimeAcrossDifferentSamplingIntervals() {
        var cache = StorageChartCache()
        cache.update(StorageChartInput(pinId: 1, capacity: 100, volumes: [-180: 2, -90: 3, 0: 5, 60: 4]))
        XCTAssertEqual(cache.position(at: 0), 0.75)
        XCTAssertEqual(cache.position(at: 60), 1)
        XCTAssertEqual(cache.position(at: -180), 0)
    }
}
