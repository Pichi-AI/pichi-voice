import SwiftUI
#if os(iOS)
import UIKit
private typealias InlineCaptionFont = UIFont
private typealias InlineCaptionColor = UIColor
private typealias InlineCaptionImage = UIImage
private typealias InlineCaptionNativeView = UIView
#else
import AppKit
private typealias InlineCaptionFont = NSFont
private typealias InlineCaptionColor = NSColor
private typealias InlineCaptionImage = NSImage
private typealias InlineCaptionNativeView = NSView
#endif

/// Only the active paragraph needs native attachments: TextKit wraps each existing waveform
/// like a word immediately after its text. Attachment characters stay inside this view.
struct MeetingInlineCaptionText: View {
    let rows: [MeetingLiveBubbleComposer.Row]
    let pending: MeetingPendingSpeechSnapshot
    var documentStyle = true

    @Environment(\.theme) private var theme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .body) private var wordHeight: CGFloat = 18
    @ScaledMetric(relativeTo: .body) private var wordWidth: CGFloat = 56

    var body: some View {
        InlineCaptionNativeText(configuration: InlineCaptionConfiguration(
            rows: self.rows, pending: self.pending, documentStyle: self.documentStyle,
            theme: self.theme, dynamicTypeSize: self.dynamicTypeSize,
            scenePhase: self.scenePhase, layoutDirection: self.layoutDirection,
            reduceMotion: self.reduceMotion, wordSize: CGSize(width: self.wordWidth, height: self.wordHeight)))
            .accessibilityHidden(true)
    }
}

private struct InlineCaptionConfiguration {
    let rows: [MeetingLiveBubbleComposer.Row]
    let pending: MeetingPendingSpeechSnapshot
    let documentStyle: Bool
    let theme: AppTheme
    let dynamicTypeSize: DynamicTypeSize
    let scenePhase: ScenePhase
    let layoutDirection: LayoutDirection
    let reduceMotion: Bool
    let wordSize: CGSize

    var font: InlineCaptionFont {
        #if os(iOS)
        // UIKit counterpart of the shared body role. Match the current SwiftUI Dynamic Type
        // environment, including previews and per-window overrides, rather than global traits.
        let size = documentStyle
            ? UIFont.preferredFont(forTextStyle: .body,
                compatibleWith: UITraitCollection(preferredContentSizeCategory: dynamicTypeSize.contentSizeCategory)).pointSize
            : 15
        let design: Font.Design = documentStyle ? .default : .monospaced
        if let name = FluidTypography.name(for: design), let named = UIFont(name: name, size: size) { return named }
        let resolved = FluidTypography.systemDesign(for: design, style: theme.typography.brandStyle)
        let nativeDesign: UIFontDescriptor.SystemDesign = switch resolved {
        case .serif: .serif
        case .rounded: .rounded
        case .monospaced: .monospaced
        default: .default
        }
        let base = UIFont.systemFont(ofSize: size)
        return base.fontDescriptor.withDesign(nativeDesign).map { UIFont(descriptor: $0, size: size) } ?? base
        #else
        return documentStyle ? theme.typography.nativeBodyFont
            : .fluidFont(ofSize: 15, weight: .regular, design: .monospaced, style: theme.typography.brandStyle)
        #endif
    }

    func waveform(_ token: MeetingPendingSpeechToken, animatedIDs: Set<UInt64>) -> AnyView {
        AnyView(MeetingPendingSpeechTokenView(token: token,
            isAnimating: !reduceMotion && scenePhase != .background && animatedIDs.contains(token.id))
            .environment(\.theme, theme)
            .environment(\.dynamicTypeSize, dynamicTypeSize)
            .environment(\.scenePhase, scenePhase)
            .environment(\.layoutDirection, layoutDirection)
            .accessibilityHidden(true))
    }
}

#if os(iOS)
private extension DynamicTypeSize {
    var contentSizeCategory: UIContentSizeCategory {
        switch self {
        case .xSmall: .extraSmall
        case .small: .small
        case .medium: .medium
        case .large: .large
        case .xLarge: .extraLarge
        case .xxLarge: .extraExtraLarge
        case .xxxLarge: .extraExtraExtraLarge
        case .accessibility1: .accessibilityMedium
        case .accessibility2: .accessibilityLarge
        case .accessibility3: .accessibilityExtraLarge
        case .accessibility4: .accessibilityExtraExtraLarge
        case .accessibility5: .accessibilityExtraExtraExtraLarge
        @unknown default: .large
        }
    }
}
#endif

/// SwiftUI proposes the same few widths to a caption on every pass over the page. Laying the paragraph
/// out again for each of them was a sixth of the main thread's work in a live meeting.
struct MeetingCaptionMeasurements {
    private var known: [CGFloat: CGRect] = [:]

    mutating func bounds(width: CGFloat, measure: () -> CGRect) -> CGRect {
        if let bounds = known[width] { return bounds }
        // A window that is being resized proposes new widths without end.
        if known.count >= 8 { known.removeAll(keepingCapacity: true) }
        let bounds = measure()
        known[width] = bounds
        return bounds
    }
}

/// Stable attachment/hosting identities preserve waveform state while only text or pending
/// tokens change. Their fixed bounds mean waveform animation never requests text layout.
@MainActor
private final class InlineCaptionContent {
    private var attachments: [UInt64: InlineCaptionAttachment] = [:]
    private var previousText: NSAttributedString?

    func attributedText(_ configuration: InlineCaptionConfiguration) -> NSAttributedString? {
        let font = configuration.font
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 5
        paragraph.lineBreakMode = .byWordWrapping
        paragraph.baseWritingDirection = configuration.layoutDirection == .rightToLeft ? .rightToLeft : .leftToRight
        paragraph.alignment = .natural
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: paragraph]
        let result = NSMutableAttributedString(string: "")
        for (index, row) in configuration.rows.enumerated() {
            let separator = MeetingLiveCaptionParagraphs.Paragraph.separator(
                after: index > 0 ? configuration.rows[index - 1].text : nil, before: row.text)
            var runAttributes = attributes
            runAttributes[.foregroundColor] = InlineCaptionColor(row.isPartial
                ? configuration.theme.palette.secondaryText : configuration.theme.palette.primaryText)
            result.append(NSAttributedString(string: separator + row.text, attributes: runAttributes))
        }
        let retained = Set(configuration.pending.tokens.map(\.id))
        attachments = attachments.filter { retained.contains($0.key) }
        let animated = configuration.pending.animatedTokenIDs
        var boundsChanged = false
        for token in configuration.pending.tokens {
            let attachment = attachments[token.id] ?? InlineCaptionAttachment(tokenID: token.id)
            attachments[token.id] = attachment
            let size = CGSize(width: configuration.wordSize.width * CGFloat(token.widthHint), height: configuration.wordSize.height)
            // Attachment origins are measured from the baseline. Center the waveform on the
            // font's x-height, keeping it in the same line box as the words it will replace.
            let bounds = CGRect(x: 0, y: (font.xHeight - size.height) / 2, width: size.width, height: size.height)
            boundsChanged = boundsChanged || attachment.bounds != bounds
            attachment.bounds = bounds
            attachment.update(configuration.waveform(token, animatedIDs: animated))
            if let last = result.string.last, !last.isWhitespace {
                result.append(NSAttributedString(string: " ", attributes: attributes))
            }
            let run = NSMutableAttributedString(attachment: attachment)
            run.addAttributes(attributes, range: NSRange(location: 0, length: run.length))
            result.append(run)
        }
        guard boundsChanged || previousText?.isEqual(to: result) != true else { return nil }
        previousText = result.copy() as? NSAttributedString
        return result
    }
}

/// TextKit owns word placement. The noninteractive caption view mounts the existing
/// waveform hosts at its attachment rectangles; no animation rasterizes the paragraph.
@MainActor
private final class InlineCaptionAttachment: NSTextAttachment {
    let tokenID: UInt64
    #if os(iOS)
    private var host: UIHostingController<AnyView>?
    #else
    private var host: NSHostingView<AnyView>?
    #endif
    private var root = AnyView(EmptyView())

    init(tokenID: UInt64) {
        self.tokenID = tokenID
        super.init(data: nil, ofType: nil)
        allowsTextAttachmentView = false
    }

    required init?(coder: NSCoder) { nil }

    func update(_ root: AnyView) {
        self.root = root
        host?.rootView = root
    }

    var waveformView: InlineCaptionNativeView {
        #if os(iOS)
        if let host { return host.view }
        let host = UIHostingController(rootView: root)
        // A waveform is a word-sized attachment, not a screen-sized presentation.
        // Window safe areas otherwise displace the SwiftUI content when a long
        // paragraph scrolls the hosting view partly or entirely offscreen.
        host.safeAreaRegions = []
        host.view.backgroundColor = .clear
        host.view.isUserInteractionEnabled = false
        host.view.isAccessibilityElement = false
        host.view.accessibilityIdentifier = "meeting.inlineWave.\(tokenID)"
        self.host = host
        return host.view
        #else
        if let host { return host }
        let host = NSHostingView(rootView: root)
        // Word-sized attachments must not inherit the window's safe area when
        // a long paragraph scrolls partly or entirely outside its viewport.
        host.safeAreaRegions = []
        host.setAccessibilityElement(false)
        host.setAccessibilityIdentifier("meeting.inlineWave.\(tokenID)")
        self.host = host
        return host
        #endif
    }

    override func image(for bounds: CGRect, attributes: [NSAttributedString.Key: Any],
                        location: any NSTextLocation, textContainer: NSTextContainer?) ->
        InlineCaptionImage? { nil }

    #if os(macOS)
    // AppKit otherwise uses the empty attachment cell's 1x1 fallback even when
    // bounds is set. Reserve the full word before placing its live waveform host.
    override func attachmentBounds(for attributes: [NSAttributedString.Key: Any],
                                   location: any NSTextLocation, textContainer: NSTextContainer?,
                                   proposedLineFragment: CGRect, position: CGPoint) -> CGRect {
        self.bounds
    }
    #endif
}

@MainActor
private final class InlineCaptionWavePlacement {
    private var displayed: [UInt64: InlineCaptionAttachment] = [:]

    func layout(in view: InlineCaptionNativeView, manager: NSTextLayoutManager?, text: NSAttributedString?) {
        guard let text, let manager, let content = manager.textContentManager else {
            if let text {
                var present: [UInt64: InlineCaptionAttachment] = [:]
                text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, _, _ in
                    guard let attachment = value as? InlineCaptionAttachment,
                          displayed[attachment.tokenID] === attachment else { return }
                    present[attachment.tokenID] = attachment
                }
                retain(present)
            }
            return
        }
        manager.ensureLayout(for: content.documentRange)
        var retained: [UInt64: InlineCaptionAttachment] = [:]
        func retainExistingPlacement(_ attachment: InlineCaptionAttachment) {
            // A transient TextKit miss is not text replacement. Preserve only the
            // exact host still represented by this attachment, never a reused ID.
            guard displayed[attachment.tokenID] === attachment,
                  attachment.waveformView.superview === view else { return }
            retained[attachment.tokenID] = attachment
        }
        text.enumerateAttribute(.attachment, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard let attachment = value as? InlineCaptionAttachment else { return }
            guard let location = content.location(content.documentRange.location, offsetBy: range.location),
                  let fragment = manager.textLayoutFragment(for: location),
                  case let local = fragment.frameForTextAttachment(at: location),
                  local.width > 0, local.height > 0 else {
                retainExistingPlacement(attachment)
                return
            }
            let rect = local.offsetBy(dx: fragment.layoutFragmentFrame.minX,
                                      dy: fragment.layoutFragmentFrame.minY)
            let waveform = attachment.waveformView
            if waveform.superview !== view { view.addSubview(waveform) }
            if waveform.frame != rect { waveform.frame = rect }
            retained[attachment.tokenID] = attachment
        }
        retain(retained)
    }

    private func retain(_ attachments: [UInt64: InlineCaptionAttachment]) {
        for (id, attachment) in displayed where attachments[id] !== attachment {
            attachment.waveformView.removeFromSuperview()
        }
        displayed = attachments
    }
}

/// SwiftUI can probe several widths before assigning the final frame. Measuring
/// on the displayed container leaves it wrapped at the last probe, which can be
/// wider than the actual cell. This TextKit-only owner never mounts wave hosts.
@MainActor
private final class InlineCaptionTextMeasurement {
    private let storage = NSTextContentStorage()
    private let manager = NSTextLayoutManager()
    private let container = NSTextContainer(size: .zero)
    private var measured = MeetingCaptionMeasurements()

    init() {
        container.lineFragmentPadding = 0
        manager.textContainer = container
        storage.addTextLayoutManager(manager)
    }

    func usedBounds(for text: @autoclosure () -> NSAttributedString, width: CGFloat) -> CGRect {
        measured.bounds(width: width) {
            storage.textStorage?.setAttributedString(text())
            container.size = CGSize(width: width, height: .greatestFiniteMagnitude)
            manager.ensureLayout(for: storage.documentRange)
            return manager.usageBoundsForTextContainer
        }
    }

    /// Follows every accepted change of the words or of a waveform's size.
    func forget() { measured = MeetingCaptionMeasurements() }
}

#if os(iOS)
@MainActor
private final class InlineCaptionTextView: UITextView {
    var retainedTextContentStorage: NSTextContentStorage?
    private let waves = InlineCaptionWavePlacement()
    let measurement = InlineCaptionTextMeasurement()

    override func layoutSubviews() {
        // The enclosing caption table is the sole viewport/height owner. Its
        // assigned width, rather than a speculative SwiftUI fitting proposal,
        // is authoritative for both the glyphs and attachment rectangles.
        if bounds.width.isFinite, bounds.width > 0 {
            let size = CGSize(width: bounds.width, height: .greatestFiniteMagnitude)
            if textContainer.size != size { textContainer.size = size }
        }
        super.layoutSubviews()
        waves.layout(in: self, manager: textLayoutManager, text: attributedText)
    }
}
#else
@MainActor
private final class InlineCaptionTextView: NSTextView {
    var retainedTextContentStorage: NSTextContentStorage?
    private let waves = InlineCaptionWavePlacement()
    let measurement = InlineCaptionTextMeasurement()

    override func layout() {
        // SwiftUI may reject a fitting proposal. Only the assigned native frame
        // owns the displayed glyph wrapping and word attachment rectangles.
        if bounds.width.isFinite, bounds.width > 0 {
            let size = CGSize(width: bounds.width, height: .greatestFiniteMagnitude)
            if textContainer?.size != size { textContainer?.size = size }
        }
        super.layout()
        waves.layout(in: self, manager: textLayoutManager, text: attributedString())
    }
}
#endif

#if os(iOS)
private struct InlineCaptionNativeText: UIViewRepresentable {
    let configuration: InlineCaptionConfiguration
    func makeCoordinator() -> InlineCaptionContent { InlineCaptionContent() }

    func makeUIView(context: Context) -> UITextView {
        let storage = NSTextContentStorage()
        let manager = NSTextLayoutManager()
        let container = NSTextContainer(size: .zero)
        manager.textContainer = container
        storage.addTextLayoutManager(manager)
        let view = InlineCaptionTextView(frame: .zero, textContainer: container)
        view.retainedTextContentStorage = storage
        view.isEditable = false
        view.isSelectable = false
        view.isScrollEnabled = false
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.textContainer.widthTracksTextView = false
        view.textContainer.heightTracksTextView = false
        view.isAccessibilityElement = false
        view.accessibilityIdentifier = "meeting.inlineCaption.text"
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        if let text = context.coordinator.attributedText(configuration) {
            view.attributedText = text
            (view as? InlineCaptionTextView)?.measurement.forget()
        }
        view.setNeedsLayout()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView view: UITextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0,
              let view = view as? InlineCaptionTextView else { return nil }
        let used = view.measurement.usedBounds(for: view.attributedText, width: width)
        let fittedWidth = configuration.documentStyle ? width : min(width, ceil(max(1, used.maxX)))
        return CGSize(width: fittedWidth, height: ceil(max(configuration.font.lineHeight, used.maxY)))
    }
}
#else
private struct InlineCaptionNativeText: NSViewRepresentable {
    let configuration: InlineCaptionConfiguration
    func makeCoordinator() -> InlineCaptionContent { InlineCaptionContent() }

    func makeNSView(context: Context) -> NSTextView {
        let storage = NSTextContentStorage()
        let manager = NSTextLayoutManager()
        let container = NSTextContainer(size: .zero)
        manager.textContainer = container
        storage.addTextLayoutManager(manager)
        let view = InlineCaptionTextView(frame: .zero, textContainer: container)
        view.retainedTextContentStorage = storage
        view.isEditable = false
        view.isSelectable = false
        view.isRichText = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.heightTracksTextView = false
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = false
        view.setAccessibilityElement(false)
        view.setAccessibilityIdentifier("meeting.inlineCaption.text")
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateNSView(_ view: NSTextView, context: Context) {
        if let text = context.coordinator.attributedText(configuration), let storage = view.textStorage {
            storage.setAttributedString(text)
            (view as? InlineCaptionTextView)?.measurement.forget()
        }
        view.needsLayout = true
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: NSTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0,
              let view = view as? InlineCaptionTextView else { return nil }
        let used = view.measurement.usedBounds(for: view.attributedString(), width: width)
        let font = configuration.font
        let fittedWidth = configuration.documentStyle ? width : min(width, ceil(max(1, used.maxX)))
        return CGSize(width: fittedWidth, height: ceil(max(font.ascender - font.descender + font.leading, used.maxY)))
    }
}
#endif
