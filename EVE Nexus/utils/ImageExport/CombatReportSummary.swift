import SwiftUI

struct CombatReportData {
    struct Slots {
        let type: FittingSlotType
        let count: Int
        let icon: String
    }

    struct Defense {
        let name: String
        let icon: String
        let hp: Double?
        let resistances: [Double]?
    }

    struct Attack {
        let name: String
        let icon: String
        let damages: DamageQuad
        let multiplier: Double
        let cycleMs: Double?
        let range: Double?

        var volley: Double {
            DamageQuadMath.total(DamageQuadMath.scaled(damages, by: multiplier))
        }

        var dps: Double? {
            guard let cycleMs, cycleMs > 0 else { return nil }
            return volley / (cycleMs / 1000)
        }
    }

    let slots: [Slots]
    let defenses: [Defense]
    let attacks: [Attack]
    let capacitor: [ReportRow]
    let targeting: [ReportRow]
    let navigation: [ReportRow]
    let isShip: Bool

    @MainActor static func make(details: ItemDetails, groups: [AttributeGroup], values: [Int: Double], database: DatabaseManager) -> CombatReportData? {
        guard details.categoryID == 6 || details.categoryID == 11 else { return nil }
        let attributes = groups.flatMap(\.attributes)
        func metric(_ id: Int, icon: String) -> ReportRow? {
            guard let attribute = attributes.first(where: { $0.id == id }) else { return nil }
            return ReportRow(cells: [attribute.displayTitle, ItemImageReport.formattedValue(attribute, values: values, database: database)], icon: icon)
        }
        func metrics(_ ids: [(Int, String)]) -> [ReportRow] {
            ids.compactMap { metric($0.0, icon: $0.1) }
        }
        let slots: [Slots] = [(14, FittingSlotType.hiSlots, "highSlot"), (13, .medSlots, "midSlot"), (12, .loSlots, "lowSlot"), (1137, .rigSlots, "rigSlot")].compactMap { id, type, icon in
            guard let count = values[id], count.isFinite, count > 0, count < 100 else { return nil }
            return Slots(type: type, count: Int(count), icon: icon)
        }
        let defenses: [Defense] = [(2, 263, "Fitting_Shield", "shield"), (3, 265, "Fitting_Armor", "armor"), (4, 9, "Report_Hull", "hull")].compactMap { group, hpID, key, icon in
            let hits = AttributeDisplayConfig.findResistanceAttributes(groupID: group, in: values)
            let ids = [hits?.emID, hits?.thermalID, hits?.kineticID, hits?.explosiveID]
            let resistances = ids.allSatisfy { $0 != nil } ? ids.map { (1 - values[$0!]!) * 100 } : nil
            guard values[hpID] != nil || resistances != nil else { return nil }
            return Defense(name: NSLocalizedString(key, comment: ""), icon: icon, hp: values[hpID], resistances: resistances)
        }
        var attacks: [Attack] = []
        if [114, 118, 117, 116].contains(where: { (values[$0] ?? 0) > 0 }) {
            attacks.append(Attack(name: NSLocalizedString("Report_Weapons", comment: ""), icon: "gunnery_turret",
                                  damages: (values[114] ?? 0, values[118] ?? 0, values[117] ?? 0, values[116] ?? 0),
                                  multiplier: values[64] ?? 1, cycleMs: values[51], range: values[54]))
        }
        if let ammo = values[507], ammo.isFinite, ammo > 0, ammo < Double(Int.max),
           let missile = database.getMissileAttributes(for: Int(ammo))
        {
            let range: Double?
            if let time = missile.flightTime, let speed = missile.flightSpeed, time > 0, speed > 0 {
                range = time / 1000 * speed * (values[645] ?? 1) * (values[646] ?? 1)
            } else {
                range = nil
            }
            attacks.append(Attack(name: NSLocalizedString("Report_Missiles", comment: ""), icon: "missile_burst",
                                  damages: missile.damages, multiplier: values[212] ?? 1, cycleMs: values[506], range: range))
        }
        var navigation = metrics([(37, "velocity"), (70, "inertia"), (4, "hull")])
        if values[4] == nil, let mass = details.mass, mass > 0 {
            navigation.append(ReportRow(cells: [NSLocalizedString("Item_Mass", comment: ""), "\(FormatUtil.format(mass)) kg"], icon: "hull"))
        }
        if let base = values[1281], let multiplier = values[600] {
            navigation.append(ReportRow(cells: [NSLocalizedString("Fitting_warp_speed", comment: ""), "\(FormatUtil.format(base * multiplier)) AU/s"], icon: "warp_speed"))
        }
        return CombatReportData(slots: slots, defenses: defenses, attacks: attacks,
                                capacitor: metrics([(482, "capacitor"), (55, "recharge")]),
                                targeting: metrics([(76, "target_range"), (564, "sensor_resolution"), (192, "target_max"), (552, "ship_sig")]),
                                navigation: navigation, isShip: details.categoryID == 6)
    }
}

/// Uses the same resistance/damage bars and asset icons as the fitting image export.
struct CombatReportPanel: View {
    enum Kind: CaseIterable {
        case slots, defense, offense, capacitor, targeting, navigation

        func isVisible(in data: CombatReportData) -> Bool {
            switch self {
            case .slots: !data.slots.isEmpty
            case .defense: !data.defenses.isEmpty
            case .offense: !data.isShip
            case .capacitor: !data.capacitor.isEmpty
            case .targeting: !data.targeting.isEmpty
            case .navigation: !data.navigation.isEmpty
            }
        }
    }

    let data: CombatReportData
    let kind: Kind
    private var secondaryText: Color {
        Color(white: 0.72)
    }

    var body: some View {
        switch kind {
        case .slots: slots
        case .defense: defense
        case .offense: offense
        case .capacitor: metrics(title: "Report_Capacitor", rows: data.capacitor)
        case .targeting: metrics(title: "Report_Targeting", rows: data.targeting)
        case .navigation: metrics(title: "Report_Navigation", rows: data.navigation)
        }
    }

    private func heading(_ key: String, value: String? = nil) -> some View {
        HStack {
            Text(NSLocalizedString(key, comment: ""))
            Spacer()
            if let value {
                Text(value).monospacedDigit()
            }
        }
        .font(.system(size: 18, weight: .semibold))
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(Color(.secondarySystemGroupedBackground))
    }

    private func icon(_ name: String, size: CGFloat = 24) -> some View {
        Image(uiImage: ReportImageRenderer.localIcon(name)).resizable().scaledToFit().frame(width: size, height: size)
    }

    private var slots: some View {
        VStack(spacing: 8) {
            heading("Report_Slots")
            ForEach(data.slots.indices, id: \.self) { index in
                let slot = data.slots[index]
                HStack(spacing: 6) {
                    icon(slot.icon)
                    Text(slot.type.localizedName).font(.system(size: 15)).frame(width: 80, alignment: .leading)
                    HStack(spacing: 4) {
                        ForEach(0 ..< min(slot.count, 8), id: \.self) { _ in
                            icon(slot.icon, size: 17).padding(3)
                                .background(Color(.secondarySystemGroupedBackground))
                                .overlay(Rectangle().strokeBorder(.secondary.opacity(0.5), lineWidth: 1))
                        }
                    }
                    Spacer(minLength: 0)
                    Text("\(slot.count)").font(.system(size: 16, weight: .medium)).monospacedDigit()
                }
            }
        }
    }

    private var defense: some View {
        VStack(alignment: .leading, spacing: 10) {
            heading("Report_Defense")
            ForEach(data.defenses.indices, id: \.self) { index in
                let layer = data.defenses[index]
                VStack(spacing: 2) {
                    HStack {
                        icon(layer.icon)
                        Text(layer.name).font(.system(size: 16))
                        Spacer()
                        if let hp = layer.hp {
                            Text("\(FormatUtil.format(hp)) HP").font(.system(size: 18, weight: .medium)).monospacedDigit()
                        }
                    }
                    if let resistances = layer.resistances {
                        ResistanceBarView(resistances: resistances)
                    }
                }
            }
        }
    }

    private var offense: some View {
        VStack(alignment: .leading, spacing: 10) {
            let allDPS = data.attacks.compactMap(\.dps)
            let totalDPS = !data.attacks.isEmpty && allDPS.count == data.attacks.count ? allDPS.reduce(0, +) : nil
            heading("Report_Offense", value: totalDPS.map { "\(FormatUtil.format($0)) DPS" })
            if data.attacks.isEmpty {
                Text(NSLocalizedString("Report_No_Offense", comment: ""))
                    .font(.system(size: 15)).foregroundStyle(secondaryText).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(data.attacks.indices, id: \.self) { index in
                let attack = data.attacks[index]
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        icon(attack.icon)
                        Text(attack.name)
                        Spacer()
                        Text(verbatim: "\(FormatUtil.format(attack.volley)) HP / \(NSLocalizedString("Report_Volley", comment: ""))")
                    }.font(.system(size: 16))
                    DamageProfileBarView(damages: attack.damages, damageMultiplier: attack.multiplier)
                    HStack {
                        if let cycle = attack.cycleMs, cycle > 0 {
                            icon("recharge", size: 20)
                            Text(verbatim: "\(FormatUtil.format(cycle / 1000)) s")
                        }
                        Spacer()
                        if let range = attack.range, range > 0 {
                            icon("target_range", size: 20)
                            Text(verbatim: "\(FormatUtil.format(range / 1000)) km")
                        }
                    }.font(.system(size: 15)).foregroundStyle(secondaryText)
                }
            }
        }
    }

    @ViewBuilder private func metrics(title: String, rows: [ReportRow]) -> some View {
        if !rows.isEmpty {
            VStack(spacing: 8) {
                heading(title)
                ForEach(rows.indices, id: \.self) { index in
                    let row = rows[index]
                    HStack(alignment: .center, spacing: 8) {
                        if let name = row.icon {
                            icon(name)
                        }
                        Text(row.cells[0]).foregroundStyle(secondaryText)
                        Spacer(minLength: 8)
                        Text(row.cells[1]).multilineTextAlignment(.trailing).monospacedDigit()
                    }.font(.system(size: 15)).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

@MainActor
enum CombatReportRenderer {
    static func renderer(data: CombatReportData, kind: CombatReportPanel.Kind, width: CGFloat) -> ImageRenderer<some View> {
        ImageRenderer(content: CombatReportPanel(data: data, kind: kind)
            .frame(width: width)
            .fixedSize(horizontal: false, vertical: true)
            .environment(\.colorScheme, .dark)
            .environment(\.dynamicTypeSize, .large))
    }
}
