import UIKit

struct LPExportCost {
    let materialCost: Double
    let missingTypeIDs: Set<Int>
    let iskCost: Double
    var total: Double? {
        missingTypeIDs.isEmpty ? materialCost + iskCost : nil
    }

    init(offer: LPStoreOffer, prices: [Int: Double]) {
        var materials: Double = 0
        var missing = Set<Int>()
        for item in offer.requiredItems {
            if let price = Self.validPrice(prices[item.typeId]) {
                materials += price * Double(item.quantity)
            } else {
                missing.insert(item.typeId)
            }
        }
        materialCost = materials
        missingTypeIDs = missing
        iskCost = Double(offer.iskCost)
    }

    static func validPrice(_ price: Double?) -> Double? {
        guard let price, price.isFinite, price > 0 else { return nil }
        return price
    }
}

@MainActor
enum LPStoreImageReport {
    static func make(corporation: String, category: String, offers: [LPStoreOffer], infos: [Int: LPStoreItemInfo]) -> ImageReport {
        func isk(_ value: Double) -> String {
            value.formatted(.number.precision(.fractionLength(0 ... 2))) + " ISK"
        }
        var sections: [ReportSection] = []
        for offer in offers {
            let typeID = offer.typeId
            var rows: [ReportRow] = []
            var currencies = "\(offer.lpCost.formatted()) LP + \(isk(Double(offer.iskCost)))"
            if offer.akCost > 0 {
                currencies += " + \(offer.akCost.formatted()) AK"
            }
            rows.append(ReportRow(cells: ["", "", currencies], presentation: .offerHeader))
            if !offer.requiredItems.isEmpty {
                for material in offer.requiredItems.sorted(by: { $0.typeId < $1.typeId }) {
                    let info = infos[material.typeId]
                    rows.append(ReportRow(cells: ["\(info?.name ?? "ID \(material.typeId)")", "", "× \(material.quantity.formatted())"], icon: info?.iconFileName ?? "not_found"))
                }
            }
            sections.append(ReportSection(title: "\(infos[typeID]?.name ?? "ID \(typeID)") × \(offer.quantity.formatted())", icon: infos[typeID]?.iconFileName ?? "not_found", columns: [0.62, 0.19, 0.19], rows: rows))
        }
        let columnCount = sections.count > 6 ? 3 : min(2, max(1, sections.count))
        let canvasWidth: CGFloat = columnCount == 1 ? 720 : CGFloat(columnCount) * 600 + CGFloat(columnCount - 1) * 24 + 56
        let offerCount = String(format: NSLocalizedString("Report_Offer_Count", comment: ""), offers.count.formatted())
        return ImageReport(title: corporation, subtitle: "\(category)  \(offerCount)",
                           note: "", image: UIImage(named: "lpstore") ?? UIImage(), columnCount: columnCount, canvasWidth: canvasWidth, sections: sections)
    }
}
