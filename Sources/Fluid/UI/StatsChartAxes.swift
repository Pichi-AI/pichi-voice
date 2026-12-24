import Charts
import SwiftUI

/// The axes every statistics chart shares, in the interface language and the theme's line and text colours.
enum StatsChartAxes {
    /// Three dates along the bottom.
    @AxisContentBuilder
    static func dates(theme: AppTheme, locale: Locale) -> some AxisContent {
        AxisMarks(values: .automatic(desiredCount: 3)) { _ in
            AxisValueLabel(format: .dateTime.month(.abbreviated).day().locale(locale))
                .foregroundStyle(theme.look.secondaryText)
        }
    }

    /// Three values up the leading side, each with its grid line.
    @AxisContentBuilder
    static func values(theme: AppTheme) -> some AxisContent {
        AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { _ in
            AxisGridLine().foregroundStyle(theme.look.divider)
            AxisTick().foregroundStyle(theme.look.divider)
            AxisValueLabel().foregroundStyle(theme.look.secondaryText)
        }
    }
}
