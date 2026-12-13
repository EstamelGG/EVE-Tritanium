import XCTest
@testable import EVE_Nexus

final class DocumentMigrationTests: XCTestCase {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private let suite = UUID().uuidString
    private let date = Date(timeIntervalSince1970: 1_700_000_000)
    private let id = UUID()

    override func tearDownWithError() throws {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        if FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
    }

    private func create(_ path: String, json: String) throws -> URL {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(json.utf8).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        return url
    }

    private func object(_ url: URL) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    func testOfflineStartupMigratesAllCategoriesOnce() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let plan = try create("SkillPlans/public_\(id).json", json: """
        {"id":"\(id)","name":"A","skills":["100:2","100:3"],"lastUpdated":"2023-11-14T22:13:20.000Z","extra":42}
        """)
        let fit = try create("Fitting/local_fitting_123.json", json: """
        {"fitting_id":123,"description":"","name":"A","ship_type_id":587,"items":[],"extra":42}
        """)
        let market = try create("MarketQuickbars/market_quickbar_\(id).json", json: """
        {"name":"A","marketLocation":"region_id:10000043","regionID":10000043,"extra":42,
        "items":[{"typeID":34,"quantity":17}],"lastUpdated":"2023-11-14T22:13:20.000Z"}
        """)
        let attributes = try create("AttributeCompares/attribute_compare_\(id).json", json: """
        {"id":"\(id)","name":"A","items":[{"typeID":34}],"lastUpdated":"2023-11-14T22:13:20.000Z","extra":42}
        """)
        defaults.set([id.uuidString], forKey: "MarketQuickbarManualOrder")
        let originals = try [plan, fit, market, attributes].map { ($0, try Data(contentsOf: $0)) }
        XCTAssertTrue(DocumentMigration.run(root: root, defaults: defaults).isEmpty)
        XCTAssertFalse(defaults.bool(forKey: "CloudSync.enabled"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: plan.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fit.path))
        let fitID = UUID.legacyDocumentID("fitting:123")
        let targets = [root.appendingPathComponent("SkillPlans/\(id).json"),
                       root.appendingPathComponent("Fitting/local_fitting_\(fitID).json"), market, attributes]
        let snapshot = try targets.map { try Data(contentsOf: $0) }
        XCTAssertTrue(DocumentMigration.run(root: root, defaults: defaults).isEmpty)
        for (index, target) in targets.enumerated() {
            let json = try object(target)
            XCTAssertEqual(json["schemaVersion"] as? Int, 1)
            XCTAssertEqual(json["extra"] as? Int, 42)
            XCTAssertEqual(try Data(contentsOf: target), snapshot[index])
            XCTAssertEqual(try target.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, date)
            let folder = target.deletingLastPathComponent().appendingPathComponent("MigrationBackups")
            let backups = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            XCTAssertEqual(backups.count, 1)
            let backup = try XCTUnwrap(backups.first).appendingPathComponent(originals[index].0.lastPathComponent)
            XCTAssertEqual(try Data(contentsOf: backup), originals[index].1)
        }
        XCTAssertNil(try object(market)["regionID"])
        XCTAssertEqual(try object(market)["marketLocation"] as? Int, 10000043)
        XCTAssertEqual(defaults.stringArray(forKey: "MarketQuickbarManualOrder"), [id.uuidString])
        let list = try MarketQuickbar.decodeList(Data(contentsOf: market))
        let compare = try AttributeCompare.decodeList(Data(contentsOf: attributes))
        XCTAssertEqual(list.id, id)
        XCTAssertEqual(list.items.first?.quantity, 17)
        XCTAssertEqual(list.revisions?.items[34], date)
        XCTAssertEqual(compare.revisions?.items[34], date)
        XCTAssertEqual(try object(targets[0])["skills"] as? [String], ["100:2", "100:3"])
    }

    func testBackupFailureLeavesSourceAndRetriesOnNextLaunch() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let blocked = try create("SkillPlans/MigrationBackups", json: "blocked")
        let original = try create("SkillPlans/123_\(id).json", json: """
        {"name":"Plan","skills":[],"lastUpdated":"2023-11-14T22:13:20.000Z"}
        """)
        let bytes = try Data(contentsOf: original)
        _ = DocumentMigration.run(root: root, defaults: defaults)
        XCTAssertEqual(try Data(contentsOf: original), bytes)
        XCTAssertEqual(defaults.integer(forKey: "DocumentMigration.plans"), 0)
        XCTAssertEqual(defaults.integer(forKey: "DocumentMigration.market"), 1)
        try FileManager.default.removeItem(at: blocked)
        _ = DocumentMigration.run(root: root, defaults: defaults)
        XCTAssertEqual(defaults.integer(forKey: "DocumentMigration.plans"), 1)
        XCTAssertEqual(try object(root.appendingPathComponent("SkillPlans/\(id).json"))["id"] as? String, id.uuidString)
    }

    func testNewerLocalAndRemoteFormatsAreNeverRewritten() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let bytes = Data(#"{"schemaVersion":2,"future":true}"#.utf8)
        let collections: [CloudCollection] = [.plans, .fittings, .market, .attributes]
        for collection in collections {
            let layout = collection.fileLayout
            _ = try create("\(layout.directory)/\(layout.prefix)\(id).json", json: String(decoding: bytes, as: UTF8.self))
            let future = CloudArchive(entries: [id.uuidString: bytes])
            XCTAssertThrowsError(try collection.reconcile(local: .init(), remote: future, baseline: [:])) {
                XCTAssertTrue($0 is DocumentFormatError)
            }
        }
        XCTAssertEqual(DocumentMigration.run(root: root, defaults: defaults), collections)
        for collection in collections {
            let layout = collection.fileLayout
            let url = root.appendingPathComponent("\(layout.directory)/\(layout.prefix)\(id).json")
            XCTAssertThrowsError(try collection.readFiles(root: root, defaults: defaults)) {
                XCTAssertTrue($0 is DocumentFormatError)
            }
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
        let payload = try PropertyListEncoder().encode(["version": 2])
        XCTAssertThrowsError(try PropertyListDecoder().decode(CloudArchive.self, from: payload)) {
            XCTAssertTrue($0 is DocumentFormatError)
        }
    }

    func testNameCollisionDoesNotOverwriteEitherFile() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let original = try create("SkillPlans/public_\(id).json", json: """
        {"name":"Old","skills":[],"lastUpdated":"2023-11-14T22:13:20.000Z"}
        """)
        let target = try create("SkillPlans/\(id).json", json: """
        {"schemaVersion":1,"id":"\(id)","name":"New","skills":[],"lastUpdated":"2023-11-14T22:13:20.000Z"}
        """)
        let before = try [original, target].map { try Data(contentsOf: $0) }
        XCTAssertThrowsError(try CloudCollection.plans.readFiles(root: root, defaults: defaults))
        XCTAssertEqual(try [original, target].map { try Data(contentsOf: $0) }, before)
    }

    func testDowngradeCannotPublishEmptySnapshotOfNewerLibrary() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(2, forKey: CloudCollection.plans.migrationKey)
        XCTAssertEqual(DocumentMigration.run(root: root, defaults: defaults), [.plans])
        XCTAssertEqual(defaults.integer(forKey: CloudCollection.plans.migrationKey), 2)
        XCTAssertThrowsError(try CloudCollection.plans.readFiles(root: root, defaults: defaults)) {
            XCTAssertTrue($0 is DocumentFormatError)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("SkillPlans").path))
        XCTAssertNoThrow(try CloudCollection.market.readFiles(root: root, defaults: defaults))
    }

    func testLegacyMarketLocationsSurviveLocalAndRemoteMigration() throws {
        let formats: [(String, Int)] = [
            ("region_id:10000043", 10000043),
            ("region_id:-1034567890123", -1034567890123),
            ("structure_id:1034567890123", -1034567890123),
            ("structure_id_1034567890123", -1034567890123),
        ]
        for (value, expected) in formats {
            let data = Data("""
            {"name":"Market","id":"\(id)","marketLocation":"\(value)","items":[],"lastUpdated":"2023-11-14T22:13:20.000Z"}
            """.utf8)
            let migrated = try CloudCollection.market.normalizedDocument(data, stem: id.uuidString)
            let remote = try CloudCollection.market.reconcile(
                local: .init(), remote: CloudArchive(entries: [id.uuidString: data]), baseline: [:]
            )
            XCTAssertEqual(remote.entries[id.uuidString], migrated)
            XCTAssertEqual(try MarketQuickbar.decodeList(migrated).locationID, expected)
            XCTAssertEqual(try CloudCollection.market.normalizedDocument(migrated, stem: id.uuidString), migrated)
        }
        let invalid = Data("""
        {"name":"Market","id":"\(id)","marketLocation":"bad","items":[],"lastUpdated":"2023-11-14T22:13:20.000Z"}
        """.utf8)
        XCTAssertThrowsError(try CloudCollection.market.normalizedDocument(invalid, stem: id.uuidString))
    }

    func testCurrentWritersEmitVersionAndRejectUnknownVersions() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .formatted(DateFormatter.iso8601Full)
        let files: [CloudCollection: Data] = [
            .plans: try encoder.encode(SkillPlanData(id: id, name: "Plan", lastUpdated: date, skills: [])),
            .fittings: try encoder.encode(LocalFitting(description: "", fitting_id: id, items: [], name: "Fit", ship_type_id: 587)),
            .market: try MarketQuickbar(id: id, name: "Market").revised(from: nil, now: date),
            .attributes: try AttributeCompare(id: id, name: "List").revised(from: nil, now: date),
        ]
        for (collection, data) in files {
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(json["schemaVersion"] as? Int, 1)
            XCTAssertEqual(try collection.identifier(for: data), id.uuidString)
            json["schemaVersion"] = 2
            let future = try JSONSerialization.data(withJSONObject: json)
            XCTAssertThrowsError(try collection.identifier(for: future)) {
                XCTAssertTrue($0 is DocumentFormatError)
            }
        }
    }
}
