import SwiftUI
import WidgetKit

// MARK: - 数据库语言数据模型

private struct DBLanguage: Identifiable {
    let code: String
    let name: String
    var id: String {
        code
    }
}

private let allDBLanguages: [DBLanguage] = [
    DBLanguage(code: "en", name: "English"),
    DBLanguage(code: "zh-Hans", name: "中文"),
    DBLanguage(code: "de", name: "Deutsch"),
    DBLanguage(code: "es", name: "Español"),
    DBLanguage(code: "fr", name: "Français"),
    DBLanguage(code: "ja", name: "日本語"),
    DBLanguage(code: "ko", name: "한국어"),
    DBLanguage(code: "ru", name: "Русский"),
]

struct LocalizationSettingsView: View {
    let appLanguages: [(code: String, name: String)] = [
        ("en", "English"),
        ("zh-Hans", "中文"),
        ("ru", "Русский (Beta)"),
    ]

    @AppStorage("selectedLanguage") private var selectedLanguage: String = "en"
    @AppStorage("selectedDatabaseLanguage") private var selectedDatabaseLanguage: String = "en"
    @ObservedObject var databaseManager: DatabaseManager
    @State private var switchingDatabaseLanguage: String? = nil

    @AppStorage(CurrencyUnitStyle.key, store: WidgetMarketWatchlist.defaults)
    private var currencyUnitStyle = CurrencyUnitStyle.defaultStyle
    @AppStorage(WidgetMarketTrendColors.key, store: WidgetMarketWatchlist.defaults)
    private var marketTrendColors = WidgetMarketTrendColors.defaultStyle
    @AppStorage("selectedTimeZone") private var selectedTimeZone = "local"

    private let rowInsets = EdgeInsets(top: 4, leading: 18, bottom: 4, trailing: 18)
    private let currencyFormatExample: Double = 150_000_000

    private var showsCurrencyFormatOptions: Bool {
        let locale = Locale(identifier: selectedLanguage)
        return CurrencyUnitStyle.localized.format(currencyFormatExample, locale: locale)
            != CurrencyUnitStyle.english.format(currencyFormatExample, locale: locale)
    }

    var body: some View {
        List {
            Section {
                ForEach(appLanguages, id: \.code) { language in
                    selectionRow(title: language.name, isSelected: selectedLanguage == language.code) {
                        guard selectedLanguage != language.code else { return }
                        applyLanguageChange(code: language.code)
                    }
                }
            } header: {
                Text("Main_Setting_App_Language")
            }
            .listRowInsets(rowInsets)

            Section {
                ForEach(0 ..< 3, id: \.self) { row in
                    HStack(spacing: 12) {
                        ForEach(0 ..< 3, id: \.self) { column in
                            let index = row * 3 + column
                            if index < allDBLanguages.count {
                                databaseLanguageCell(allDBLanguages[index])
                            } else {
                                Color.clear
                                    .frame(maxWidth: .infinity)
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                }
            } header: {
                Text("Main_Setting_SDE_Language")
            }
            .listRowInsets(EdgeInsets(top: 0, leading: 18, bottom: 0, trailing: 18))

            if showsCurrencyFormatOptions {
                Section {
                    ForEach(CurrencyUnitStyle.allCases, id: \.self) { style in
                        selectionRow(
                            title: style.settingsTitle,
                            subtitle: style.format(currencyFormatExample, locale: Locale(identifier: selectedLanguage)),
                            isSelected: currencyUnitStyle == style
                        ) {
                            guard currencyUnitStyle != style else { return }
                            currencyUnitStyle = style
                            reloadMarketWidget()
                        }
                    }
                } header: {
                    Text("Main_Setting_Currency_Format")
                }
                .listRowInsets(rowInsets)
            }

            Section {
                ForEach([WidgetMarketTrendColors.redUp, .greenUp], id: \.self) { style in
                    selectionRow(title: style.settingsTitle, isSelected: marketTrendColors == style) {
                        guard marketTrendColors != style else { return }
                        marketTrendColors = style
                        reloadMarketWidget()
                    }
                }
            } header: {
                Text(verbatim: NSLocalizedString(
                    "Widget_Market_Trend_Colors",
                    tableName: "Widgets",
                    bundle: Bundle.localizedBundle(),
                    comment: ""
                ))
            }
            .listRowInsets(rowInsets)

            Section {
                selectionRow(
                    title: NSLocalizedString("Main_Setting_TimeZone_Current", comment: ""),
                    subtitle: currentTimeZoneDescription,
                    isSelected: selectedTimeZone == "local"
                ) { selectedTimeZone = "local" }
                selectionRow(
                    title: NSLocalizedString("Main_Setting_TimeZone_EVE", comment: ""),
                    isSelected: selectedTimeZone == "utc"
                ) { selectedTimeZone = "utc" }
            } header: {
                Text("Main_Setting_TimeZone")
            } footer: {
                Text("Main_Setting_TimeZone_Footer")
            }
            .listRowInsets(rowInsets)
        }
        .listStyle(.insetGrouped)
        .navigationTitle(NSLocalizedString("Main_Setting_Localization", comment: ""))
        .navigationBarTitleDisplayMode(.inline)
    }

    private var currentTimeZoneDescription: String {
        let zone = TimeZone.autoupdatingCurrent
        let name = zone.localizedName(
            for: zone.isDaylightSavingTime(for: Date()) ? .daylightSaving : .standard,
            locale: Locale(identifier: selectedLanguage)
        ) ?? zone.identifier
        let seconds = zone.secondsFromGMT(for: Date())
        let offset = String(format: "UTC%@%02d:%02d", seconds >= 0 ? "+" : "−", abs(seconds) / 3600, abs(seconds) % 3600 / 60)
        return "\(name) · \(offset)"
    }

    private func reloadMarketWidget() {
        WidgetCenter.shared.reloadTimelines(ofKind: NexusWidgetKind.market.rawValue)
    }

    private func selectionRow(
        title: String, subtitle: String? = nil, isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).foregroundStyle(.primary)
                    if let subtitle {
                        Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                selectionIndicator(isSelected)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func selectionIndicator(_ isSelected: Bool) -> some View {
        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
            .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
            .accessibilityHidden(true)
    }

    private func databaseLanguageCell(_ language: DBLanguage) -> some View {
        let isSelected = selectedDatabaseLanguage == language.code
        return Button {
            guard !isSelected, switchingDatabaseLanguage == nil else { return }
            applyDatabaseLanguageChange(code: language.code)
        } label: {
            HStack(spacing: 6) {
                Text(language.name)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if switchingDatabaseLanguage == language.code {
                    ProgressView().controlSize(.small)
                } else {
                    selectionIndicator(isSelected)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(switchingDatabaseLanguage != nil)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func applyLanguageChange(code: String) {
        selectedLanguage = code
        WidgetMarketWatchlist.defaults?.set(code, forKey: WidgetLocalization.languageKey)
        WidgetCenter.shared.reloadAllTimelines()
        WidgetShortcutAppDelegate.updateShortcut(in: .shared)
        UserDefaults.standard.set([code], forKey: "AppleLanguages")
        UserDefaults.standard.synchronize()

        if let languageBundlePath = Bundle.main.path(forResource: code, ofType: "lproj"),
           Bundle(path: languageBundlePath) != nil
        {
            Bundle.setLanguage(code)
        }

        databaseManager.clearCache()
        databaseManager.loadDatabase()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            NotificationCenter.default.post(
                name: NSNotification.Name("LanguageChanged"), object: nil
            )
        }
    }

    private func applyDatabaseLanguageChange(code: String) {
        switchingDatabaseLanguage = code
        Task { @MainActor in
            await Task.yield() // 先让对勾位显示加载指示器

            selectedDatabaseLanguage = code
            databaseManager.clearCache()
            databaseManager.loadDatabase()
            await WidgetRefreshService.shared.relocalize()
            switchingDatabaseLanguage = nil

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                NotificationCenter.default.post(
                    name: NSNotification.Name("DatabaseLanguageChanged"), object: nil
                )
            }
        }
    }
}

// MARK: - Bundle 扩展

extension Bundle {
    private static var bundle: Bundle?

    static func setLanguage(_ language: String) {
        defer {
            object_setClass(Bundle.main, AnyLanguageBundle.self)
        }

        guard let path = Bundle.main.path(forResource: language, ofType: "lproj") else {
            bundle = nil
            return
        }

        bundle = Bundle(path: path)
    }

    static func localizedBundle() -> Bundle! {
        return bundle ?? Bundle.main
    }
}

@objc final class AnyLanguageBundle: Bundle, @unchecked Sendable {
    private static let fallbackLanguage = "en"

    override func localizedString(forKey key: String, value: String?, table tableName: String?)
        -> String
    {
        guard let bundle = Bundle.localizedBundle() else {
            return super.localizedString(forKey: key, value: value, table: tableName)
        }

        let fallbackValue = value ?? ""
        let result = bundle.localizedString(forKey: key, value: fallbackValue, table: tableName)
        // NSLocalizedString 默认 value 为空串，未找到时返回 ""；部分调用可能传 key。两种都视为未找到，回退英文
        let notFound = result.isEmpty || result == key
        if notFound, let enPath = Bundle.main.path(forResource: Self.fallbackLanguage, ofType: "lproj"),
           let enBundle = Bundle(path: enPath)
        {
            let enResult = enBundle.localizedString(forKey: key, value: key, table: tableName)
            if enResult != key {
                return enResult
            }
        }
        // 都未找到时：有 value 用 value，否则用 key，避免显示空
        return result.isEmpty ? (fallbackValue.isEmpty ? key : fallbackValue) : result
    }
}

private extension CurrencyUnitStyle {
    var settingsTitle: String {
        switch self {
        case .localized: NSLocalizedString("Main_Setting_Currency_Units_Localized", comment: "")
        case .english: NSLocalizedString("Main_Setting_Currency_Units_English", comment: "")
        }
    }
}

private extension WidgetMarketTrendColors {
    var settingsTitle: String {
        switch self {
        case .redUp:
            NSLocalizedString(
                "Widget_Market_Red_Up", tableName: "Widgets",
                bundle: Bundle.localizedBundle(), comment: ""
            )
        case .greenUp:
            NSLocalizedString(
                "Widget_Market_Green_Up", tableName: "Widgets",
                bundle: Bundle.localizedBundle(), comment: ""
            )
        }
    }
}
