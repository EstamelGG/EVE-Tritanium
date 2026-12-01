import SwiftUI

enum AppFontSize: String, CaseIterable, Identifiable {
    case smaller
    case normal
    case larger

    var id: String {
        rawValue
    }

    var title: String {
        switch self {
        case .smaller: NSLocalizedString("Main_Setting_FontSize_Smaller", comment: "")
        case .normal: NSLocalizedString("Main_Setting_FontSize_Normal", comment: "")
        case .larger: NSLocalizedString("Main_Setting_FontSize_Larger", comment: "")
        }
    }

    func adjustedSize(for systemSize: DynamicTypeSize) -> DynamicTypeSize {
        let sizes = DynamicTypeSize.allCases.sorted()
        guard let index = sizes.firstIndex(of: systemSize) else { return systemSize }
        let offset: Int
        switch self {
        case .smaller: offset = -1
        case .normal: offset = 0
        case .larger: offset = 1
        }
        return sizes[min(max(index + offset, 0), sizes.count - 1)]
    }
}

private struct AppSystemDynamicTypeSizeKey: EnvironmentKey {
    static let defaultValue: DynamicTypeSize? = nil
}

private extension EnvironmentValues {
    var appSystemDynamicTypeSize: DynamicTypeSize? {
        get { self[AppSystemDynamicTypeSizeKey.self] }
        set { self[AppSystemDynamicTypeSizeKey.self] = newValue }
    }
}

struct AppFontSizeModifier: ViewModifier {
    @AppStorage("selectedFontSize") private var selectedFontSize: AppFontSize = .normal
    @Environment(\.dynamicTypeSize) private var systemSize
    @Environment(\.appSystemDynamicTypeSize) private var inheritedSystemSize

    func body(content: Content) -> some View {
        // Sheets reset Dynamic Type; keep the system baseline when reapplying the preference.
        let baseline = inheritedSystemSize ?? systemSize
        content
            .dynamicTypeSize(selectedFontSize.adjustedSize(for: baseline))
            .environment(\.appSystemDynamicTypeSize, baseline)
    }
}

private struct ScaledSystemFontModifier: ViewModifier {
    @ScaledMetric private var size: CGFloat
    let weight: Font.Weight

    init(size: CGFloat, relativeTo textStyle: Font.TextStyle, weight: Font.Weight) {
        _size = ScaledMetric(wrappedValue: size, relativeTo: textStyle)
        self.weight = weight
    }

    func body(content: Content) -> some View {
        content.font(.system(size: size, weight: weight))
    }
}

extension View {
    /// Preserve custom baseline sizes while following the app's Dynamic Type environment.
    func scaledSystemFont(
        size: CGFloat, relativeTo textStyle: Font.TextStyle, weight: Font.Weight = .regular
    ) -> some View {
        modifier(ScaledSystemFontModifier(size: size, relativeTo: textStyle, weight: weight))
    }
}
