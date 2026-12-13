import CloudKit
import Security
import XCTest
@testable import EVE_Nexus

final class CloudSyncTests: XCTestCase {
    private func preferences() throws -> UserDefaults {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    @MainActor
    func testUnifiedOptInKeepsTokensSeparate() throws {
        let defaults = try preferences()
        let sync = CloudSyncController(defaults: defaults)
        XCTAssertFalse(sync.enabled)
        sync.setEnabled(true)
        XCTAssertTrue(sync.enabled)
        XCTAssertFalse(sync.tokens)
        sync.setTokens(true)
        let restored = CloudSyncController(defaults: defaults)
        XCTAssertTrue(restored.enabled)
        XCTAssertTrue(restored.tokens)
        restored.setEnabled(false)
        XCTAssertFalse(restored.enabled)
        restored.setEnabled(true)
        XCTAssertFalse(restored.tokens)
    }

    func testCheckCooldownDebounceAndBackoff() {
        var timing = CloudSyncTiming()
        let now = ContinuousClock.now
        timing.resume(at: now)
        XCTAssertEqual(timing.deadline, now + .seconds(3))
        timing.completed(at: now, full: true, retryAfter: nil)
        timing.resume(at: now + .seconds(179))
        XCTAssertEqual(timing.deadline, now + .seconds(900))
        timing.edited(at: now)
        timing.edited(at: now + .seconds(4))
        XCTAssertEqual(timing.deadline, now + .seconds(9))
        for offset in stride(from: 8, through: 28, by: 4) {
            timing.edited(at: now + .seconds(offset))
        }
        XCTAssertEqual(timing.deadline, now + .seconds(30))
        timing.drain()
        timing.resume(at: now + .seconds(180))
        XCTAssertEqual(timing.deadline, now + .seconds(183))
        timing.completed(at: now, full: true, retryAfter: 0)
        XCTAssertEqual(timing.deadline, now + .seconds(15))
        timing.completed(at: now, full: true, retryAfter: 0)
        XCTAssertEqual(timing.deadline, now + .seconds(30))
        timing.completed(at: now, full: true, retryAfter: 120)
        timing.edited(at: now + .seconds(2))
        timing.resume(at: now + .seconds(3))
        XCTAssertEqual(timing.deadline, now + .seconds(120))
    }

    func testBatchCheckSkipsEmptyAndUnchangedPayloads() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = TestCloudRecordStore(directory: root)
        let defaults = try preferences()
        let store = CloudDatabase(database: database, root: root, defaults: defaults)
        let selected = Set(CloudCollection.allCases)
        for _ in 0 ..< 2 {
            let versions = try await store.versions(for: selected)
            XCTAssertEqual(versions.count, 7)
            for category in selected {
                _ = try await store.sync(category, account: "test", version: versions[category])
            }
        }
        let batches = await database.batches
        let reads = await database.reads
        XCTAssertEqual(batches, [7, 7])
        XCTAssertEqual(reads, 0)
    }

    @MainActor
    func testHomeFeatureSyncMergesVisibilityAndPins() throws {
        let first = try preferences()
        let second = try preferences()
        let encoder = JSONEncoder()
        first.set(try encoder.encode(["market"]), forKey: "hiddenFeatures")
        first.set(try encoder.encode(["market", "fitting"]), forKey: "pinnedFeatures")
        second.set(try encoder.encode(["star_map"]), forKey: "hiddenFeatures")
        second.set(try encoder.encode(["character_skills", "fitting"]), forKey: "pinnedFeatures")
        first.set(true, forKey: "showCorporationAffairs")
        let fromFirst = try CloudCollection.homeEntries(defaults: first)
        let fromSecond = try CloudCollection.homeEntries(defaults: second)
        let merged = try CloudCollection.homeFeatures.merge(local: fromSecond, remote: fromFirst, baseline: [:])
        try CloudCollection.applyHomeEntries(merged, expected: fromSecond, defaults: second)
        let data = try XCTUnwrap(second.data(forKey: "hiddenFeatures"))
        XCTAssertEqual(try HomeFeaturePreferences.hiddenIDs(from: data), ["market", "star_map"])
        XCTAssertTrue(second.bool(forKey: "showCorporationAffairs"))
        let pins = try XCTUnwrap(second.data(forKey: "pinnedFeatures"))
        XCTAssertEqual(try HomeFeaturePreferences.pinnedIDs(from: pins), ["character_skills", "fitting", "market"])
        XCTAssertEqual(try CloudCollection.homeEntries(defaults: second), merged)
        let restored = try CloudCollection.homeFeatures.merge(
            local: merged, remote: [:], baseline: CloudCollection.fingerprints(merged)
        )
        try CloudCollection.applyHomeEntries(restored, expected: merged, defaults: second)
        XCTAssertTrue(try CloudCollection.homeEntries(defaults: second).isEmpty)
        XCTAssertFalse(second.bool(forKey: "showCorporationAffairs"))
        let cleared = try XCTUnwrap(second.data(forKey: "pinnedFeatures"))
        XCTAssertTrue(try HomeFeaturePreferences.pinnedIDs(from: cleared).isEmpty)
    }

    @MainActor
    func testUnpinAndHideMergeIndependentlyWithNewPins() throws {
        let first = try preferences()
        let second = try preferences()
        let encoder = JSONEncoder()
        first.set(try encoder.encode(["market"]), forKey: "pinnedFeatures")
        let initial = try CloudCollection.homeEntries(defaults: first)
        try CloudCollection.applyHomeEntries(initial, expected: [:], defaults: second)
        first.set(try encoder.encode(["market"]), forKey: "hiddenFeatures")
        first.set(try encoder.encode(["market", "planetary"]), forKey: "pinnedFeatures")
        second.removeObject(forKey: "pinnedFeatures")
        let local = try CloudCollection.homeEntries(defaults: first)
        let remote = try CloudCollection.homeEntries(defaults: second)
        let merged = try CloudCollection.homeFeatures.merge(
            local: local, remote: remote, baseline: CloudCollection.fingerprints(initial)
        )
        try CloudCollection.applyHomeEntries(merged, expected: local, defaults: first)
        try CloudCollection.applyHomeEntries(merged, expected: remote, defaults: second)
        for defaults in [first, second] {
            let pins = try XCTUnwrap(defaults.data(forKey: "pinnedFeatures"))
            XCTAssertEqual(try HomeFeaturePreferences.pinnedIDs(from: pins), ["planetary"])
            let hidden = try XCTUnwrap(defaults.data(forKey: "hiddenFeatures"))
            XCTAssertEqual(try HomeFeaturePreferences.hiddenIDs(from: hidden), ["market"])
            XCTAssertEqual(try CloudCollection.homeEntries(defaults: defaults), merged)
        }
    }

    @MainActor
    func testHomeFeatureSyncRejectsStaleChangesAndProtectedKeys() throws {
        let defaults = try preferences()
        defaults.set(try JSONEncoder().encode(["market", "legacy"]), forKey: "hiddenFeatures")
        let current = try CloudCollection.homeEntries(defaults: defaults)
        XCTAssertEqual(Set(current.keys), ["market"])
        XCTAssertThrowsError(try CloudCollection.applyHomeEntries([:], expected: [:], defaults: defaults))
        for key in ["settings", "pinnedFeatures", "CloudSync.tokens", "pin.settings", "pin.unknown", "pin."] {
            XCTAssertThrowsError(try CloudCollection.homeFeatures.validate([key: Data(key.utf8)]))
        }
        XCTAssertEqual(try CloudCollection.homeEntries(defaults: defaults), current)
        defaults.set(try JSONEncoder().encode(["legacy", "planetary"]), forKey: "pinnedFeatures")
        XCTAssertThrowsError(try CloudCollection.applyHomeEntries([:], expected: current, defaults: defaults))
        let updated = try CloudCollection.homeEntries(defaults: defaults)
        XCTAssertEqual(Set(updated.keys), ["market", "pin.planetary"])
        try CloudCollection.applyHomeEntries([:], expected: updated, defaults: defaults)
        let data = try XCTUnwrap(defaults.data(forKey: "hiddenFeatures"))
        XCTAssertEqual(try HomeFeaturePreferences.hiddenIDs(from: data), ["legacy"])
        let pins = try XCTUnwrap(defaults.data(forKey: "pinnedFeatures"))
        XCTAssertEqual(try HomeFeaturePreferences.pinnedIDs(from: pins), ["legacy"])
    }

    func testInitialUnionAndSubsequentDeletesAndEdits() throws {
        let collection = CloudCollection.market
        let original = Data("old".utf8)
        let edited = Data("new".utf8)
        let initial = try collection.merge(local: ["1": original], remote: ["2": original], baseline: [:])
        XCTAssertEqual(initial, ["1": original, "2": original])
        let baseline = CloudCollection.fingerprints(initial)
        XCTAssertTrue(try collection.merge(local: ["1": original], remote: ["2": original], baseline: baseline).isEmpty)
        let changes = try collection.merge(local: ["1": edited], remote: ["2": edited], baseline: baseline)
        XCTAssertEqual(changes, ["1": edited, "2": edited])
        XCTAssertEqual(try collection.merge(local: initial, remote: changes, baseline: baseline), changes)
    }

    func testConcurrentPlansChooseLatestAndRejectInvalidKeys() throws {
        let id = UUID()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .formatted(DateFormatter.iso8601Full)
        func plan(_ name: String, _ seconds: TimeInterval) throws -> Data {
            try encoder.encode(SkillPlanData(id: id, name: name, lastUpdated: Date(timeIntervalSince1970: seconds), skills: ["123:2"]))
        }
        let collection = CloudCollection.plans
        let remote = try plan("remote", 300)
        let newer = [id.uuidString: remote]
        let older = [id.uuidString: try plan("local", 200)]
        let baseline = CloudCollection.fingerprints([id.uuidString: try plan("original", 100)])
        var backups = [Data]()
        let merged = try collection.merge(local: older, remote: newer, baseline: baseline) { data, fromCloud in
            XCTAssertFalse(fromCloud)
            backups.append(data)
        }
        XCTAssertEqual(merged, newer)
        XCTAssertEqual(backups, Array(older.values))
        XCTAssertEqual(try collection.merge(local: newer, remote: older, baseline: baseline), newer)
        XCTAssertEqual(try collection.merge(local: [:], remote: newer, baseline: baseline), newer)
        let tied = [id.uuidString: try plan("tie", 300)]
        XCTAssertEqual(
            try collection.merge(local: tied, remote: newer, baseline: baseline),
            try collection.merge(local: newer, remote: tied, baseline: baseline)
        )
        try collection.validate(merged)
        XCTAssertThrowsError(try collection.validate(["../other": remote]))
        XCTAssertThrowsError(try collection.validate([UUID().uuidString: remote]))
        XCTAssertThrowsError(try collection.validate(["order": Data()]))
    }

    func testLegacyDocumentsMigrateOnceWithStableIDsAndOriginalDates() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try preferences()
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let fixtures: [(CloudCollection, String, String)] = [
            (.plans, "SkillPlans/legacy.json", """
            {"name":"Plan","lastUpdated":"2023-11-14T22:13:20.000Z","skills":["123:2"],"custom":true}
            """),
            (.fittings, "Fitting/local_fitting_123.json", """
            {"fitting_id":123,"name":"Fit","description":"","ship_type_id":587,"items":[],"custom":true}
            """),
        ]
        for (collection, path, json) in fixtures {
            var previous: CloudCollection.Entries?
            for device in ["first", "second"] {
                let directory = root.appendingPathComponent(device)
                let file = directory.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data(json.utf8).write(to: file)
                try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
                let migrated = try collection.readFiles(root: directory, defaults: defaults)
                XCTAssertEqual(migrated.entries.count, 1)
                let key = try XCTUnwrap(migrated.entries.keys.first)
                XCTAssertNotNil(UUID(uuidString: key))
                XCTAssertEqual(migrated.dates[key], date)
                let data = try XCTUnwrap(migrated.entries[key])
                let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                XCTAssertEqual(object["custom"] as? Bool, true)
                try collection.validate(migrated.entries)
                XCTAssertEqual(try collection.readFiles(root: directory, defaults: defaults).entries, migrated.entries)
                if let previous { XCTAssertEqual(previous, migrated.entries) }
                previous = migrated.entries
            }
        }
    }

    func testPrefixedPlanNamesKeepOriginalUUID() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        for prefix in ["public_", "123456_", ""] {
            let defaults = try preferences()
            let directory = root.appendingPathComponent(prefix + "device/SkillPlans")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent("\(prefix)\(id).json")
            let data = Data("""
            {"name":"\(prefix)Plan","lastUpdated":"2023-11-14T22:13:20.000Z","skills":["123:2"]}
            """.utf8)
            try data.write(to: url)
            XCTAssertTrue(DocumentMigration.run(root: directory.deletingLastPathComponent(), defaults: defaults).isEmpty)
            let target = directory.appendingPathComponent("\(id).json")
            XCTAssertEqual(try CloudCollection.plans.identifier(for: Data(contentsOf: target)), id.uuidString)
            let backups = directory.appendingPathComponent("MigrationBackups")
            let folders = try FileManager.default.contentsOfDirectory(at: backups, includingPropertiesForKeys: nil)
            XCTAssertEqual(folders.count, 1)
            let backup = try XCTUnwrap(folders.first).appendingPathComponent(url.lastPathComponent)
            XCTAssertEqual(try Data(contentsOf: backup), data)
            let renamed = SkillPlan(id: id, name: "Renamed", skills: [], lastUpdated: Date())
            let manager = SkillPlanFileManager(directory: directory)
            try manager.saveSkillPlan(characterId: 0, plan: renamed, databaseManager: .shared)
            XCTAssertEqual(try Set(FileManager.default.contentsOfDirectory(atPath: directory.path)), [target.lastPathComponent, "MigrationBackups"])
            XCTAssertEqual(manager.loadPlanNames().map(\.name), ["Renamed"])
            SkillPlanFileManager(directory: directory).deleteSkillPlan(characterId: 0, plan: renamed)
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        }
    }

    func testDeletedFileStaysDeletedAfterRestoreAndConcurrentEditWins() throws {
        let collection = CloudCollection.fittings
        let id = UUID()
        let key = id.uuidString
        let original = LocalFitting(description: "", fitting_id: id, items: [], name: "Fit", ship_type_id: 587)
        let data = try JSONEncoder().encode(original)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let originalFile = CloudCollection.Snapshot(entries: [key: data], dates: [key: start])
        let first = try collection.reconcile(local: originalFile, remote: CloudArchive(), baseline: [:])
        let baseline = CloudCollection.fingerprints(first.entries)
        let now = start.addingTimeInterval(60)
        let deleted = try collection.reconcile(local: .init(), remote: first, baseline: baseline, now: now)
        XCTAssertEqual(deleted.deletions, [key: now])
        XCTAssertTrue(deleted.entries.isEmpty)
        var backups = [Data]()
        let restored = try collection.reconcile(local: originalFile, remote: deleted, baseline: [:], now: now) { data, cloud in
            XCTAssertFalse(cloud)
            backups.append(data)
        }
        XCTAssertEqual(restored, deleted)
        XCTAssertEqual(backups, [data])
        let edited = try JSONEncoder().encode(original.renamed("Edited offline"))
        let changed = CloudCollection.Snapshot(entries: [key: edited], dates: [key: start.addingTimeInterval(10)])
        let merged = try collection.reconcile(local: changed, remote: deleted, baseline: baseline, now: now)
        XCTAssertEqual(merged.entries[key], edited)
        XCTAssertTrue(merged.deletions.isEmpty)
        let reverse = try collection.reconcile(local: .init(), remote: merged, baseline: baseline, now: now)
        XCTAssertEqual(reverse, merged)
        let expired = try collection.reconcile(
            local: .init(), remote: deleted, baseline: [:], now: now.addingTimeInterval(90 * 86400)
        )
        XCTAssertEqual(expired, CloudArchive())
    }

    func testOrderConflictUsesLastDragAndRemovesDeletedIDs() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try preferences()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .formatted(DateFormatter.iso8601Full)
        let first = AttributeCompare(name: "A")
        let second = AttributeCompare(name: "B")
        let entries = [first.id.uuidString: try encoder.encode(first), second.id.uuidString: try encoder.encode(second)]
        let collection = CloudCollection.attributes
        try collection.applyFiles(entries, expected: [:], root: root, defaults: defaults)
        let early = Date(timeIntervalSince1970: 1_700_000_000)
        let late = early.addingTimeInterval(5)
        collection.saveOrder([first.id.uuidString, second.id.uuidString], defaults: defaults, date: early)
        let left = try collection.readFiles(root: root, defaults: defaults)
        collection.saveOrder([second.id.uuidString, UUID().uuidString, first.id.uuidString], defaults: defaults, date: late)
        let right = try collection.readFiles(root: root, defaults: defaults)
        let baseline = CloudCollection.fingerprints(entries)
        func reconcile(_ local: CloudCollection.Snapshot, _ remote: CloudCollection.Snapshot) throws -> CloudArchive {
            try collection.reconcile(
                local: local, remote: CloudArchive(entries: remote.entries, dates: remote.dates), baseline: baseline
            )
        }
        let result = try reconcile(left, right)
        XCTAssertEqual(result, try reconcile(right, left))
        XCTAssertEqual(result.entries["order"], try encoder.encode([second.id, first.id]))
        try collection.applyFiles(result.entries, expected: right.entries, root: root, defaults: defaults, dates: result.dates)
        let local = try collection.readFiles(root: root, defaults: defaults)
        XCTAssertEqual(local.dates["order"], late)
        XCTAssertEqual(try collection.reconcile(local: local, remote: result, baseline: baseline), result)
    }

    func testInvalidArchiveDoesNotReplaceLocalFiles() throws {
        let collection = CloudCollection.fittings
        let id = UUID()
        let fitting = LocalFitting(description: "", fitting_id: id, items: [], name: "Fit", ship_type_id: 587)
        let entries = [id.uuidString: try JSONEncoder().encode(fitting)]
        let dates = [id.uuidString: Date()]
        let invalid = [
            CloudArchive(version: 2),
            CloudArchive(entries: entries),
            CloudArchive(entries: entries, dates: dates, deletions: dates),
            CloudArchive(deletions: ["../bad": Date()]),
        ]
        for archive in invalid {
            XCTAssertThrowsError(try collection.reconcile(local: .init(), remote: archive, baseline: [:]))
        }
    }

    func testPersonalSyncLogExcludesFileContentsAndRawIdentifiers() throws {
        let id = UUID().uuidString
        let secret = Data("private-plan-name".utf8)
        let previous = [id: secret, "order": Data(), "private-key": secret]
        let updated = [id: Data(), "order": secret, "123456789012": secret]
        let message = CloudSyncLog.changes(from: previous, to: updated)
        let code = try XCTUnwrap(CloudSyncLog.fileCode(id))
        XCTAssertEqual(code, CloudSyncLog.fileCode(id.lowercased()))
        XCTAssertTrue(message.contains("新增 1，更新 1 [\(code)]，删除 1，排序已变更"))
        for value in [id, "private-plan-name", "private-key", "123456789012"] {
            XCTAssertFalse(message.contains(value))
        }
        let error = CKError(.permissionFailure, userInfo: [NSLocalizedDescriptionKey: "private-account"])
        XCTAssertEqual(CloudSyncLog.failure(error), "CloudKit \(CKError.Code.permissionFailure.rawValue)")
    }

    func testInvalidArgumentsLogDistinguishesProductionSchemaWithoutLeakingServerMessages() {
        let missing = CKError(.invalidArguments, userInfo: [
            NSLocalizedFailureReasonErrorKey: "Cannot create new type NexusCollection in production schema: private-account",
        ])
        XCTAssertEqual(CloudSyncLog.diagnostic(missing), "CloudKit 12 (invalidArguments)，生产环境缺少记录类型 NexusCollection")
        let field = NSError(domain: "fixture", code: 2006, userInfo: [
            NSLocalizedDescriptionKey: "Cannot create or modify field 'payload' in record 'NexusCollection' in production schema: private-account",
        ])
        let nested = CKError(.invalidArguments, userInfo: [NSUnderlyingErrorKey: field])
        XCTAssertEqual(CloudSyncLog.diagnostic(nested), "CloudKit 12 (invalidArguments)，生产环境拒绝字段变更，请检查 NexusCollection.payload (Asset)")
        let unknown = CKError(.invalidArguments, userInfo: [NSLocalizedDescriptionKey: "private-account"])
        XCTAssertEqual(CloudSyncLog.diagnostic(unknown), "CloudKit 12 (invalidArguments)")
        XCTAssertEqual(CloudSyncLog.failure(missing), "CloudKit 12")
    }

    func testMissingCloudRecordIsRecognizedOnlyForRequestedID() {
        let id = CKRecord.ID(recordName: "plans")
        let missing = CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: [id: CKError(.unknownItem)]])
        XCTAssertEqual((PrivateCloudRecordStore.itemError(missing, id: id) as? CKError)?.code, .unknownItem)
        let other = CKRecord.ID(recordName: "other")
        XCTAssertEqual((PrivateCloudRecordStore.itemError(missing, id: other) as? CKError)?.code, .partialFailure)
        let denied = CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: [id: CKError(.permissionFailure)]])
        XCTAssertEqual((PrivateCloudRecordStore.itemError(denied, id: id) as? CKError)?.code, .permissionFailure)
    }

    @MainActor
    func testQueuedPlanUploadSurvivesLeavingForeground() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try preferences()
        let database = TestCloudRecordStore(directory: root)
        let store = CloudDatabase(database: database, root: root, defaults: defaults)
        let controller = CloudSyncController(defaults: defaults, store: store, accountID: { "fixture" })
        defer { controller.setEnabled(false) }
        controller.setEnabled(true)
        controller.setForeground(true)
        controller.schedule(immediate: true)
        for _ in 0 ..< 100 where controller.lastSync == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNotNil(controller.lastSync)
        XCTAssertEqual(controller.status, "synced")
        let id = UUID()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .formatted(DateFormatter.iso8601Full)
        let plan = try encoder.encode(SkillPlanData(id: id, name: "Plan", lastUpdated: Date(), skills: []))
        try CloudCollection.plans.applyFiles([id.uuidString: plan], expected: [:], root: root, defaults: defaults)
        controller.localDataChanged(.market)
        controller.localDataChanged(.plans)
        controller.localDataChanged(.plans)
        XCTAssertEqual(controller.status, "pending")
        controller.setForeground(false)
        for _ in 0 ..< 150 where controller.results[.plans] == nil || controller.results[.market] == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard case .synced(1) = controller.results[.plans] else { return XCTFail("Pending plan was not synced") }
        guard case .synced(0) = controller.results[.market] else { return XCTFail("Pending market check was skipped") }
        let batches = await database.batches
        XCTAssertEqual(batches, [2])
        let remote = try Data(contentsOf: root.appendingPathComponent("nexus-snapshot-v1-plans"))
        XCTAssertEqual(try PropertyListDecoder().decode(CloudArchive.self, from: remote).entries[id.uuidString], plan)
    }

    private func marketStructure(_ id: Int) -> MarketStructure {
        MarketStructure(
            structureId: id, structureName: "Structure \(id)", characterId: 101, characterName: "Pilot",
            systemId: 30000142, regionId: 10000002, security: 0.9,
            addedDate: Date(timeIntervalSince1970: 1_700_000_000), structureTypeId: 35834
        )
    }

    @MainActor
    func testMasterSwitchSyncsAllCollectionsWithoutTokens() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try preferences()
        let database = TestCloudRecordStore(directory: root)
        let store = CloudDatabase(database: database, root: root, defaults: defaults)
        let controller = CloudSyncController(defaults: defaults, store: store, accountID: { "fixture" })
        defer { controller.setEnabled(false) }
        controller.setEnabled(true)
        XCTAssertFalse(controller.tokens)
        let structure = marketStructure(1_023_456_789_001)
        try MarketStructureStore.save([structure], root: root, defaults: defaults, orderDate: Date())
        controller.setForeground(true)
        controller.schedule(immediate: true)
        for _ in 0 ..< 100 where controller.lastSync == nil {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(Set(controller.results.keys), Set(CloudCollection.allCases))
        guard case .synced(1) = controller.results[.marketStructures],
              case .synced(0) = controller.results[.market]
        else { return XCTFail("Market structures and watchlists must sync independently") }
        let record = root.appendingPathComponent("nexus-snapshot-v1-marketStructures")
        let uploaded = try Data(contentsOf: record)
        let archive = try PropertyListDecoder().decode(CloudArchive.self, from: uploaded)
        XCTAssertNotNil(archive.entries[structure.cloudID.uuidString])
        controller.setEnabled(false)
        controller.localDataChanged(.marketStructures)
        XCTAssertFalse(controller.enabled)
        XCTAssertTrue(controller.results.isEmpty)
        XCTAssertEqual(try Data(contentsOf: record), uploaded)
    }

    func testStructureSyncMergesByStructureIDAndPreservesOrderAndCharacter() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = TestCloudRecordStore(directory: root)
        let left = root.appendingPathComponent("left")
        let right = root.appendingPathComponent("right")
        let firstDefaults = try preferences()
        let secondDefaults = try preferences()
        let first = CloudDatabase(database: database, root: left, defaults: firstDefaults)
        let second = CloudDatabase(database: database, root: right, defaults: secondDefaults)
        let shared = marketStructure(1_023_456_789_001)
        let duplicate = marketStructure(shared.structureId)
        let other = marketStructure(1_023_456_789_002)
        let third = marketStructure(1_023_456_789_003)
        let now = Date()
        try MarketStructureStore.save([other, shared], root: left, defaults: firstDefaults, orderDate: now)
        try MarketStructureStore.save([duplicate, third], root: right, defaults: secondDefaults, orderDate: now.addingTimeInterval(-60))
        _ = try await first.sync(.marketStructures, account: "test")
        _ = try await second.sync(.marketStructures, account: "test")
        _ = try await first.sync(.marketStructures, account: "test")
        XCTAssertEqual(try MarketStructureStore.load(root: left).map(\.structureId), [other, shared, third].map(\.structureId))
        let merged = try MarketStructureStore.load(root: right)
        XCTAssertEqual(merged.map(\.structureId), [other, shared, third].map(\.structureId))
        XCTAssertEqual(merged[1].id, duplicate.id)
        var changed = merged[1]
        changed.characterId = 202
        changed.characterName = "Another pilot"
        changed.modifiedAt = now.addingTimeInterval(5)
        try MarketStructureStore.save([third, changed], root: right, defaults: secondDefaults, orderDate: now.addingTimeInterval(5))
        _ = try await second.sync(.marketStructures, account: "test")
        _ = try await first.sync(.marketStructures, account: "test")
        let final = try MarketStructureStore.load(root: left)
        XCTAssertEqual(final.map(\.structureId), [third.structureId, shared.structureId])
        XCTAssertEqual(final.last?.id, shared.id)
        XCTAssertEqual(final.last?.characterId, 202)
        XCTAssertEqual(final.last?.characterName, "Another pilot")
        try MarketStructureStore.save([], root: left, defaults: firstDefaults, orderDate: now)
        _ = try await first.sync(.marketStructures, account: "test")
        _ = try await second.sync(.marketStructures, account: "test")
        XCTAssertTrue(try MarketStructureStore.load(root: right).isEmpty)
    }

    func testStructureSyncProtectsConcurrentEditsAndUnreadableFiles() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try preferences()
        let structure = marketStructure(1_023_456_789_001)
        try MarketStructureStore.save([structure], root: root, defaults: defaults, orderDate: nil)
        XCTAssertThrowsError(try CloudCollection.marketStructures.applyFiles([:], expected: [:], root: root, defaults: defaults))
        XCTAssertEqual(try MarketStructureStore.load(root: root), [structure])
        let url = root.appendingPathComponent("Structure_Market/selected_structures.json")
        let invalid = Data("invalid".utf8)
        try invalid.write(to: url)
        XCTAssertThrowsError(try CloudCollection.marketStructures.readFiles(root: root, defaults: defaults))
        XCTAssertEqual(try Data(contentsOf: url), invalid)
    }

    func testPersonalDataSyncAcrossTwoInstallations() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = TestCloudRecordStore(directory: root)
        let firstRoot = root.appendingPathComponent("first")
        let secondRoot = root.appendingPathComponent("second")
        let firstDefaults = try preferences()
        let secondDefaults = try preferences()
        let first = CloudDatabase(database: database, root: firstRoot, defaults: firstDefaults)
        let second = CloudDatabase(database: database, root: secondRoot, defaults: secondDefaults)
        let id = UUID()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .formatted(DateFormatter.iso8601Full)
        let fixtures: [CloudCollection: Data] = [
            .plans: try encoder.encode(SkillPlanData(id: id, name: "Plan", lastUpdated: Date(), skills: ["3300:1"])),
            .fittings: try encoder.encode(LocalFitting(description: "", fitting_id: id, items: [], name: "Fit", ship_type_id: 587)),
            .market: try encoder.encode(MarketQuickbar(id: id, name: "Market", locationID: 10000002)),
            .attributes: try encoder.encode(AttributeCompare(id: id, name: "Compare")),
        ]
        for (collection, document) in fixtures {
            var entries = [id.uuidString: document]
            if collection.fileLayout.order != nil {
                entries["order"] = try encoder.encode([id])
            }
            let empty = try await second.sync(collection, account: "test")
            XCTAssertEqual(empty.count, 0)
            try collection.applyFiles(entries, expected: [:], root: firstRoot, defaults: firstDefaults)
            let uploaded = try await first.sync(collection, account: "test")
            let downloaded = try await second.sync(collection, account: "test")
            XCTAssertEqual(uploaded.count, 1)
            XCTAssertEqual(downloaded.count, 1)
            XCTAssertEqual(try collection.readFiles(root: secondRoot, defaults: secondDefaults).entries, entries)
        }
        let manager = SkillPlanFileManager(directory: secondRoot.appendingPathComponent("SkillPlans"))
        XCTAssertEqual(manager.loadSkillPlans(characterId: 0).map(\.id), [id])
        let before = await database.payloadReads
        _ = try await second.sync(.plans, account: "test")
        let cached = await database.payloadReads
        XCTAssertEqual(cached, before)
        _ = try await second.sync(.plans, account: "test", forceFetch: true)
        let manual = await database.payloadReads
        XCTAssertEqual(manual, before + 1)
        let previous = try CloudCollection.plans.readFiles(root: secondRoot, defaults: secondDefaults)
        let edited = try encoder.encode(SkillPlanData(id: id, name: "New", lastUpdated: Date(), skills: []))
        try CloudCollection.plans.applyFiles([id.uuidString: edited], expected: previous.entries, root: secondRoot, defaults: secondDefaults)
        _ = try await second.sync(.plans, account: "test")
        _ = try await first.sync(.plans, account: "test")
        XCTAssertEqual(try CloudCollection.plans.readFiles(root: firstRoot, defaults: firstDefaults).entries[id.uuidString], edited)
        try CloudCollection.plans.applyFiles([:], expected: [id.uuidString: edited], root: firstRoot, defaults: firstDefaults)
        _ = try await first.sync(.plans, account: "test")
        let afterDelete = try await second.sync(.plans, account: "test", forceFetch: true)
        XCTAssertEqual(afterDelete.count, 0)
        XCTAssertTrue(manager.loadSkillPlans(characterId: 0).isEmpty)
    }

    func testRetryOnlyOnConcurrentCloudWrites() async throws {
        var attempts = 0
        try await CloudDatabase.retryConflicts {
            attempts += 1
            if attempts == 1 { throw CKError(.serverRecordChanged) }
            if attempts == 2 {
                throw CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: ["id": CKError(.serverRecordChanged)]])
            }
        }
        XCTAssertEqual(attempts, 3)
        for code in [CKError.Code.networkUnavailable, .serverRecordChanged] {
            attempts = 0
            do {
                try await CloudDatabase.retryConflicts {
                    attempts += 1
                    throw CKError(code)
                }
                XCTFail("Expected a CloudKit error")
            } catch let error as CKError {
                XCTAssertEqual(error.code, code)
                XCTAssertEqual(attempts, code == .serverRecordChanged ? 4 : 1)
            }
        }
    }

    func testFittingAndFileDateSurviveUploadAndDownload() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try preferences()
        let id = UUID()
        let collection = CloudCollection.fittings
        func fitting(_ name: String) throws -> CloudCollection.Entries {
            [id.uuidString: try JSONEncoder().encode(LocalFitting(
                description: "", fitting_id: id, items: [], name: name, ship_type_id: 587
            ))]
        }
        let local = try fitting("local")
        let remote = try fitting("remote")
        let earlier = Date(timeIntervalSince1970: 1_700_000_000)
        let later = earlier.addingTimeInterval(60)
        let archive = CloudArchive(entries: remote, dates: [id.uuidString: later])
        let payload = try PropertyListEncoder().encode(archive)
        let merged = try collection.reconcile(
            local: .init(entries: local, dates: [id.uuidString: earlier]),
            remote: PropertyListDecoder().decode(CloudArchive.self, from: payload), baseline: [:]
        )
        XCTAssertEqual(merged, archive)
        try collection.applyFiles(merged.entries, expected: [:], root: root, defaults: defaults, dates: merged.dates)
        let downloaded = try collection.readFiles(root: root, defaults: defaults)
        XCTAssertEqual(downloaded.entries, remote)
        XCTAssertEqual(downloaded.dates[id.uuidString], later)
    }

    func testWatchlistEditsMergeIndependentlyAndDoNotResurrectDeletes() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first.json")
        let second = root.appendingPathComponent("second.json")
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        var local = MarketQuickbar(name: "Initial", items: [.init(typeID: 1), .init(typeID: 2)])
        local.lastUpdated = start
        var remote = local
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .formatted(DateFormatter.iso8601Full)
        let original = try encoder.encode(local)
        try original.write(to: first)
        try original.write(to: second)
        local.items = [.init(typeID: 1, quantity: 5), .init(typeID: 3)]
        try local.saveWatchlist(to: first, now: start.addingTimeInterval(10))
        remote.items[0].quantity = 9
        remote.items.append(.init(typeID: 4))
        remote.locationID = 10000043
        try remote.saveWatchlist(to: second, now: start.addingTimeInterval(20))
        local.name = "Renamed"
        try local.saveWatchlist(to: first, now: start.addingTimeInterval(30))
        let key = local.id.uuidString
        let baseline = CloudCollection.fingerprints([key: original])
        let left = [key: try Data(contentsOf: first)]
        let right = [key: try Data(contentsOf: second)]
        let merged = try CloudCollection.market.merge(local: left, remote: right, baseline: baseline)
        XCTAssertEqual(merged, try CloudCollection.market.merge(local: right, remote: left, baseline: baseline))
        let list = try MarketQuickbar.decodeList(XCTUnwrap(merged[key]))
        XCTAssertEqual(list.items, [.init(typeID: 1, quantity: 9), .init(typeID: 3), .init(typeID: 4)])
        XCTAssertEqual(list.locationID, 10000043)
        XCTAssertEqual(list.name, "Renamed")
        XCTAssertEqual(try CloudCollection.market.merge(local: left, remote: merged, baseline: baseline), merged)
    }

    func testLegacyAttributeListsMergeWithoutHistory() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .formatted(DateFormatter.iso8601Full)
        let first = AttributeCompare(name: "List", items: [.init(typeID: 1)])
        let second = AttributeCompare(id: first.id, name: "List", items: [.init(typeID: 2)])
        let data = try AttributeCompare.mergeLists(newer: encoder.encode(second), older: encoder.encode(first))
        XCTAssertEqual(Set(try AttributeCompare.decodeList(data).items.map(\.typeID)), [1, 2])
    }

    func testLegacyMarketLocationAndLimitDuringMerge() throws {
        let id = UUID()
        let old = Data("""
        {"id":"\(id.uuidString)","name":"Old","regionID":10000043,"marketLocation":"region_id:10000043",
        "items":[{"typeID":1,"quantity":7}],"lastUpdated":"2023-11-14T22:13:20.000Z"}
        """.utf8)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .formatted(DateFormatter.iso8601Full)
        let count = MarketClipboardParser.maxImportDistinctTypeCount
        let list = MarketQuickbar(id: id, name: "New", items: (2 ... count + 1).map { QuickbarItem(typeID: $0) })
        let current = try encoder.encode(list)
        XCTAssertEqual(try MarketQuickbar.decodeList(old).locationID, 10000043)
        XCTAssertThrowsError(try MarketQuickbar.mergeLists(newer: current, older: old)) { error in
            XCTAssertEqual(error as? WatchlistMergeError, .tooManyItems)
        }
    }

    func testUnreadableLegacyPlanIsNeverDeleted() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("SkillPlans")
        let manager = SkillPlanFileManager(directory: directory)
        let url = directory.appendingPathComponent("invalid.json")
        let original = Data("incomplete".utf8)
        try original.write(to: url)
        XCTAssertThrowsError(try CloudCollection.plans.readFiles(root: root, defaults: preferences()))
        XCTAssertTrue(manager.loadSkillPlans(characterId: 0).isEmpty)
        XCTAssertEqual(try Data(contentsOf: url), original)
    }

    func testConflictBackupsRestoreInPlaceExpireAndIsolateAccounts() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try preferences()
        let storage = CloudConflictBackups(account: "first", root: root)
        let id = UUID()
        let first = LocalFitting(description: "", fitting_id: id, items: [], name: "First", ship_type_id: 587)
        let original = try JSONEncoder().encode(first)
        let updated = try JSONEncoder().encode(first.renamed("Second"))
        try storage.save(original, collection: .fittings)
        try storage.save(original, collection: .fittings)
        XCTAssertEqual(try storage.list().count, 1)
        let backup = try XCTUnwrap(storage.list().first)
        XCTAssertTrue(try CloudConflictBackups(account: "second", root: root).list().isEmpty)
        try CloudCollection.fittings.applyFiles([id.uuidString: updated], expected: [:], root: root, defaults: defaults)
        try storage.restore(backup, root: root, defaults: defaults)
        let files = try CloudCollection.fittings.readFiles(root: root, defaults: defaults)
        XCTAssertEqual(files.entries, [id.uuidString: original])
        XCTAssertEqual(Set(try storage.list().map(\.name)), ["First", "Second"])
        CloudConflictBackups.pruneExpired(root: root, now: Date().addingTimeInterval(8 * 86400))
        XCTAssertTrue(try storage.list().isEmpty)
    }

    func testFileRoundTripsAndLocalEditsDuringNetworkRequest() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = try preferences()
        let id = UUID()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .formatted(DateFormatter.iso8601Full)
        let fitting = LocalFitting(description: "", fitting_id: id, items: [], name: "Test", ship_type_id: 587)
        let fixtures: [CloudCollection: Data] = [
            .plans: try encoder.encode(SkillPlanData(id: id, name: "Plan", lastUpdated: Date(), skills: [])),
            .fittings: try encoder.encode(fitting),
            .attributes: try encoder.encode(AttributeCompare(id: id, name: "Compare")),
            .market: try encoder.encode(MarketQuickbar(id: id, name: "Market", locationID: 10000002)),
        ]
        for (collection, data) in fixtures {
            var entries = [id.uuidString: data]
            if collection == .market || collection == .attributes {
                entries["order"] = try encoder.encode([id.uuidString])
            }
            try collection.applyFiles(entries, expected: [:], root: root, defaults: defaults)
            XCTAssertEqual(try collection.readFiles(root: root, defaults: defaults).entries, entries)
            XCTAssertThrowsError(try collection.applyFiles([:], expected: [:], root: root, defaults: defaults))
            XCTAssertEqual(try collection.readFiles(root: root, defaults: defaults).entries, entries)
            try collection.applyFiles([:], expected: entries, root: root, defaults: defaults)
            XCTAssertTrue(try collection.readFiles(root: root, defaults: defaults).entries.isEmpty)
        }
    }

    func testKillmailIdentityMatchesPayload() throws {
        let item = FavoriteKillMailRecord(killmailId: 123, hash: "abc", value: nil, droppedValue: nil, destroyedValue: nil)
        let data = try JSONEncoder().encode(item)
        try CloudCollection.killmails.validate(["123": data])
        XCTAssertThrowsError(try CloudCollection.killmails.validate(["124": data]))
    }

    func testTokenRotationAndLogout() throws {
        let revision = UUID()
        let remote = CloudToken(characterID: 1, owner: "owner", clientID: "client", refreshToken: "old", revision: revision)
        var local = WidgetCredential(refreshToken: "local", accessToken: "private", clientID: "client")
        XCTAssertEqual(CloudToken.action(local: nil, remote: remote), .restore)
        XCTAssertEqual(CloudToken.action(local: local, remote: nil), .publish)
        XCTAssertEqual(CloudToken.action(local: local, remote: remote), .independent)
        local.syncRevision = revision
        XCTAssertEqual(CloudToken.action(local: local, remote: remote), .publish)
        local.syncRevision = UUID()
        XCTAssertEqual(CloudToken.action(local: local, remote: remote), .independent)
        local.expiresAt = Date().addingTimeInterval(600)
        XCTAssertEqual(CloudToken.action(local: local, remote: remote), .independent)
        local.refreshToken = ""
        local.invalidGrant = true
        XCTAssertEqual(CloudToken.action(local: local, remote: remote), .restore)
        local.syncRevision = revision
        XCTAssertEqual(CloudToken.action(local: local, remote: remote), .expired)
        local.syncRevision = nil
        XCTAssertEqual(CloudToken.action(local: local, remote: remote), .restore)
        local.invalidGrant = nil
        XCTAssertEqual(CloudToken.action(local: local, remote: remote), .keep)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(remote), as: UTF8.self).contains("accessToken"))
    }

    func testValidLocalRefreshTokenNeverImportsCloudCredentials() {
        let remote = CloudToken(characterID: 1, owner: "owner", clientID: "client", refreshToken: "cloud", revision: UUID())
        for expiry in [nil, Date.distantPast, Date.distantFuture] {
            for revision in [nil, UUID(), remote.revision] {
                let local = WidgetCredential(
                    refreshToken: "local", accessToken: "cached", expiresAt: expiry,
                    clientID: "client", syncRevision: revision
                )
                XCTAssertNotEqual(CloudToken.action(local: local, remote: remote), .restore)
            }
        }
    }

    #if targetEnvironment(simulator)
    private func setCharacters(_ ids: [Int], order: [Int]) throws {
        let defaults = UserDefaults.standard
        let previous = defaults.data(forKey: "EVECharacters")
        let previousOrder = defaults.array(forKey: "EVECharacterOrder") as? [Int]
        addTeardownBlock {
            await MainActor.run {
                UserDefaults.standard.set(previous, forKey: "EVECharacters")
                UserDefaults.standard.set(previousOrder, forKey: "EVECharacterOrder")
                WidgetRefreshService.shared.reconcileCharacters()
            }
        }
        let characters = ids.map { id in
            let character = EVECharacterInfo(
                CharacterID: id, CharacterName: "Fixture \(id)", ExpiresOn: "", Scopes: "",
                TokenType: "Bearer", CharacterOwnerHash: "fixture"
            )
            return CharacterAuth(character: character, addedDate: Date(), lastTokenUpdateTime: Date())
        }
        defaults.set(try JSONEncoder().encode(characters), forKey: "EVECharacters")
        defaults.set(order, forKey: "EVECharacterOrder")
    }

    func testPartialCharacterOrderDoesNotHideOrDuplicateCharacters() async throws {
        try setCharacters([993_101, 993_102, 993_103], order: [993_102, 993_102, 993_104])
        let expected = [993_102, 993_101, 993_103]
        XCTAssertEqual(EVELogin.shared.loadCharacters().map(\.character.CharacterID), expected)
        let character = try XCTUnwrap(EVELogin.shared.getCharacterByID(993_101)?.character)
        try await EVELogin.shared.saveCharacterInfo(character)
        XCTAssertEqual(UserDefaults.standard.array(forKey: "EVECharacterOrder") as? [Int], expected)
        XCTAssertEqual(EVELogin.shared.loadCharacters().map(\.character.CharacterID), expected)
    }

    func testMissingProfileIsRestoredFromLocalAuthorizationOnlyOnce() async throws {
        let id = 993_107
        guard try WidgetCredentialStore.read(id) == nil else { throw XCTSkip("Fixture ID is already in use") }
        try setCharacters([], order: [id])
        let store = CloudTokenKeychain(account: UUID().uuidString)
        defer {
            try? WidgetCredentialStore.remove(id)
            SecItemDelete(store.query as CFDictionary)
        }
        let clientID = EVEConfig.OAuth.clientId
        let remote = CloudToken(characterID: id, owner: "fixture", clientID: clientID, refreshToken: "other", revision: UUID())
        try store.save(remote, replacing: nil)
        try WidgetCredentialStore.write(.init(refreshToken: "current", clientID: clientID), id: id)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ProfileRenewalProtocol.self]
        let sync = CloudTokenSync(authorization: WidgetAuthorization(session: URLSession(configuration: configuration)))
        let first = try await sync.run(account: store.account)
        XCTAssertEqual(first.restored, 1)
        XCTAssertEqual(first.independent, 0)
        XCTAssertEqual(first.failures, 0)
        XCTAssertEqual(EVELogin.shared.getCharacterByID(id)?.character.CharacterName, "Local fixture")
        XCTAssertEqual(try WidgetCredentialStore.read(id)?.refreshToken, "current")
        XCTAssertEqual(try store.tokens()[id]?.refreshToken, "other")
        let second = try await sync.run(account: store.account)
        XCTAssertEqual(second.restored, 0)
        XCTAssertEqual(second.independent, 1)
        XCTAssertEqual(EVELogin.shared.loadCharacters().map(\.character.CharacterID), [id])
    }

    func testMissingProfileChecksOwnerAndRespectsLogout() async throws {
        let id = 993_107
        guard try WidgetCredentialStore.read(id) == nil else { throw XCTSkip("Fixture ID is already in use") }
        try setCharacters([], order: [])
        defer { try? WidgetCredentialStore.remove(id) }
        let store = CloudTokenKeychain(account: UUID().uuidString)
        let clientID = EVEConfig.OAuth.clientId
        let local = WidgetCredential(
            refreshToken: "current", accessToken: ProfileRenewalProtocol.access, expiresAt: .distantFuture, clientID: clientID
        )
        try WidgetCredentialStore.write(local, id: id)
        let sync = CloudTokenSync()
        let remote = CloudToken(characterID: id, owner: "different", clientID: clientID, refreshToken: "other", revision: UUID())
        do {
            _ = try await sync.sync(id: id, remote: remote, keychain: store)
            XCTFail("Mismatched character owner")
        } catch WidgetAuthorizationError.invalidResponse {}
        XCTAssertNil(EVELogin.shared.getCharacterByID(id))
        XCTAssertEqual(try WidgetCredentialStore.read(id)?.refreshToken, "current")
        try await WidgetAuthorization.shared.revoke(id)
        let action = try await sync.sync(id: id, remote: remote, keychain: store)
        XCTAssertEqual(action, .keep)
        XCTAssertNil(EVELogin.shared.getCharacterByID(id))
    }

    func testExistingLocalCredentialIsUntouchedEvenWithExpiredAccessToken() async throws {
        let id = 993_108
        try setCharacters([id], order: [id])
        let store = CloudTokenKeychain(account: UUID().uuidString)
        let clientID = EVEConfig.OAuth.clientId
        let remote = CloudToken(characterID: id, owner: "fixture", clientID: clientID, refreshToken: "other", revision: UUID())
        let local = WidgetCredential(
            refreshToken: "current", accessToken: "expired", expiresAt: Date(timeIntervalSince1970: 100),
            clientID: clientID, syncRevision: UUID()
        )
        guard try WidgetCredentialStore.read(id) == nil else { throw XCTSkip("Fixture ID is already in use") }
        try WidgetCredentialStore.write(local, id: id)
        defer { try? WidgetCredentialStore.remove(id) }
        let action = try await CloudTokenSync().sync(id: id, remote: remote, keychain: store)
        XCTAssertEqual(action, .independent)
        let stored = try XCTUnwrap(WidgetCredentialStore.read(id))
        XCTAssertEqual(stored.refreshToken, local.refreshToken)
        XCTAssertEqual(stored.accessToken, local.accessToken)
        XCTAssertEqual(stored.expiresAt, local.expiresAt)
        XCTAssertEqual(stored.syncRevision, local.syncRevision)
        XCTAssertEqual(stored.clientID, local.clientID)
    }

    func testKeychainRejectsStaleRevisionAndIsolatesAccounts() throws {
        let store = CloudTokenKeychain(account: UUID().uuidString)
        defer { SecItemDelete(store.query as CFDictionary) }
        func token(_ value: String) -> CloudToken {
            CloudToken(characterID: 42, owner: "fixture", clientID: EVEConfig.OAuth.clientId,
                       refreshToken: value, revision: UUID())
        }
        let first = token("first")
        let second = token("second")
        try store.save(first, replacing: nil)
        XCTAssertEqual(try store.tokens()[42]?.revision, first.revision)
        XCTAssertTrue(try CloudTokenKeychain(account: UUID().uuidString).tokens().isEmpty)
        try store.save(second, replacing: first.revision)
        XCTAssertThrowsError(try store.save(first, replacing: first.revision))
        XCTAssertEqual(try store.tokens(id: 42)[42]?.refreshToken, "second")
    }
    #endif
}

private actor TestCloudRecordStore: CloudRecordStore {
    let directory: URL
    private var tags = [CKRecord.ID: String]()
    private(set) var payloadReads = 0

    init(directory: URL) {
        self.directory = directory
    }

    private(set) var batches = [Int]()
    private(set) var reads = 0

    func versions(_ ids: [CKRecord.ID]) -> [CKRecord.ID: CloudVersion] {
        batches.append(ids.count)
        return Dictionary(uniqueKeysWithValues: ids.map { ($0, .success(tags[$0])) })
    }

    func fetch(_ id: CKRecord.ID, includePayload: Bool) -> (record: CKRecord, tag: String)? {
        reads += 1
        guard let tag = tags[id] else { return nil }
        let record = CKRecord(recordType: "NexusCollection", recordID: id)
        if includePayload {
            payloadReads += 1
            record["payload"] = CKAsset(fileURL: directory.appendingPathComponent(id.recordName))
        }
        return (record, tag)
    }

    func save(_ record: CKRecord) throws -> String {
        let asset = try XCTUnwrap(record["payload"] as? CKAsset)
        let source = try XCTUnwrap(asset.fileURL)
        try Data(contentsOf: source).write(to: directory.appendingPathComponent(record.recordID.recordName))
        let tag = UUID().uuidString
        tags[record.recordID] = tag
        return tag
    }
}

#if targetEnvironment(simulator)
private final class ProfileRenewalProtocol: URLProtocol, @unchecked Sendable {
    static let access: String = {
        let payload = #"{"sub":"CHARACTER:EVE:993107","name":"Local fixture","owner":"fixture","scp":["test"]}"#
        return "e30.\(Data(payload.utf8).base64EncodedString()).fixture"
    }()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        let body = #"{"access_token":"\#(Self.access)","expires_in":1200}"#
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
#endif
