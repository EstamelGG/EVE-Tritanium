import SwiftSoup
import UIKit

@MainActor
enum ItemImageReport {
    static let renderCategories: Set<Int> = [2, 3, 6, 11, 18, 22, 23, 40, 41, 46, 65, 87, 91]

    static func make(
        details: ItemDetails, groups: [AttributeGroup], database: DatabaseManager,
        modifiedAttributes: [Int: Double]? = nil,
        activities: [(String, BlueprintActivity?)] = [],
        additionalSections: [ReportSection] = []
    ) async -> ImageReport {
        if details.categoryID == 9 {
            return BlueprintImageReport.make(details: details, database: database, activities: activities)
        }
        AttributeDisplayConfig.initializeUnits(with: database.loadAttributeUnits())
        var values: [Int: Double] = [:]
        for attribute in groups.flatMap(\.attributes) {
            values[attribute.id] = attribute.modifiedValue ?? attribute.value
        }
        let combat = CombatReportData.make(details: details, groups: groups, values: values, database: database)
        var basic: [ReportRow] = []
        func add(_ key: String, _ value: Double?, unit: String, icon: String) {
            if let value {
                basic.append(ReportRow(cells: [NSLocalizedString(key, comment: ""), FormatUtil.format(value) + " " + unit], icon: icon))
            }
        }
        add("Item_Volume", modifiedAttributes?[161] ?? details.volume, unit: "m³", icon: "volume")
        add("Item_RepackagesVolume", details.repackagedVolume, unit: "m³", icon: "packages")
        add("Item_Capacity", modifiedAttributes?[38] ?? details.capacity, unit: "m³", icon: "cargo_fit")
        add("Item_Mass", modifiedAttributes?[4] ?? details.mass, unit: "kg", icon: "hull")
        let hasRender = renderCategories.contains(details.categoryID ?? -1)
        var sections = [ReportSection(title: NSLocalizedString("Item_Basic_Info", comment: ""), rows: basic)]
        for group in groups.sorted(by: {
            let left = AttributeDisplayConfig.getGroupOrder($0.id)
            let right = AttributeDisplayConfig.getGroupOrder($1.id)
            return left == right ? $0.id < $1.id : left < right
        }) {
            let rows = group.attributes.sorted {
                let left = AttributeDisplayConfig.getAttributeOrder(attributeID: $0.id, in: group.id)
                let right = AttributeDisplayConfig.getAttributeOrder(attributeID: $1.id, in: group.id)
                return left == right ? $0.id < $1.id : left < right
            }.map { attribute in
                ReportRow(cells: [attribute.displayTitle, formattedValue(attribute, values: values, database: database)],
                          icon: attribute.iconID == 0 ? nil : attribute.iconFileName,
                          emphasized: attribute.modifiedValue != nil && attribute.modifiedValue != attribute.value)
            }
            sections.append(ReportSection(title: group.name == "NULL" || group.name.isEmpty ? NSLocalizedString("Main_Other", comment: "") : group.name, rows: rows))
        }
        for (title, activity) in activities {
            guard let activity else { continue }
            var rows = [ReportRow(cells: [NSLocalizedString("Report_Base_Time", comment: ""), FormatUtil.formatTimeWithPrecision(Double(activity.time))])]
            if activity.maxRunsPerCopy > 0 {
                rows.append(ReportRow(cells: [NSLocalizedString("Blueprint_Max_Runs_Per_Copy", comment: ""), "\(activity.maxRunsPerCopy)"]))
            }
            for product in activity.products {
                var value = "× \(product.quantity.formatted())"
                if let probability = product.probability {
                    value += " (\(FormatUtil.formatPercent(probability, fractionDigits: 2)))"
                }
                rows.append(ReportRow(cells: ["\(NSLocalizedString("Blueprint_Product", comment: "")): \(product.typeName)", value], icon: product.typeIcon, emphasized: true))
            }
            rows += activity.materials.map { ReportRow(cells: [$0.typeName, "× \($0.quantity.formatted())"], icon: $0.typeIcon) }
            rows += activity.skills.map { ReportRow(cells: [$0.typeName, "\(NSLocalizedString("Report_Skill_Level", comment: "")) \($0.level)"], icon: $0.typeIcon) }
            sections.append(ReportSection(title: title, rows: rows))
        }
        sections += additionalSections
        var render: UIImage?
        if hasRender {
            render = try? await ItemRenderAPI.shared.fetchItemRender(typeId: details.typeId, size: 512)
        }
        return ImageReport(
            title: details.name,
            subtitle: details.en_name == details.name ? "" : (details.en_name ?? ""),
            note: "",
            image: render ?? ReportImageRenderer.localIcon(details.iconFileName),
            itemMetadata: .init(category: details.categoryName, group: details.groupName, typeID: details.typeId),
            usesRender: render != nil, usesItemLayout: true, descriptionRows: descriptionRows(details.description),
            combat: combat,
            sections: sections
        )
    }

    static func descriptionRows(_ html: String) -> [ReportRow] {
        let visitor = DescriptionVisitor()
        if let document = try? SwiftSoup.parse(RichTextProcessor.normalizeEVELinks(html)), let body = document.body() {
            try? NodeTraversor(visitor).traverse(body)
        } else {
            visitor.text = html
        }
        let plain = visitor.text
        let percentages = try? NSRegularExpression(pattern: #"[+−–-]?\d+(?:[.,]\d+)?\s*[%％]"#)
        var paragraphOffset = 0
        return plain.components(separatedBy: .newlines).flatMap { paragraph -> [ReportRow] in
            defer { paragraphOffset += (paragraph as NSString).length + 1 }
            var remainder = paragraph.trimmingCharacters(in: .whitespacesAndNewlines)[...]
            var rows: [ReportRow] = []
            var searchOffset = 0
            let isBonus = remainder.first.map { "•·‧∙".contains($0) } == true
            // Keep natural paragraph/sentence boundaries while bounding each text measurement.
            while !remainder.isEmpty {
                var end = remainder.index(remainder.startIndex, offsetBy: min(380, remainder.count))
                if end < remainder.endIndex {
                    let candidate = remainder[..<end]
                    if let sentence = candidate.lastIndex(where: { ".!?。！？；".contains($0) }),
                       candidate.distance(from: candidate.startIndex, to: sentence) > 190
                    {
                        end = candidate.index(after: sentence)
                    } else if let space = candidate.lastIndex(where: { $0.isWhitespace }) {
                        end = candidate.index(after: space)
                    }
                }
                let text = String(remainder[..<end]).trimmingCharacters(in: .whitespaces)
                let source = paragraph as NSString
                let localRange = source.range(of: text, range: NSRange(location: searchOffset, length: source.length - searchOffset))
                searchOffset = NSMaxRange(localRange)
                let globalRange = NSRange(location: paragraphOffset + localRange.location, length: localRange.length)
                var boldRanges = visitor.boldRanges.compactMap { range -> NSRange? in
                    let intersection = NSIntersectionRange(range, globalRange)
                    guard intersection.length > 0 else { return nil }
                    return NSRange(location: intersection.location - globalRange.location, length: intersection.length)
                }
                boldRanges += percentages?.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length)).map(\.range) ?? []
                rows.append(ReportRow(cells: [text], descriptionBoldRanges: boldRanges,
                                      descriptionIndent: isBonus ? 16 : 0))
                remainder = remainder[end...]
            }
            return rows
        }
    }

    private final class DescriptionVisitor: NodeVisitor {
        var text = ""
        var boldRanges: [NSRange] = []
        private var boldDepth = 0

        func head(_ node: Node, _: Int) throws {
            if let value = node as? TextNode {
                let content = value.getWholeText()
                if boldDepth > 0 {
                    boldRanges.append(NSRange(location: (text as NSString).length, length: (content as NSString).length))
                }
                text += content
            } else if let element = node as? Element {
                switch element.tagName().lowercased() {
                case "b", "strong": boldDepth += 1
                case "br": text += "\n"
                case "p", "div", "li":
                    if !text.isEmpty, !text.hasSuffix("\n") {
                        text += "\n"
                    }
                    if element.tagName().lowercased() == "li" {
                        text += "• "
                    }
                default: break
                }
            }
        }

        func tail(_ node: Node, _: Int) throws {
            guard let element = node as? Element else { return }
            switch element.tagName().lowercased() {
            case "b", "strong": boldDepth -= 1
            case "p", "div", "li":
                if !text.hasSuffix("\n") {
                    text += "\n"
                }
            default: break
            }
        }
    }

    static func formattedValue(_ attribute: DogmaAttribute, values: [Int: Double], database: DatabaseManager) -> String {
        let value = values[attribute.id] ?? attribute.value
        if value.isFinite, value >= Double(Int.min), value < Double(Int.max) {
            let id = Int(value)
            switch attribute.unitID {
            case 115: return database.getGroupName(for: id) ?? "ID \(id)"
            case 116: return database.getTypeName(for: id) ?? "ID \(id)"
            case 119: return database.getAttributeName(for: id) ?? "ID \(id)"
            default: break
            }
        }
        switch AttributeDisplayConfig.transformValue(attribute.id, allAttributes: values, unitID: attribute.unitID, applyCalculations: false) {
        case let .number(number, unit): return FormatUtil.format(number) + (unit ?? "")
        case let .text(text): return text
        case let .resistance(resistances): return resistances.map { FormatUtil.format($0) + "%" }.joined(separator: " / ")
        }
    }
}
