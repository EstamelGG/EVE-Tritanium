import XCTest
import UIKit
import Zip
@testable import EVE_Nexus

@MainActor
final class ImageReportExportTests: XCTestCase {
    private func offer(required: [RequiredItem]) -> LPStoreOffer {
        LPStoreOffer(akCost: 3, iskCost: 500, lpCost: 1000, offerId: 77, quantity: 5, requiredItems: required, typeId: 34)
    }

    func testCostsArePerExchangeAndMissingPricesNeverBecomeZero() {
        let input = offer(required: [RequiredItem(quantity: 4, typeId: 1), RequiredItem(quantity: 2, typeId: 2)])
        let full = LPExportCost(offer: input, prices: [1: 12.5, 2: 100])
        XCTAssertEqual(full.materialCost, 250)
        XCTAssertEqual(full.total, 750)
        for invalid: Double? in [nil, 0, -1, .nan, .infinity] {
            var prices = [1: 12.5]
            prices[2] = invalid
            let partial = LPExportCost(offer: input, prices: prices)
            XCTAssertEqual(partial.materialCost, 50)
            XCTAssertEqual(partial.missingTypeIDs, [2])
            XCTAssertNil(partial.total)
        }
        XCTAssertEqual(LPExportCost(offer: offer(required: []), prices: [:]).total, 500)
    }

    func testCombatDamageUsesMultiplierAndMillisecondsWithoutInventingHullDPS() throws {
        let details = ItemDetails(name: "Test NPC", en_name: "Test NPC", description: "", iconFileName: "not_found", groupName: "Test", categoryID: 11, categoryName: "Test", typeId: 1)
        let report = try XCTUnwrap(CombatReportData.make(details: details, groups: [],
            values: [114: 10, 118: 20, 64: 2, 51: 2000], database: DatabaseManager.shared))
        XCTAssertEqual(report.attacks.count, 1)
        XCTAssertEqual(report.attacks[0].volley, 60)
        XCTAssertEqual(report.attacks[0].dps, 30)
        let noWeapons = try XCTUnwrap(CombatReportData.make(details: details, groups: [], values: [:], database: DatabaseManager.shared))
        XCTAssertTrue(noWeapons.attacks.isEmpty)
        XCTAssertTrue(noWeapons.defenses.isEmpty)
    }

    func testLPReportRetainsOffersWithoutMetadataAndAKCost() throws {
        let report = LPStoreImageReport.make(corporation: "Test corporation", category: "Test category",
            offers: [offer(required: [RequiredItem(quantity: 3, typeId: 999)])], infos: [:])
        XCTAssertEqual(report.sections.count, 1)
        XCTAssertTrue(report.sections[0].title == "ID 34 × 5")
        XCTAssertTrue(report.sections[0].rows[0].cells[2].contains("3 AK"))
        XCTAssertTrue(report.sections[0].rows.contains { $0.cells == ["ID 999", "", "× 3"] })
        XCTAssertEqual(report.sections[0].rows.last!.cells.last!, "× 3")
    }

    func testLPOffersRemainSeparateWithoutEstimatedPrices() throws {
        let variants = [offer(required: [RequiredItem(quantity: 3, typeId: 999)]),
            LPStoreOffer(akCost: 0, iskCost: 2500, lpCost: 800, offerId: 78, quantity: 10, requiredItems: [], typeId: 34),
            LPStoreOffer(akCost: 0, iskCost: 100, lpCost: 20, offerId: 79, quantity: 1, requiredItems: [], typeId: 35)]
        let report = LPStoreImageReport.make(corporation: "Test", category: "", offers: variants, infos: [:])
        XCTAssertEqual(report.sections.map(\.title), ["ID 34 × 5", "ID 34 × 10", "ID 35 × 1"])
        XCTAssertEqual(report.sections.map { $0.rows.count }, [2, 1, 1])
        XCTAssertTrue(report.sections[0].rows[0].cells[2].contains("3 AK"))
        XCTAssertFalse(report.sections[1].rows[0].cells[2].contains("AK"))
        XCTAssertEqual(report.sections[0].rows[1].cells, ["ID 999", "", "× 3"])
        XCTAssertFalse(report.sections.flatMap(\.rows).contains( where: \.emphasized))
        let page = try ReportImageRenderer.layout(report)
        XCTAssertEqual(page.fragments.count, variants.count)
        let currencies = ReportImageRenderer.offerCurrencyText("100 LP + 500 ISK")
        let lpColor = currencies.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor
        let iskColor = currencies.attribute(.foregroundColor, at: 9, effectiveRange: nil) as? UIColor
        XCTAssertNotEqual(lpColor, iskColor)
    }

    func testItemLayoutKeepsDescriptionsAndWholeGroupsBelowHero() throws {
        for usesRender in [false, true] {
            let report = ImageReport(title: String(repeating: "Long item title ", count: 6), subtitle: "Subtitle", note: "", image: UIImage(), usesRender: usesRender, usesItemLayout: true,
                descriptionRows: [ReportRow(cells: [String(repeating: "Description ", count: 50)])],
                sections: (0..<3).map { index in ReportSection(title: "Other", rows: (0..<(index + 1)).map { ReportRow(cells: ["Attribute \($0)", "123"]) }) })
            let page = try ReportImageRenderer.layout(report)
            XCTAssertGreaterThanOrEqual(page.descriptionRect.minY, page.imageRect.maxY)
            XCTAssertEqual(page.fragments.count, 3)
            XCTAssertGreaterThan(page.footerRect.height, 0)
            XCTAssertEqual(page.footerRect.maxY, page.height)
            XCTAssertTrue(page.fragments.allSatisfy { $0.rect.maxY < page.footerRect.minY })
            for fragment in page.fragments {
                XCTAssertGreaterThan(fragment.rect.minY, page.descriptionRect.maxY)
                XCTAssertEqual(fragment.rows.count, report.sections[fragment.section].rows.count)
            }
            _ = try ReportImageRenderer.image(report, page: page)
        }
    }

    func testSingleImagePreservesEveryRowAndRespectsPixelBudget() async throws {
        let sections = (0..<8).map { section in
            ReportSection(title: "Test section \(section)", rows: (0..<55).map { index in
                ReportRow(cells: ["\(index) " + String(repeating: "Long material name 中文属性 ", count: index % 4 + 1), "123,456,789.12 ISK"])
            })
        }
        for columns in [1, 2, 3] {
            let report = ImageReport(title: "Long image test fixture", subtitle: "Long names", note: "Test data", image: UIImage(), columnCount: columns, sections: sections)
            let page = try ReportImageRenderer.layout(report)
            XCTAssertGreaterThan(page.footerRect.height, 0)
            XCTAssertEqual(page.footerRect.maxY, page.height)
            XCTAssertEqual(page.footerRect.width, report.canvasWidth)
            XCTAssertTrue(page.fragments.allSatisfy { $0.rect.maxY < page.footerRect.minY })
            var visited = Set<String>()
            for fragment in page.fragments {
                XCTAssertLessThanOrEqual(fragment.rect.maxX, ReportImageRenderer.width)
                XCTAssertLessThanOrEqual(fragment.rect.maxY, page.height - 28)
                for row in fragment.rows {
                    XCTAssertTrue(visited.insert("\(fragment.section):\(row)").inserted)
                }
            }
            XCTAssertEqual(visited.count, 440)
            let file = try await ReportImageRenderer.export(report)
            defer { file.remove() }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: file.directory.path), ["EVE-Nexus.png"])
            let image = try XCTUnwrap(UIImage(contentsOfFile: file.url.path))
            XCTAssertLessThanOrEqual(max(image.size.width, image.size.height), ReportImageRenderer.maximumPixelDimension)
        }
    }

    func testInvalidColumnLayoutThrowsInsteadOfDroppingCells() {
        let report = ImageReport(title: "Test", subtitle: "", note: "", image: UIImage(), sections: [
            ReportSection(title: "Invalid", columns: [1], rows: [ReportRow(cells: ["one", "two"])])
        ])
        XCTAssertThrowsError(try ReportImageRenderer.layout(report))
    }

    func testDescriptionsStayWithImagesWithoutOverlappingAttributes() throws {
        XCTAssertEqual(ItemImageReport.descriptionRows("<b>First paragraph.</b><br>Second paragraph.").map(\.cells), [["First paragraph."], ["Second paragraph."]])
        let words = String(repeating: "description ", count: 100)
        XCTAssertTrue(ItemImageReport.descriptionRows(words).allSatisfy { $0.cells[0].hasSuffix("description") })
        for usesRender in [false, true] {
            for paragraphCount in [1, 40] {
                let report = ImageReport(title: "Layout test fixture", subtitle: "", note: "Test data", image: UIImage(), usesRender: usesRender,
                    descriptionRows: (0..<paragraphCount).map { ReportRow(cells: ["\($0) " + String(repeating: "Long description 中文说明 ", count: 15)]) },
                    sections: [ReportSection(title: "Attributes", rows: (0..<80).map { ReportRow(cells: ["Attribute \($0)", "123"]) })])
                let page = try ReportImageRenderer.layout(report)
                XCTAssertEqual(Array(page.descriptionRows), Array(0..<paragraphCount))
                XCTAssertEqual(page.fragments.flatMap { Array($0.rows) }, Array(0..<80))
                if usesRender {
                    XCTAssertGreaterThan(page.descriptionRect.minY, page.imageRect.maxY)
                } else {
                    XCTAssertGreaterThan(page.descriptionRect.minX, page.imageRect.maxX)
                }
                for fragment in page.fragments {
                    XCTAssertFalse(fragment.rect.intersects(page.imageRect))
                    XCTAssertFalse(fragment.rect.intersects(page.descriptionRect))
                    if !page.hasSidebar, !page.descriptionRows.isEmpty {
                        XCTAssertGreaterThan(fragment.rect.minY, page.descriptionRect.maxY)
                    }
                }
            }
        }
    }

    func testDescriptionTypographyPreservesBonusesAndIndentation() throws {
        let rows = ItemImageReport.descriptionRows("- 特有加成<br>· <b>7.5%</b> 装甲维修量加成<br>• −10% 电容消耗<br><p>普通描述，保留段落层次与自然换行。</p><ul><li><strong>20</strong> 无人机带宽加成</li></ul>")
        XCTAssertEqual(rows.count, 5)
        XCTAssertEqual(rows[0].descriptionIndent, 0)
        XCTAssertEqual(rows[1].descriptionIndent, 16)
        XCTAssertEqual(rows[2].descriptionIndent, 16)
        XCTAssertEqual(rows[3].descriptionIndent, 0)
        XCTAssertEqual(rows[4].descriptionIndent, 16)
        let plainRows = ItemImageReport.descriptionRows("- Assault Frigates bonuses<br>50% bonus<br>  English description.<br>中文描述。")
        XCTAssertTrue(plainRows.allSatisfy { $0.descriptionIndent == 0 })
        for row in rows {
            let style = try XCTUnwrap(ReportImageRenderer.descriptionText(row).attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
            XCTAssertEqual(style.firstLineHeadIndent, style.headIndent)
        }
        for (index, value) in [(1, "7.5%"), (2, "−10%"), (4, "20")] {
            let text = ReportImageRenderer.descriptionText(rows[index])
            let range = (text.string as NSString).range(of: value)
            let font = try XCTUnwrap(text.attribute(.font, at: range.location, effectiveRange: nil) as? UIFont)
            XCTAssertTrue(font.fontDescriptor.symbolicTraits.contains(.traitBold))
        }
        let report = ImageReport(title: "物品描述排版", subtitle: "Typography preview", note: "", image: UIImage(),
                                 descriptionRows: rows, sections: [])
        let image = try ReportImageRenderer.image(report, page: ReportImageRenderer.layout(report))
        let attachment = XCTAttachment(image: image)
        attachment.name = "Description typography"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testBundledItemReportsAndPNGExport() async throws {
        let db = DatabaseManager.shared
        let zip = try XCTUnwrap(Bundle.main.url(forResource: "sde", withExtension: "zip"))
        let destination = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("sde")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Zip.unzipFile(zip, destination: destination, overwrite: true, password: nil)
        let icons = try XCTUnwrap(Bundle.main.url(forResource: "icons", withExtension: "zip"))
        try await IconManager.shared.unzipIcons(from: icons, to: destination.appendingPathComponent("icons"), progress: { _ in })
        IconManager.shared.clearCache()
        db.loadDatabase()
        let previews = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("export-previews")
        try FileManager.default.createDirectory(at: previews, withIntermediateDirectories: true)
        let npc = try XCTUnwrap(SDEMemoryStore.types.filter { id, type in
            type.categoryID == 11 && (SDEMemoryStore.typeAttributeValue(for: id, attributeID: 114) ?? 0) > 0
                && (SDEMemoryStore.typeAttributeValue(for: id, attributeID: 51) ?? 0) > 0
        }.sorted { $0.key < $1.key }.first)
        for id in [47271, 2048, 688, npc.key] {
            let details = try XCTUnwrap(db.getItemDetails(for: id))
            let groups = db.loadAttributeGroups(for: id)
            var activities: [(String, BlueprintActivity?)] = []
            if let times = db.getBlueprintProcessTime(for: id), times.manufacturing_time > 0 {
                let activity = BlueprintActivity(materials: db.getBlueprintManufacturingMaterials(for: id), skills: [],
                    products: db.getBlueprintManufacturingOutput(for: id).map { ($0.typeID, $0.typeName, $0.typeIcon, $0.quantity, nil) },
                    time: times.manufacturing_time, maxRunsPerCopy: 0)
                activities = [(NSLocalizedString("Blueprint_Manufacturing", comment: ""), activity)]
            }
            let report = await ItemImageReport.make(details: details, groups: groups, database: db, activities: activities)
            XCTAssertTrue(report.note.isEmpty)
            XCTAssertFalse(report.sections.contains { $0.title == NSLocalizedString("Report_Description", comment: "") })
            let attributeCount = groups.reduce(0) { $0 + $1.attributes.count }
            if details.categoryID == 9 {
                XCTAssertEqual(report.columnCount, 1)
                XCTAssertFalse(report.sections.contains { $0.title == NSLocalizedString("Item_Basic_Info", comment: "") })
            } else {
                XCTAssertGreaterThanOrEqual(report.sections.reduce(0) { $0 + $1.rows.count }, attributeCount)
            }
            XCTAssertTrue(report.sections.flatMap(\.rows).allSatisfy { $0.cells.count == 2 })
            let file = try await ReportImageRenderer.export(report)
            defer { file.remove() }
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: file.directory.path).count, 1)
            let image = try XCTUnwrap(UIImage(contentsOfFile: file.url.path))
            XCTAssertLessThanOrEqual(image.size.width, 1800)
            XCTAssertLessThanOrEqual(image.size.height, ReportImageRenderer.maximumPixelDimension)
            let attachment = XCTAttachment(image: image)
            attachment.name = "Item-\(id)"
            attachment.lifetime = .keepAlways
            add(attachment)
            try Data(contentsOf: file.url).write(to: previews.appendingPathComponent("item-\(id).png"))
        }
        let offers = try await LPStoreAPI.shared.fetchCorporationLPStoreOffers(corporationId: 1000035)
        let selected = Array(offers.filter { SDEMemoryStore.type(for: $0.typeId)?.categoryID == 9 }.prefix(9))
        XCTAssertFalse(selected.isEmpty)
        var infos: [Int: LPStoreItemInfo] = [:]
        for id in Set(selected.map(\.typeId) + selected.flatMap { $0.requiredItems.map(\.typeId) }) {
            if let type = SDEMemoryStore.type(for: id) {
                infos[id] = LPStoreItemInfo(names: type.names, iconFileName: type.iconFilename, categoryName: "", categoryId: type.categoryID)
            }
        }
        for count in [4, 9] {
            let lpReport = LPStoreImageReport.make(corporation: "Caldari Navy", category: "Blueprints", offers: Array(selected.prefix(count)), infos: infos)
            let groupCount = selected.prefix(count).count
            XCTAssertEqual(lpReport.columnCount, groupCount > 6 ? 3 : min(2, max(1, groupCount)))
            let layout = try ReportImageRenderer.layout(lpReport)
            XCTAssertEqual(layout.fragments.count, lpReport.sections.count)
            for fragment in layout.fragments {
                XCTAssertLessThanOrEqual(fragment.rect.maxX, lpReport.canvasWidth)
                XCTAssertEqual(fragment.rows.count, lpReport.sections[fragment.section].rows.count)
            }
            let lpFiles = try await ReportImageRenderer.export(lpReport)
            defer { lpFiles.remove() }
            try Data(contentsOf: lpFiles.url).write(to: previews.appendingPathComponent("lp-blueprints-\(lpReport.columnCount)columns.png"))
        }
        let resistance = DogmaAttribute(id: 271, categoryID: 2, name: "shieldEmDamageResonance", displayName: nil, iconID: 0, iconFileName: "", value: 1, unitID: nil, highIsGood: false, modifiedValue: 0.5)
        XCTAssertEqual(ItemImageReport.formattedValue(resistance, values: [271: 0.5], database: db), "50%")
    }
}
