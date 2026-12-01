import XCTest
@testable import EVE_Nexus

final class StarMapSystemInfoTests: XCTestCase {
    func testFileCacheSurvivesNewInstanceAndExpiresByModificationTime() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let cache = StarMapSystemInfoCache(directory: directory)
        let data = Data("[]".utf8)
        cache.write(data, name: "system_kills")
        cache.write(data, name: "system_jumps")
        let now = Date()
        let file = directory.appendingPathComponent("system_kills.json")
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-3599)], ofItemAtPath: file.path)
        let reopened = StarMapSystemInfoCache(directory: directory)
        XCTAssertEqual(reopened.read("system_kills", now: now), data)
        XCTAssertNil(reopened.read("system_kills", now: now.addingTimeInterval(1)))
        XCTAssertEqual(reopened.read("system_jumps", now: now), data)
        XCTAssertNil(reopened.read("missing", now: now))
        let modified = try FileManager.default.attributesOfItem(atPath: file.path)[.modificationDate] as? Date
        XCTAssertEqual(modified?.timeIntervalSince1970 ?? 0, now.addingTimeInterval(-3599).timeIntervalSince1970, accuracy: 0.001)
    }

    func testMissingSnapshotIsUnknownButOmittedSystemIsZero() throws {
        var snapshot = StarMapSystemInfoSnapshot()
        XCTAssertNil(snapshot.value(.npcKills, systemID: 1))
        XCTAssertNil(snapshot.value(.jumps, systemID: 1))
        let payload = Data("""
        [{"system_id":1,"npc_kills":123,"ship_kills":4,"pod_kills":2}]
        """.utf8)
        let rows = try JSONDecoder().decode([StarMapSystemKills].self, from: payload)
        snapshot.kills = [1: rows[0]]
        snapshot.jumps = [1: 42]
        XCTAssertEqual(snapshot.value(.npcKills, systemID: 1), 123)
        XCTAssertEqual(snapshot.value(.shipKills, systemID: 1), 4)
        XCTAssertEqual(snapshot.value(.podKills, systemID: 1), 2)
        XCTAssertEqual(snapshot.value(.jumps, systemID: 1), 42)
        XCTAssertEqual(snapshot.value(.npcKills, systemID: 2), 0)
        XCTAssertEqual(snapshot.value(.jumps, systemID: 2), 0)
    }

    func testActivityColorThresholds() {
        for info in [StarMapSystemInfo.npcKills, .shipKills, .podKills] {
            XCTAssertEqual(info.color(for: 0), .white)
            for value in [1, 29] { XCTAssertEqual(info.color(for: value), .yellow) }
            for value in [30, 99] { XCTAssertEqual(info.color(for: value), StarMapColors.security(0.3)) }
            for value in [100, 199] { XCTAssertEqual(info.color(for: value), StarMapColors.security(0.1)) }
            for value in [200, 1000] { XCTAssertEqual(info.color(for: value), StarMapColors.security(0.0)) }
            XCTAssertEqual(info.color(for: nil), .systemGray)
        }
        XCTAssertEqual(StarMapSystemInfo.jumps.color(for: 0), .white)
        for value in [1, 49] { XCTAssertEqual(StarMapSystemInfo.jumps.color(for: value), StarMapColors.security(0.8)) }
        for value in [50, 99] { XCTAssertEqual(StarMapSystemInfo.jumps.color(for: value), StarMapColors.security(0.9)) }
        for value in [100, 1000] { XCTAssertEqual(StarMapSystemInfo.jumps.color(for: value), StarMapColors.security(1.0)) }
        XCTAssertNil(StarMapSystemInfo.security.color(for: 100))
    }

    func testInformationColorsPreserveSecurityModeAndSelection() {
        let systems = [
            SystemNodeData(systemId: 1, name: "A", security: 0.7, regionId: 1,
                          position: .zero, connections: [2], planetCounts: PlanetCounts(gas: 3)),
            SystemNodeData(systemId: 2, name: "B", security: 0.2, regionId: 1,
                          position: CGPoint(x: 100, y: 100), connections: [1], planetCounts: PlanetCounts()),
        ]
        let original = StarMapGraphBuilder.buildSystemGraph(
            systems: systems, selectedId: 1, searchMatchedIds: [1],
            filterMatchedIds: [1], filter: .gas, incursionSystemIds: [2]
        )
        let snapshot = StarMapSystemInfoSnapshot(
            kills: [1: StarMapSystemKills(system_id: 1, npc_kills: 123, ship_kills: 4, pod_kills: 2)],
            jumps: [1: 42]
        )
        for info in StarMapSystemInfo.allCases {
            var graph = original
            info.apply(to: &graph, systems: systems, snapshot: snapshot)
            for (before, after) in zip(original.nodes, graph.nodes) {
                if info == .security {
                    XCTAssertEqual(after.accent, before.accent)
                    XCTAssertEqual(after.fill, before.fill)
                    XCTAssertEqual(after.accentRing, before.accentRing)
                    XCTAssertNil(after.subtitleColor)
                } else {
                    let color = info.color(for: snapshot.value(info, systemID: after.id))!
                    XCTAssertEqual(after.accent, color)
                    XCTAssertEqual(after.subtitleColor, color)
                    XCTAssertEqual(after.fill, StarMapColors.darkened(color, factor: 0.35))
                    if before.accentRing != nil { XCTAssertEqual(after.accentRing, color) }
                }
                XCTAssertEqual(after.dimmed, before.dimmed)
                XCTAssertEqual(after.selected, before.selected)
                XCTAssertEqual(after.highlighted, before.highlighted)
                XCTAssertEqual(after.incursionGlow, before.incursionGlow)
                let system = systems.first { $0.systemId == after.id }!
                let expected = info == .security ? formatSystemSecurity(system.security)
                    : snapshot.value(info, systemID: after.id)!.formatted()
                XCTAssertEqual(after.subtitle, expected)
            }
            XCTAssertEqual(graph.edges.count, original.edges.count)
        }
    }
}
