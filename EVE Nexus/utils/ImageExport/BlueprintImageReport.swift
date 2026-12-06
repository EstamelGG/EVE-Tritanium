import SwiftUI
import UIKit

@MainActor
enum BlueprintImageReport {
    static func copyIcon(typeID: Int, fallback: String) -> String {
        SDEMemoryStore.type(for: typeID)?.bpcIconFilename ?? (fallback.isEmpty ? IconManager.defaultItemIcon : fallback)
    }

    static func make(details: ItemDetails, database: DatabaseManager,
                     activities supplied: [(String, BlueprintActivity?)]) -> ImageReport
    {
        let id = details.typeId
        var sections: [ReportSection] = []
        if let times = database.getBlueprintProcessTime(for: id) {
            typealias Material = (typeID: Int, typeName: String, typeIcon: String, quantity: Int)
            typealias Skill = (typeID: Int, typeName: String, typeIcon: String, level: Int)
            let definitions: [(key: String, time: Int, materials: [Material], skills: [Skill])] = [
                ("Blueprint_Manufacturing", times.manufacturing_time, database.getBlueprintManufacturingMaterials(for: id), database.getBlueprintManufacturingSkills(for: id)),
                ("Blueprint_Research_Material", times.research_material_time, database.getBlueprintResearchMaterialMaterials(for: id), database.getBlueprintResearchMaterialSkills(for: id)),
                ("Blueprint_Research_Time", times.research_time_time, database.getBlueprintResearchTimeMaterials(for: id), database.getBlueprintResearchTimeSkills(for: id)),
                ("Blueprint_Copying", times.copying_time, database.getBlueprintCopyingMaterials(for: id), database.getBlueprintCopyingSkills(for: id)),
                ("Blueprint_Invention", times.invention_time, database.getBlueprintInventionMaterials(for: id), database.getBlueprintInventionSkills(for: id)),
            ]
            for definition in definitions where definition.time > 0 {
                let title = NSLocalizedString(definition.key, comment: "")
                let provided = supplied.first { $0.0 == title }?.1
                var products: [(typeID: Int, typeName: String, typeIcon: String, quantity: Int, probability: Double?)] = []
                if definition.key == "Blueprint_Manufacturing" {
                    products = database.getBlueprintManufacturingOutput(for: id).map { ($0.typeID, $0.typeName, $0.typeIcon, $0.quantity, nil) }
                } else if definition.key == "Blueprint_Invention" {
                    products = database.getBlueprintInventionProducts(for: id).map { ($0.typeID, $0.typeName, $0.typeIcon, $0.quantity, $0.probability) }
                }
                let activity = provided ?? BlueprintActivity(materials: definition.materials,
                                                             skills: definition.skills.map { ($0.typeID, $0.typeName, $0.typeIcon, $0.level, nil) },
                                                             products: products, time: definition.time,
                                                             maxRunsPerCopy: definition.key == "Blueprint_Copying" ? times.maxRunsPerCopy : 0)
                var rows: [ReportRow] = []
                if definition.key == "Blueprint_Copying" {
                    rows.append(ReportRow(cells: [NSLocalizedString("Blueprint_Product", comment: ""), details.name],
                                          icon: copyIcon(typeID: id, fallback: details.iconFileName), presentation: .copyProduct))
                    if activity.maxRunsPerCopy > 0 {
                        rows.append(ReportRow(cells: [NSLocalizedString("Blueprint_Max_Runs_Per_Copy", comment: ""), activity.maxRunsPerCopy.formatted()]))
                    }
                }
                for product in activity.products {
                    let probability = product.probability.map { " (\(FormatUtil.formatPercent($0, fractionDigits: 2)))" } ?? ""
                    let icon = definition.key == "Blueprint_Invention"
                        ? copyIcon(typeID: product.typeID, fallback: product.typeIcon) : product.typeIcon
                    rows.append(ReportRow(cells: ["\(NSLocalizedString("Blueprint_Product", comment: "")): \(product.typeName)", "× \(product.quantity.formatted())\(probability)"], icon: icon, emphasized: true, presentation: .product))
                }
                if !activity.materials.isEmpty {
                    rows.append(ReportRow(cells: [NSLocalizedString("Blueprint_Required_Materials", comment: ""), ""], emphasized: true, presentation: .label))
                    rows += activity.materials.map { ReportRow(cells: [$0.typeName, "× \($0.quantity.formatted())"], icon: $0.typeIcon) }
                }
                if !activity.skills.isEmpty {
                    rows.append(ReportRow(cells: [NSLocalizedString("Blueprint_Required_Skills", comment: ""), ""], emphasized: true, presentation: .label))
                    rows += activity.skills.map { ReportRow(cells: [$0.typeName, "\(NSLocalizedString("Report_Skill_Level", comment: "")) \($0.level)"], icon: $0.typeIcon) }
                }
                let activityType: WidgetIndustryActivity = switch definition.key {
                case "Blueprint_Manufacturing": .manufacturing
                case "Blueprint_Research_Material": .materialResearch
                case "Blueprint_Research_Time": .timeResearch
                case "Blueprint_Copying": .copying
                default: .invention
                }
                let color = UIColor(activityType.progressColor).resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
                sections.append(ReportSection(title: title, accentColor: color, industryActivity: activityType,
                                              industryDuration: FormatUtil.formatBlueprintDuration(activity.time), columns: [0.72, 0.28], rows: rows))
            }
        }
        return ImageReport(title: details.name, subtitle: details.en_name == details.name ? "" : (details.en_name ?? ""),
                           note: "", image: ReportImageRenderer.localIcon(details.iconFileName),
                           itemMetadata: .init(category: details.categoryName, group: details.groupName, typeID: id),
                           columnCount: 1, canvasWidth: 720, sections: sections)
    }
}
