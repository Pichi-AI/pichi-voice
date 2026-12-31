import Combine
import SwiftUI
import UIKit

/// The text of one paragraph. A tap on a word offers corrections beside it, and a word is rewritten in its
/// place while the text around makes room. While the recording plays, the word being said is marked and a
/// tap on a word plays from there instead.
struct MobileTranscriptText: UIViewRepresentable {
    let paragraph: MeetingTranscriptExporter.DisplayParagraph
    let words: MobileTranscriptWords
    let playback: MeetingSegmentPlayback
    let following: MobileTranscriptFollowing
    /// Plays the recording from a moment.
    let play: (MeetingSegmentPlaybackPlan.Start) -> Void
    /// Opens the text for people who do not point at words.
    let edit: () -> Void
    @Environment(\.theme) private var theme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func makeUIView(context: Context) -> MobileTranscriptTextView { MobileTranscriptTextView(self.paragraph, words: self.words) }

    func updateUIView(_ view: MobileTranscriptTextView, context: Context) {
        view.belongs(to: self.words)
        view.opens(self.edit)
        view.follows(self.playback, on: self.following, play: self.play)
        view.show(self.paragraph, in: .init(
            font: self.theme.typography.nativeBodyFont(at: self.dynamicTypeSize), spacing: MeetingLiveParagraphRow.lineSpacing,
            radius: self.theme.metrics.corners.sm, text: self.theme.palette.primaryText, accent: self.theme.palette.accent
        ))
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView view: MobileTranscriptTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        return CGSize(width: width, height: view.height(for: width))
    }

    static func dismantleUIView(_ view: MobileTranscriptTextView, coordinator: ()) { view.finishEditing() }
}

final class MobileTranscriptTextView: UIView, UITextViewDelegate, UIGestureRecognizerDelegate {
    typealias Paragraph = MeetingTranscriptExporter.DisplayParagraph

    struct Style: Equatable {
        let font: UIFont
        let spacing: CGFloat
        let radius: CGFloat
        let text: Color
        let accent: Color
    }

    /// The word being rewritten and how much text stays after it.
    struct Editing {
        let shown: String
        let place: NSRange
        let after: Int
    }

    private var edit: () -> Void = {}
    let textView = PlainTextView(usingTextLayoutManager: true)
    private(set) var editing: Editing?
    private(set) var menu: WordMenu?
    /// The word under a finger or a pointer, or the one being rewritten.
    private(set) var marked: NSRange? { didSet { self.showMark() } }

    private(set) var words: MobileTranscriptWords
    private var paragraph: Paragraph
    private var style: Style?
    private let mark = WordMark()
    /// The word being said while the recording plays, and where it was paused.
    private(set) var spoken: NSRange? { didSet { if self.spoken != oldValue { self.showSpoken(animated: true) } } }
    let spokenMark = MobileSpokenMark()
    /// For what is said over several lines: a piece whose words have no times, or a word with a hyphen.
    private let spokenLines = WordMark()
    private var spokenWords: MeetingSpokenWords?
    private weak var playback: MeetingSegmentPlayback?
    private var play: (MeetingSegmentPlaybackPlan.Start) -> Void = { _ in }
    private var changes: AnyCancellable?
    private weak var following: MobileTranscriptFollowing?
    /// A touch that stops the page, clears a selection or ends editing does nothing more.
    private var isTouchSpent = false
    private var outsideTap: UITapGestureRecognizer?
    private var measured = MeetingCaptionMeasurements()
    private static let measurement = InlineCaptionTextMeasurement()

    init(_ paragraph: Paragraph, words: MobileTranscriptWords) {
        self.paragraph = paragraph
        self.words = words
        super.init(frame: .zero)
        self.textView.delegate = self
        self.textView.cancel = { [weak self] in self?.finishEditing(saving: false) }
        self.addSubview(self.spokenLines)
        self.addSubview(self.spokenMark)
        self.addSubview(self.mark)
        self.addSubview(self.textView)
        let tap = UITapGestureRecognizer(target: self, action: #selector(self.tapped))
        tap.delegate = self
        self.textView.addGestureRecognizer(tap)
        self.textView.addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(self.hovered)))
        self.isAccessibilityElement = true
        self.accessibilityTraits = .staticText
        NotificationCenter.default.addObserver(self, selector: #selector(self.reveal), name: UIResponder.keyboardDidShowNotification, object: nil)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    /// The saved text takes the place of the one shown since Stop, and the same paragraph stays on the page.
    func belongs(to words: MobileTranscriptWords) {
        guard words !== self.words else { return }
        self.finishEditing()
        self.words = words
    }

    /// What opens the whole text, named in the language the app has now.
    func opens(_ edit: @escaping () -> Void) {
        self.edit = edit
        self.accessibilityCustomActions = [UIAccessibilityCustomAction(name: AppLocalization.text("Edit text")) { [weak self] _ in
            self?.edit()
            return true
        }]
    }

    /// Without pointing at a word there is only the whole text to open.
    override func accessibilityActivate() -> Bool {
        if self.isListening { self.listen(from: NSRange()) } else { self.edit() }
        return true
    }

    // MARK: - Listening

    /// Follows the sound of the page.
    func follows(_ playback: MeetingSegmentPlayback, on page: MobileTranscriptFollowing? = nil, play: @escaping (MeetingSegmentPlaybackPlan.Start) -> Void) {
        self.play = play
        self.following = page
        page?.add(self)
        guard playback !== self.playback else { return }
        self.playback = playback
        let progress = playback.progress
        // The values arrive before they are set, so they are read a moment later. A page that is being moved goes on following.
        self.changes = Publishers.Merge5(
            playback.$activeSegmentID.map { _ in }, playback.$isLoading.map { _ in }, progress.$elapsed.map { _ in }, progress.$isPlaying.map { _ in },
            playback.moments
        ).receive(on: DispatchQueue.main).sink { [weak self] in self?.follow() }
    }

    func follow() {
        guard let playback, let active = playback.activeSegmentID, self.editing == nil,
              self.holds(active),
              // At its end nothing is being said any more.
              playback.isLoading || playback.progress.isPlaying || playback.progress.elapsed < playback.progress.duration
        else { return self.spoken = nil }
        self.spoken = self.timed.place(at: playback.position ?? 0)
    }

    func holds(_ segment: MeetingTranscriptSegmentID) -> Bool {
        self.paragraph.id == segment || self.paragraph.segments.contains { $0.id == segment }
    }

    /// The line of the word being said, as it stands on the page.
    func spokenLine(on page: UIScrollView) -> CGRect? {
        guard let spoken, let first = self.rects(of: spoken).first else { return nil }
        let place = self.rects(of: spoken).reduce(first) { $0.union($1) }
        return self.convert(CGRect(x: 0, y: place.minY, width: self.bounds.width, height: place.height), to: page)
    }

    private var timed: MeetingSpokenWords {
        if let spokenWords { return spokenWords }
        let words = MeetingSpokenWords(self.paragraph)
        self.spokenWords = words
        return words
    }

    /// Words are corrected only while nothing plays.
    private var isListening: Bool { self.playback.map { $0.isLoading || $0.progress.isPlaying } ?? false }

    /// Plays from a word.
    func listen(from place: NSRange) {
        self.play(self.timed.start(of: place) ?? MeetingSpokenWords.start(of: self.paragraph))
    }

    private func showSpoken(animated: Bool) {
        let rects = (self.spoken.map(self.rects) ?? []).map(SpokenLight.around)
        self.spokenMark.move(to: rects.count == 1 ? rects[0] : nil, animated: animated)
        if rects.count > 1 { self.spokenLines.cover(rects) }
        let alpha: CGFloat = rects.count > 1 ? 1 : 0
        if self.spokenLines.alpha != alpha { UIView.animate(withDuration: animated ? 0.2 : 0) { self.spokenLines.alpha = alpha } }
    }

    // MARK: - The text

    func show(_ paragraph: Paragraph, in style: Style) {
        guard paragraph != self.paragraph || style != self.style else { return }
        let isChanged = self.style != nil && paragraph.text != self.paragraph.text
        self.paragraph = paragraph
        self.style = style
        // Another correction may arrive while a word is being typed. It shows when that is done.
        if self.editing == nil { self.render(fading: isChanged) }
    }

    /// What the recording reads now, without waiting for the page.
    private func refresh(fading: Bool = false) {
        if let paragraph = self.words.paragraph(self.paragraph.id) { self.paragraph = paragraph }
        self.render(fading: fading)
    }

    private func render(fading: Bool) {
        guard let style else { return }
        let words = TranscriptWords(self.paragraph), lines = NSMutableParagraphStyle()
        lines.lineSpacing = style.spacing
        let text = NSMutableAttributedString(string: words.text, attributes: [
            .font: style.font, .foregroundColor: UIColor(style.text), .paragraphStyle: lines,
        ])
        for change in words.changes {
            text.addAttributes([
                .underlineStyle: NSUnderlineStyle([.single, .patternDot]).rawValue, .underlineColor: UIColor(style.accent),
            ], range: NSRange(change.range, in: words.text))
        }
        self.tintColor = UIColor(style.accent)
        self.mark.radius = style.radius
        self.spokenMark.radius = style.radius
        self.spokenLines.radius = style.radius
        self.accessibilityLabel = words.text
        self.marked = nil
        self.spokenWords = nil
        self.spoken = nil
        defer { self.follow() }
        guard fading, self.window != nil else { return self.setText(text) }
        UIView.transition(with: self.textView, duration: 0.25, options: [.transitionCrossDissolve, .allowUserInteraction]) { self.setText(text) }
    }

    private func setText(_ text: NSAttributedString) {
        self.textView.attributedText = text
        self.resize()
    }

    private func resize() {
        self.measured = MeetingCaptionMeasurements()
        self.invalidateIntrinsicContentSize()
    }

    func height(for width: CGFloat) -> CGFloat {
        let used = self.measured.bounds(width: width) {
            // One layout measures every paragraph and would answer with the one before.
            Self.measurement.forget()
            return Self.measurement.usedBounds(for: self.textView.attributedText, width: width)
        }
        return ceil(max(self.style?.font.lineHeight ?? 0, used.maxY))
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        self.textView.frame = self.bounds
        self.showMark()
        self.spokenMark.frame = self.bounds
        self.showSpoken(animated: false)
        self.reveal()
        self.following?.placed(self)
    }

    // MARK: - Pointing at a word

    private func showMark() {
        let rects = self.marked.map(self.rects) ?? []
        if !rects.isEmpty { self.mark.cover(rects.map { $0.insetBy(dx: -3, dy: -1) }) }
        let alpha: CGFloat = rects.isEmpty ? 0 : 1
        if self.mark.alpha != alpha { UIView.animate(withDuration: rects.isEmpty ? 0.25 : 0.1) { self.mark.alpha = alpha } }
    }

    private func rects(of place: NSRange) -> [CGRect] {
        guard let manager = self.textView.textLayoutManager, let content = manager.textContentManager,
              let start = content.location(content.documentRange.location, offsetBy: place.location),
              let end = content.location(start, offsetBy: place.length),
              let range = NSTextRange(location: start, end: end) else { return [] }
        manager.ensureLayout(for: range)
        var rects: [CGRect] = []
        manager.enumerateTextSegments(in: range, type: .standard, options: .rangeNotRequired) { _, rect, _, _ in
            rects.append(rect)
            return true
        }
        return rects
    }

    private func isNear(_ place: NSRange, _ point: CGPoint) -> Bool {
        self.rects(of: place).contains { $0.insetBy(dx: -12, dy: -8).contains(point) }
    }

    /// The word at a point of the text or right next to it.
    func word(at point: CGPoint) -> NSRange? {
        let words = TranscriptWords(self.paragraph)
        guard let position = self.textView.closestPosition(to: point),
              let index = Range(NSRange(location: self.textView.offset(from: self.textView.beginningOfDocument, to: position), length: 0), in: words.text),
              let word = words.word(at: index.lowerBound) else { return nil }
        let place = NSRange(word, in: words.text)
        return self.isNear(place, point) ? place : nil
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if recognizer !== self.outsideTap {
            self.isTouchSpent = self.words.isEditing || self.textView.selectedRange.length > 0 || self.page?.isDecelerating == true
        }
        return true
    }

    func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    @objc private func tapped(_ tap: UITapGestureRecognizer) {
        guard !self.isTouchSpent, self.textView.selectedRange.length == 0, let place = self.word(at: tap.location(in: self.textView)) else { return }
        self.touch(place)
    }

    /// A word that is touched is played from while the recording plays, and corrected otherwise.
    func touch(_ place: NSRange) {
        if self.isListening { self.listen(from: place) } else if self.words.isReady() { self.point(at: place) }
    }

    @objc private func hovered(_ hover: UIHoverGestureRecognizer) {
        guard self.editing == nil, self.menu == nil else { return }
        let isOver = hover.state == .began || hover.state == .changed
        let place = isOver ? self.word(at: hover.location(in: self.textView)) : nil
        if place != self.marked { self.marked = place }
    }

    var page: UIScrollView? {
        var view = self.superview
        while let current = view, !(current is UIScrollView) { view = current.superview }
        return view as? UIScrollView
    }

    // MARK: - The menu

    /// Marks the word at once. Its menu follows as soon as the dictionary has answered.
    @discardableResult func point(at place: NSRange) -> Task<Void, Never> {
        self.marked = place
        let paragraph = self.paragraph
        return Task {
            let offer = await self.words.offer(at: place, in: paragraph)
            // Another correction may have changed the text meanwhile. Even the same word in this place could be another one then.
            guard self.paragraph.text == paragraph.text, self.words.paragraph(paragraph.id)?.text == paragraph.text,
                  self.editing == nil, self.menu == nil, self.window != nil, let offer,
                  let shown = self.text(at: offer.place) else { return self.marked = nil }
            self.marked = offer.place
            self.open(UIMenu(children: self.items(offer, for: shown)))
        }
    }

    private func text(at place: NSRange) -> String? { Range(place, in: self.paragraph.text).map { String(self.paragraph.text[$0]) } }

    private func items(_ offer: MobileTranscriptWords.Offer, for shown: String) -> [UIMenuElement] {
        func write(_ word: String) -> UIActionHandler {
            { [weak self] _ in
                guard let self else { return }
                self.words.correct(shown, at: offer.place, of: self.paragraph.id, to: word)
                self.refresh(fading: true)
            }
        }
        let suggestions = offer.words.map { UIAction(title: $0, handler: write($0)) }
        let back = offer.heard.map {
            UIAction(title: AppLocalization.format("transcript.word.restore", $0), image: UIImage(systemName: "arrow.uturn.backward"), handler: write($0))
        }
        let groups = [suggestions, [self.rewriting(offer.place)] + [back].compactMap { $0 }].filter { !$0.isEmpty }
        return groups.map { UIMenu(options: .displayInline, children: $0) }
    }

    private func rewriting(_ place: NSRange) -> UIAction {
        let shown = self.text(at: place)
        return UIAction(title: AppLocalization.text("transcript.word.correct"), image: UIImage(systemName: "pencil")) { [weak self] _ in
            // Another correction may have moved the word while the menu was open.
            guard let self, self.text(at: place) == shown else { return }
            self.rewrite(place)
        }
    }

    private func open(_ items: UIMenu) {
        let word = self.mark.frame, isLow = self.convert(word, to: nil).midY > (self.window?.bounds.midY ?? 0)
        let menu = WordMenu(items, beside: word, above: isLow) { [weak self] in
            self?.menu?.removeFromSuperview()
            self?.menu = nil
            if self?.editing == nil { self?.marked = nil }
        }
        self.menu = menu
        self.addSubview(menu)
        menu.open()
    }

    /// Several words are selected as anywhere else and then rewritten as one.
    func textView(_ textView: UITextView, editMenuForTextIn range: NSRange, suggestedActions: [UIMenuElement]) -> UIMenu? {
        let words = TranscriptWords(self.paragraph)
        guard self.editing == nil, !self.isListening, let selected = Range(range, in: words.text), let place = words.words(in: selected) else { return nil }
        return UIMenu(children: [self.rewriting(NSRange(place, in: words.text))] + suggestedActions)
    }

    // MARK: - Rewriting in place

    func rewrite(_ place: NSRange) {
        guard self.editing == nil, let shown = self.text(at: place), self.words.isReady() else { return }
        self.editing = Editing(shown: shown, place: place, after: self.paragraph.text.utf16.count - place.upperBound)
        self.spoken = nil
        self.words.endEditing?()
        self.words.endEditing = { [weak self] in self?.finishEditing() }
        self.isAccessibilityElement = false
        self.textView.textStorage.removeAttribute(.underlineStyle, range: place)
        self.textView.isEditable = true
        self.textView.becomeFirstResponder()
        self.textView.selectedRange = place
        self.marked = place
        let tap = UITapGestureRecognizer(target: self, action: #selector(self.tappedOutside))
        tap.cancelsTouchesInView = false
        tap.delegate = self
        self.outsideTap = tap
        // Menus and the keyboard are not part of this view, so touching them does not end editing.
        self.window?.rootViewController?.view.addGestureRecognizer(tap)
    }

    /// Where the word stands with what has been typed so far.
    private var rewritten: NSRange {
        guard let editing else { return NSRange() }
        return NSRange(location: editing.place.location, length: self.textView.textStorage.length - editing.after - editing.place.location)
    }

    /// Saves the word, or leaves it as it was.
    func finishEditing(saving: Bool = true) {
        guard let editing else { return }
        let written = (self.textView.text as NSString).substring(with: self.rewritten)
        self.editing = nil
        self.words.endEditing = nil
        if let outsideTap { outsideTap.view?.removeGestureRecognizer(outsideTap) }
        self.outsideTap = nil
        self.textView.resignFirstResponder()
        self.textView.isEditable = false
        self.textView.selectedRange = NSRange()
        self.isAccessibilityElement = true
        if saving { self.words.correct(editing.shown, at: editing.place, of: self.paragraph.id, to: written) }
        self.refresh()
    }

    @objc private func tappedOutside(_ tap: UITapGestureRecognizer) {
        if !self.isNear(self.rewritten, tap.location(in: self.textView)) { self.finishEditing() }
    }

    func textViewDidEndEditing(_ textView: UITextView) { self.finishEditing() }

    /// Only the word can change. Return saves it.
    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        if text == "\n" {
            self.finishEditing()
            return false
        }
        let word = self.rewritten
        return range.location >= word.location && range.upperBound <= word.upperBound
    }

    func textViewDidChange(_ textView: UITextView) {
        self.marked = self.rewritten
        self.resize()
    }

    func textViewDidChangeSelection(_ textView: UITextView) {
        guard self.editing != nil else { return }
        let word = self.rewritten, selected = textView.selectedRange
        let start = min(max(selected.location, word.location), word.upperBound)
        let end = min(max(selected.upperBound, start), word.upperBound)
        if start != selected.location || end != selected.upperBound { textView.selectedRange = NSRange(location: start, length: end - start) }
    }

    /// Keeps the word in sight, above the keyboard.
    @objc private func reveal() {
        guard self.editing != nil, let page else { return }
        page.scrollRectToVisible(self.convert(self.mark.frame.insetBy(dx: 0, dy: -24), to: page), animated: true)
    }
}

/// A transcript is read, selected and copied like any text, but a copy leaves the look of this page behind.
final class PlainTextView: UITextView {
    fileprivate var cancel: () -> Void = {}

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        self.isEditable = false
        self.isScrollEnabled = false
        self.backgroundColor = .clear
        self.textContainerInset = .zero
        self.textContainer.lineFragmentPadding = 0
        // Names and terms are typed as they are.
        self.autocorrectionType = .no
        self.autocapitalizationType = .none
        self.spellCheckingType = .no
        self.inlinePredictionType = .no
        self.smartQuotesType = .no
        self.smartDashesType = .no
        self.smartInsertDeleteType = .no
        self.returnKeyType = .done
        if #available(iOS 18.0, *) { self.writingToolsBehavior = .none }
    }

    override func copy(_ sender: Any?) {
        guard let range = self.selectedTextRange, let text = self.text(in: range) else { return }
        UIPasteboard.general.string = text
    }

    override var keyCommands: [UIKeyCommand]? {
        self.isEditable ? [UIKeyCommand(input: UIKeyCommand.inputEscape, modifierFlags: [], action: #selector(self.escape))] : nil
    }

    @objc private func escape() { self.cancel() }
}

/// The pale place of a word or a phrase, one rounded piece on each line it takes.
private final class WordMark: UIView {
    var radius: CGFloat = 0
    private var pieces: [CGRect] = []

    init() {
        super.init(frame: .zero)
        self.isOpaque = false
        self.alpha = 0
        self.isUserInteractionEnabled = false
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    func cover(_ rects: [CGRect]) {
        let frame = rects.dropFirst().reduce(rects[0]) { $0.union($1) }
        self.frame = frame
        self.pieces = rects.map { $0.offsetBy(dx: -frame.minX, dy: -frame.minY) }
        self.setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        self.tintColor.withAlphaComponent(SpokenLight.still(isDark: self.traitCollection.userInterfaceStyle == .dark)).setFill()
        // Filled at once, so pieces of neighbouring lines that touch do not add up.
        let path = UIBezierPath()
        for piece in self.pieces { path.append(UIBezierPath(roundedRect: piece, cornerRadius: self.radius)) }
        path.fill()
    }
}

/// A menu that opens beside a word and leaves the word in sight. UIKit opens menus from code only for a control and
/// lays them over it, so this one is a thin line next to the word, and it never takes a touch itself.
final class WordMenu: UIButton, UIEditMenuInteractionDelegate {
    private let isAbove: Bool
    private let closed: () -> Void

    init(_ menu: UIMenu, beside word: CGRect, above isAbove: Bool, closed: @escaping () -> Void) {
        self.isAbove = isAbove
        self.closed = closed
        super.init(frame: CGRect(x: word.minX, y: isAbove ? word.minY - 5 : word.maxY + 4, width: word.width, height: 1))
        self.menu = menu
        self.showsMenuAsPrimaryAction = true
        self.preferredMenuElementOrder = .priority
        self.isAccessibilityElement = false
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }

    /// The menu grows away from the word.
    override func menuAttachmentPoint(for configuration: UIContextMenuConfiguration) -> CGPoint {
        CGPoint(x: super.menuAttachmentPoint(for: configuration).x, y: self.isAbove ? -1 : self.bounds.height + 1)
    }

    func open() {
        if #available(iOS 17.4, *) { return self.performPrimaryAction() }
        let interaction = UIEditMenuInteraction(delegate: self)
        self.addInteraction(interaction)
        let place = UIEditMenuConfiguration(identifier: nil, sourcePoint: CGPoint(x: self.bounds.midX, y: 0))
        place.preferredArrowDirection = self.isAbove ? .down : .up
        interaction.presentEditMenu(with: place)
    }

    override func contextMenuInteraction(
        _ interaction: UIContextMenuInteraction, willEndFor configuration: UIContextMenuConfiguration, animator: (any UIContextMenuInteractionAnimating)?
    ) {
        super.contextMenuInteraction(interaction, willEndFor: configuration, animator: animator)
        if let animator { animator.addCompletion(self.closed) } else { self.closed() }
    }

    func editMenuInteraction(
        _ interaction: UIEditMenuInteraction, menuFor configuration: UIEditMenuConfiguration, suggestedActions: [UIMenuElement]
    ) -> UIMenu? { self.menu }

    func editMenuInteraction(
        _ interaction: UIEditMenuInteraction, willDismissMenuFor configuration: UIEditMenuConfiguration, animator: any UIEditMenuInteractionAnimating
    ) { animator.addCompletion(self.closed) }
}
