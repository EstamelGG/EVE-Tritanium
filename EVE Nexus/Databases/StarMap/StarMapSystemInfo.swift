import Foundation
import SwiftUI
import UIKit

enum StarMapSystemInfo: String, CaseIterable, Identifiable {
    case security, npcKills, shipKills, podKills, jumps

    var id: String {
        rawValue
    }

    var title: String {
        NSLocalizedString("StarMap_Info_" + rawValue, comment: "")
    }

    func color(for value: Int?) -> UIColor? {
        guard self != .security else { return nil }
        guard let value else { return .systemGray }
        guard value > 0 else { return .white }
        if self == .jumps {
            if value >= 100 {
                return StarMapColors.security(1.0)
            }
            if value >= 50 {
                return StarMapColors.security(0.9)
            }
            return StarMapColors.security(0.8)
        }
        if value >= 200 {
            return StarMapColors.security(0.0)
        }
        if value >= 100 {
            return StarMapColors.security(0.1)
        }
        if value >= 30 {
            return StarMapColors.security(0.3)
        }
        return .yellow
    }

    func apply(to graph: inout MapGraph, systems: [SystemNodeData], snapshot: StarMapSystemInfoSnapshot) {
        let security = Dictionary(uniqueKeysWithValues: systems.map { ($0.systemId, $0.security) })
        for index in graph.nodes.indices {
            let id = graph.nodes[index].id
            if self == .security {
                graph.nodes[index].subtitle = security[id].map(formatSystemSecurity) ?? "—"
            } else {
                let value = snapshot.value(self, systemID: id)
                let color = color(for: value)!
                graph.nodes[index].subtitle = value.map { $0.formatted() } ?? "—"
                graph.nodes[index].subtitleColor = color
                graph.nodes[index].accent = color
                graph.nodes[index].fill = StarMapColors.darkened(color, factor: graph.nodes[index].isExternal ? 0.22 : 0.35)
                if graph.nodes[index].accentRing != nil, !graph.nodes[index].isExternal {
                    graph.nodes[index].accentRing = color
                }
            }
        }
    }
}

struct StarMapSystemKills: Decodable {
    let system_id: Int
    let npc_kills: Int
    let ship_kills: Int
    let pod_kills: Int
}

private struct StarMapSystemJumps: Decodable {
    let system_id: Int
    let ship_jumps: Int
}

struct StarMapSystemInfoSnapshot {
    var kills: [Int: StarMapSystemKills]?
    var jumps: [Int: Int]?

    func value(_ info: StarMapSystemInfo, systemID: Int) -> Int? {
        // ESI omits systems with zero activity; an absent snapshot is still unknown.
        switch info {
        case .security: return nil
        case .npcKills: return kills.map { $0[systemID]?.npc_kills ?? 0 }
        case .shipKills: return kills.map { $0[systemID]?.ship_kills ?? 0 }
        case .podKills: return kills.map { $0[systemID]?.pod_kills ?? 0 }
        case .jumps: return jumps.map { $0[systemID] ?? 0 }
        }
    }
}

@MainActor
final class StarMapSystemInfoStore: ObservableObject {
    @Published private(set) var snapshot = StarMapSystemInfoSnapshot()
    @Published private(set) var loading = false
    @Published private(set) var failed = false
    private let cache = StarMapSystemInfoCache()

    func load(_ info: StarMapSystemInfo) async {
        failed = false
        guard info != .security else { return }
        let path = info == .jumps ? "system_jumps" : "system_kills"
        if let data = cache.read(path), (try? updateSnapshot(data, info: info)) != nil {
            return
        }
        loading = true
        defer { loading = false }
        do {
            let data = try await NetworkManager.shared.fetchData(
                from: URL(string: "https://esi.evetech.net/universe/\(path)/")!
            )
            try Task.checkCancellation()
            try updateSnapshot(data, info: info)
            cache.write(data, name: path)
        } catch {
            if !Task.isCancelled {
                failed = true
                Logger.error("星图统计信息加载失败: \(error)")
            }
        }
    }

    private func updateSnapshot(_ data: Data, info: StarMapSystemInfo) throws {
        if info == .jumps {
            let rows = try JSONDecoder().decode([StarMapSystemJumps].self, from: data)
            snapshot.jumps = Dictionary(rows.map { ($0.system_id, $0.ship_jumps) }, uniquingKeysWith: { _, last in last })
        } else {
            let rows = try JSONDecoder().decode([StarMapSystemKills].self, from: data)
            snapshot.kills = Dictionary(rows.map { ($0.system_id, $0) }, uniquingKeysWith: { _, last in last })
        }
    }
}

struct StarMapSystemInfoCache {
    let directory: URL

    init(directory: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("StarMapSystemInfoCache", isDirectory: true))
    {
        self.directory = directory
    }

    func read(_ name: String, now: Date = Date()) -> Data? {
        let file = directory.appendingPathComponent(name + ".json")
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              let modified = attributes[.modificationDate] as? Date,
              now.timeIntervalSince(modified) >= 0,
              now.timeIntervalSince(modified) < 3600
        else { return nil }
        return try? Data(contentsOf: file)
    }

    func write(_ data: Data, name: String) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: directory.appendingPathComponent(name + ".json"), options: .atomic)
        } catch {
            Logger.error("星图统计缓存保存失败: \(error)")
        }
    }
}
