import SwiftUI

struct StatsTodayHero: View {
    let words: Int
    let sessions: Int
    let savedMinutes: Double
    let streak: Int
    let activity: [(date: Date, words: Int)]
    @Environment(\.theme) private var theme
    @Environment(\.locale) private var interfaceLocale

    private var milestone: StatsDailyMilestone {
        StatsDailyMilestone(words: self.words)
    }

    private var nextTarget: Int? {
        self.milestone.nextTarget
    }

    private var progress: Double {
        self.milestone.progress
    }

    private var savedTime: String {
        AppLocalization.formattedTimeSaved(minutes: self.savedMinutes)
    }

    var body: some View {
        let spacing = self.theme.metrics.spacing
        FluidSurfaceCard(padding: spacing.xxl) {
            VStack(alignment: .leading, spacing: spacing.xl) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: 40) {
                        self.headline.frame(minWidth: 300, maxWidth: .infinity, alignment: .leading)
                        self.momentum.frame(width: 240)
                    }
                    VStack(alignment: .leading, spacing: spacing.xl) {
                        self.headline
                        self.momentum
                    }
                }
                FluidHairline()
                self.nextStep
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .fluidLeadGlow()
    }

    private var headline: some View {
        let look = self.theme.look
        return VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
            if self.words > 0, self.savedMinutes > 0 {
                Text(self.savedTime)
                    .fluidText(.pageTitle)
                    .foregroundStyle(look.text)
                    .fluidMonospacedDigit()
                Text("back in your day.")
                    .fluidText(.subtitle)
                    .foregroundStyle(look.secondaryText)
            } else {
                Text(AppLocalization.text(self.words == 0 ? "Great ideas\nstart with a word." : "Look at you go."))
                    .fluidText(.pageTitle)
                    .foregroundStyle(look.text)
                    .fixedSize(horizontal: false, vertical: true)
                Text(self.words == 0 ? AppLocalization.text("Make a little space for your next big thought.") : AppLocalization.format("%@ words captured, without the typing.", self.words.formatted()))
                    .fluidText(.subtitle)
                    .foregroundStyle(look.secondaryText)
            }
        }
    }

    private var momentum: some View {
        let look = self.theme.look
        return VStack(alignment: .leading, spacing: self.theme.metrics.spacing.md) {
            HStack(alignment: .firstTextBaseline, spacing: self.theme.metrics.spacing.xs + 2) {
                Text("\(self.streak)")
                    .fluidText(.detailTitle)
                    .foregroundStyle(look.text)
                    .fluidMonospacedDigit()
                Text(AppLocalization.formattedStreakUnit(days: self.streak))
                    .fluidText(.body)
                    .foregroundStyle(look.secondaryText)
            }
            Text(AppLocalization.text(self.streak == 0 ? "Your next streak starts with today." : "One day at a time. Look how far you've come."))
                .fluidText(.label)
                .foregroundStyle(look.tertiaryText)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: self.theme.metrics.spacing.sm) {
                ForEach(Array(self.activity.enumerated()), id: \.element.date) { index, day in
                    StatsStreakDay(
                        date: day.date,
                        words: day.words,
                        ink: look.data,
                        tooltipAlignment: index < 2 ? .topLeading : (index > 4 ? .topTrailing : .top)
                    )
                }
            }
        }
    }

    private var nextStep: some View {
        let look = self.theme.look
        return VStack(alignment: .leading, spacing: self.theme.metrics.spacing.md) {
            Text(self.nextTarget.map { AppLocalization.format("You're %@ words from your next win.", ($0 - self.words).formatted()) } ?? AppLocalization.text("Look how far your voice has taken you today."))
                .fluidText(.detailTitle)
                .foregroundStyle(look.text)
                .fixedSize(horizontal: false, vertical: true)
            HStack(alignment: .firstTextBaseline) {
                Text(self.nextTarget.map { AppLocalization.format("%@ spoken. Let's make it %@.", self.words.formatted(), $0.formatted()) } ?? AppLocalization.format("%@ words spoken. Keep your ideas coming.", self.words.formatted()))
                    .fluidText(.body)
                    .foregroundStyle(look.secondaryText)
                Spacer(minLength: self.theme.metrics.spacing.md)
                Text("\(Int(self.progress * 100))%")
                    .fluidText(.value)
                    .foregroundStyle(look.text)
                    .fluidMonospacedDigit()
            }
            FluidProgressBar(fraction: self.progress)
                .accessibilityLabel(AppLocalization.text("Today's word milestone"))
                .accessibilityValue(AppLocalization.format("%lld percent", Int(self.progress * 100)))
            Text("\(self.sessions.formatted()) dictations")
                .fluidText(.label)
                .foregroundStyle(look.tertiaryText)
        }
    }
}

/// Hover changes only an overlay in this cell, never the streak caption or page layout.
private struct StatsStreakDay: View {
    let date: Date
    let words: Int
    /// This day's color along the week.
    let ink: Color
    let tooltipAlignment: Alignment
    @Environment(\.theme) private var theme
    @Environment(\.locale) private var interfaceLocale
    @State private var isHovered = false

    var body: some View {
        let look = self.theme.look
        VStack(spacing: self.theme.metrics.spacing.xs + 2) {
            // A filled circle marks a day you dictated; an empty one a quiet day.
            Circle()
                .fill(self.words > 0 ? self.ink : look.quietFill)
                .frame(width: 12, height: 12)
                .frame(width: 24, height: 24)
            Text(self.date.formatted(.dateTime.weekday(.narrow).locale(self.interfaceLocale)))
                .fluidText(.label)
                .foregroundStyle(look.tertiaryText)
        }
        .contentShape(Rectangle())
        .overlay(alignment: self.tooltipAlignment) {
            if self.isHovered {
                StatsTooltip(title: self.date.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().locale(self.interfaceLocale)), value: AppLocalization.format("%@ words", self.words.formatted()))
                    .offset(y: -60)
            }
        }
        .zIndex(self.isHovered ? 1 : 0)
        .onHover { self.isHovered = $0 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(AppLocalization.format("%@, %lld words", self.date.formatted(Date.FormatStyle(date: .complete, time: .omitted).locale(self.interfaceLocale)), self.words))
    }
}

/// The small label that follows the pointer over a chart square or day: what it is, then its value.
struct StatsTooltip: View {
    @Environment(\.theme) private var theme
    let title: String
    let value: String

    var body: some View {
        let look = self.theme.look
        let shape = RoundedRectangle(cornerRadius: self.theme.metrics.corners.sm, style: .continuous)
        VStack(alignment: .leading, spacing: self.theme.metrics.spacing.xs) {
            Text(self.title)
                .fluidText(.label)
                .foregroundStyle(look.secondaryText)
            Text(self.value)
                .fluidText(.rowTitle)
                .foregroundStyle(look.text)
        }
        .padding(self.theme.metrics.spacing.sm + 2)
        .background(look.sheet, in: shape)
        .overlay(shape.strokeBorder(look.edge))
        .fixedSize()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
