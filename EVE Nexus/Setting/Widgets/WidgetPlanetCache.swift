import Foundation

/// Copy only the display data into the App Group. The full colony layout,
/// inventory and routes stay in the app's private Documents/Planetary cache.
enum WidgetPlanetCache {
    @PlanetaryCacheWriter
    static func share(characterID: Int, store: WidgetStore = .shared) async throws -> Bool {
        guard let listedAt = CharacterPlanetaryAPI.cachedColoniesAt(characterID: characterID),
              let colonies = CharacterPlanetaryAPI.cachedColonies(characterID: characterID),
              colonies.allSatisfy({ $0.ownerId == characterID }) else { return false }
        let formatter = ISO8601DateFormatter()
        var dates: [Int: Date] = [:]
        var planets: [WidgetPlanet] = []
        for colony in colonies.sorted(by: { $0.planetId < $1.planetId }).prefix(6) {
            let sample = CharacterPlanetaryAPI.cachedColonySample(characterID: characterID, planetID: colony.planetId)
            dates[colony.planetId] = sample?.date
            let pins = (sample?.detail.pins ?? []).map { pin in
                WidgetRepository.Pin(
                    extractor_details: pin.extractorDetails != nil || ItemInfoMap.typeInfo(for: pin.typeId)?.groupID == 1063
                        ? .init() : nil,
                    install_time: pin.installTime.flatMap(formatter.date(from:)),
                    expiry_time: pin.expiryTime.flatMap(formatter.date(from:))
                )
            }
            planets.append(WidgetRepository.planet(
                .init(planet_id: colony.planetId, planet_type: colony.planetType), pins: pins, name: nil
            ))
        }
        return try await save(planets, listedAt: listedAt, detailDates: dates, characterID: characterID, store: store)
    }

    static func save(
        _ incoming: [WidgetPlanet], listedAt: Date, detailDates incomingDates: [Int: Date], characterID: Int,
        store: WidgetStore
    ) async throws -> Bool {
        let target = WidgetResource(source: .planets, id: characterID)
        let lock = try await WidgetFileLock.acquire(target.key)
        defer { withExtendedLifetime(lock) {} }
        guard store.catalog.accounts.contains(where: { $0.id == characterID && !$0.needsLogin }) else { return false }

        let current = store.read(target)
        // The app can refresh a detail without refreshing its day-old list.
        // Keep membership from the newer list and merge details by planet ID.
        let previousList = current?.planetListDate ?? current?.fetchedAt ?? .distantPast
        let listDate = max(listedAt, previousList)
        var planets = incoming
        var detailDates = incomingDates
        if case let .planets(previous) = current?.value {
            if previousList > listedAt {
                planets = previous
            }
            detailDates = [:]
            for index in planets.indices {
                let id = planets[index].id
                let old = previous.first { $0.id == id }
                let oldDate = old == nil ? nil : (current?.planetDetailDates?[id] ?? current?.fetchedAt)
                if let newDate = incomingDates[id], newDate > (oldDate ?? .distantPast),
                   let updated = incoming.first(where: { $0.id == id })
                {
                    planets[index] = updated
                    detailDates[id] = newDate
                } else if let oldDate, let old {
                    planets[index] = old
                    detailDates[id] = oldDate
                }
            }
            if planets == previous, detailDates == current?.planetDetailDates || current?.planetDetailDates == nil,
               listDate == previousList || incomingDates.count < incoming.count
            {
                return false
            }
        }
        // Incomplete first samples can show icons without claiming a sync.
        let complete = planets.allSatisfy { detailDates[$0.id] != nil }
        let stamp = complete ? min(listDate, detailDates.values.min() ?? listDate) : nil
        if let previous = current?.fetchedAt, (stamp ?? .distantPast) < previous {
            return false
        }
        let cooldown = current.flatMap { $0.failure != nil && $0.retryAfter > Date() ? $0 : nil }
        try store.write(WidgetRecord(
            value: .planets(planets), fetchedAt: stamp, attemptedAt: current?.attemptedAt ?? listDate,
            retryAfter: cooldown?.retryAfter ?? .distantPast,
            failure: cooldown?.failure, planetListDate: listDate, planetDetailDates: detailDates
        ), for: target)
        WidgetLog.write(.info, "\(target.key) 已共享 App 殖民地缓存，详情 \(detailDates.count)/\(planets.count)")
        return true
    }
}
