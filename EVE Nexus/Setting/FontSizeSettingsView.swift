import SwiftUI

struct FontSizeSettingsView: View {
    @ObservedObject var databaseManager: DatabaseManager
    @AppStorage("selectedFontSize") private var selectedFontSize: AppFontSize = .normal
    @State private var itemDetails: ItemDetails?
    @State private var isLoading = true
    @State private var sliderValue = 1.0
    @State private var isEditing = false

    private var pendingFontSize: AppFontSize {
        let index = min(max(Int(sliderValue.rounded()), 0), AppFontSize.allCases.count - 1)
        return AppFontSize.allCases[index]
    }

    var body: some View {
        List {
            Section {
                VStack(spacing: 12) {
                    Slider(value: $sliderValue, in: 0 ... 2, step: 1) {
                        Text("Main_Setting_FontSize")
                    } onEditingChanged: { editing in
                        isEditing = editing
                        if !editing {
                            selectedFontSize = pendingFontSize
                        }
                    }
                    .accessibilityValue(pendingFontSize.title)
                    .accessibilityAdjustableAction { direction in
                        switch direction {
                        case .increment: sliderValue = min(sliderValue + 1, 2)
                        case .decrement: sliderValue = max(sliderValue - 1, 0)
                        @unknown default: return
                        }
                        selectedFontSize = pendingFontSize
                    }

                    HStack(alignment: .firstTextBaseline) {
                        ForEach(AppFontSize.allCases) { size in
                            Text(size.title)
                                .font(.subheadline)
                                .fontWeight(size == pendingFontSize ? .semibold : .regular)
                                .foregroundStyle(size == pendingFontSize ? .primary : .secondary)
                                .frame(maxWidth: .infinity, alignment: labelAlignment(for: size))
                        }
                    }
                }
                .padding(.vertical, 8)
            }

            if let itemDetails {
                ItemBasicInfoView(
                    itemDetails: itemDetails,
                    databaseManager: databaseManager,
                    modifiedAttributes: nil,
                    showsRelatedActions: false
                )
            } else if isLoading {
                Section {
                    ProgressView("Misc_Loading")
                }
            } else {
                Section {
                    Text("Main_Setting_FontSize_PreviewUnavailable")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Main_Setting_FontSize")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            sliderValue = Double(AppFontSize.allCases.firstIndex(of: selectedFontSize) ?? 1)
        }
        .onChange(of: selectedFontSize) { _, size in
            if !isEditing {
                sliderValue = Double(AppFontSize.allCases.firstIndex(of: size) ?? 1)
            }
        }
        .task {
            itemDetails = databaseManager.getItemDetails(for: 44992)
            isLoading = false
        }
    }

    private func labelAlignment(for size: AppFontSize) -> Alignment {
        switch size {
        case .smaller: .leading
        case .normal: .center
        case .larger: .trailing
        }
    }
}
