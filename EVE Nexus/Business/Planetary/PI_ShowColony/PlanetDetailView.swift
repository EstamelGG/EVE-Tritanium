import Combine
import SwiftUI

struct PlanetDetailView: View {
    @Environment(\.locale) private var displayLocale
    @Environment(\.timeZone) private var displayTimeZone
    let characterId: Int
    let planetId: Int
    let planetName: String
    @State private var planetDetail: PlanetaryDetail?
    @State private var isLoading = true
    @State private var error: Error?
    @State private var typeNames: [Int: String] = [:]
    @State private var typeIcons: [Int: String] = [:]
    @State private var typeGroupIds: [Int: Int] = [:] // 存储type_id到group_id的映射（用于判断设施类型）
    @State private var typeMarketGroupIds: [Int: Int] = [:] // 存储type_id到marketGroupID的映射（用于排序仓储内容）
    @State private var typeVolumes: [Int: Double] = [:] // 存储type_id到体积的映射
    @State private var typeEnNames: [Int: String] = [:] // 存储type_id到en_name的映射（用于识别工厂类型）
    private struct StoragePriceRequest: Equatable {
        let revision: UUID
        let typeIds: [Int]
    }

    @State private var storagePriceRequest: StoragePriceRequest?
    @State private var storageContentMarketPrices: [Int: MarketPriceData] = [:] // 仓储物品 EIV 估价（整页一次拉取）
    @State private var schematicDetails: [Int: SchematicInfo] = [:]
    @State private var colonyRevision = UUID() // 刷新后丢弃旧模拟及快照结果
    @State private var simulatedColony: Colony? // 添加模拟结果状态
    @State private var hourlySnapshots: [Int: Colony] = [:] // 快照 [分钟数: 殖民地状态]，使用分钟数作为key以保留精度
    @State private var selectedMinutes: Int = 0 // 当前选中的分钟数（0 = 当前时间）
    @State private var isGeneratingSnapshots = false // 是否正在生成快照
    @State private var storageVolumeCache: [Int64: [Int: Double]] = [:] // 存储设施体积缓存 [pinId: [分钟数: 体积]]
    @State private var simulationProgress: Double = 0.0 // 模拟进度（0.0 到 1.0）
    @State private var isSimulatingInitial = false // 是否正在执行初始模拟
    @State private var currentTime = Date()
    @State private var lastCycleCheck: Int = -1
    @State private var hasInitialized = false
    @State private var isRealtimeMode: Bool = false // 实时模式状态
    @State private var lastSimulationTime: Date? // 上次模拟的时间，用于防抖
    @State private var isSimulating: Bool = false // 是否正在模拟中，避免重复触发
    @State private var checkpointTime: Date? // 存储 checkpoint 时间，用于计算进度
    let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    /// 计算要显示的殖民地
    /// - 如果selectedMinutes == 0，显示实时模拟结果（simulatedColony）
    /// - 如果selectedMinutes > 0，显示对应分钟数的快照
    private var displayColony: Colony? {
        if selectedMinutes == 0 {
            return simulatedColony
        } else if let snapshot = hourlySnapshots[selectedMinutes] {
            return snapshot
        }
        return simulatedColony
    }

    /// 判断当前现实时间的殖民地是否已停工（用于禁用控件和显示提示）
    private var isRealtimeColonyStopped: Bool {
        // 只有在实时模式（selectedMinutes == 0）时才检查
        guard selectedMinutes == 0, let colony = simulatedColony else { return false }
        return !ColonySimulation.isColonyStillWorking(colony: colony)
    }

    /// 计算最大分钟数
    private var maxMinutes: Int {
        hourlySnapshots.keys.max() ?? 0
    }

    /// 获取所有可用的快照分钟数（排序后）
    private var availableSnapShot: [Int] {
        hourlySnapshots.keys.sorted()
    }

    /// 获取当前选中分钟数在采样点序列中的索引
    private var selectedSnapshotIndex: Int {
        let sorted = availableSnapShot
        return sorted.firstIndex(of: selectedMinutes) ?? 0
    }

    /// 根据索引获取对应的分钟数
    private func getMinutesAtIndex(_ index: Int) -> Int {
        let sorted = availableSnapShot
        guard index >= 0 && index < sorted.count else {
            return index < 0 ? 0 : (sorted.last ?? 0)
        }
        return sorted[index]
    }

    /// 找到下一个可用的快照时间点（分钟数）
    private func nextAvailableMinutes(after minutes: Int) -> Int? {
        let sorted = availableSnapShot
        return sorted.first { $0 > minutes }
    }

    /// 找到上一个可用的快照时间点（分钟数）
    private func previousAvailableMinutes(before minutes: Int) -> Int? {
        let sorted = availableSnapShot
        return sorted.last { $0 < minutes }
    }

    private let storageCapacities: [Int: Double] = [
        1027: 500.0, // 500m3
        1030: 10000.0, // 10000m3
        1029: 12000.0, // 12000m3
    ]

    var body: some View {
        ZStack {
            if let error = error {
                // 错误状态
                VStack {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.largeTitle)
                        .foregroundColor(.red)
                    Text(error.localizedDescription)
                        .multilineTextAlignment(.center)
                        .padding()
                }
            } else if let detail = planetDetail, !isLoading {
                // 数据已加载，显示列表
                List {
                    // 对设施进行排序
                    let sortedPins = detail.pins.sorted { pin1, pin2 in
                        let group1 = typeGroupIds[pin1.typeId] ?? 0
                        let group2 = typeGroupIds[pin2.typeId] ?? 0

                        /// 定义组的优先级
                        func getPriority(_ groupId: Int) -> Int {
                            switch groupId {
                            case 1027: return 0 // 指挥中心优先级最高
                            case 1029, 1030: return 1 // 仓库类（存储设施、发射台）
                            case 1063: return 2 // 采集器
                            case 1028: return 3 // 工厂
                            default: return 999
                            }
                        }

                        let priority1 = getPriority(group1)
                        let priority2 = getPriority(group2)

                        // 如果优先级不同，按优先级排序
                        if priority1 != priority2 {
                            return priority1 < priority2
                        }

                        // 如果都是工厂（groupId == 1028）：输出等级 P4>P3>P2>P1>P0，再按输入种类数，再 pinId
                        if group1 == 1028 && group2 == 1028 {
                            let level1 = getFactoryOutputProductLevel(pin: pin1)
                            let level2 = getFactoryOutputProductLevel(pin: pin2)
                            if level1 != level2 {
                                return level1 > level2
                            }
                            let inputCount1 = getFactoryInputCount(pin: pin1)
                            let inputCount2 = getFactoryInputCount(pin: pin2)
                            if inputCount1 != inputCount2 {
                                return inputCount1 > inputCount2
                            }
                            return pin1.pinId < pin2.pinId
                        }

                        // 其他情况保持原顺序
                        return false
                    }

                    ForEach(sortedPins, id: \.pinId) { pin in
                        if let groupId = typeGroupIds[pin.typeId] {
                            // 提前获取匹配的模拟Pin
                            let _ = simulatedColony?.pins.first(where: {
                                $0.id == pin.pinId
                            })

                            if storageCapacities.keys.contains(groupId) {
                                // 存储设施的显示方式
                                Section {
                                    StorageFacilityView(
                                        pin: pin,
                                        simulatedPin: displayColony?.pins.first(where: { $0.id == pin.pinId }),
                                        typeNames: typeNames,
                                        typeIcons: typeIcons,
                                        typeVolumes: typeVolumes,
                                        typeGroupIds: typeGroupIds,
                                        typeMarketGroupIds: typeMarketGroupIds,
                                        typeEnNames: typeEnNames,
                                        marketPrices: storageContentMarketPrices,
                                        capacity: storageCapacities[groupId] ?? 0,
                                        hourlySnapshots: hourlySnapshots,
                                        selectedMinutes: selectedMinutes,
                                        realtimeColony: simulatedColony,
                                        isSnapshotsReady: !hourlySnapshots.isEmpty && !isGeneratingSnapshots,
                                        storageVolumeCache: storageVolumeCache,
                                        commandCenterUpgradeLevel: groupId == 1027
                                            ? (displayColony?.upgradeLevel ?? simulatedColony?.upgradeLevel)
                                            : nil
                                    )

                                } footer: {
                                    HStack {
                                        if groupId == 1027 {
                                            VStack(alignment: .leading, spacing: 4) {
                                                if let lastUpdateTime = simulatedColony?.checkpointSimTime {
                                                    Text(
                                                        "\(NSLocalizedString("Planet_Detail_Last_Update", comment: "")): \(FormatUtil.formatRelativeAgo(since: lastUpdateTime, now: currentTime))"
                                                    )
                                                    .font(.system(.caption, design: .monospaced))
                                                    .foregroundColor(.secondary)
                                                }

                                                if isSimulatingInitial {
                                                    VStack(alignment: .leading, spacing: 4) {
                                                        HStack {
                                                            PulsingProgressBar(progress: simulationProgress)
                                                            Text("\(Int(simulationProgress * 100))%")
                                                                .fontDesign(.monospaced)
                                                                .fontDesign(.monospaced)
                                                                .font(.caption2)
                                                                .foregroundColor(.secondary)
                                                                .frame(width: 40)
                                                        }
                                                        Text(NSLocalizedString("Planet_Detail_Simulating", comment: "正在模拟..."))
                                                            .font(.caption)
                                                            .foregroundColor(.secondary)
                                                    }
                                                }

                                                // 如果当前现实时间的殖民地已停工，显示红色提示
                                                if isRealtimeColonyStopped {
                                                    Text(NSLocalizedString("Planet_Colony_Stopped", comment: "星球已停工"))
                                                        .font(.caption)
                                                        .foregroundColor(.red)
                                                }
                                            }
                                        }
                                        Spacer()
                                        Text(PlanetaryFacility(identifier: pin.pinId).name)
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                }
                            } else if groupId == 1028 {
                                // 加工设施
                                Section {
                                    FactoryFacilityView(
                                        pin: pin,
                                        simulatedPin: displayColony?.pins.first(where: {
                                            $0.id == pin.pinId
                                        }) as? Pin.Factory,
                                        typeNames: typeNames,
                                        typeIcons: typeIcons,
                                        typeGroupIds: typeGroupIds,
                                        typeEnNames: typeEnNames,
                                        schematic: pin.schematicId != nil
                                            ? schematicDetails[pin.schematicId!] : nil,
                                        currentTime: selectedMinutes == 0 ? currentTime : (displayColony?.currentSimTime ?? currentTime),
                                        isLive: selectedMinutes == 0
                                    )
                                } footer: {
                                    HStack {
                                        Spacer()
                                        Text(PlanetaryFacility(identifier: pin.pinId).name)
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                }
                            } else if let extractor = pin.extractorDetails {
                                // 提取器设施
                                Section {
                                    ExtractorFacilityView(
                                        pin: pin,
                                        extractor: extractor,
                                        typeNames: typeNames,
                                        typeIcons: typeIcons,
                                        typeGroupIds: typeGroupIds,
                                        typeEnNames: typeEnNames,
                                        currentTime: selectedMinutes == 0 ? currentTime : (displayColony?.currentSimTime ?? currentTime),
                                        isLive: selectedMinutes == 0
                                    )
                                } footer: {
                                    HStack {
                                        Spacer()
                                        Text(PlanetaryFacility(identifier: pin.pinId).name)
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                    }
                                }
                            }
                        }
                    }
                }
                .listStyle(.insetGrouped)
                .transition(.opacity)
            } else if isLoading {
                // 加载状态 - 显示模拟进度
                VStack(spacing: 16) {
                    if isSimulatingInitial && simulationProgress > 0 {
                        VStack(spacing: 12) {
                            PulsingProgressBar(progress: simulationProgress)

                            HStack {
                                Text("\(Int(simulationProgress * 100))%")
                                    .fontDesign(.monospaced)
                                    .font(.headline)
                                    .foregroundColor(.primary)

                                if let checkpoint = checkpointTime {
                                    let targetTime = Date()
                                    let timeDiff = targetTime.timeIntervalSince(checkpoint)
                                    let currentSimTime = checkpoint.addingTimeInterval(timeDiff * simulationProgress)
                                    Text(formatDate(currentSimTime))
                                        .fontDesign(.monospaced)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }

                            Text(NSLocalizedString("Planet_Detail_Simulating", comment: "正在模拟..."))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .padding(.horizontal, 40)
                    } else {
                        ProgressView()
                    }
                }
                .transition(.opacity)
            } else {
                // 无数据状态
                Text(NSLocalizedString("Planet_Detail_No_Data", comment: ""))
            }
        }
        .animation(.easeInOut(duration: 0.3), value: isLoading)
        .animation(.easeInOut(duration: 0.3), value: isSimulatingInitial)
        .safeAreaInset(edge: .bottom) {
            // 底部悬浮窗 - 时间滑动条（延伸到底部，毛玻璃背景）
            // 显示条件：无异常、有快照数据，或者正在生成快照
            if error == nil, let _ = planetDetail, !isLoading, !hourlySnapshots.isEmpty || isGeneratingSnapshots {
                VStack(spacing: 0) {
                    // 顶部分隔线
                    Divider()
                        .opacity(0.2)

                    timeSliderFloatingView
                        .padding(.top, 14)
                        .padding(.bottom, 20)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(alignment: .top) {
                            // 磨玻璃效果背景，顶部圆角，底部延伸到边缘
                            UnevenRoundedRectangle(cornerRadii: .init(
                                topLeading: 20,
                                bottomLeading: 0,
                                bottomTrailing: 0,
                                topTrailing: 20
                            ), style: .continuous)
                                .fill(.regularMaterial)
                                .shadow(color: Color.black.opacity(0.1), radius: 10, x: 0, y: -2)
                                .ignoresSafeArea(edges: .bottom)
                        }
                }
            }
        }
        .navigationTitle(planetName)
        .navigationBarTitleDisplayMode(.inline)
        // 估价独立于模拟和刷新，离开页面或请求变化时由 SwiftUI 取消。
        .task(id: storagePriceRequest, priority: .utility) { [storagePriceRequest] in
            if let request = storagePriceRequest {
                await loadStorageContentMarketPrices(request)
            }
        }
        .task {
            if !hasInitialized {
                // 延迟一小段时间，确保视图层级完全建立
                try? await Task.sleep(nanoseconds: 100_000_000) // 0.1秒
                // 立即更新当前时间，避免显示缓存的旧时间
                currentTime = Date()
                let didInitialSimulation = await loadPlanetDetail()
                // 如果执行了初始模拟，等待0.5秒再显示详情页面
                // 这样可以让用户看到进度条达到100%的状态
                if didInitialSimulation {
                    try? await Task.sleep(nanoseconds: 500_000_000) // 0.5秒
                    // 延迟后使用动画同时设置 isSimulatingInitial = false 和 isLoading = false
                    // 以隐藏进度条并显示详情页面，使用渐出渐入动画
                    await MainActor.run {
                        withAnimation(.easeInOut(duration: 0.3)) {
                            isSimulatingInitial = false
                            isLoading = false
                        }
                    }
                }
                hasInitialized = true
            }
        }
        .refreshable {
            // 立即更新当前时间，避免显示缓存的旧时间
            currentTime = Date()
            let didInitialSimulation = await loadPlanetDetail(forceRefresh: true)
            // 刷新时如果执行了初始模拟，也需要延迟后设置
            if didInitialSimulation {
                try? await Task.sleep(nanoseconds: 500_000_000) // 0.5秒
                // 延迟后使用动画同时设置 isSimulatingInitial = false 和 isLoading = false
                withAnimation(.easeInOut(duration: 0.3)) {
                    isSimulatingInitial = false
                    isLoading = false
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AppDataUpdate.notification)) { notification in
            guard hasInitialized, !isLoading,
                  let update = notification.object as? AppDataUpdate,
                  case let .colony(id, updatedPlanetID, detail, _) = update,
                  id == characterId, updatedPlanetID == planetId,
                  let info = CharacterPlanetaryAPI.cachedColonies(characterID: id)?.first(where: { $0.planetId == planetId })
            else { return }
            Task {
                guard !isLoading else { return }
                if await loadPlanetDetail(shared: (info, detail)) {
                    isSimulatingInitial = false
                    isLoading = false
                }
            }
        }
        .onReceive(timer) { newTime in
            let shouldUpdate = shouldUpdateView(newTime: newTime)
            if shouldUpdate {
                currentTime = newTime
            }

            // 检查是否有工厂周期完成，需要重新模拟
            // 防抖机制：如果正在模拟中，或者距离上次模拟时间太近（1秒内），则跳过
            if !isSimulating, shouldResimulate(newTime: newTime) {
                // 检查距离上次模拟的时间
                if let lastSimTime = lastSimulationTime {
                    let timeSinceLastSim = newTime.timeIntervalSince(lastSimTime)
                    // 如果距离上次模拟超过1秒，则触发模拟
                    if timeSinceLastSim >= 1.0 {
                        Task {
                            await resimulateColony()
                        }
                    }
                } else {
                    // 如果没有上次模拟时间，立即模拟
                    Task {
                        await resimulateColony()
                    }
                }
            }
        }
        .onAppear {
            // 视图出现时立即更新当前时间
            currentTime = Date()
        }
        .onChange(of: selectedMinutes) { _, newValue in
            // 当滑动条位置变化时，自动更新实时模式状态
            isRealtimeMode = (newValue == 0)
        }
    }

    /// 底部悬浮窗 - 时间滑动条视图
    @ViewBuilder
    private var timeSliderFloatingView: some View {
        // 显示条件：有快照数据，或者正在生成快照
        if !hourlySnapshots.isEmpty || isGeneratingSnapshots {
            timeSliderControlsView
        }
    }

    /// 时间滑动条控制组件（包含正在生成快照、实时按钮、滑动条、停工文本、查看时间）
    private var timeSliderControlsView: some View {
        VStack(alignment: .leading, spacing: 10) {
            // 如果正在生成快照，显示生成进度
            if isGeneratingSnapshots {
                HStack(spacing: 8) {
                    ProgressView()
                        .scaleEffect(0.9)
                    Text(NSLocalizedString("Planet_Detail_Generating_Snapshots", comment: ""))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .padding(.leading, 32)
                .padding(.trailing, 32)
            } else if !hourlySnapshots.isEmpty {
                // 第一行：减号按钮、实时按钮、滑动条、停工按钮、加号按钮
                HStack(spacing: 8) {
                    // 减号按钮 - 跳转到上一个快照点
                    Button(action: {
                        if let prev = previousAvailableMinutes(before: selectedMinutes) {
                            selectedMinutes = prev
                        } else {
                            selectedMinutes = 0
                        }
                    }) {
                        Image(systemName: "minus.circle.fill")
                            .font(.title3)
                            .foregroundColor(isRealtimeColonyStopped ? .gray : (selectedMinutes > 0 ? .blue : .gray))
                    }
                    .buttonStyle(.plain)
                    .disabled(isRealtimeColonyStopped || selectedMinutes == 0)
                    .padding(.leading, 32)

                    // 实时按钮 - 激活状态与滑动条位置关联
                    let isRealtimeActive = selectedMinutes == 0
                    Button(action: {
                        // 点击实时按钮，将滑动条移到最左侧
                        selectedMinutes = 0
                    }) {
                        Text(NSLocalizedString("Planet_Detail_Realtime", comment: "实时"))
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundColor(isRealtimeColonyStopped ? .gray : (isRealtimeActive ? .white : .blue))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(isRealtimeColonyStopped ? Color.clear : (isRealtimeActive ? Color.blue : Color.clear))
                            .cornerRadius(6)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(isRealtimeColonyStopped ? Color.gray : Color.blue, lineWidth: isRealtimeActive ? 0 : 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(isRealtimeColonyStopped)

                    // 滑动条，左右距离实时和停工组件各4单位
                    // 滑动条直接操作采样点的索引，在离散的采样点之间移动
                    // 注意：滑动条内部使用索引（0到count-1），但时间显示使用formatDate保持秒级精度
                    let snapshotCount = availableSnapShot.count
                    Slider(value: Binding(
                        get: {
                            // 返回当前选中采样点的索引（0到count-1）
                            Double(selectedSnapshotIndex)
                        },
                        set: { newIndex in
                            // 根据索引找到对应的采样点
                            let index = Int(newIndex.rounded())
                            selectedMinutes = getMinutesAtIndex(index)
                        }
                    ), in: 0 ... Double(max(0, snapshotCount - 1)), step: 1.0)
                        .disabled(isRealtimeColonyStopped)

                    // 停工按钮 - 激活状态与滑动条位置关联
                    let isExpireActive = selectedMinutes == maxMinutes
                    Button(action: {
                        // 点击停工按钮，将滑动条移到最右侧
                        selectedMinutes = maxMinutes
                    }) {
                        Text(NSLocalizedString("Planet_Detail_Expire", comment: "停工"))
                            .font(.caption)
                            .fontWeight(.medium)
                            .foregroundColor(isRealtimeColonyStopped ? .gray : (isExpireActive ? .white : .orange))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(isRealtimeColonyStopped ? Color.clear : (isExpireActive ? Color.orange : Color.clear))
                            .cornerRadius(6)
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(isRealtimeColonyStopped ? Color.gray : Color.orange, lineWidth: isExpireActive ? 0 : 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(isRealtimeColonyStopped)

                    // 加号按钮 - 跳转到下一个快照点
                    Button(action: {
                        if let next = nextAvailableMinutes(after: selectedMinutes) {
                            selectedMinutes = next
                        } else {
                            selectedMinutes = maxMinutes
                        }
                    }) {
                        Image(systemName: "plus.circle.fill")
                            .font(.title3)
                            .foregroundColor(isRealtimeColonyStopped ? .gray : (selectedMinutes < maxMinutes ? .blue : .gray))
                    }
                    .buttonStyle(.plain)
                    .disabled(isRealtimeColonyStopped || selectedMinutes == maxMinutes)
                    .padding(.trailing, 32)
                }

                // 第二行：当前查看时间或停工提示（显示在滚动条下方）
                if isRealtimeColonyStopped {
                    // 如果当前现实时间的殖民地已停工，显示红色提示
                    Text(NSLocalizedString("Planet_Colony_Stopped", comment: "星球已停工"))
                        .font(.caption)
                        .foregroundColor(.red)
                        .padding(.leading, 64)
                        .padding(.trailing, 64)
                } else if let colony = displayColony {
                    // 显示采样点的实际时间，保持秒级精度（yyyy-MM-dd HH:mm:ss）
                    // 计算模拟时间点与原始数据基准时间的差值
                    let timeDiff = colony.currentSimTime.timeIntervalSince(colony.checkpointSimTime)
                    HStack {
                        Text(NSLocalizedString("Planet_Detail_View_Time", comment: ""))
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text(formatDate(colony.currentSimTime))
                            .fontDesign(.monospaced)
                            .font(.caption)
                            .fontWeight(.medium)
                        Text("(+\(FormatUtil.formatCompactDuration(timeDiff)))")
                            .fontDesign(.monospaced)
                            .font(.caption)
                            .foregroundColor(.blue)
                    }
                    .padding(.leading, 64)
                    .padding(.trailing, 64)
                }
            }
        }
    }

    /// 工厂配方产出物在 PI 中的等级（P0=0 … P4=4），未知为 -1（排在 P0 之后）
    private func getFactoryOutputProductLevel(pin: PlanetaryPin) -> Int {
        let schematicId: Int?
        if let factoryDetails = pin.factoryDetails {
            schematicId = factoryDetails.schematicId
        } else {
            schematicId = pin.schematicId
        }
        guard let id = schematicId,
              let schematic = schematicDetails[id]
        else {
            return -1
        }
        let marketGroupId = typeMarketGroupIds[schematic.outputTypeId] ?? -1
        return PlanetaryUtils.determineResourceLevel(marketGroupId: marketGroupId)
    }

    /// 获取工厂的输入物品种类数量
    /// - Parameter pin: 工厂pin
    /// - Returns: 输入物品种类数量，如果没有配方则返回0
    private func getFactoryInputCount(pin: PlanetaryPin) -> Int {
        // 获取配方ID，首先尝试从factoryDetails获取，如果不存在则直接使用schematicId
        let schematicId: Int?
        if let factoryDetails = pin.factoryDetails {
            schematicId = factoryDetails.schematicId
        } else {
            schematicId = pin.schematicId
        }

        guard let id = schematicId,
              let schematic = schematicDetails[id]
        else {
            return 0
        }
        return schematic.inputs.count
    }

    /// 格式化日期
    private func formatDate(_ date: Date) -> String {
        return FormatUtil.formatDate(date, pattern: "yyyy-MM-dd HH:mm:ss", locale: Locale(identifier: "en_US_POSIX"))
    }

    private func shouldUpdateView(newTime: Date) -> Bool {
        guard let detail = planetDetail else { return false }

        // 实时模式下（滑动条在最左侧），总是更新视图以确保进度条实时更新
        if selectedMinutes == 0 {
            return true
        }

        // 检查是否有任何提取器需要更新
        for pin in detail.pins {
            if let extractor = pin.extractorDetails,
               let installTime = pin.installTime,
               let cycleTime = extractor.cycleTime,
               let expiryTime = pin.expiryTime
            {
                let currentCycle = ExtractorYieldCalculator.getCurrentCycle(
                    installTime: installTime,
                    expiryTime: expiryTime,
                    cycleTime: cycleTime,
                    currentTime: displayColony?.currentSimTime ?? currentTime
                )

                // 如果周期发生变化，需要更新视图
                if currentCycle != lastCycleCheck {
                    lastCycleCheck = currentCycle
                    return true
                }
            }
        }

        // 如果没有周期变化，只在整秒时更新（用于更新倒计时显示）
        return floor(newTime.timeIntervalSince1970) != floor(currentTime.timeIntervalSince1970)
    }

    /// 检查是否有工厂或提取器周期完成需要重新模拟
    /// - Parameter newTime: 新时间
    /// - Returns: 是否需要重新模拟
    private func shouldResimulate(newTime: Date) -> Bool {
        guard let colony = simulatedColony else { return false }

        // 检查所有工厂
        for pin in colony.pins {
            if let factory = pin as? Pin.Factory,
               factory.isActive,
               let lastCycleStartTime = factory.lastCycleStartTime,
               let schematic = factory.schematic
            {
                let cycleEndTime = lastCycleStartTime.addingTimeInterval(schematic.cycleTime)

                // 如果工厂周期已完成且超过了模拟时间，需要重新模拟
                if newTime >= cycleEndTime && cycleEndTime > colony.currentSimTime {
                    Logger.info("检测到工厂(\(factory.id))周期完成，触发重新模拟")
                    return true
                }
            }

            // 检查提取器周期
            if let extractor = pin as? Pin.Extractor,
               extractor.isActive,
               let lastRunTime = extractor.lastRunTime,
               let cycleTime = extractor.cycleTime
            {
                let cycleEndTime = lastRunTime.addingTimeInterval(cycleTime)

                // 如果提取器周期已完成且超过了模拟时间，需要重新模拟
                if newTime >= cycleEndTime && cycleEndTime > colony.currentSimTime {
                    Logger.info("检测到提取器(\(extractor.id))周期完成，触发重新模拟")
                    return true
                }
            }
        }

        return false
    }

    private func loadPlanetDetail(
        forceRefresh: Bool = false, shared: (CharacterPlanetaryInfo, PlanetaryDetail)? = nil
    ) async -> Bool {
        var didInitialSimulation = false // 跟踪是否执行了初始模拟
        let task = Task { @MainActor in
            let revision = UUID()
            colonyRevision = revision
            isLoading = true
            error = nil
            storagePriceRequest = nil
            storageContentMarketPrices = [:]

            do {
                let currentPlanetInfo: CharacterPlanetaryInfo?
                let fetchedDetail: PlanetaryDetail
                if let (info, detail) = shared {
                    currentPlanetInfo = info
                    fetchedDetail = detail
                } else {
                    let planetaryInfo = try await CharacterPlanetaryAPI.fetchCharacterPlanetary(
                        characterId: characterId, forceRefresh: forceRefresh
                    )
                    guard colonyRevision == revision else { return }
                    currentPlanetInfo = planetaryInfo.first { $0.planetId == planetId }
                    fetchedDetail = try await CharacterPlanetaryAPI.fetchPlanetaryDetail(
                        characterId: characterId, planetId: planetId, forceRefresh: forceRefresh
                    )
                }
                guard colonyRevision == revision else { return }
                planetDetail = fetchedDetail

                // 进行殖民地模拟并保存结果
                if let detail = planetDetail, let info = currentPlanetInfo {
                    // 保存 checkpoint 时间，用于显示进度
                    // lastUpdate 是 ISO8601 格式的字符串，需要转换为 Date
                    let dateFormatter = ISO8601DateFormatter()
                    dateFormatter.formatOptions = [.withInternetDateTime]
                    checkpointTime = dateFormatter.date(from: info.lastUpdate) ?? Date()

                    // 将PlanetaryDetail转换为Colony模型
                    let colony = PlanetaryConverter.convertToColony(
                        detail: detail,
                        characterId: characterId,
                        planetId: planetId,
                        planetName: planetName,
                        planetType: info.planetType,
                        systemId: info.solarSystemId,
                        upgradeLevel: info.upgradeLevel,
                        lastUpdate: info.lastUpdate
                    )

                    // 在初次模拟中采集仓储历史，不生成历史殖民地快照。
                    // 在后台线程执行，避免阻塞主线程和 UI 交互
                    isSimulatingInitial = true
                    simulationProgress = 0.0
                    let (simulatedColonyResult, history) = await Task.detached(priority: .userInitiated) {
                        let now = Date()
                        let recorder = StorageVolumeHistory(start: colony.currentSimTime, now: now)
                        let result = ColonySimulation.simulate(
                            colony: colony, targetTime: now, storageHistory: recorder
                        ) { progress in
                            // 在主线程更新进度
                            Task { @MainActor in
                                guard self.colonyRevision == revision else { return }
                                self.simulationProgress = progress
                            }
                        }
                        recorder.sample(before: now, pins: result.pins)
                        return (result, recorder.volumes)
                    }.value
                    await MainActor.run {
                        guard self.colonyRevision == revision else { return }
                        self.simulatedColony = simulatedColonyResult
                        // 保持 isSimulatingInitial = true，让进度条继续显示100%
                        // 延迟后会在 .task 中设置为 false
                        self.simulationProgress = 1.0
                    }
                    guard colonyRevision == revision else { return }
                    didInitialSimulation = true

                    // 生成每小时快照（在后台执行）
                    // 注意：从已模拟到当前时间的殖民地开始生成快照
                    // 如果是强制刷新，清空旧快照并重新生成
                    if forceRefresh || shared != nil {
                        await MainActor.run {
                            self.hourlySnapshots = [:]
                            self.storageVolumeCache = [:]
                            self.selectedMinutes = 0
                        }
                    }

                    if hourlySnapshots.isEmpty, let currentColony = simulatedColony {
                        isGeneratingSnapshots = true
                        Task.detached(priority: .utility) {
                            // 第一步：生成所有快照
                            let snapshots = ColonySimulationManager.shared.generateHourlySnapshots(colony: currentColony)

                            let volumes = StorageVolumeHistory.combined(history: history, snapshots: snapshots)
                            await MainActor.run {
                                guard self.colonyRevision == revision else { return }
                                self.storageVolumeCache = volumes
                                self.hourlySnapshots = snapshots
                                self.isGeneratingSnapshots = false
                                // 设置初始选中小时为0（当前时间）
                                self.selectedMinutes = 0
                                // 输出快照数据点数量日志
                                Logger.info("快照计算完成，共有 \(snapshots.count) 个数据点位")
                            }
                        }
                    }
                }

                var typeIds = Set<Int>()
                var contentTypeIds = Set<Int>()
                var schematicIds = Set<Int>()

                planetDetail?.pins.forEach { pin in
                    typeIds.insert(pin.typeId)
                    if let productTypeId = pin.extractorDetails?.productTypeId {
                        typeIds.insert(productTypeId)
                    }
                    if let schematicId = pin.schematicId {
                        schematicIds.insert(schematicId)
                    }
                    pin.contents?.forEach { content in
                        typeIds.insert(content.typeId)
                        contentTypeIds.insert(content.typeId)
                    }
                }

                if !typeIds.isEmpty {
                    for typeId in typeIds {
                        guard let info = SDEMemoryStore.type(for: typeId) else { continue }
                        typeNames[typeId] = info.name
                        typeIcons[typeId] = info.iconFilename
                        if let groupId = info.groupID {
                            typeGroupIds[typeId] = groupId
                        }
                        if let marketGroupId = info.marketGroupID {
                            typeMarketGroupIds[typeId] = marketGroupId
                        }
                        typeVolumes[typeId] = info.volume
                        typeEnNames[typeId] = info.enName
                    }
                }

                if !schematicIds.isEmpty {
                    // 内存索引获取 schematic 详情
                    for schematicId in schematicIds {
                        guard let schematicData = SDEMemoryStore.planetSchematicsByID[schematicId]
                        else { continue }

                        let outputTypeId = schematicData.outputTypeID
                        let cycleTime = schematicData.cycleTime
                        let outputValue = schematicData.outputValue

                        // 将配方的输出类型ID添加到typeIds集合中
                        typeIds.insert(outputTypeId)

                        let inputTypeIdArray = schematicData.rawInputTypeIDs.split(separator: ",").compactMap
                            { Int($0) }
                        let inputValueArray = schematicData.rawInputValues.split(separator: ",").compactMap {
                            Int($0)
                        }

                        // 将配方的输入类型ID也添加到typeIds集合中
                        inputTypeIdArray.forEach { typeIds.insert($0) }

                        let inputs = zip(inputTypeIdArray, inputValueArray).map {
                            (typeId: $0, value: $1)
                        }

                        schematicDetails[schematicId] = SchematicInfo(
                            outputTypeId: outputTypeId,
                            cycleTime: cycleTime,
                            outputValue: outputValue,
                            inputs: inputs
                        )
                    }

                    // 如果有新的类型ID被添加，重新查询类型信息
                    if !typeIds.isEmpty {
                        for typeId in typeIds {
                            guard let info = SDEMemoryStore.type(for: typeId) else { continue }
                            typeNames[typeId] = info.name
                            typeIcons[typeId] = info.iconFilename
                            if let groupId = info.groupID {
                                typeGroupIds[typeId] = groupId
                            }
                            if let marketGroupId = info.marketGroupID {
                                typeMarketGroupIds[typeId] = marketGroupId
                            }
                            typeVolumes[typeId] = info.volume
                            typeEnNames[typeId] = info.enName
                        }
                    }
                }

                if let detail = planetDetail {
                    updateStoragePriceRequest(detail: detail, simulatedColony: simulatedColony)
                }

                // 数据加载完成后，更新当前时间以确保显示最新的倒计时
                currentTime = Date()

            } catch {
                guard colonyRevision == revision else { return }
                if (error as? CancellationError) == nil {
                    self.error = error
                }
                storageContentMarketPrices = [:]
            }

            // 如果没有执行初始模拟，立即设置 isLoading = false
            // 如果执行了初始模拟，由调用者控制延迟后设置
            guard colonyRevision == revision else { return }
            if !didInitialSimulation {
                isLoading = false
            }
        }

        await task.value
        return didInitialSimulation
    }

    /// 重新模拟殖民地到当前时间
    private func resimulateColony() async {
        // 检查并设置模拟中标志（在主线程上执行，避免竞态条件）
        let shouldProceed = await MainActor.run {
            // 如果正在模拟中，跳过
            if isSimulating || isLoading || isSimulatingInitial {
                return false
            }
            // 设置模拟中标志
            isSimulating = true
            return true
        }

        guard shouldProceed else { return }
        let revision = colonyRevision
        guard let colony = simulatedColony else {
            await MainActor.run {
                isSimulating = false
            }
            return
        }

        // 立即更新当前时间
        let now = Date()
        await MainActor.run {
            currentTime = now
        }

        // 如果当前时间早于或等于模拟时间，不需要重新模拟
        if now <= colony.currentSimTime {
            await MainActor.run {
                isSimulating = false
            }
            return
        }

        Logger.info("重新模拟殖民地到当前时间: \(now)")

        // 使用ColonySimulationManager执行模拟
        let newSimulatedColony = await Task.detached(priority: .userInitiated) {
            ColonySimulationManager.shared.simulateColony(
                colony: colony,
                targetTime: now
            )
        }.value

        // 更新模拟结果和防抖状态
        await MainActor.run {
            self.isSimulating = false
            guard self.colonyRevision == revision else { return }
            self.simulatedColony = newSimulatedColony
            self.lastSimulationTime = now
            if let detail = self.planetDetail {
                self.updateStoragePriceRequest(detail: detail, simulatedColony: newSimulatedColony)
            }
        }
    }

    /// 所有仓储设施中实际会出现的物品 type_id（ESI 快照 + 模拟后库存并集），用于批量拉价
    private func updateStoragePriceRequest(detail: PlanetaryDetail, simulatedColony: Colony?) {
        var ids = Set<Int>()
        for pin in detail.pins {
            guard let groupId = typeGroupIds[pin.typeId],
                  storageCapacities.keys.contains(groupId)
            else {
                continue
            }
            pin.contents?.forEach { ids.insert($0.typeId) }
        }
        if let colony = simulatedColony {
            for pin in colony.pins {
                guard let groupId = typeGroupIds[pin.type.id],
                      storageCapacities.keys.contains(groupId)
                else {
                    continue
                }
                for (contentType, amount) in pin.contents where amount > 0 {
                    ids.insert(contentType.id)
                }
            }
        }
        storagePriceRequest = ids.isEmpty ? nil : StoragePriceRequest(
            revision: colonyRevision, typeIds: ids.sorted()
        )
        if ids.isEmpty {
            storageContentMarketPrices = [:]
        }
    }

    private func loadStorageContentMarketPrices(_ request: StoragePriceRequest) async {
        let storageIds = request.typeIds
        var prices = await MarketPriceUtil.getMarketPrices(typeIds: storageIds)
        guard !Task.isCancelled, storagePriceRequest == request else { return }
        // 已有的均价先显示，无需等待缺价物品的 Jita 订单。
        storageContentMarketPrices = prices
        let needJita = storageIds.filter { id in
            guard let p = prices[id] else { return true }
            return p.averagePrice <= 0 && p.adjustedPrice <= 0
        }
        if !needJita.isEmpty {
            let jita = await MarketPriceUtil.getJitaOrderPricesFromGitHubList(
                typeIds: needJita
            )
            guard !Task.isCancelled, storagePriceRequest == request else { return }
            for (id, sell) in jita where sell > 0 {
                if prices[id] == nil {
                    prices[id] = MarketPriceData(adjustedPrice: sell, averagePrice: sell)
                } else if let p = prices[id], p.averagePrice <= 0, p.adjustedPrice <= 0 {
                    prices[id] = MarketPriceData(adjustedPrice: sell, averagePrice: sell)
                }
            }
            storageContentMarketPrices = prices
        }
    }
}
