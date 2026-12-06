import UIKit

@MainActor
enum BlueprintReportSectionRenderer {
    private static let foreground = UIColor(white: 0.94, alpha: 1)
    private static let secondary = UIColor(white: 0.65, alpha: 1)

    private static func height(_ text: String, width: CGFloat, size: CGFloat, weight: UIFont.Weight = .regular) -> CGFloat {
        ceil((text as NSString).boundingRect(with: CGSize(width: max(1, width), height: CGFloat.greatestFiniteMagnitude),
                                             options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: UIFont.systemFont(ofSize: size, weight: weight)], context: nil).height)
    }

    static func headerHeight(_ section: ReportSection, width: CGFloat) -> CGFloat {
        max(84, height(section.title, width: width * 0.6 - 90, size: 22, weight: .semibold) + 40,
            height(section.industryDuration ?? "", width: width * 0.4 - 24, size: 22, weight: .medium) + 48)
    }

    private static func productName(_ row: ReportRow) -> String {
        if row.presentation == .copyProduct {
            return row.cells.last ?? ""
        }
        let prefix = NSLocalizedString("Blueprint_Product", comment: "") + ": "
        return row.cells[0].hasPrefix(prefix) ? String(row.cells[0].dropFirst(prefix.count)) : row.cells[0]
    }

    static func rowHeight(_ row: ReportRow, width: CGFloat) -> CGFloat {
        switch row.presentation {
        case .product, .copyProduct:
            return max(96, height(productName(row), width: width * 0.65 - 102, size: 19, weight: .semibold) + 52,
                       height(row.cells.last ?? "", width: width * 0.35 - 24, size: 19, weight: .medium) + 24)
        case .label:
            return height(row.cells[0], width: width - 48, size: 14, weight: .semibold) + 26
        case .standard, .offerHeader:
            return max(22, height(row.cells[0], width: width * 0.67 - 58, size: 16),
                       height(row.cells.last ?? "", width: width * 0.33 - 24, size: 16)) + 14
        }
    }

    static func draw(_ section: ReportSection, in rect: CGRect) {
        @MainActor func text(_ value: String, rect: CGRect, size: CGFloat, weight: UIFont.Weight = .regular,
                             color: UIColor? = nil, alignment: NSTextAlignment = .left)
        {
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = alignment
            (value as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [
                .font: UIFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color ?? foreground, .paragraphStyle: paragraph,
            ], context: nil)
        }
        UIColor(white: 0.105, alpha: 1).setFill()
        UIBezierPath(roundedRect: rect, cornerRadius: 8).fill()
        let header = headerHeight(section, width: rect.width)
        let tint = section.accentColor ?? foreground
        if let activity = section.industryActivity {
            let icon = ReportImageRenderer.localIcon(getActivityTypeIcon(for: activity.rawValue)).withTintColor(tint, renderingMode: .alwaysOriginal)
            icon.draw(in: CGRect(x: rect.minX + 24, y: rect.minY + 25, width: 28, height: 28))
        }
        text(section.title, rect: CGRect(x: rect.minX + 66, y: rect.minY + 24, width: rect.width * 0.6 - 90, height: header - 36),
             size: 22, weight: .semibold)
        let timeRect = CGRect(x: rect.minX + rect.width * 0.6, y: rect.minY + 18, width: rect.width * 0.4 - 24, height: 20)
        text(NSLocalizedString("Report_Base_Time", comment: ""), rect: timeRect, size: 12, color: secondary, alignment: .right)
        text(section.industryDuration ?? "", rect: CGRect(x: timeRect.minX, y: timeRect.maxY + 3, width: timeRect.width, height: header - 44),
             size: 22, weight: .medium, color: tint, alignment: .right)
        var y = rect.minY + header
        for row in section.rows {
            let h = rowHeight(row, width: rect.width)
            switch row.presentation {
            case .product, .copyProduct:
                let box = CGRect(x: rect.minX + 16, y: y, width: rect.width - 32, height: h - 10)
                UIColor(white: 0.15, alpha: 1).setFill()
                UIBezierPath(roundedRect: box, cornerRadius: 6).fill()
                if let icon = row.icon {
                    ReportImageRenderer.localIcon(icon).draw(in: CGRect(x: box.minX + 12, y: box.minY + 14, width: 52, height: 52))
                }
                text(NSLocalizedString("Blueprint_Product", comment: ""), rect: CGRect(x: rect.minX + 92, y: y + 13, width: 180, height: 18), size: 12, color: secondary)
                text(productName(row), rect: CGRect(x: rect.minX + 92, y: y + 36, width: rect.width * 0.65 - 102, height: h - 44), size: 19, weight: .semibold)
                if row.presentation == .product {
                    text(row.cells.last ?? "", rect: CGRect(x: rect.minX + rect.width * 0.65, y: y + 34, width: rect.width * 0.35 - 32, height: h - 42),
                         size: 19, weight: .medium, alignment: .right)
                }
            case .label:
                text(row.cells[0], rect: CGRect(x: rect.minX + 24, y: y + 16, width: rect.width - 48, height: h - 20), size: 14, weight: .semibold, color: secondary)
            case .standard, .offerHeader:
                let inset: CGFloat = row.icon == nil ? 24 : 58
                if let icon = row.icon {
                    ReportImageRenderer.localIcon(icon).draw(in: CGRect(x: rect.minX + 24, y: y + 7, width: 22, height: 22))
                }
                text(row.cells[0], rect: CGRect(x: rect.minX + inset, y: y + 7, width: rect.width * 0.67 - inset, height: h - 14), size: 16)
                text(row.cells.last ?? "", rect: CGRect(x: rect.minX + rect.width * 0.67, y: y + 7, width: rect.width * 0.33 - 24, height: h - 14),
                     size: 16, alignment: .right)
            }
            y += h
        }
    }
}
