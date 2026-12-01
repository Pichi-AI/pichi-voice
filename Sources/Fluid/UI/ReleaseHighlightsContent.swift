import Foundation

/// Edit this definition for each release. The renderer and acknowledgement logic stay unchanged.
struct ReleaseHighlightsContent {
    enum Destination { case meetings, dashboard, aiProviders, voiceEngine }
    enum Preview { case meeting, dashboard, ripple, splash, speech }

    struct Feature: Identifiable {
        let id: String
        let preview: Preview
        let eyebrow: String
        let title: String
        let detail: String
        let action: String
        let destination: Destination
    }

    let release: String
    let title: String
    let subtitle: String
    var officialSiteNotice: String? = nil
    let features: [Feature]

    static func current(hasPrivateAI _: Bool) -> Self {
        Self(
            release: "0.4.0",
            title: "On-device Russian dictation",
            subtitle: "GigaAM uses one Core ML package for live dictation and pronunciation matching.",
            features: [
                Feature(
                    id: "gigaam-coreml", preview: .speech, eyebrow: "ON-DEVICE DICTATION",
                    title: "One speech model package",
                    detail: "GigaAM uses the same weights for live previews, final word timings and pronunciation examples.",
                    action: "Open Voice Engine", destination: .voiceEngine
                ),
            ]
        )
    }
}
