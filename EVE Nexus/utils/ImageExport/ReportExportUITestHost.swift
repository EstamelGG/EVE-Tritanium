#if DEBUG
    import SwiftUI

    struct ReportExportUITestHost: View {
        var body: some View {
            NavigationStack {
                List {
                    Text("Image export test fixture")
                    ReportExportButton(title: "Export test fixture") {
                        ImageReport(title: "Image export test fixture", subtitle: "UI interaction checks", note: "Synthetic test data", image: UIImage(named: "lpstore") ?? UIImage(), sections: [
                            ReportSection(title: "Test attributes", rows: (0 ..< 80).map {
                                ReportRow(cells: ["Test attribute \($0)", "\($0)"])
                            }),
                        ])
                    }
                }
            }
        }
    }
#endif
