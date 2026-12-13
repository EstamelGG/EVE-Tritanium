import Photos
import SwiftUI
import UIKit

struct ReportRow {
    enum Presentation { case standard, product, copyProduct, label, offerHeader }
    let cells: [String]
    var icon: String? = nil
    var emphasized = false
    var descriptionBoldRanges: [NSRange] = []
    var descriptionIndent: CGFloat = 0
    var presentation: Presentation = .standard
}

struct ReportSection {
    let title: String
    var accentColor: UIColor? = nil
    var industryActivity: WidgetIndustryActivity? = nil
    var industryDuration: String? = nil
    var icon: String? = nil
    var subtitle: String = ""
    var columns: [CGFloat] = [0.58, 0.42]
    let rows: [ReportRow]
}

struct ImageReport {
    struct ItemMetadata {
        let category: String
        let group: String
        let typeID: Int

        var path: String {
            [category, group].filter { !$0.isEmpty }.joined(separator: " › ")
        }

        var identifier: String {
            String(format: NSLocalizedString("Report_Type_ID", comment: ""), Int64(typeID))
        }
    }

    let title: String
    let subtitle: String
    let note: String
    let image: UIImage
    var itemMetadata: ItemMetadata? = nil
    var usesRender = false
    var usesItemLayout = false
    var columnCount = 2
    var canvasWidth: CGFloat = 900
    var descriptionRows: [ReportRow] = []
    var combat: CombatReportData? = nil
    let sections: [ReportSection]

    var hasInlineDescription: Bool {
        !usesItemLayout && !usesRender && !descriptionRows.isEmpty
    }
}

struct ReportExportFile {
    let directory: URL
    let url: URL

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}

/// Measure the complete report before allocating a single image, as in the fitting export.
@MainActor
enum ReportImageRenderer {
    static let width: CGFloat = 900
    static let maximumPixelDimension: CGFloat = 8192
    private static let margin: CGFloat = 28
    private static let gap: CGFloat = 24
    private static let font = UIFont.systemFont(ofSize: 16)
    private static let headingFont = UIFont.systemFont(ofSize: 18, weight: .semibold)
    private static let metadataFont = UIFont.systemFont(ofSize: 15)
    private static let identifierFont = UIFont.monospacedDigitSystemFont(ofSize: 13, weight: .regular)

    struct Fragment {
        let section: Int
        let rows: Range<Int>
        let rect: CGRect
    }

    struct Layout {
        var fragments: [Fragment] = []
        var panels: [(kind: CombatReportPanel.Kind, rect: CGRect)] = []
        var descriptionRows: Range<Int> = 0 ..< 0
        var descriptionRect = CGRect.zero
        var imageRect = CGRect.zero
        var noteRect = CGRect.zero
        var footerRect = CGRect.zero
        var contentTop: CGFloat = 0
        var hasSidebar = false
        var height: CGFloat = 0
    }

    enum ExportError: LocalizedError {
        case invalidLayout, imageEncoding, photoPermission
        var errorDescription: String? {
            switch self {
            case .invalidLayout: NSLocalizedString("Report_Layout_Error", comment: "")
            case .imageEncoding: NSLocalizedString("Report_Image_Error", comment: "")
            case .photoPermission: NSLocalizedString("Report_Photo_Permission", comment: "")
            }
        }
    }

    private static func textHeight(_ text: String, width: CGFloat, font: UIFont) -> CGFloat {
        ceil((text as NSString).boundingRect(
            with: CGSize(width: max(1, width), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font], context: nil
        ).height)
    }

    private static func headerHeight(_ report: ImageReport) -> CGFloat {
        let width = report.canvasWidth
        let imageWidth = headerIconWidth(report)
        let textWidth = width - margin * 2 - (imageWidth > 0 ? imageWidth + 24 : 0)
        let textSize = textHeight(report.title, width: textWidth, font: .systemFont(ofSize: 30, weight: .bold))
            + subtitleHeight(report, width: textWidth)
            + (report.note.isEmpty ? 0 : textHeight(report.note, width: textWidth, font: font) + 10) + 10
        if report.hasInlineDescription {
            return margin + textHeight(report.title, width: textWidth, font: .systemFont(ofSize: 30, weight: .bold))
                + subtitleHeight(report, width: textWidth) + 20
        }
        return margin + max(imageWidth, textSize) + 24
    }

    private static func headerIconWidth(_ report: ImageReport) -> CGFloat {
        !report.usesRender ? 88 : 0
    }

    private static func identifierWidth(_ metadata: ImageReport.ItemMetadata) -> CGFloat {
        ceil((metadata.identifier as NSString).size(withAttributes: [.font: identifierFont]).width)
    }

    private static func metadataHeight(_ metadata: ImageReport.ItemMetadata, width: CGFloat) -> CGFloat {
        max(textHeight(metadata.path, width: width - identifierWidth(metadata) - 24, font: metadataFont), ceil(identifierFont.lineHeight))
    }

    private static func subtitleHeight(_ report: ImageReport, width: CGFloat) -> CGFloat {
        guard let metadata = report.itemMetadata else { return textHeight(report.subtitle, width: width, font: font) }
        return metadataHeight(metadata, width: width)
            + (report.subtitle.isEmpty ? 0 : 6 + textHeight(report.subtitle, width: width, font: metadataFont))
    }

    private static func sectionHeadingHeight(_ section: ReportSection, width: CGFloat) -> CGFloat {
        if section.industryActivity != nil {
            return BlueprintReportSectionRenderer.headerHeight(section, width: width)
        }
        let textWidth = width - 20 - (section.icon == nil ? 0 : 52)
        let titleHeight = textHeight(section.title, width: textWidth, font: headingFont)
        let subtitleHeight = section.subtitle.isEmpty ? 0 : textHeight(section.subtitle, width: textWidth, font: font) + 5
        return max(section.icon == nil ? 0 : 40, titleHeight + subtitleHeight) + 18
    }

    private static func rowLayout(_ row: ReportRow, columns: [CGFloat]) -> (cells: [String], columns: [CGFloat], icons: [String?]) {
        let icons = row.cells.indices.map { $0 == 0 ? row.icon : nil }
        if row.cells.count > 2, row.cells.dropFirst().dropLast().allSatisfy({ $0.isEmpty }) {
            return ([row.cells[0], row.cells[row.cells.count - 1]], [columns[0], 1 - columns[0]], [icons[0], icons[icons.count - 1]])
        }
        return (row.cells, columns, icons)
    }

    private static func rowHeight(_ row: ReportRow, columns: [CGFloat], width: CGFloat) -> CGFloat {
        if row.presentation == .offerHeader {
            return ceil(offerCurrencyText(row.cells[2]).boundingRect(with: CGSize(width: width - 24, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).height) + 20
        }
        let rowFont = row.emphasized ? UIFont.systemFont(ofSize: 16, weight: .semibold) : font
        let layout = rowLayout(row, columns: columns)
        return max(24, zip(layout.cells.indices, layout.columns).map { index, fraction in
            textHeight(layout.cells[index], width: width * fraction - 20 - (layout.icons[index] != nil ? 30 : 0), font: rowFont)
        }.max() ?? 0) + 12
    }

    static func offerCurrencyText(_ text: String) -> NSAttributedString {
        let result = NSMutableAttributedString(string: text, attributes: [
            .font: UIFont.monospacedDigitSystemFont(ofSize: 16, weight: .semibold),
            .foregroundColor: UIColor(white: 0.72, alpha: 1),
        ])
        let dark = UITraitCollection(userInterfaceStyle: .dark)
        var offset = 0
        for part in text.components(separatedBy: " + ") {
            let color: UIColor = part.hasSuffix(" LP") ? .systemBlue : part.hasSuffix(" ISK") ? .systemGreen : .systemOrange
            result.addAttribute(.foregroundColor, value: color.resolvedColor(with: dark), range: NSRange(location: offset, length: (part as NSString).length))
            offset += (part as NSString).length + 3
        }
        return result
    }

    static func descriptionText(_ row: ReportRow) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.firstLineHeadIndent = row.descriptionIndent
        paragraph.headIndent = row.descriptionIndent
        paragraph.lineSpacing = 4
        paragraph.lineBreakMode = .byWordWrapping
        let text = NSMutableAttributedString(string: row.cells[0], attributes: [
            .font: font, .foregroundColor: UIColor(white: 0.72, alpha: 1), .paragraphStyle: paragraph,
        ])
        for range in row.descriptionBoldRanges {
            text.addAttribute(.font, value: UIFont.systemFont(ofSize: 16, weight: .bold), range: range)
        }
        return text
    }

    private static func descriptionHeight(_ row: ReportRow, width: CGFloat) -> CGFloat {
        ceil(descriptionText(row).boundingRect(
            with: CGSize(width: max(1, width), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil
        ).height) + 12
    }

    static func layout(_ report: ImageReport) throws -> Layout {
        let minimumWidth: CGFloat = report.columnCount == 1 ? 600 : width
        guard (1 ... 3).contains(report.columnCount), report.canvasWidth.isFinite, report.canvasWidth >= minimumWidth else { throw ExportError.invalidLayout }
        let width = report.canvasWidth
        let columnWidth = (width - 2 * margin - gap * CGFloat(report.columnCount - 1)) / CGFloat(report.columnCount)
        for section in report.sections {
            guard !section.columns.isEmpty, section.columns.allSatisfy({ $0 > 0 }),
                  abs(section.columns.reduce(0, +) - 1) < 0.001,
                  section.rows.allSatisfy({ $0.cells.count == section.columns.count })
            else { throw ExportError.invalidLayout }
        }
        guard !report.usesRender || report.columnCount == 2,
              report.descriptionRows.allSatisfy({ $0.cells.count == 1 }) else { throw ExportError.invalidLayout }
        if report.usesItemLayout {
            return try itemLayout(report)
        }
        let descriptionSection = ReportSection(title: NSLocalizedString("Report_Description", comment: ""), columns: [1], rows: report.descriptionRows)
        let top = headerHeight(report)
        var page = Layout(contentTop: top, hasSidebar: report.usesRender, height: top + margin)
        var descriptionY = top
        let descriptionX = report.usesRender ? margin : margin + 112
        let descriptionWidth = report.usesRender ? columnWidth : width - margin - descriptionX
        if report.usesRender {
            page.imageRect = CGRect(x: margin + (columnWidth - 300) / 2, y: top, width: 300, height: 300)
            descriptionY += 318
            page.height = page.imageRect.maxY + margin
        } else {
            page.imageRect = CGRect(x: margin, y: margin, width: 88, height: 88)
        }
        if !report.descriptionRows.isEmpty {
            let headingHeight = report.hasInlineDescription ? 0 : sectionHeadingHeight(descriptionSection, width: descriptionWidth)
            let height = report.descriptionRows.reduce(headingHeight) {
                $0 + descriptionHeight($1, width: descriptionWidth - (report.hasInlineDescription ? 0 : 20))
            }
            page.descriptionRows = report.descriptionRows.indices
            page.descriptionRect = CGRect(x: descriptionX, y: descriptionY, width: descriptionWidth, height: height)
            page.height = max(page.height, page.descriptionRect.maxY + margin)
        }
        if report.hasInlineDescription {
            var end = max(top, page.descriptionRect.maxY, page.imageRect.maxY)
            if !report.note.isEmpty {
                let noteHeight = textHeight(report.note, width: descriptionWidth, font: font)
                page.noteRect = CGRect(x: descriptionX, y: end + 12, width: descriptionWidth, height: noteHeight)
                end = page.noteRect.maxY
            }
            page.contentTop = end + 24
            page.height = max(page.height, end + margin)
        }
        var offsets = Array(repeating: page.contentTop, count: report.columnCount)
        if page.hasSidebar {
            offsets[0] = max(page.imageRect.maxY, page.descriptionRect.maxY) + 18
        }
        func nextColumn() -> Int {
            offsets.indices.min(by: { offsets[$0] < offsets[$1] }) ?? 0
        }
        if let combat = report.combat {
            for kind in CombatReportPanel.Kind.allCases where kind.isVisible(in: combat) {
                let renderer = CombatReportRenderer.renderer(data: combat, kind: kind, width: columnWidth)
                var size = CGSize.zero
                renderer.render { measured, _ in size = measured }
                guard size.height.isFinite, size.height > 0 else { throw ExportError.invalidLayout }
                let column = page.hasSidebar ? 1 : nextColumn()
                let rect = CGRect(x: margin + CGFloat(column) * (columnWidth + gap), y: offsets[column], width: columnWidth, height: size.height)
                page.panels.append((kind, rect))
                page.height = max(page.height, rect.maxY + margin)
                offsets[column] = rect.maxY + 18
            }
        }
        for (sectionIndex, section) in report.sections.enumerated() where !section.rows.isEmpty || !section.subtitle.isEmpty || section.industryActivity != nil {
            let headingHeight = sectionHeadingHeight(section, width: columnWidth)
            let heights = section.rows.map { section.industryActivity != nil
                ? BlueprintReportSectionRenderer.rowHeight($0, width: columnWidth)
                : rowHeight($0, columns: section.columns, width: columnWidth)
            }
            let column = nextColumn()
            let y = offsets[column]
            let height = headingHeight + heights.reduce(0, +)
            page.fragments.append(Fragment(section: sectionIndex, rows: section.rows.indices,
                                           rect: CGRect(x: margin + CGFloat(column) * (columnWidth + gap), y: y, width: columnWidth, height: height)))
            offsets[column] = y + height + 18
            page.height = max(page.height, y + height + margin)
        }
        guard page.height.isFinite, page.height > 0 else { throw ExportError.invalidLayout }
        try appendFooter(to: &page, width: report.canvasWidth)
        return page
    }

    private static func footerRenderer(width: CGFloat) -> ImageRenderer<some View> {
        ImageRenderer(content: FooterView()
            .frame(width: width)
            .fixedSize(horizontal: false, vertical: true)
            .environment(\.colorScheme, .dark))
    }

    private static func appendFooter(to page: inout Layout, width: CGFloat) throws {
        let renderer = footerRenderer(width: width)
        var size = CGSize.zero
        renderer.render { measured, _ in size = measured }
        guard size.height.isFinite, size.height > 0 else { throw ExportError.invalidLayout }
        page.height = max(420, page.height + size.height)
        page.footerRect = CGRect(x: 0, y: page.height - size.height, width: width, height: size.height)
    }

    static func localIcon(_ name: String) -> UIImage {
        UIImage(named: name) ?? IconManager.shared.loadLocalUIImage(for: name) ?? UIImage(named: "not_found") ?? UIImage()
    }

    static func image(_ report: ImageReport, page: Layout) throws -> UIImage {
        let width = report.canvasWidth
        let panelImages: [(UIImage, CGRect)] = try page.panels.map { panel in
            guard let combat = report.combat else { throw ExportError.invalidLayout }
            let renderer = CombatReportRenderer.renderer(data: combat, kind: panel.kind, width: panel.rect.width)
            renderer.scale = 2
            guard let image = renderer.uiImage else { throw ExportError.imageEncoding }
            return (image, panel.rect)
        }
        let footerRenderer = footerRenderer(width: width)
        footerRenderer.scale = 2
        guard let footerImage = footerRenderer.uiImage else { throw ExportError.imageEncoding }
        let background = UIColor(white: 0.075, alpha: 1)
        let foreground = UIColor(white: 0.94, alpha: 1)
        let secondary = UIColor(white: 0.72, alpha: 1)
        let panel = UIColor(white: 0.14, alpha: 1)
        let size = CGSize(width: width, height: max(420, page.height))
        let format = UIGraphicsImageRendererFormat()
        format.scale = min(2, maximumPixelDimension / max(size.width, size.height))
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { context in
            background.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            func draw(_ text: String, rect: CGRect, font: UIFont, color: UIColor, alignment: NSTextAlignment = .left) {
                let paragraph = NSMutableParagraphStyle()
                paragraph.alignment = alignment
                paragraph.lineBreakMode = .byWordWrapping
                (text as NSString).draw(with: rect, options: [.usesLineFragmentOrigin, .usesFontLeading],
                                        attributes: [.font: font, .foregroundColor: color, .paragraphStyle: paragraph], context: nil)
            }
            if report.usesItemLayout && report.usesRender {
                drawItemHero(report, page: page, context: context.cgContext)
            } else {
                let imageWidth = headerIconWidth(report)
                let target = imageWidth > 0 ? CGRect(x: margin, y: margin, width: imageWidth, height: imageWidth) : page.imageRect
                if !target.isEmpty {
                    let ratio = min(target.width / max(1, report.image.size.width), target.height / max(1, report.image.size.height))
                    let imageSize = CGSize(width: report.image.size.width * ratio, height: report.image.size.height * ratio)
                    let imageRect = CGRect(x: target.midX - imageSize.width / 2, y: target.midY - imageSize.height / 2, width: imageSize.width, height: imageSize.height)
                    context.cgContext.saveGState()
                    UIBezierPath(roundedRect: imageRect, cornerRadius: 12).addClip()
                    report.image.draw(in: imageRect)
                    context.cgContext.restoreGState()
                }
                let textX = margin + (imageWidth > 0 ? imageWidth + 24 : 0)
                let textWidth = width - margin - textX
                let titleFont = UIFont.systemFont(ofSize: 30, weight: .bold)
                let titleHeight = textHeight(report.title, width: textWidth, font: titleFont)
                draw(report.title, rect: CGRect(x: textX, y: margin, width: textWidth, height: titleHeight), font: titleFont, color: foreground)
                let subtitleY = margin + titleHeight + 10
                let subtitleHeight = subtitleHeight(report, width: textWidth)
                if let metadata = report.itemMetadata {
                    let idWidth = identifierWidth(metadata)
                    let pathHeight = metadataHeight(metadata, width: textWidth)
                    let path = NSMutableAttributedString(string: metadata.path, attributes: [.font: metadataFont, .foregroundColor: secondary])
                    if !metadata.group.isEmpty {
                        let groupRange = NSRange(location: (metadata.path as NSString).length - (metadata.group as NSString).length, length: (metadata.group as NSString).length)
                        path.addAttribute(.foregroundColor, value: foreground, range: groupRange)
                    }
                    path.draw(with: CGRect(x: textX, y: subtitleY, width: textWidth - idWidth - 24, height: pathHeight), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
                    draw(metadata.identifier, rect: CGRect(x: width - margin - idWidth, y: subtitleY + 1, width: idWidth, height: pathHeight), font: identifierFont, color: secondary, alignment: .right)
                    if !report.subtitle.isEmpty {
                        draw(report.subtitle, rect: CGRect(x: textX, y: subtitleY + pathHeight + 6, width: textWidth, height: subtitleHeight - pathHeight - 6), font: metadataFont, color: secondary)
                    }
                } else {
                    draw(report.subtitle, rect: CGRect(x: textX, y: subtitleY, width: textWidth, height: subtitleHeight), font: font, color: secondary)
                }
                let noteRect = report.hasInlineDescription ? page.noteRect : CGRect(x: textX, y: subtitleY + subtitleHeight + 10, width: textWidth, height: textHeight(report.note, width: textWidth, font: font))
                draw(report.note, rect: noteRect, font: font, color: secondary)
            }

            if !page.descriptionRows.isEmpty {
                let section = ReportSection(title: NSLocalizedString("Report_Description", comment: ""), columns: [1], rows: report.descriptionRows)
                let rect = page.descriptionRect
                let headingHeight = report.hasInlineDescription ? 0 : sectionHeadingHeight(section, width: rect.width)
                if !report.hasInlineDescription {
                    draw(section.title, rect: CGRect(x: rect.minX + 10, y: rect.minY + 9, width: rect.width - 20, height: headingHeight - 18), font: headingFont, color: foreground)
                }
                var y = rect.minY + headingHeight
                let inset: CGFloat = report.hasInlineDescription ? 0 : 10
                for rowIndex in page.descriptionRows {
                    let row = report.descriptionRows[rowIndex]
                    let height = descriptionHeight(row, width: rect.width - 2 * inset)
                    descriptionText(row).draw(with: CGRect(x: rect.minX + inset, y: y + 6, width: rect.width - 2 * inset, height: height - 12),
                                              options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
                    y += height
                }
            }
            footerImage.draw(in: page.footerRect)

            for (image, rect) in panelImages {
                image.draw(in: rect)
            }

            for fragment in page.fragments {
                let section = report.sections[fragment.section]
                if section.industryActivity != nil {
                    BlueprintReportSectionRenderer.draw(section, in: fragment.rect)
                    continue
                }
                let isOffer = section.rows.first?.presentation == .offerHeader
                if isOffer {
                    UIColor(white: 0.115, alpha: 1).setFill()
                    UIBezierPath(roundedRect: fragment.rect, cornerRadius: 10).fill()
                }
                let headingHeight = sectionHeadingHeight(section, width: fragment.rect.width)
                panel.setFill()
                if !isOffer {
                    context.fill(CGRect(x: fragment.rect.minX, y: fragment.rect.minY, width: fragment.rect.width, height: headingHeight))
                }
                let headingInset: CGFloat = section.icon == nil ? 10 : 62
                let headingWidth = fragment.rect.width - headingInset - 10
                let titleHeight = textHeight(section.title, width: headingWidth, font: headingFont)
                if let icon = section.icon {
                    localIcon(icon).draw(in: CGRect(x: fragment.rect.minX + 10, y: fragment.rect.minY + 9, width: 40, height: 40))
                }
                draw(section.title, rect: CGRect(x: fragment.rect.minX + headingInset, y: fragment.rect.minY + 9, width: headingWidth, height: titleHeight), font: headingFont, color: section.accentColor ?? foreground)
                if !section.subtitle.isEmpty {
                    draw(section.subtitle, rect: CGRect(x: fragment.rect.minX + headingInset, y: fragment.rect.minY + 14 + titleHeight, width: headingWidth, height: headingHeight - titleHeight - 23), font: font, color: secondary)
                }
                var y = fragment.rect.minY + headingHeight
                for rowIndex in fragment.rows {
                    let row = section.rows[rowIndex]
                    let height = rowHeight(row, columns: section.columns, width: fragment.rect.width)
                    if row.presentation == .offerHeader {
                        offerCurrencyText(row.cells[2]).draw(with: CGRect(x: fragment.rect.minX + 12, y: y + 6, width: fragment.rect.width - 24, height: height - 12), options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)
                        y += height
                        continue
                    }
                    let rowFont = row.emphasized ? UIFont.systemFont(ofSize: 16, weight: .semibold) : font
                    var x = fragment.rect.minX
                    let layout = rowLayout(row, columns: section.columns)
                    for cell in layout.cells.indices {
                        let cellWidth = fragment.rect.width * layout.columns[cell]
                        let iconWidth: CGFloat = layout.icons[cell] != nil ? 30 : 0
                        if let icon = layout.icons[cell] {
                            localIcon(icon).draw(in: CGRect(x: x + 10, y: y + 6, width: 24, height: 24))
                        }
                        draw(layout.cells[cell], rect: CGRect(x: x + 10 + iconWidth, y: y + 6, width: cellWidth - 20 - iconWidth, height: height - 12), font: rowFont,
                             color: row.emphasized ? (section.accentColor ?? foreground) : (cell == 0 ? secondary : foreground), alignment: cell == 0 ? .left : .right)
                        x += cellWidth
                    }
                    panel.setFill()
                    context.fill(CGRect(x: fragment.rect.minX, y: y + height - 1, width: fragment.rect.width, height: 0.5))
                    y += height
                }
            }
        }
    }

    static func export(_ report: ImageReport) async throws -> ReportExportFile {
        try Task.checkCancellation()
        let page = try layout(report)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("EVE-Nexus-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            let url = directory.appendingPathComponent("EVE-Nexus.png")
            try autoreleasepool {
                guard let data = try image(report, page: page).pngData() else {
                    throw ExportError.imageEncoding
                }
                try data.write(to: url, options: .atomic)
            }
            try Task.checkCancellation()
            return ReportExportFile(directory: directory, url: url)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }
}

struct ReportExportButton: View {
    let title: String
    let makeReport: @MainActor () async throws -> ImageReport
    @State private var showingConfirmation = false
    @State private var showingSuccess = false
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var task: Task<Void, Never>?

    var body: some View {
        Button {
            showingConfirmation = true
        } label: {
            if isLoading {
                ProgressView().accessibilityLabel(NSLocalizedString("Report_Preparing", comment: ""))
            } else {
                Label(title, systemImage: "square.and.arrow.up")
            }
        }
        .disabled(isLoading)
        .accessibilityIdentifier("report.export")
        .alert(NSLocalizedString("Report_Confirm_Export", comment: ""), isPresented: $showingConfirmation) {
            Button(NSLocalizedString("Common_Cancel", comment: ""), role: .cancel) {}
            Button(NSLocalizedString("Common_Confirm", comment: "")) { exportImage() }
        }
        .alert(NSLocalizedString("Report_Saved", comment: ""), isPresented: $showingSuccess) {
            Button(NSLocalizedString("Common_OK", comment: "")) { showingSuccess = false }
        }
        .alert(NSLocalizedString("Report_Error", comment: ""), isPresented: Binding(get: { errorMessage != nil }, set: {
            if !$0 {
                errorMessage = nil
            }
        })) {
            Button(NSLocalizedString("Common_OK", comment: "")) { errorMessage = nil }
        } message: { Text(errorMessage ?? "") }
        .onDisappear { task?.cancel() }
    }

    private func exportImage() {
        guard !isLoading else { return }
        isLoading = true
        task = Task { @MainActor in
            defer { isLoading = false }
            do {
                let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
                guard status == .authorized || status == .limited else { throw ReportImageRenderer.ExportError.photoPermission }
                let report = try await makeReport()
                let file = try await ReportImageRenderer.export(report)
                defer { file.remove() }
                try Task.checkCancellation()
                try await PHPhotoLibrary.shared().performChanges {
                    PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: file.url)
                }
                showingSuccess = true
            } catch is CancellationError {
                // Leaving the source screen cancels export and removes partial files.
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

private extension ReportImageRenderer {
    static func itemHeroText(_ report: ImageReport) -> String {
        [report.itemMetadata?.path, report.itemMetadata?.identifier, report.subtitle.isEmpty ? nil : report.subtitle, report.note.isEmpty ? nil : report.note].compactMap { $0 }.joined(separator: "\n")
    }

    static func itemLayout(_ report: ImageReport) throws -> Layout {
        guard report.columnCount == 2 else { throw ExportError.invalidLayout }
        let fullWidth = report.canvasWidth - margin * 2
        let columnWidth = (fullWidth - gap) / 2
        var page = Layout()
        let topKinds: [CombatReportPanel.Kind] = [.slots, .defense, .offense]
        func addPanel(_ kind: CombatReportPanel.Kind, x: CGFloat, y: CGFloat, width: CGFloat) throws -> CGFloat {
            guard let combat = report.combat else { return y }
            let renderer = CombatReportRenderer.renderer(data: combat, kind: kind, width: width)
            var size = CGSize.zero
            renderer.render { measured, _ in size = measured }
            guard size.height.isFinite, size.height > 0 else { throw ExportError.invalidLayout }
            let rect = CGRect(x: x, y: y, width: width, height: size.height)
            page.panels.append((kind, rect))
            return rect.maxY
        }
        var y: CGFloat
        if report.usesRender {
            var panelY: CGFloat = 20
            if let combat = report.combat {
                for kind in topKinds where kind.isVisible(in: combat) {
                    panelY = try addPanel(kind, x: margin + columnWidth + gap, y: panelY, width: columnWidth) + 10
                }
            }
            let textWidth = columnWidth - 28
            let titleHeight = textHeight(report.title, width: textWidth, font: .systemFont(ofSize: 34, weight: .bold))
            let detailHeight = textHeight(itemHeroText(report), width: textWidth, font: identifierFont)
            y = max(390, panelY + 4, titleHeight + detailHeight + 180)
            page.imageRect = CGRect(x: margin, y: 0, width: columnWidth, height: y)
        } else {
            y = headerHeight(report)
            page.imageRect = CGRect(x: margin, y: margin, width: 88, height: 88)
            if let combat = report.combat {
                let visible = topKinds.filter { $0.isVisible(in: combat) }
                let panelWidth = (fullWidth - 16 * CGFloat(max(0, visible.count - 1))) / CGFloat(max(1, visible.count))
                var end = y
                for (index, kind) in visible.enumerated() {
                    end = try max(end, addPanel(kind, x: margin + CGFloat(index) * (panelWidth + 16), y: y, width: panelWidth))
                }
                y = end + 12
            }
        }
        page.contentTop = y
        if !report.descriptionRows.isEmpty {
            let section = ReportSection(title: NSLocalizedString("Report_Description", comment: ""), columns: [1], rows: report.descriptionRows)
            let height = sectionHeadingHeight(section, width: fullWidth) + report.descriptionRows.reduce(0) { $0 + descriptionHeight($1, width: fullWidth - 20) }
            page.descriptionRows = report.descriptionRows.indices
            page.descriptionRect = CGRect(x: margin, y: y, width: fullWidth, height: height)
            y += height + 12
        }
        if let combat = report.combat {
            let visible = CombatReportPanel.Kind.allCases.filter { !topKinds.contains($0) && $0.isVisible(in: combat) }
            let panelWidth = (fullWidth - 16 * CGFloat(max(0, visible.count - 1))) / CGFloat(max(1, visible.count))
            var end = y
            for (index, kind) in visible.enumerated() {
                end = try max(end, addPanel(kind, x: margin + CGFloat(index) * (panelWidth + 16), y: y, width: panelWidth))
            }
            y = end + 14
        }
        var offsets = [y, y]
        for (index, section) in report.sections.enumerated() where !section.rows.isEmpty || !section.subtitle.isEmpty {
            let column = offsets[0] <= offsets[1] ? 0 : 1
            let height = sectionHeadingHeight(section, width: columnWidth) + section.rows.reduce(0) { $0 + rowHeight($1, columns: section.columns, width: columnWidth) }
            let rect = CGRect(x: margin + CGFloat(column) * (columnWidth + gap), y: offsets[column], width: columnWidth, height: height)
            page.fragments.append(Fragment(section: index, rows: section.rows.indices, rect: rect))
            offsets[column] = rect.maxY + 12
        }
        page.height = max(offsets[0], offsets[1]) + margin
        guard page.height.isFinite else { throw ExportError.invalidLayout }
        try appendFooter(to: &page, width: report.canvasWidth)
        return page
    }

    static func drawItemHero(_ report: ImageReport, page: Layout, context: CGContext) {
        let frame = page.imageRect
        context.saveGState()
        context.clip(to: frame)
        let ratio = frame.width / max(1, report.image.size.width)
        let size = CGSize(width: frame.width, height: report.image.size.height * ratio)
        let imageRect = CGRect(x: frame.minX, y: frame.midY - size.height / 2, width: size.width, height: size.height)
        report.image.draw(in: imageRect)
        let background = UIColor(white: 0.075, alpha: 1)
        let colors = [background.cgColor, background.withAlphaComponent(0).cgColor, background.withAlphaComponent(0).cgColor, background.cgColor]
        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors as CFArray, locations: [0, 0.18, 0.65, 1]) {
            context.drawLinearGradient(gradient, start: CGPoint(x: frame.midX, y: imageRect.minY), end: CGPoint(x: frame.midX, y: imageRect.maxY), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        context.restoreGState()
        let textWidth = frame.width - 28
        let details = itemHeroText(report)
        let detailHeight = textHeight(details, width: textWidth, font: identifierFont)
        let titleFont = UIFont.systemFont(ofSize: 34, weight: .bold)
        let titleHeight = textHeight(report.title, width: textWidth, font: titleFont)
        let detailsY = frame.maxY - detailHeight - 18
        let shadow = NSShadow()
        shadow.shadowColor = UIColor.black
        shadow.shadowBlurRadius = 6
        (report.title as NSString).draw(with: CGRect(x: frame.minX + 14, y: detailsY - titleHeight - 10, width: textWidth, height: titleHeight), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: titleFont, .foregroundColor: UIColor.white, .shadow: shadow], context: nil)
        (details as NSString).draw(with: CGRect(x: frame.minX + 14, y: detailsY, width: textWidth, height: detailHeight), options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: identifierFont, .foregroundColor: UIColor(white: 0.72, alpha: 1), .shadow: shadow], context: nil)
    }
}
