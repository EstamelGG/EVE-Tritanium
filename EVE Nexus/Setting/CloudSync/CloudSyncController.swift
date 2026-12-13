import CloudKit
import SwiftUI
import UIKit

struct CloudSyncTiming {
    typealias Instant = ContinuousClock.Instant
    var lastCheck: Instant?
    var nextCheck = Instant.now
    private var firstEdit: Instant?
    private(set) var upload: Instant?
    private(set) var retry: Instant?
    private var delay = 15

    mutating func resume(at now: Instant) {
        if retry == nil, lastCheck.map({ $0.duration(to: now) >= .seconds(180) }) ?? true {
            nextCheck = now.advanced(by: .seconds(3))
        }
    }

    mutating func edited(at now: Instant) {
        let first = firstEdit ?? now
        firstEdit = first
        upload = min(first.advanced(by: .seconds(30)), now.advanced(by: .seconds(5)))
    }

    mutating func drain() {
        firstEdit = nil
        upload = nil
    }

    mutating func completed(at now: Instant, full: Bool, retryAfter: TimeInterval?) {
        if full {
            lastCheck = now
            nextCheck = now.advanced(by: .seconds(900))
            retry = nil
        }
        if let retryAfter {
            retry = now.advanced(by: .seconds(max(Double(delay), retryAfter)))
            delay = min(delay * 2, 900)
        } else if full {
            delay = 15
        }
    }

    var deadline: Instant {
        retry ?? min(nextCheck, upload ?? nextCheck)
    }
}

@MainActor
final class CloudSyncController: ObservableObject {
    enum CollectionResult {
        case synced(Int)
        case failed(String)
    }

    static let shared = CloudSyncController()
    private let defaults: UserDefaults
    private let accountID: () async throws -> String
    private let store: CloudDatabase
    private var task: Task<Void, Never>?
    private var idleWait: Task<Void, Never>?
    @Published private var pendingChanges = Set<CloudCollection>()
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    private var timing = CloudSyncTiming()
    private var foreground = false
    private let tokenSync = CloudTokenSync()
    @Published private(set) var enabled: Bool
    @Published private(set) var tokens: Bool
    @Published private(set) var running = false
    @Published private(set) var issue: String?
    @Published private(set) var results = [CloudCollection: CollectionResult]()
    @Published private(set) var tokenSummary: CloudTokenSync.Summary?
    @Published private(set) var lastSync: Date?

    init(
        defaults: UserDefaults = .standard, store: CloudDatabase = CloudDatabase(),
        accountID: @escaping () async throws -> String = {
            let container = CKContainer.default()
            guard try await container.accountStatus() == .available else { throw CKError(.notAuthenticated) }
            return try await container.userRecordID().recordName
        }
    ) {
        self.defaults = defaults
        self.store = store
        self.accountID = accountID
        let active = defaults.bool(forKey: "CloudSync.enabled")
        enabled = active
        tokens = active && defaults.bool(forKey: "CloudSync.tokens")
        lastSync = defaults.object(forKey: "CloudSync.lastSync") as? Date
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        defaults.set(value, forKey: "CloudSync.enabled")
        if !value {
            tokens = false
            defaults.set(false, forKey: "CloudSync.tokens")
            defaults.removeObject(forKey: "CloudSync.account")
        }
        schedule()
    }

    func setTokens(_ value: Bool) {
        tokens = enabled && value
        defaults.set(tokens, forKey: "CloudSync.tokens")
        schedule()
    }

    var status: String {
        if running {
            return "syncing"
        }
        if issue != nil || (tokenSummary?.failures ?? 0) > 0 || results.values.contains(where: {
            if case .failed = $0 {
                return true
            }
            return false
        }) {
            return "incomplete"
        }
        if !pendingChanges.isEmpty || results.count != CloudCollection.allCases.count || (tokens && tokenSummary == nil) {
            return "pending"
        }
        return "synced"
    }

    func setForeground(_ value: Bool) {
        guard foreground != value else { return }
        foreground = value
        if value {
            Task.detached(priority: .utility) { CloudConflictBackups.pruneExpired() }
            guard enabled else { return }
            if backgroundTask != .invalid {
                idleWait?.cancel()
                return
            }
            timing.resume(at: .now)
            start()
        } else if backgroundTask != .invalid {
            idleWait?.cancel()
        } else {
            stop()
        }
    }

    private func stop() {
        task?.cancel()
        idleWait?.cancel()
        finishBackgroundTask()
        running = false
    }

    private func finishBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    func localDataChanged(_ collection: CloudCollection) {
        guard foreground, enabled else { return }
        if backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "CloudSync") { [weak self] in
                self?.finishBackgroundTask()
                if self?.foreground == false {
                    self?.schedule()
                }
            }
        }
        pendingChanges.insert(collection)
        timing.edited(at: .now)
        results[collection] = nil
        idleWait?.cancel()
    }

    func schedule(immediate: Bool = false) {
        stop()
        timing = CloudSyncTiming()
        pendingChanges.removeAll()
        issue = nil
        results = [:]
        tokenSummary = nil
        guard foreground, enabled else { return }
        if !immediate {
            timing.resume(at: .now)
        }
        start(forceFetch: immediate)
    }

    private func start(forceFetch: Bool = false) {
        task = Task {
            var manual = forceFetch
            while !Task.isCancelled {
                if pendingChanges.isEmpty {
                    finishBackgroundTask()
                    guard foreground else { return }
                }
                let deadline = timing.deadline
                if !foreground, let retry = timing.retry, retry > .now {
                    // The next full check reads edits from disk after the server cooldown.
                    finishBackgroundTask()
                    return
                }
                if foreground, !manual, deadline > .now {
                    let wait = Task<Void, Never> { try? await Task.sleep(until: deadline, clock: .continuous) }
                    idleWait = wait
                    await wait.value
                    guard !Task.isCancelled else { return }
                    idleWait = nil
                    continue
                }
                let full = foreground && (manual || (timing.retry ?? timing.nextCheck) <= .now)
                let selected = full ? Set(CloudCollection.allCases) : pendingChanges
                pendingChanges.removeAll()
                timing.drain()
                let retry = await sync(selected, fullCheck: full, forceFetch: manual)
                guard !Task.isCancelled else { return }
                timing.completed(at: .now, full: full, retryAfter: retry)
                manual = false
            }
        }
    }

    private func retryDelay(_ error: Error) -> TimeInterval? {
        guard let error = error as? CKError else { return nil }
        switch error.code {
        case .networkFailure, .networkUnavailable, .serviceUnavailable, .requestRateLimited, .zoneBusy:
            return error.retryAfterSeconds ?? 0
        default:
            return nil
        }
    }

    private func sync(_ selected: Set<CloudCollection>, fullCheck: Bool, forceFetch: Bool) async -> TimeInterval? {
        running = true
        let started = ContinuousClock.now
        let trigger = forceFetch ? "手动检查" : (fullCheck ? "自动检查" : "本机变更")
        var unchanged = 0
        var retry: TimeInterval?
        if fullCheck || issue == "unavailable" {
            issue = nil
        }
        if fullCheck {
            tokenSummary = nil
        }
        defer {
            if !Task.isCancelled {
                running = false
            }
        }
        do {
            let account = try await accountID()
            try Task.checkCancellation()
            if let previous = defaults.string(forKey: "CloudSync.account"), account != previous {
                Logger.warning("[CloudSync] Apple 账户已变更，暂停同步")
                issue = "changed"
                return nil
            }
            defaults.set(account, forKey: "CloudSync.account")
            var versions = [CloudCollection: CloudVersion]()
            if !forceFetch, !selected.isEmpty {
                do {
                    versions = try await store.versions(for: selected)
                } catch {
                    try Task.checkCancellation()
                    retry = retryDelay(error)
                    Logger.error("[CloudSync] 批量检查失败，\(CloudSyncLog.diagnostic(error))")
                    issue = "unavailable"
                    for collection in selected {
                        results[collection] = nil
                    }
                }
            }
            for collection in CloudCollection.allCases where selected.contains(collection) {
                guard forceFetch || versions[collection] != nil else { continue }
                try Task.checkCancellation()
                do {
                    let outcome = try await store.sync(
                        collection, account: account, forceFetch: forceFetch, version: versions[collection]
                    )
                    try Task.checkCancellation()
                    if outcome.unchanged {
                        unchanged += 1
                    }
                    results[collection] = .synced(outcome.count)
                } catch DocumentFormatError.newerVersion {
                    try Task.checkCancellation()
                    results[collection] = .failed(String(format: cloudText("newerDocuments"), cloudText(collection.rawValue)))
                } catch WatchlistMergeError.tooManyItems {
                    try Task.checkCancellation()
                    results[collection] = .failed(String(format: cloudText("marketLimit"), MarketClipboardParser.maxImportDistinctTypeCount))
                } catch {
                    try Task.checkCancellation()
                    if let delay = retryDelay(error) {
                        retry = max(retry ?? 0, delay)
                    }
                    let code = CloudSyncLog.failure(error)
                    results[collection] = .failed(String(format: cloudText("failed"), cloudText(collection.rawValue)) + " (\(code))")
                }
            }
            if fullCheck, foreground, tokens {
                try Task.checkCancellation()
                do {
                    let summary = try await tokenSync.run(account: account)
                    try Task.checkCancellation()
                    tokenSummary = summary
                } catch {
                    try Task.checkCancellation()
                    issue = "keychainError"
                }
            }
            try Task.checkCancellation()
            let complete = selected.allSatisfy { collection in
                if case .synced = results[collection] {
                    return true
                }
                return false
            }
            if !selected.isEmpty {
                let elapsed = started.duration(to: .now).formatted(.units(allowed: [.milliseconds]))
                let summary = unchanged == selected.count ? "全部无变化" : "无变化 \(unchanged) 类，\(complete ? "同步成功" : "部分失败")"
                Logger.info("[CloudSync] 个人数据云同步，\(trigger)，共 \(selected.count) 类，\(summary)，耗时 \(elapsed)")
            }
            if fullCheck, foreground, complete, pendingChanges.isEmpty, issue == nil, tokenSummary?.failures ?? 0 == 0 {
                lastSync = Date()
                defaults.set(lastSync, forKey: "CloudSync.lastSync")
            }
        } catch {
            if !Task.isCancelled {
                Logger.error("[CloudSync] 检查 iCloud 账户失败，\(CloudSyncLog.failure(error))")
                retry = retryDelay(error)
                issue = "unavailable"
            } else if !selected.isEmpty {
                Logger.info("[CloudSync] 个人数据同步任务已取消")
            }
        }
        return retry
    }
}
