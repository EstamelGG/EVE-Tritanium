import CloudKit
import CryptoKit
import Foundation

enum CloudSyncLog {
    static func diagnostic(_ error: Error) -> String {
        let code = failure(error)
        guard let cloud = error as? CKError, cloud.code == .invalidArguments else { return code }
        let info = (cloud as NSError).userInfo
        let underlying = info[NSUnderlyingErrorKey] as? NSError
        let messages = info.values.compactMap { $0 as? String }
            + (underlying?.userInfo.values.compactMap { $0 as? String } ?? [])
        let prefix = "\(code) (invalidArguments)"
        for message in messages.map({ $0.lowercased() }) where message.contains("production schema") {
            if message.contains("cannot create new type"), message.contains("nexuscollection") {
                return "\(prefix)，生产环境缺少记录类型 NexusCollection"
            }
            if message.contains("field"), message.contains("payload") {
                return "\(prefix)，生产环境拒绝字段变更，请检查 NexusCollection.payload (Asset)"
            }
            return "\(prefix)，请检查 CloudKit 生产环境 Schema"
        }
        return prefix
    }

    static func failure(_ error: Error) -> String {
        if let cloud = error as? CKError {
            return "CloudKit \(cloud.code.rawValue)"
        }
        if case DocumentFormatError.newerVersion = error {
            return "数据格式版本过高"
        }
        if case WatchlistMergeError.tooManyItems = error {
            return "市场关注列表超出上限"
        }
        let reason = error as NSError
        return "\(reason.domain) \(reason.code)"
    }

    static func fileCode(_ key: String) -> String? {
        guard let id = UUID(uuidString: key) else { return nil }
        return SHA256.hash(data: Data(id.uuidString.utf8)).prefix(5).map { String(format: "%02x", $0) }.joined()
    }

    static func changes(from original: CloudCollection.Entries, to updated: CloudCollection.Entries) -> String {
        let before = Set(original.keys).subtracting(["order"])
        let after = Set(updated.keys).subtracting(["order"])
        func describe(_ keys: Set<String>) -> String {
            let codes = keys.sorted().prefix(20).compactMap(fileCode)
            guard !codes.isEmpty else { return "\(keys.count)" }
            let suffix = keys.count > codes.count ? "…" : ""
            return "\(keys.count) [\(codes.joined(separator: ", "))\(suffix)]"
        }
        let modified = before.intersection(after).filter { original[$0] != updated[$0] }
        let order = original["order"] == updated["order"] ? "" : "，排序已变更"
        return "新增 \(describe(after.subtracting(before)))，更新 \(describe(modified))，删除 \(describe(before.subtracting(after)))\(order)"
    }
}

typealias CloudVersion = Result<String?, Error>

protocol CloudRecordStore: Sendable {
    func versions(_ ids: [CKRecord.ID]) async throws -> [CKRecord.ID: CloudVersion]
    func fetch(_ id: CKRecord.ID, includePayload: Bool) async throws -> (record: CKRecord, tag: String)?
    func save(_ record: CKRecord) async throws -> String
}

struct PrivateCloudRecordStore: CloudRecordStore {
    private var database: CKDatabase {
        CKContainer.default().privateCloudDatabase
    }

    static func itemError(_ error: Error, id: CKRecord.ID) -> Error {
        guard let cloud = error as? CKError, cloud.code == .partialFailure,
              let failures = cloud.partialErrorsByItemID, failures.count == 1,
              let failure = failures[id] else { return error }
        return failure
    }

    func versions(_ ids: [CKRecord.ID]) async throws -> [CKRecord.ID: CloudVersion] {
        let records = try await database.records(for: ids, desiredKeys: [])
        return records.mapValues { result in
            Result {
                do {
                    guard let tag = try result.get().recordChangeTag else { throw CocoaError(.fileReadUnknown) }
                    return tag
                } catch let error as CKError where error.code == .unknownItem {
                    return nil
                }
            }
        }
    }

    func fetch(_ id: CKRecord.ID, includePayload: Bool) async throws -> (record: CKRecord, tag: String)? {
        do {
            let results = try await database.records(for: [id], desiredKeys: includePayload ? ["payload"] : [])
            guard let record = try results[id]?.get(), let tag = record.recordChangeTag else {
                throw CocoaError(.fileReadUnknown)
            }
            return (record, tag)
        } catch {
            let failure = Self.itemError(error, id: id)
            if (failure as? CKError)?.code == .unknownItem {
                return nil
            }
            throw failure
        }
    }

    func save(_ record: CKRecord) async throws -> String {
        do {
            let changes = try await database.modifyRecords(
                saving: [record], deleting: [], savePolicy: .ifServerRecordUnchanged
            )
            guard let tag = try changes.saveResults[record.recordID]?.get().recordChangeTag else {
                throw CocoaError(.fileWriteUnknown)
            }
            return tag
        } catch {
            throw Self.itemError(error, id: record.recordID)
        }
    }
}

actor CloudDatabase {
    private struct Checkpoint: Codable {
        let tag: String
        let fingerprints: CloudCollection.Entries
    }

    private let database: any CloudRecordStore
    private let root: URL
    private let defaults: UserDefaults

    init(
        database: any CloudRecordStore = PrivateCloudRecordStore(),
        root: URL = .documentsDirectory, defaults: UserDefaults = .standard
    ) {
        self.database = database
        self.root = root
        self.defaults = defaults
    }

    private func recordID(_ collection: CloudCollection) -> CKRecord.ID {
        CKRecord.ID(recordName: "nexus-snapshot-v1-\(collection.rawValue)")
    }

    func versions(for selected: Set<CloudCollection>) async throws -> [CloudCollection: CloudVersion] {
        let ids = selected.map(recordID)
        let versions = try await database.versions(ids)
        return Dictionary(uniqueKeysWithValues: selected.map { collection in
            (collection, versions[recordID(collection)] ?? .failure(CocoaError(.fileReadUnknown)))
        })
    }

    struct Outcome {
        let count: Int
        let unchanged: Bool
    }

    func sync(
        _ collection: CloudCollection, account: String, forceFetch: Bool = false, version: CloudVersion? = nil
    ) async throws -> Outcome {
        let prefix = "[CloudSync][\(collection.rawValue)]"
        var stage = "开始"
        var attempt = 0
        do {
            return try await Self.retryConflicts {
                if attempt > 0 {
                    Logger.warning("\(prefix) 云端写入冲突，第 \(attempt) 次重试")
                }
                attempt += 1
                return try await self.syncOnce(
                    collection, account: account, forceFetch: forceFetch,
                    version: attempt == 1 ? version : nil, prefix: prefix, stage: &stage
                )
            }
        } catch {
            if Task.isCancelled || error is CancellationError {
                Logger.info("\(prefix) 同步已取消，阶段 \(stage)")
            } else {
                Logger.error("\(prefix) \(stage)失败，\(CloudSyncLog.diagnostic(error))")
            }
            throw error
        }
    }

    static func retryConflicts<Result>(_ operation: () async throws -> Result) async throws -> Result {
        for attempt in 0 ... 3 {
            try Task.checkCancellation()
            do {
                return try await operation()
            } catch let error as CKError where attempt < 3 {
                let failures = error.partialErrorsByItemID?.values.compactMap { $0 as? CKError } ?? []
                guard error.code == .serverRecordChanged ||
                    (error.code == .partialFailure && failures.count == 1 && failures.first?.code == .serverRecordChanged)
                else { throw error }
                try await Task.sleep(for: .seconds(1 << attempt))
            }
        }
        throw CKError(.serverRecordChanged)
    }

    private func syncOnce(
        _ collection: CloudCollection, account: String, forceFetch: Bool, version: CloudVersion?, prefix: String, stage: inout String
    ) async throws -> Outcome {
        stage = "读取本机数据"
        let recordID = recordID(collection)
        let preferenceKey = "CloudSync.\(account).\(recordID.recordName)"
        let saved = defaults.data(forKey: preferenceKey)
        let checkpoint = saved.flatMap { try? PropertyListDecoder().decode(Checkpoint.self, from: $0) }
        if saved != nil, checkpoint == nil {
            Logger.warning("\(prefix) 本机同步记录无法读取，按首次合并处理")
        }
        let local = try await collection.read(root: root, defaults: defaults)
        try collection.validate(local.entries)
        let localCount = local.entries.keys.count { $0 != "order" }
        stage = "检查云端版本"
        let knownMissing = try version.map { try $0.get() == nil } ?? false
        if !forceFetch, let checkpoint, CloudCollection.fingerprints(local.entries) == checkpoint.fingerprints {
            let tag: String?
            if let version {
                tag = try version.get()
            } else {
                tag = try await database.fetch(recordID, includePayload: false)?.tag
            }
            if tag == checkpoint.tag {
                return Outcome(count: localCount, unchanged: true)
            }
        }
        stage = "下载云端快照"
        let fetched = knownMissing ? nil : try await database.fetch(recordID, includePayload: true)
        try Task.checkCancellation()
        let remote: CloudArchive
        if let fetched {
            stage = "解析云端快照"
            guard let asset = fetched.record["payload"] as? CKAsset, let url = asset.fileURL else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let data = try Data(contentsOf: url)
            remote = try PropertyListDecoder().decode(CloudArchive.self, from: data)
            let count = remote.entries.keys.count { $0 != "order" }
            Logger.info("\(prefix) 已下载 \(data.count) 字节，云端 \(count) 项，删除记录 \(remote.deletions.count) 条")
        } else {
            guard !local.entries.isEmpty else {
                defaults.removeObject(forKey: preferenceKey)
                return Outcome(count: 0, unchanged: true)
            }
            Logger.info("\(prefix) 云端无快照，准备首次上传")
            remote = CloudArchive()
        }
        stage = "校验与合并"
        let backups = CloudConflictBackups(account: account)
        let merged = try collection.reconcile(
            local: local, remote: remote, baseline: fetched == nil ? [:] : checkpoint?.fingerprints ?? [:]
        ) { data, fromCloud in
            try backups.save(data, collection: collection, fromCloud: fromCloud)
            Logger.info("\(prefix) 已备份冲突版本，来源 \(fromCloud ? "云端" : "本机")")
        }
        var tag = fetched?.tag
        if merged != remote {
            stage = "生成上传文件"
            let record = fetched?.record ?? CKRecord(recordType: "NexusCollection", recordID: recordID)
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            let data = try PropertyListEncoder().encode(merged)
            try data.write(to: file, options: [.atomic, .completeFileProtection])
            record["payload"] = CKAsset(fileURL: file)
            try Task.checkCancellation()
            stage = "上传云端快照"
            Logger.info("\(prefix) 准备\(fetched == nil ? "创建" : "更新") NexusCollection，payload (Asset) \(data.count) 字节")
            tag = try await database.save(record)
            Logger.info("\(prefix) 已上传 \(data.count) 字节，\(CloudSyncLog.changes(from: remote.entries, to: merged.entries))")
        }
        guard let tag else { throw CocoaError(.fileWriteUnknown) }
        try Task.checkCancellation()
        if merged.entries != local.entries {
            stage = "写回本机"
            try await collection.apply(merged.entries, expected: local.entries, dates: merged.dates, root: root, defaults: defaults)
            Logger.info("\(prefix) 已写回本机，\(CloudSyncLog.changes(from: local.entries, to: merged.entries))")
        }
        stage = "保存同步记录"
        let updated = Checkpoint(tag: tag, fingerprints: CloudCollection.fingerprints(merged.entries))
        try defaults.set(PropertyListEncoder().encode(updated), forKey: preferenceKey)
        let count = merged.entries.keys.count { $0 != "order" }
        return Outcome(count: count, unchanged: false)
    }
}
