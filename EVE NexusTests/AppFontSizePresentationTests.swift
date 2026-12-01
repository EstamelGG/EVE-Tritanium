import SwiftUI
import UIKit
import XCTest
@testable import EVE_Nexus

@MainActor
final class AppFontSizePresentationTests: XCTestCase {
    func testFontSizeReachesNavigationListInsideSheet() async throws {
        try await verifyPresentation(.sheet)
    }

    func testFontSizeReachesItemSheet() async throws {
        try await verifyPresentation(.itemSheet)
    }

    func testFontSizeReachesFullScreenCover() async throws {
        try await verifyPresentation(.fullScreenCover)
    }

    func testPresentationPreservesSystemAccessibilitySize() async throws {
        try await verifyPresentation(.sheet, systemSize: .accessibility1)
    }

    private func verifyPresentation(
        _ presentation: FontSizePresentationKind, systemSize: DynamicTypeSize = .large
    ) async throws {
        let suiteName = "AppFontSizePresentationTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindow = scene.windows.first { $0.isKeyWindow }
        var heights: [AppFontSize: CGFloat] = [:]
        var rowWidths: [AppFontSize: CGFloat] = [:]
        var fixedHeights: [AppFontSize: CGFloat] = [:]

        for selection in AppFontSize.allCases {
            defaults.set(selection.rawValue, forKey: "selectedFontSize")
            let probe = FontSizePresentationProbe()
            let host = UIHostingController(rootView:
                FontSizePresentationHost(probe: probe, presentation: presentation)
                    .modifier(AppFontSizeModifier())
                    .environment(\.dynamicTypeSize, systemSize)
                    .defaultAppStorage(defaults)
            )
            let window = UIWindow(windowScene: scene)
            window.frame = scene.coordinateSpace.bounds
            window.rootViewController = host
            window.makeKeyAndVisible()
            defer {
                window.isHidden = true
                window.rootViewController = nil
                previousWindow?.makeKeyAndVisible()
            }

            for _ in 0..<80 {
                if probe.sheetSize != nil, probe.sheetHeight > 0,
                   probe.itemWidth > 0, probe.fixedHeight > 0 { break }
                try await Task.sleep(for: .milliseconds(50))
            }
            let expected = selection.adjustedSize(for: systemSize)
            XCTAssertEqual(probe.rootSize, expected, "Root: \(selection)")
            XCTAssertEqual(probe.sheetSize, expected, "Presentation: \(selection)")
            XCTAssertGreaterThan(probe.sheetHeight, 0)
            XCTAssertGreaterThan(probe.fixedHeight, 0)
            heights[selection] = probe.sheetHeight
            rowWidths[selection] = probe.itemWidth
            fixedHeights[selection] = probe.fixedHeight
            print("Font size \(presentation)/\(selection): baseline=\(systemSize), presented=\(String(describing: probe.sheetSize)), textHeight=\(probe.sheetHeight), fixedHeight=\(probe.fixedHeight)")
            host.dismiss(animated: false)
            try await Task.sleep(for: .milliseconds(100))
        }
        XCTAssertLessThan(try XCTUnwrap(heights[.smaller]), try XCTUnwrap(heights[.normal]))
        XCTAssertLessThan(try XCTUnwrap(heights[.normal]), try XCTUnwrap(heights[.larger]))
        XCTAssertLessThan(try XCTUnwrap(rowWidths[.smaller]), try XCTUnwrap(rowWidths[.normal]))
        XCTAssertLessThan(try XCTUnwrap(rowWidths[.normal]), try XCTUnwrap(rowWidths[.larger]))
        XCTAssertEqual(try XCTUnwrap(fixedHeights[.smaller]), try XCTUnwrap(fixedHeights[.normal]))
        XCTAssertEqual(try XCTUnwrap(fixedHeights[.normal]), try XCTUnwrap(fixedHeights[.larger]))
    }
}

private enum FontSizePresentationKind {
    case sheet, itemSheet, fullScreenCover
}

@MainActor
private final class FontSizePresentationProbe {
    var rootSize: DynamicTypeSize?
    var sheetSize: DynamicTypeSize?
    var sheetHeight: CGFloat = 0
    var itemWidth: CGFloat = 0
    var fixedHeight: CGFloat = 0
}

private struct FontSizePresentationHost: View {
    private struct PresentedItem: Identifiable { let id = 1 }

    let probe: FontSizePresentationProbe
    let presentation: FontSizePresentationKind
    @State private var isSheetPresented = false
    @State private var isCoverPresented = false
    @State private var item: PresentedItem?

    var body: some View {
        NavigationStack {
            FontSizeProbeText(isSheet: false, probe: probe)
                .task {
                    switch presentation {
                    case .sheet: isSheetPresented = true
                    case .itemSheet: item = PresentedItem()
                    case .fullScreenCover: isCoverPresented = true
                    }
                }
                .appSheet(isPresented: $isSheetPresented) { presentedContent }
                .appSheet(item: $item) { _ in presentedContent }
                .appFullScreenCover(isPresented: $isCoverPresented) { presentedContent }
        }
    }

    private var presentedContent: some View {
        NavigationStack {
            List {
                Button {} label: {
                    FontSizeProbeText(isSheet: true, probe: probe)
                }
                .buttonStyle(.plain)
                DatabaseListItemView(
                    item: DatabaseListItem(
                        id: 44992, name: "Market item name", enName: nil,
                        iconFileName: "", published: true
                    ),
                    showDetails: true
                )
                .fixedSize()
                .onGeometryChange(for: CGFloat.self) { $0.size.width } action: {
                    probe.itemWidth = $0
                }
                Text("Fixed chart label")
                    .font(.system(size: 12))
                    .fixedSize()
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                        probe.fixedHeight = $0
                    }
            }
            // Reused selectors may also apply the preference inside the presentation.
            .modifier(AppFontSizeModifier())
        }
    }
}

private struct FontSizeProbeText: View {
    @Environment(\.dynamicTypeSize) private var size
    let isSheet: Bool
    let probe: FontSizePresentationProbe

    var body: some View {
        Text("Market item name")
            .font(.body)
            .fixedSize()
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                if isSheet {
                    probe.sheetSize = size
                    probe.sheetHeight = height
                } else {
                    probe.rootSize = size
                }
            }
    }
}
