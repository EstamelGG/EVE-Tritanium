import Foundation
import WidgetKit

struct NexusWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot?
    var marketTrendColors = WidgetMarketTrendColors.defaultStyle
    var isPlaceholder = false

    // WidgetKit can request a placeholder outside the gallery, including
    // when private content is hidden. Never put sample or account data here.
    static func placeholder(at date: Date) -> Self {
        Self(date: date, snapshot: nil, isPlaceholder: true)
    }
}
