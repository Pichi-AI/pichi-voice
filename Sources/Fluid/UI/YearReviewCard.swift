import SwiftUI
import UniformTypeIdentifiers

struct ReviewTotals {
    let metrics: [(String, String)]

    init(review: YearReview, typingWPM: Int) {
        let minutes = StatsSnapshot.savedMinutes(words: review.words, typingWPM: typingWPM)
        // Pichi: the number stands apart from its unit, and the unit still needs the right plural form.
        self.metrics = [
            (AppLocalization.format("stats.dictations.unit", review.count), YearReview.number(review.count)),
            (AppLocalization.format("stats.activeDays.unit", review.days), YearReview.number(review.days)),
        ] + (minutes > 0 ? [(AppLocalization.text("est. time saved"), StatsSnapshot.formatMinutes(minutes))] : [])
    }
}

enum ReviewExportFormat: String, CaseIterable {
    case landscape = "X post"
    case story = "Story"

    /// Pichi: the raw value stays the parent's, people see the interface language.
    var title: String {
        switch self {
        case .landscape: AppLocalization.text("X post")
        case .story: AppLocalization.text("Story")
        }
    }

    var size: CGSize {
        self == .story ? CGSize(width: 540, height: 960) : CGSize(width: 800, height: 450)
    }
}

/// One slide and everything needed to draw it. An export keeps its copy, so changing format keeps the same highlight.
struct ReviewSlide: Identifiable {
    let scene: ReviewScene
    let review: YearReview
    let typingWPM: Int
    let weekdays: Bool

    var id: ReviewScene.Kind {
        self.scene.id
    }

    var disclosure: String? {
        if !self.scene.bars.isEmpty { return AppLocalization.text("This image includes the app names and icons shown above.") }
        // The finale's characters appear only when their slide did, so they give a little away.
        let hints = self.scene.cast.compactMap { character -> String? in
            switch character {
            case .meetings: AppLocalization.text("your meetings")
            case .peak: AppLocalization.text("your busiest time of day")
            case .cleanup: AppLocalization.text("your AI cleanup")
            default: nil
            }
        }
        return hints.isEmpty ? nil : AppLocalization.format(
            "The characters in this image hint at %@.", hints.formatted(.list(type: .and).locale(AppLocalization.locale))
        )
    }

    var imageDescription: String {
        [self.scene.label, self.scene.title, self.scene.detail, self.scene.caption].joined(separator: ". ")
    }

    @MainActor func rendered(format: ReviewExportFormat) async -> NSBitmapImageRep? {
        for app in self.scene.bars {
            await HistoryAppIcon.preload(appName: app.name)
        }
        guard !Task.isCancelled else { return nil }
        let renderer = ImageRenderer(content: ReviewSlideCard(slide: self, format: format).environment(\.locale, AppLocalization.locale))
        renderer.scale = 2
        return renderer.cgImage.map { NSBitmapImageRep(cgImage: $0) }
    }
}

private struct ReviewSlideCard: View {
    let slide: ReviewSlide
    let format: ReviewExportFormat

    var body: some View {
        let portrait = self.format == .story
        let period = self.slide.review.period
        let finale = self.slide.scene.id == .finale
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                FluidVoiceBrandIcon(size: 44)
                Text(AppBrand.appName).font(.fluidSystem(size: 21, weight: .semibold))
                Spacer()
                // The finale already says the year next to its word count.
                if !finale {
                    Text(String(period.year)).font(.fluidSystem(size: 21, weight: .medium))
                        .foregroundStyle(Color(white: 0.7))
                }
            }
            .padding(.leading, -4)
            Spacer()
            if !finale {
                Text(self.slide.scene.label)
                    .font(.fluidSystem(size: portrait ? 22 : 17, weight: .medium))
                    .foregroundStyle(Color(white: 0.7))
                    .frame(maxWidth: .infinity, alignment: portrait ? .center : .leading)
                    .padding(.bottom, portrait ? 20 : 12)
            }
            ReviewSceneBody(
                slide: self.slide,
                motion: ReviewMotion(time: ReviewPlayback.duration),
                portrait: portrait
            )
            .frame(height: portrait ? nil : 268)
            Spacer()
            if period.now < period.end {
                Text(period.scope).font(.fluidSystem(size: portrait ? 18 : 14))
                    .foregroundStyle(Color(white: 0.7))
                    .frame(maxWidth: .infinity, alignment: portrait ? .center : .trailing)
            }
        }
        .padding(.horizontal, portrait ? 38 : 40)
        .padding(.top, portrait ? 80 : 24)
        .padding(.bottom, portrait ? 100 : 24)
        .frame(width: self.format.size.width, height: self.format.size.height)
        .foregroundStyle(.white)
        .background(Color(white: 0.025))
        .clipped()
        .appTheme(.dark)
        .environment(\.colorScheme, .dark)
        .environment(\.layoutDirection, .leftToRight)
    }
}

struct YearReviewShareSheet: View {
    let slide: ReviewSlide
    @Environment(\.dismiss) private var dismiss
    @Environment(\.theme) private var theme
    @State private var format = ReviewExportFormat.landscape
    @State private var bitmap: NSBitmapImageRep?
    @State private var loading = true
    @State private var copied = false
    @State private var error: String?

    var body: some View {
        VStack(spacing: 16) {
            HStack {
                Picker("Format", selection: self.$format) {
                    ForEach(ReviewExportFormat.allCases, id: \.self) { format in
                        Text(format.title).tag(format)
                    }
                }.labelsHidden().pickerStyle(.segmented).frame(width: 170)
                Spacer()
                Button("Done") { self.dismiss() }.fluidAction().keyboardShortcut(.cancelAction)
            }
            if self.loading {
                ProgressView("Preparing image…").frame(height: 360)
            } else if let bitmap, let cgImage = bitmap.cgImage {
                let image = Image(decorative: cgImage, scale: 2)
                image.resizable().scaledToFit().frame(height: 300)
                    .accessibilityLabel(self.slide.imageDescription)
                if let disclosure = self.slide.disclosure {
                    Text(disclosure).fluidText(.label)
                }
                HStack {
                    ShareLink(item: image, preview: SharePreview(self.slide.scene.label, image: image)) {
                        Text("Share")
                    }.fluidAction(.primary)
                    Button(self.copied ? AppLocalization.text("Copied") : AppLocalization.text("Copy image")) {
                        guard let data = bitmap.representation(using: .png, properties: [:]) else { return }
                        NSPasteboard.general.clearContents()
                        self.copied = NSPasteboard.general.setData(data, forType: .png)
                    }.fluidAction()
                    Button("Save PNG…") { self.save(bitmap) }.fluidAction()
                }
            } else {
                Text("Couldn’t prepare the image.")
            }
            if let error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .fluidText(.label).foregroundStyle(self.theme.look.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(24)
        .frame(width: 650)
        .background(self.theme.look.sheet)
        .task(id: self.format) {
            self.copied = false
            self.error = nil
            self.loading = true
            let bitmap = await self.slide.rendered(format: self.format)
            guard !Task.isCancelled else { return }
            self.bitmap = bitmap
            self.loading = false
        }
    }

    private func save(_ bitmap: NSBitmapImageRep) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.nameFieldStringValue = "\(AppBrand.filenamePrefix) \(self.slide.review.period.year) - \(self.slide.scene.label) - \(self.format.title).png"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            guard let png = bitmap.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
            try png.write(to: url, options: .atomic)
        } catch {
            self.error = error.localizedDescription
        }
    }
}
