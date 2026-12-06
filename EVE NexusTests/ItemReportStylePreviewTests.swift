import UIKit
import XCTest
import Zip
@testable import EVE_Nexus

/// Export snapshots using the production renderer.
@MainActor
final class ItemReportStylePreviewTests: XCTestCase {
    func testGenerateItemScenarios() async throws {
        try await generateItemScenarios([(688, "Blueprint"), (2048, "Module-no-render"), (2010, "NPC"), (47271, "Ship-final")])
    }

    func testLPOfferCardsPreview() async throws {
        try await generateItemScenarios([])
    }

    func testBlueprintExportPreview() async throws {
        try await generateItemScenarios([(688, "Blueprint")])
    }

    private func generateItemScenarios(_ scenarios: [(Int, String)]) async throws {
        let database = DatabaseManager.shared
        let destination = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("sde")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        try Zip.unzipFile(XCTUnwrap(Bundle.main.url(forResource: "sde", withExtension: "zip")), destination: destination, overwrite: true, password: nil)
        try await IconManager.shared.unzipIcons(from: XCTUnwrap(Bundle.main.url(forResource: "icons", withExtension: "zip")), to: destination.appendingPathComponent("icons"), progress: { _ in })
        IconManager.shared.clearCache()
        database.loadDatabase()
        if scenarios.isEmpty {
            let offers = [
                LPStoreOffer(akCost: 0, iskCost: 12000000, lpCost: 15000, offerId: 101, quantity: 1, requiredItems: [], typeId: 688),
                LPStoreOffer(akCost: 0, iskCost: 4500000, lpCost: 10000, offerId: 102, quantity: 1, requiredItems: [RequiredItem(quantity: 1200, typeId: 34), RequiredItem(quantity: 500, typeId: 35)], typeId: 688),
                LPStoreOffer(akCost: 3, iskCost: 30000000, lpCost: 40000, offerId: 103, quantity: 5, requiredItems: [RequiredItem(quantity: 1500, typeId: 36)], typeId: 688)]
            var infos: [Int: LPStoreItemInfo] = [:]
            for id in [688, 34, 35, 36] {
                if let type = SDEMemoryStore.type(for: id) {
                    infos[id] = LPStoreItemInfo(names: type.names, iconFileName: type.iconFilename, categoryName: "", categoryId: type.categoryID)
                }
            }
            let report = LPStoreImageReport.make(corporation: "LP 商店", category: "蓝图（测试数据）", offers: offers, infos: infos)
            let image = try ReportImageRenderer.image(report, page: ReportImageRenderer.layout(report))
            let attachment = XCTAttachment(image: image)
            attachment.name = "LP-offer-cards"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        let heat = try XCTUnwrap(database.loadAttributeGroups(for: 47271).first { $0.id == 52 })
        XCTAssertTrue(heat.attributes.contains { $0.name == "heatCapacityHi" })
        for (id, name) in scenarios {
            let details = try XCTUnwrap(database.getItemDetails(for: id))
            var activities: [(String, BlueprintActivity?)] = []
            if let times = database.getBlueprintProcessTime(for: id), times.manufacturing_time > 0 {
                activities = [(NSLocalizedString("Blueprint_Manufacturing", comment: ""), BlueprintActivity(
                    materials: database.getBlueprintManufacturingMaterials(for: id), skills: [],
                    products: database.getBlueprintManufacturingOutput(for: id).map { ($0.typeID, $0.typeName, $0.typeIcon, $0.quantity, nil) },
                    time: times.manufacturing_time, maxRunsPerCopy: 0))]
            }
            let report = await ItemImageReport.make(details: details, groups: database.loadAttributeGroups(for: id), database: database, activities: activities)
            if id == 2010 || id == 47271 { XCTAssertTrue(report.usesRender, "Expected official render for \(id)") }
            let preview: UIImage
            if details.categoryID == 9 {
                XCTAssertEqual(report.columnCount, 1)
                XCTAssertEqual(report.canvasWidth, 720)
                XCTAssertEqual(report.sections.map(\.title), ["Blueprint_Manufacturing", "Blueprint_Research_Material", "Blueprint_Research_Time", "Blueprint_Copying", "Blueprint_Invention"].map { NSLocalizedString($0, comment: "") })
                XCTAssertFalse(report.sections.flatMap(\.rows).flatMap(\.cells).contains { $0.contains(" · ") })
                let copying = try XCTUnwrap(report.sections.first { $0.title == NSLocalizedString("Blueprint_Copying", comment: "") })
                let copyRow = try XCTUnwrap(copying.rows.first { $0.cells.last == details.name })
                XCTAssertEqual(copyRow.icon, try XCTUnwrap(SDEMemoryStore.type(for: id)?.bpcIconFilename))
                XCTAssertNotEqual(copyRow.icon, details.iconFileName)
                let invention = try XCTUnwrap(report.sections.first { $0.title == NSLocalizedString("Blueprint_Invention", comment: "") })
                for product in database.getBlueprintInventionProducts(for: id) {
                    let row = try XCTUnwrap(invention.rows.first { $0.cells[0].hasSuffix(": \(product.typeName)") })
                    XCTAssertEqual(row.icon, try XCTUnwrap(SDEMemoryStore.type(for: product.typeID)?.bpcIconFilename))
                }
                XCTAssertEqual(BlueprintImageReport.copyIcon(typeID: -1, fallback: "fallback-icon"), "fallback-icon")
                XCTAssertEqual(BlueprintImageReport.copyIcon(typeID: -1, fallback: ""), IconManager.defaultItemIcon)
                let page = try ReportImageRenderer.layout(report)
                XCTAssertEqual(page.fragments.count, report.sections.count)
                XCTAssertEqual(page.fragments.reduce(0) { $0 + $1.rows.count }, report.sections.reduce(0) { $0 + $1.rows.count })
                preview = try ReportImageRenderer.image(report, page: page)
            } else {
                preview = try ReportImageRenderer.image(report, page: ReportImageRenderer.layout(report))
            }
            let attachment = XCTAttachment(image: preview)
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

}
