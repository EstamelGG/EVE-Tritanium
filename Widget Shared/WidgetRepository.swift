import Foundation

actor WidgetRepository {
    static let shared = WidgetRepository()
    private let session: URLSession
    private let store: WidgetStore
    private let snapshotLoader: @Sendable (NexusWidgetKind, Int) -> WidgetSnapshot
    private let tokenProvider: @Sendable (Int, String?, Date) async throws -> String
    private var activeRequests = 0
    private static let maxRequests = 6

    init(
        session: URLSession? = nil, store: WidgetStore = .shared,
        snapshotLoader: @escaping @Sendable (NexusWidgetKind, Int) -> WidgetSnapshot = {
            WidgetPresentation.load(kind: $0, rowLimit: $1)
        },
        tokenProvider: @escaping @Sendable (Int, String?, Date) async throws -> String = {
            try await WidgetAuthorization.shared.accessToken(for: $0, rejecting: $1, deadline: $2)
        }
    ) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpMaximumConnectionsPerHost = Self.maxRequests
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 20
        self.session = session ?? URLSession(configuration: configuration)
        self.store = store
        self.snapshotLoader = snapshotLoader
        self.tokenProvider = tokenProvider
    }

    func timelineSnapshot(
        kind: NexusWidgetKind, rowLimit: Int, cachedPlanetTimeout: TimeInterval = 8
    ) async -> WidgetSnapshot {
        let cached = snapshotLoader(kind, rowLimit)
        let targets = WidgetPresentation.targets(in: cached, kind: kind, rowLimit: rowLimit)
        // A colony list plus up to six details per character can outlive the
        // extension. Limit the wait only when we can display a real sample.
        let hasPlanets = kind == .planets && cached.planetRows.prefix(rowLimit).contains { $0.planets != nil }
        await refresh(
            targets, kind: kind, force: false, timeout: hasPlanets ? cachedPlanetTimeout : 20,
            skipBusy: hasPlanets
        )

        // Re-read the selection as well as the samples. An account may have
        // been removed, or the app may have committed newer data meanwhile.
        let current = snapshotLoader(kind, rowLimit)
        if kind == .planets, let stamp = current.lastSync(for: kind, rowLimit: rowLimit),
           Date().timeIntervalSince(stamp) >= WidgetSyncSource.planets.interval {
            WidgetLog.write(.info, "\(kind.rawValue) 继续显示缓存，最早同步时间 \(stamp)")
        }
        return current
    }

    func refresh(kind: NexusWidgetKind, rowLimit: Int, force: Bool = false, characterID: Int? = nil) async {
        let targets = characterID.map { [WidgetResource(source: kind.refreshSource, id: $0)] }
            ?? WidgetPresentation.targets(in: snapshotLoader(kind, rowLimit), kind: kind, rowLimit: rowLimit)
        await refresh(targets, kind: kind, force: force, timeout: 20)
    }

    private func refresh(
        _ targets: [WidgetResource], kind: NexusWidgetKind, force: Bool, timeout: TimeInterval, skipBusy: Bool = false
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        let due = targets.filter { $0.isDue(at: Date(), record: store.read($0), force: force) }
        WidgetLog.write(.debug, "\(kind.rawValue) 待刷新资源 \(due.count)/\(targets.count)，强制刷新 \(force)")
        guard !due.isEmpty else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.refreshTargets(due, force: force, deadline: deadline, skipBusy: skipBusy) }
            group.addTask { try? await Task.sleep(for: .seconds(timeout)) }
            await group.next()
            group.cancelAll()
        }
        if Task.isCancelled {
            WidgetLog.write(.debug, "\(kind.rawValue) 刷新已取消")
        } else if Date() >= deadline {
            WidgetLog.write(.warning, "\(kind.rawValue) 刷新达到 \(timeout) 秒时限")
        }
    }

    func skillQueue(
        for id: Int,
        maxAge: TimeInterval,
        force: Bool,
        afterCompletion: Bool
    ) async throws -> CharacterSkillQueueSample {
        if !force, let sample = store.skillQueue(for: id),
           !sample.needsRefresh(at: Date(), maxAge: maxAge, afterSkillFinishes: afterCompletion)
        {
            return sample
        }
        await refresh(kind: .skills, rowLimit: 1, force: true, characterID: id)
        try Task.checkCancellation()
        let record = store.read(.init(source: .skills, id: id))
        if record?.failure == .needsLogin {
            throw WidgetAuthorizationError.needsLogin
        }
        guard record?.failure == nil,
              let sample = store.skillQueue(for: id) else { throw URLError(.cannotLoadFromNetwork) }
        return sample
    }

    private func refreshTargets(_ due: [WidgetResource], force: Bool, deadline: Date, skipBusy: Bool) async {
        await withTaskGroup(of: Void.self) { group in
            var pending = due.makeIterator()
            for _ in 0 ..< 3 {
                guard let target = pending.next() else { break }
                group.addTask { await self.refresh(target, force: force, deadline: deadline, skipBusy: skipBusy) }
            }
            for await _ in group {
                if !Task.isCancelled, Date() < deadline, let target = pending.next() {
                    group.addTask { await self.refresh(target, force: force, deadline: deadline, skipBusy: skipBusy) }
                }
            }
        }
    }

    private func refresh(
        _ target: WidgetResource, force: Bool, deadline: Date, skipBusy: Bool
    ) async {
        do {
            let timeout = skipBusy ? 0 : max(0, deadline.timeIntervalSinceNow)
            let lock = try await WidgetFileLock.acquire(target.key, timeout: timeout)
            defer { withExtendedLifetime(lock) {} }
            var record = store.read(target)
                ?? WidgetRecord(attemptedAt: .distantPast, retryAfter: .distantPast)
            guard target.isDue(at: Date(), record: record, force: force) else {
                WidgetLog.write(.debug, "\(target.key) 等待期间已刷新或进入冷却")
                return
            }
            do {
                let value = try await load(target, cached: force ? nil : record, deadline: deadline)
                record = value
            } catch {
                guard !Task.isCancelled else { return }
                record.attemptedAt = Date()
                record.retryAfter = Date().addingTimeInterval(force ? 60 : 5 * 60)
                record.failure = .unavailable
                if case WidgetAuthorizationError.needsLogin = error {
                    record.failure = .needsLogin
                    record.retryAfter = Date().addingTimeInterval(15 * 60)
                } else if let failure = error as? HTTPFailure {
                    if failure.status == 403 {
                        record.failure = .missingPermission
                    }
                    record.retryAfter = max(record.retryAfter, failure.retryAfter ?? .distantPast)
                }
                let reason = (error as? HTTPFailure).map { "HTTP \($0.status)" } ?? WidgetLog.reason(error)
                WidgetLog.write(
                    .warning,
                    "\(target.key) 刷新失败 \(record.failure?.rawValue ?? "unknown")（\(reason)），最早重试 \(record.retryAfter)"
                )
            }
            try store.write(record, for: target)
            if record.failure == nil {
                WidgetLog.write(.info, "\(target.key) 已更新")
            }
        } catch {
            guard !Task.isCancelled else { return }
            if skipBusy, (error as? URLError)?.code == .timedOut {
                WidgetLog.write(.debug, "\(target.key) 正由其他任务刷新，直接使用已有缓存")
                return
            }
            WidgetLog.write(.error, "\(target.key) 无法获取锁或保存数据: \(WidgetLog.reason(error))")
        }
    }

    private func load(
        _ target: WidgetResource, cached: WidgetRecord?, deadline: Date
    ) async throws -> WidgetRecord {
        let id = target.id
        let catalog = store.catalog
        let value: WidgetValue
        var serverExpiry: Date?
        var detailDates: [Int: Date]?
        switch target.source {
        case .industry:
            let response = try await request(
                "characters/\(id)/industry/jobs/?include_completed=false",
                characterID: id,
                deadline: deadline
            )
            let jobs = try decoder().decode([ESIIndustryJob].self, from: response.data)
            let names = await names(
                for: Set(jobs.map(\.blueprint_type_id)),
                known: catalog.typeNames,
                deadline: deadline
            )
            value = .industry(jobs.compactMap { $0.widgetJob(characterID: id, name: names[$0.blueprint_type_id]) })
            serverExpiry = response.expires
        case .skills:
            let response = try await request("characters/\(id)/skillqueue/", characterID: id, deadline: deadline)
            let queue = try decoder().decode([SkillQueueItem].self, from: response.data)
            let names = await names(for: Set(queue.map(\.skill_id)), known: catalog.typeNames, deadline: deadline)
            let stamp = Date()
            value = .skills(CharacterSkillQueueSample(queue: queue, fetchedAt: stamp, names: names))
            serverExpiry = response.expires
        case .planets:
            let response = try await request("characters/\(id)/planets/", characterID: id, deadline: deadline)
            let colonies = try decoder().decode([Colony].self, from: response.data)
                .sorted { $0.planet_id < $1.planet_id }.prefix(6)
            var planets: [WidgetPlanet] = []
            var dates: [Int: Date] = [:]
            // Names are already localized by the app. A missing name must
            // never hold up the visible extractor state.
            let names = catalog.planetNames
            try await withThrowingTaskGroup(of: (Colony, Response).self) { group in
                for colony in colonies {
                    if let date = cached?.planetDetailDates?[colony.planet_id],
                       Date().timeIntervalSince(date) < WidgetSyncSource.planets.interval,
                       date >= (colony.last_update ?? .distantPast),
                       case let .planets(existing) = cached?.value,
                       let planet = existing.first(where: { $0.id == colony.planet_id && $0.planetType == colony.planet_type }) {
                        planets.append(planet)
                        dates[colony.planet_id] = date
                        continue
                    }
                    group.addTask {
                        let detail = try await self.request(
                            "characters/\(id)/planets/\(colony.planet_id)/",
                            characterID: id,
                            deadline: deadline
                        )
                        return (colony, detail)
                    }
                }
                for try await (colony, detail) in group {
                    let pins = try decoder().decode(ColonyDetail.self, from: detail.data).pins
                    planets.append(Self.planet(colony, pins: pins, name: names[colony.planet_id]))
                    dates[colony.planet_id] = Date()
                    serverExpiry = max(serverExpiry ?? .distantPast, detail.expires ?? .distantPast)
                }
            }
            // Commit only a complete colony set; failures retain the previous sample and timestamp.
            try Task.checkCancellation()
            value = .planets(planets.sorted { $0.id < $1.id })
            detailDates = dates
            serverExpiry = max(serverExpiry ?? .distantPast, response.expires ?? .distantPast)
        case .quotes:
            let region = id == 44992 ? 19_000_001 : 10_000_002
            var price: Double?
            var page = 1
            var pages = 1
            repeat {
                let response = try await request(
                    "markets/\(region)/orders/?order_type=sell&type_id=\(id)&page=\(page)",
                    deadline: deadline
                )
                let orders = try decoder().decode([MarketOrder].self, from: response.data)
                for order in orders where !order.is_buy_order && order.price.isFinite && order.price > 0
                    && (id == 44992 || order.location_id == WidgetMarketWatchlist.stationID)
                {
                    price = min(price ?? order.price, order.price)
                }
                pages = response.pages
                serverExpiry = max(serverExpiry ?? .distantPast, response.expires ?? .distantPast)
                page += 1
                guard pages <= 30 else { throw URLError(.dataLengthExceedsMaximum) }
            } while page <= pages
            value = .quote(price)
        case .history:
            let region = id == 44992 ? 19_000_001 : 10_000_002
            let response = try await request("markets/\(region)/history/?type_id=\(id)", deadline: deadline)
            let history = try JSONDecoder().decode([HistoryPoint].self, from: response.data)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withFullDate]
            value = .history(WidgetMarketPoint.recent(history.compactMap { point in
                formatter.date(from: point.date).map { WidgetMarketPoint(date: $0, average: point.average) }
            }, through: Date()))
            serverExpiry = response.expires
        }
        return WidgetRecord(
            value: value, fetchedAt: detailDates?.values.min() ?? Date(), attemptedAt: Date(),
            retryAfter: max(Date().addingTimeInterval(60), serverExpiry ?? .distantPast),
            planetListDate: target.source == .planets ? Date() : nil, planetDetailDates: detailDates
        )
    }

    private func names(for ids: Set<Int>, known: [Int: String], deadline: Date) async -> [Int: String] {
        let missing = ids.subtracting(known.keys)
        guard !missing.isEmpty, missing.count <= 1000,
              let body = try? JSONEncoder().encode(missing.sorted()),
              let response = try? await request("universe/names/", body: body, deadline: deadline),
              let values = try? JSONDecoder().decode([Name].self, from: response.data) else { return known }
        return known.merging(Dictionary(values.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })) { a, _ in a }
    }

    private struct Response {
        let data: Data
        let expires: Date?
        let pages: Int
    }

    private struct HTTPFailure: Error {
        let status: Int
        var retryAfter: Date?
    }

    private func request(
        _ path: String, characterID: Int? = nil, body: Data? = nil, deadline: Date
    ) async throws -> Response {
        try Task.checkCancellation()
        guard Date() < deadline else { throw URLError(.timedOut) }
        let defaults = WidgetMarketWatchlist.defaults
        if let until = defaults?.object(forKey: "widgetESIRetryAfter") as? Date, until > Date() {
            throw HTTPFailure(status: 429, retryAfter: until)
        }
        var request = URLRequest(url: URL(string: "https://esi.evetech.net/latest/" + path)!)
        request.setValue("Tritanium Widgets; tritanium_support@icloud.com", forHTTPHeaderField: "User-Agent")
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        var token: String?
        if let characterID {
            token = try await tokenProvider(characterID, nil, deadline)
        }
        for attempt in 0 ..< 2 {
            try Task.checkCancellation()
            guard Date() < deadline else { throw URLError(.timedOut) }
            request.timeoutInterval = min(8, max(1, deadline.timeIntervalSinceNow))
            if let token {
                request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            }
            let (data, response) = try await send(request, deadline: deadline)
            guard let response = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            if response.statusCode == 401, attempt == 0, let characterID {
                token = try await tokenProvider(characterID, token, deadline)
                continue
            }
            if response.statusCode == 420 || response.statusCode == 429 {
                let seconds = response.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
                    ?? response.value(forHTTPHeaderField: "X-Esi-Error-Limit-Reset").flatMap(Double.init) ?? 300
                let until = Date().addingTimeInterval(max(60, seconds))
                defaults?.set(until, forKey: "widgetESIRetryAfter")
                throw HTTPFailure(status: response.statusCode, retryAfter: until)
            }
            guard response.statusCode == 200 else { throw HTTPFailure(status: response.statusCode) }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = .gmt
            formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss z"
            return Response(
                data: data,
                expires: response.value(forHTTPHeaderField: "Expires").flatMap(formatter.date(from:)),
                pages: max(1, response.value(forHTTPHeaderField: "X-Pages").flatMap(Int.init) ?? 1)
            )
        }
        throw HTTPFailure(status: 401)
    }

    private func send(_ request: URLRequest, deadline: Date) async throws -> (Data, URLResponse) {
        while activeRequests >= Self.maxRequests {
            try Task.checkCancellation()
            guard Date() < deadline else { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(50))
        }
        try Task.checkCancellation()
        activeRequests += 1
        defer { activeRequests -= 1 }
        return try await session.data(for: request)
    }

    private func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    struct Colony: Decodable { let planet_id: Int
        let planet_type: String
        var last_update: Date?
    }

    struct ColonyDetail: Decodable { let pins: [Pin] }
    struct Pin: Decodable {
        let extractor_details: Extractor?
        let install_time: Date?
        let expiry_time: Date?
    }

    struct Extractor: Decodable {}
    private struct MarketOrder: Decodable { let is_buy_order: Bool
        let location_id: Int
        let price: Double
    }

    private struct HistoryPoint: Decodable { let date: String
        let average: Double
    }

    private struct Name: Decodable { let id: Int
        let name: String
    }

    static func planet(_ colony: Colony, pins: [Pin], name: String?) -> WidgetPlanet {
        let extractors = pins.filter { $0.extractor_details != nil }
        let cycles = extractors.compactMap { pin -> DateInterval? in
            guard let start = pin.install_time, let end = pin.expiry_time, end > start else { return nil }
            return DateInterval(start: start, end: end)
        }
        return WidgetPlanet(
            id: colony.planet_id,
            name: name,
            planetType: colony.planet_type,
            hasExtractor: !extractors.isEmpty,
            cycles: cycles
        )
    }
}
