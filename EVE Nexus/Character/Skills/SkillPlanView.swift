import Foundation
import SwiftUI

struct SkillPlan: Identifiable {
    let id: UUID
    var name: String
    var skills: [PlannedSkill]
    var lastUpdated: Date
}

struct PlannedSkill: Identifiable {
    let id: UUID
    let skillID: Int
    let skillName: String
    let targetLevel: Int
}

struct SkillPlanData: Codable {
    private(set) var schemaVersion = DocumentSchema.current
    let id: UUID? // 可选，用于支持旧版本文件
    let name: String
    let lastUpdated: Date
    var skills: [String] // 格式: "type_id:level"
}

extension SkillPlanData {
    init(from decoder: Decoder) throws {
        try DocumentSchema.check(decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        lastUpdated = try container.decode(Date.self, forKey: .lastUpdated)
        skills = try container.decode([String].self, forKey: .skills)
    }
}

class SkillPlanFileManager {
    static let shared = SkillPlanFileManager()

    private convenience init() {
        let paths = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
        self.init(directory: paths[0].appendingPathComponent("SkillPlans", isDirectory: true))
    }

    init(directory: URL) {
        skillPlansDirectory = directory
        createSkillPlansDirectory()
    }

    private let skillPlansDirectory: URL

    private let saveLock = CloudCollection.plans.fileLock

    private func createSkillPlansDirectory() {
        do {
            try FileManager.default.createDirectory(
                at: skillPlansDirectory, withIntermediateDirectories: true
            )
        } catch {
            Logger.error("创建技能计划目录失败: \(error)")
        }
    }

    @discardableResult
    func saveSkillPlan(characterId _: Int, plan: SkillPlan, databaseManager _: DatabaseManager) throws -> SkillPlan {
        saveLock.lock()
        defer { saveLock.unlock() }
        let existingPlans = try loadPlanRecords()
        try SkillPlanNaming.validate(
            plan.name, planID: plan.id, existingPlans: existingPlans.map { ($0.data.id, $0.data.name) }
        )

        let inputSkills = plan.skills.map { (skillId: $0.skillID, level: $0.targetLevel) }
        let correctedSkills = SkillQueueCorrector().correctSkillQueue(inputSkills: inputSkills)
        var correctedPlan = plan
        correctedPlan.name = SkillPlanNaming.normalized(plan.name)
        correctedPlan.skills = SkillPlanHelper.rebuildSkills(
            corrected: correctedSkills, existing: plan.skills
        )

        let fileURL = existingPlans.first { $0.data.id == plan.id }?.url
            ?? skillPlansDirectory.appendingPathComponent("\(plan.id).json")

        let correctedSkillStrings = correctedSkills.map { "\($0.skillId):\($0.level)" }

        if FileManager.default.fileExists(atPath: fileURL.path) {
            guard let existing = existingPlans.first(where: { $0.url == fileURL && $0.data.id == plan.id }) else {
                throw CocoaError(.fileWriteFileExists)
            }
            if existing.data.name == correctedPlan.name, existing.data.skills == correctedSkillStrings {
                return correctedPlan
            }
        }

        // 如果文件不存在或内容有变化，则创建新的计划数据并保存
        let planData = SkillPlanData(
            id: plan.id,
            name: correctedPlan.name,
            lastUpdated: Date(),
            skills: correctedSkillStrings
        )

        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .formatted(DateFormatter.iso8601Full)
            let data = try encoder.encode(planData)
            try data.write(to: fileURL, options: .atomic)
            CloudCollection.plans.localDataChanged()
            // 写盘成功后将内存中的计划时间同步为落盘时间，避免列表行的“更新时间”滞后
            correctedPlan.lastUpdated = planData.lastUpdated
            Logger.debug("保存技能计划成功: \(fileURL.lastPathComponent)")
        } catch {
            Logger.error("保存技能计划失败: \(fileURL.lastPathComponent) - \(error)")
            throw error
        }

        return correctedPlan
    }

    func loadSkillPlans(
        characterId: Int,
        learnedSkills _: [Int: CharacterSkill] = [:]
    ) -> [SkillPlan] {
        saveLock.lock()
        defer { saveLock.unlock() }
        let fileManager = FileManager.default

        do {
            Logger.debug("开始加载技能计划，角色ID: \(characterId)")
            let files = try fileManager.contentsOfDirectory(
                at: skillPlansDirectory, includingPropertiesForKeys: nil
            )
            Logger.debug("找到文件数量: \(files.count)")

            preprocessFiles(files)
            try renameDuplicatePlans()

            // 预处理后重新扫描目录，获取迁移后的新文件
            let updatedFiles = try fileManager.contentsOfDirectory(
                at: skillPlansDirectory, includingPropertiesForKeys: nil
            )
            Logger.debug("预处理后文件数量: \(updatedFiles.count)")

            let plans = updatedFiles.filter { url in
                url.pathExtension == "json"
            }.compactMap { url -> SkillPlan? in
                do {
                    Logger.debug("尝试解析文件: \(url.lastPathComponent)")
                    let data = try Data(contentsOf: url)

                    let decoder = JSONDecoder()
                    decoder.dateDecodingStrategy = .formatted(DateFormatter.iso8601Full)
                    let planData = try decoder.decode(SkillPlanData.self, from: data)

                    // 从文件内容中读取 UUID（预处理后所有文件都应该有 UUID）
                    guard let validPlanId = planData.id else {
                        Logger.error("文件缺少 UUID（预处理可能失败）: \(url.lastPathComponent)")
                        return nil
                    }

                    Logger.debug("从文件内容中读取 UUID: \(validPlanId)")

                    // 将技能字符串转换为 PlannedSkill 列表（文件已在保存时修正）
                    let skills = planData.skills.compactMap { skillString -> PlannedSkill? in
                        let components = skillString.split(separator: ":")
                        guard components.count == 2,
                              let typeId = Int(components[0]),
                              let level = Int(components[1])
                        else {
                            return nil
                        }
                        let skillName = SkillTreeManager.shared.getSkillName(for: typeId)
                            ?? "Unknown Skill (\(typeId))"
                        return PlannedSkill(
                            id: UUID(),
                            skillID: typeId,
                            skillName: skillName,
                            targetLevel: level
                        )
                    }

                    let plan = SkillPlan(
                        id: validPlanId,
                        name: planData.name,
                        skills: skills,
                        lastUpdated: planData.lastUpdated
                    )

                    Logger.success("成功创建技能计划对象: \(plan.name)")
                    return plan

                } catch {
                    Logger.error("读取技能计划失败: \(error.localizedDescription)")
                    if let decodingError = error as? DecodingError {
                        switch decodingError {
                        case let .dataCorrupted(context):
                            Logger.error("数据损坏: \(context.debugDescription)")
                        case let .keyNotFound(key, context):
                            Logger.error("未找到键: \(key.stringValue), 路径: \(context.codingPath)")
                        case let .typeMismatch(type, context):
                            Logger.error("类型不匹配: 期望 \(type), 路径: \(context.codingPath)")
                        case let .valueNotFound(type, context):
                            Logger.error("值未找到: 类型 \(type), 路径: \(context.codingPath)")
                        @unknown default:
                            Logger.error("未知解码错误: \(decodingError)")
                        }
                    }
                    return nil
                }
            }
            .sorted { $0.lastUpdated > $1.lastUpdated }

            Logger.success("成功加载技能计划数量: \(plans.count)")
            return plans

        } catch {
            Logger.error("读取技能计划目录失败: \(error.localizedDescription)")
            return []
        }
    }

    func loadPlanNames() -> [(id: UUID?, name: String)] {
        saveLock.lock()
        defer { saveLock.unlock() }
        do {
            try renameDuplicatePlans()
            return try loadPlanRecords().map { ($0.data.id, $0.data.name) }
        } catch {
            Logger.error("读取技能计划名称失败: \(error)")
            return []
        }
    }

    private func loadPlanRecords() throws -> [(url: URL, data: SkillPlanData)] {
        let files = try FileManager.default.contentsOfDirectory(
            at: skillPlansDirectory, includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .formatted(DateFormatter.iso8601Full)
        return files.compactMap { url in
            guard let data = try? Data(contentsOf: url),
                  let plan = try? decoder.decode(SkillPlanData.self, from: data)
            else { return nil }
            return (url, plan)
        }
    }

    private func renameDuplicatePlans() throws {
        let records = try loadPlanRecords().sorted {
            ($0.data.id?.uuidString ?? $0.url.lastPathComponent) < ($1.data.id?.uuidString ?? $1.url.lastPathComponent)
        }
        let names = SkillPlanNaming.uniqueNames(for: records.map { $0.data.name })
        for (record, name) in zip(records, names) where record.data.name != name {
            _ = try Self.updateMetadata(
                Data(contentsOf: record.url), at: record.url, field: "name", value: name, fallback: record.data.lastUpdated
            )
            Logger.info("技能计划重名，自动重命名: \(record.data.name) → \(name)")
        }
    }

    func deleteSkillPlan(characterId _: Int, plan: SkillPlan) {
        saveLock.lock()
        defer { saveLock.unlock() }
        do {
            guard let fileURL = try loadPlanRecords().first(where: { $0.data.id == plan.id })?.url else { return }
            try FileManager.default.removeItem(at: fileURL)
            CloudCollection.plans.localDataChanged()
            Logger.debug("删除技能计划成功: \(fileURL.lastPathComponent)")
        } catch {
            Logger.error("删除技能计划失败: \(plan.id) - \(error)")
        }
    }

    private static func updateMetadata(
        _ data: Data, at url: URL, field: String, value: String, fallback: Date
    ) throws -> Data {
        guard var json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        json[field] = value
        let migrated = try JSONSerialization.data(withJSONObject: json, options: .sortedKeys)
        let date = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate ?? fallback
        guard try Data(contentsOf: url) == data else { throw CocoaError(.fileWriteFileExists) }
        try migrated.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
        return migrated
    }

    private func preprocessFiles(_ files: [URL]) {
        for url in files where url.pathExtension == "json" {
            do {
                let data = try Data(contentsOf: url)
                if try JSONDecoder().decode(DocumentSchema.self, from: data).version < DocumentSchema.current {
                    _ = try CloudCollection.plans.migrateDocument(data, at: url)
                }
            } catch {
                Logger.error("无法迁移技能计划，保留原文件: \(url.lastPathComponent) - \(error)")
            }
        }
    }
}

struct SkillPlanView: View {
    @Environment(\.timeZone) private var displayTimeZone
    @Environment(\.locale) private var displayLocale
    let characterId: Int
    @ObservedObject var databaseManager: DatabaseManager
    @State private var skillPlans: [SkillPlan] = []
    @State private var isShowingAddAlert = false
    @State private var newPlanName = ""
    @State private var searchText = ""
    @State private var learnedSkills: [Int: CharacterSkill] = [:] // 添加已学习技能的状态变量
    @State private var isShowingRenameAlert = false
    @State private var renamePlan: SkillPlan?
    @State private var renamePlanName = ""
    /// 手动新建计划后自动进入的详情页
    @State private var newPlanToOpen: UUID?
    @State private var showSaveError = false
    @State private var saveErrorMessage = ""

    private var newPlanNameError: SkillPlanNaming.ValidationError? {
        SkillPlanNaming.validationError(
            for: newPlanName, existingPlans: skillPlans.map { ($0.id, $0.name) }
        )
    }

    private var renamePlanNameError: SkillPlanNaming.ValidationError? {
        SkillPlanNaming.validationError(
            for: renamePlanName, excludingPlanID: renamePlan?.id,
            existingPlans: skillPlans.map { ($0.id, $0.name) }
        )
    }

    /// 添加过滤后的计划列表计算属性
    private var filteredPlans: [SkillPlan] {
        if searchText.isEmpty {
            return skillPlans
        } else {
            return skillPlans.filter { plan in
                plan.name.localizedCaseInsensitiveContains(searchText)
            }
        }
    }

    var body: some View {
        List {
            if filteredPlans.isEmpty {
                if searchText.isEmpty {
                    Text(NSLocalizedString("Main_Skills_Plan_Empty", comment: ""))
                        .foregroundColor(.secondary)
                } else {
                    Text(String.localizedStringWithFormat(NSLocalizedString("Main_EVE_Mail_No_Results", comment: "")))
                        .foregroundColor(.secondary)
                }
            } else {
                ForEach(filteredPlans) { plan in
                    NavigationLink {
                        SkillPlanDetailView(
                            plan: plan,
                            characterId: characterId,
                            databaseManager: databaseManager,
                            skillPlans: $skillPlans
                        )
                    } label: {
                        planRowView(plan)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            if let index = skillPlans.firstIndex(where: { $0.id == plan.id }) {
                                deletePlan(at: IndexSet(integer: index))
                            }
                        } label: {
                            Label(NSLocalizedString("Misc_Delete", comment: ""), systemImage: "trash")
                        }

                        Button {
                            renamePlan = plan
                            renamePlanName = plan.name
                            isShowingRenameAlert = true
                        } label: {
                            Label(NSLocalizedString("Misc_Rename", comment: ""), systemImage: "pencil")
                        }
                        .tint(.blue)
                    }
                    .contextMenu {
                        Button {
                            renamePlan = plan
                            renamePlanName = plan.name
                            isShowingRenameAlert = true
                        } label: {
                            Label(NSLocalizedString("Misc_Rename", comment: ""), systemImage: "pencil")
                        }

                        Button(role: .destructive) {
                            if let index = skillPlans.firstIndex(where: { $0.id == plan.id }) {
                                deletePlan(at: IndexSet(integer: index))
                            }
                        } label: {
                            Label(NSLocalizedString("Misc_Delete", comment: ""), systemImage: "trash")
                        }
                    }
                }
                .listRowInsets(EdgeInsets(top: 4, leading: 18, bottom: 4, trailing: 18))
            }
        }
        .navigationTitle(NSLocalizedString("Main_Skills_Plan", comment: ""))
        .navigationDestination(item: $newPlanToOpen) { planID in
            if let plan = skillPlans.first(where: { $0.id == planID }) {
                SkillPlanDetailView(
                    plan: plan,
                    characterId: characterId,
                    databaseManager: databaseManager,
                    skillPlans: $skillPlans
                )
            }
        }
        .searchable(
            text: $searchText,
            // placement: .navigationBarDrawer(displayMode: .always),
            prompt: NSLocalizedString("Main_Database_Search", comment: "")
        )
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    newPlanName = ""
                    isShowingAddAlert = true
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .alert(
            NSLocalizedString("Main_Skills_Plan_Add", comment: ""), isPresented: $isShowingAddAlert
        ) {
            TextField(NSLocalizedString("Main_Skills_Plan_Name", comment: ""), text: $newPlanName)

            Button(NSLocalizedString("Main_Skills_Plan_Add", comment: "")) {
                if !newPlanName.isEmpty {
                    let newPlan = SkillPlan(
                        id: UUID(),
                        name: newPlanName,
                        skills: [],
                        lastUpdated: Date()
                    )
                    do {
                        let savedPlan = try SkillPlanFileManager.shared.saveSkillPlan(
                            characterId: characterId, plan: newPlan, databaseManager: databaseManager
                        )
                        skillPlans.append(savedPlan)
                        newPlanToOpen = savedPlan.id
                        newPlanName = ""
                    } catch {
                        saveErrorMessage = error.localizedDescription
                        showSaveError = true
                    }
                }
            }
            .disabled(newPlanNameError != nil)

            Button(NSLocalizedString("Main_EVE_Mail_Cancel", comment: ""), role: .cancel) {
                newPlanName = ""
            }
        } message: {
            Text(newPlanNameError == .duplicateName
                ? (newPlanNameError?.localizedDescription ?? "")
                : NSLocalizedString("Main_Skills_Plan_Name", comment: ""))
        }
        .alert(NSLocalizedString("Misc_Rename", comment: ""), isPresented: $isShowingRenameAlert) {
            TextField(NSLocalizedString("Misc_Name", comment: ""), text: $renamePlanName)

            Button(NSLocalizedString("Misc_Done", comment: "")) {
                if let plan = renamePlan, !renamePlanName.isEmpty {
                    if let index = skillPlans.firstIndex(where: { $0.id == plan.id }) {
                        var updatedPlan = skillPlans[index]
                        updatedPlan.name = renamePlanName
                        do {
                            skillPlans[index] = try SkillPlanFileManager.shared.saveSkillPlan(
                                characterId: characterId,
                                plan: updatedPlan,
                                databaseManager: databaseManager
                            )
                        } catch {
                            saveErrorMessage = error.localizedDescription
                            showSaveError = true
                        }
                    }
                }
                renamePlan = nil
                renamePlanName = ""
            }
            .disabled(renamePlanNameError != nil)

            Button(NSLocalizedString("Main_EVE_Mail_Cancel", comment: ""), role: .cancel) {
                renamePlan = nil
                renamePlanName = ""
            }
        } message: {
            if renamePlanNameError == .duplicateName {
                Text(renamePlanNameError?.localizedDescription ?? "")
            }
        }
        .alert(NSLocalizedString("Main_Skills_Plan_Name", comment: ""), isPresented: $showSaveError) {
            Button(NSLocalizedString("Misc_Done", comment: ""), role: .cancel) {}
        } message: {
            Text(saveErrorMessage)
        }
        .task {
            // 先加载角色已学习的技能
            await loadLearnedSkills()
            // 然后加载已保存的技能计划
            skillPlans = SkillPlanFileManager.shared.loadSkillPlans(
                characterId: characterId,
                learnedSkills: learnedSkills
            )
        }
        .onReceive(NotificationCenter.default.publisher(for: CloudCollection.plans.didChange)) { _ in
            skillPlans = SkillPlanFileManager.shared.loadSkillPlans(characterId: characterId, learnedSkills: learnedSkills)
        }
    }

    private func planRowView(_ plan: SkillPlan) -> some View {
        HStack(alignment: .center, spacing: 8) {
            // 左侧：计划名称和更新时间
            VStack(alignment: .leading, spacing: 4) {
                Text(plan.name)
                    .font(.headline)
                    .lineLimit(1)

                Text(formatDate(plan.lastUpdated))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Spacer()

            // 右侧：技能数量和训练时间
            VStack(alignment: .trailing, spacing: 4) {
                Text(
                    String(
                        format: "%d %@", plan.skills.count,
                        NSLocalizedString("Main_Skills_Plan_Skills", comment: "")
                    )
                )
                .font(.subheadline)
                .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private func formatDate(_ date: Date) -> String {
        let now = Date()
        let components = Calendar.current.dateComponents(
            [.minute, .hour, .day], from: date, to: now
        )

        if let days = components.day {
            if days > 30 {
                // 超过30天显示具体日期
                return FormatUtil.formatDate(date, pattern: NSLocalizedString("Date_Format_Month_Day", comment: ""))
            } else if days > 0 {
                return String.localizedStringWithFormat(NSLocalizedString("Time_Days_Ago", comment: ""), days)
            }
        }

        if let hours = components.hour, hours > 0 {
            return String.localizedStringWithFormat(NSLocalizedString("Time_Hours_Ago", comment: ""), hours)
        } else if let minutes = components.minute, minutes > 0 {
            return String.localizedStringWithFormat(NSLocalizedString("Time_Minutes_Ago", comment: ""), minutes)
        } else {
            return NSLocalizedString("Time_Just_Now", comment: "")
        }
    }

    private func deletePlan(at offsets: IndexSet) {
        let planIdsToDelete = offsets.map { filteredPlans[$0].id }
        skillPlans.removeAll { plan in
            if planIdsToDelete.contains(plan.id) {
                SkillPlanFileManager.shared.deleteSkillPlan(characterId: characterId, plan: plan)
                return true
            }
            return false
        }
    }

    /// 添加加载已学习技能的方法
    private func loadLearnedSkills() async {
        do {
            // 调用API获取技能数据
            let skillsResponse = try await CharacterSkillsAPI.shared.fetchCharacterSkills(
                characterId: characterId,
                forceRefresh: false
            )

            // 使用技能ID到技能信息的映射
            learnedSkills = skillsResponse.skillsMap
            Logger.success("成功加载角色技能数量: \(learnedSkills.count)")
        } catch {
            Logger.error("获取技能数据失败: \(error)")
        }
    }
}

extension DateFormatter {
    static let iso8601Full: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSZZZZZ"
        formatter.calendar = Calendar(identifier: .iso8601)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }()
}
