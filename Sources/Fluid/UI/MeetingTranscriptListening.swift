import AppKit
import Combine
import SwiftUI

/// Shows in the texts of a meeting which words are being said and keeps them in sight. A person who moves the page away
/// reads on undisturbed, until the word is in sight again or they choose another moment of the recording.
@MainActor
final class MeetingTranscriptListening: ObservableObject {
    typealias Paragraph = MeetingTranscriptExporter.DisplayParagraph
    typealias Document = MeetingResultTranscriptProjection.Document

    /// Opens another page of the transcript.
    var turn: (Int) -> Void = { _ in }
    /// The speakers stay at the upper edge of the page and cover what scrolls under them.
    var headerHeight: CGFloat = 0
    private(set) var isFollowing = true
    private let lights = NSHashTable<SpokenLightView>.weakObjects()
    private weak var playback: MeetingSegmentPlayback?
    private var changes: AnyCancellable?
    private var document: Document?
    private var page = 0
    /// Something on the page is being typed into, so the page stays with it.
    private var isHeld = false
    private var words: [MeetingTranscriptSegmentID: (paragraph: Paragraph, words: MeetingSpokenWords)] = [:]
    #if DEBUG
    var cachedParagraphIDs: Set<MeetingTranscriptSegmentID> { Set(self.words.keys) }
    #endif
    /// The row being said, which is found once and not for every word.
    private var activeRow: (segment: MeetingTranscriptSegmentID, index: Int)?
    private var seenJumps = 0
    private var shown: Spoken?
    /// The text of the word was not there yet when it had to be shown.
    private var isWaiting = false
    private var moves: [NSObjectProtocol] = []
    private weak var scroll: NSScrollView? { didSet { if self.scroll !== oldValue { self.watchMoves() } } }

    /// The page moves by lines, so it can come to rest while the words go on.
    private struct Spoken: Equatable {
        let segment: MeetingTranscriptSegmentID
        let page: Int?
        let line: CGFloat?
    }

    deinit { self.moves.forEach(NotificationCenter.default.removeObserver) }

    /// What the page shows now. It is told with every update of the page, so nothing is published from here.
    func show(_ document: Document?, page: Int, isEditing: Bool, playing playback: MeetingSegmentPlayback) {
        self.follow(playback)
        // Word ranges belong to the page being read. Keep no trail of previously visited pages.
        if self.page != page || document == nil {
            self.words.removeAll()
        } else if let document, document.pages.indices.contains(page), !self.words.isEmpty {
            // An edit can replace rows without changing the page number.
            let current = Set(document.pages[page].map(\.id))
            for id in self.words.keys where !current.contains(id) { self.words[id] = nil }
        }
        (self.page, self.isHeld) = (page, isEditing)
        guard let document else {
            if playback.activeSegmentID == nil { self.document = nil }
            return
        }
        if playback.isWholeRecording, let sessionID = playback.activeSessionID, self.document?.rows != document.rows {
            let places = Self.places(of: document)
            DispatchQueue.main.async { [weak playback] in playback?.show(places: places, of: sessionID) }
        }
        self.document = document
        self.activeRow = nil
    }

    static func places(of document: Document) -> [MeetingSegmentPlaybackPlan.Place] {
        MeetingSpokenWords.places(of: document.rows.map(\.paragraph), withEnds: true)
    }

    /// The reader has turned the page.
    func leave() { (self.isFollowing, self.isWaiting) = (false, false) }

    func add(_ light: SpokenLightView) {
        self.lights.add(light)
        self.light(light, at: self.moment)
        // Reusing a row of the same size need not cause another layout. A paused
        // seek has no next playback tick to reveal the new line after the turn.
        if self.isWaiting, light.spoken != nil { light.needsLayout = true }
    }

    func remove(_ light: SpokenLightView) { self.lights.remove(light) }

    /// A text that has just come has a place only now.
    func placed(_ light: SpokenLightView) {
        self.light(light, at: self.moment, animated: false)
        if self.isWaiting, !light.bounds.isEmpty { DispatchQueue.main.async { [weak self] in self?.update() } }
    }

    func words(of paragraph: Paragraph) -> MeetingSpokenWords {
        if let known = self.words[paragraph.id], known.paragraph == paragraph { return known.words }
        let words = MeetingSpokenWords(paragraph)
        // A detached SwiftUI row can still receive a final layout pass. Its ranges and
        // the next page's lookup are temporary until the reader opens that page.
        if let document = self.document, document.pages.indices.contains(self.page),
           document.pages[self.page].contains(where: { $0.id == paragraph.id }) {
            self.words[paragraph.id] = (paragraph, words)
        }
        return words
    }

    // MARK: - The light

    private func follow(_ playback: MeetingSegmentPlayback) {
        guard playback !== self.playback else { return }
        self.playback = playback
        self.seenJumps = playback.seekRevision
        let progress = playback.progress
        // The values arrive before they are set, so they are read a moment later.
        self.changes = Publishers.Merge5(
            playback.$activeSegmentID.map { _ in }, playback.$isLoading.map { _ in }, progress.$elapsed.map { _ in }, progress.$isPlaying.map { _ in },
            playback.moments
        ).receive(on: DispatchQueue.main).sink { [weak self] in self?.update() }
    }

    /// What is being said, where it was paused, or nil. At the end nothing is being said any more.
    struct Moment {
        let position: Double
        let segment: MeetingTranscriptSegmentID
        let isWholeRecording: Bool
    }

    private var moment: Moment? {
        guard let playback, let segment = playback.activeSegmentID,
              playback.isLoading || playback.progress.isPlaying || playback.progress.elapsed < playback.progress.duration else { return nil }
        return Moment(position: playback.position ?? 0, segment: segment, isWholeRecording: playback.isWholeRecording)
    }

    /// Everyone who speaks at that moment has a light of their own. In a silence only the last voice keeps one.
    func spoken(in paragraph: Paragraph, at moment: Moment?) -> NSRange? {
        guard let moment else { return nil }
        let isActive = paragraph.segments.contains { $0.id == moment.segment }
        guard isActive || moment.isWholeRecording && paragraph.firstSegment.start.seconds <= moment.position + 1 else { return nil }
        let words = self.words(of: paragraph)
        return isActive || words.isSaid(at: moment.position) ? words.place(at: moment.position) : nil
    }

    private func light(_ light: SpokenLightView, at moment: Moment?, animated: Bool = true) {
        let place = light.paragraph.flatMap { self.spoken(in: $0, at: moment) }
        light.show(place, animated: animated)
    }

    // MARK: - Following

    private func update() {
        // Read the player once. All voices and the page turn must agree at a word boundary.
        let lights = self.lights.allObjects, moment = self.moment
        lights.forEach { self.light($0, at: moment) }
        guard let playback, let active = playback.activeSegmentID else {
            (self.shown, self.isWaiting, self.isFollowing) = (nil, false, true)
            return
        }
        let light = lights.first { $0.window != nil && $0.spoken != nil && $0.paragraph?.segments.contains { $0.id == active } == true }
        if let scroll = light?.enclosingScrollView { self.scroll = scroll }
        let place = self.scroll.flatMap { scroll in light?.spokenLine(on: scroll).map { (scroll, $0) } }
        let isJump = playback.seekRevision != self.seenJumps
        self.seenJumps = playback.seekRevision
        if isJump { self.isFollowing = true }
        // While the reader stays on another page, do not look up and retain words
        // from the rest of the document. A seek still resumes following immediately.
        guard place != nil || self.isFollowing else { return }
        let spoken = Spoken(segment: active, page: place == nil ? self.spokenPage(active, at: moment) : self.page, line: place?.1.minY)
        if isJump || self.isWaiting || spoken != self.shown {
            self.shown = spoken
            // Someone who moves through the page with VoiceOver is not carried away by the sound.
            guard self.isFollowing, isJump || self.isWaiting || !(self.isHeld || NSWorkspace.shared.isVoiceOverEnabled) else { return }
            if let place {
                self.isWaiting = false
                self.reveal(place.1, on: place.0)
            } else {
                self.isWaiting = spoken.page != nil
                // A draft is lost with its page.
                if let page = spoken.page, page != self.page, !self.isHeld { self.turn(page) }
            }
        } else if let place, self.isInSight(place.1, on: place.0) {
            self.isFollowing = true
        }
    }

    /// The page with the word being said.
    private func spokenPage(_ active: MeetingTranscriptSegmentID, at moment: Moment?) -> Int? {
        guard let document else { return nil }
        if self.activeRow?.segment != active {
            self.activeRow = document.rows.firstIndex { $0.paragraph.segments.contains { $0.id == active } }.map { (active, $0) }
        }
        guard let index = self.activeRow?.index, let word = self.spoken(in: document.rows[index].paragraph, at: moment) else { return nil }
        var end = 0
        // A long paragraph fills several pages.
        return document.pages.firstIndex { page in
            page.contains { entry in
                guard entry.rowIndex == index else { return false }
                end += entry.text.utf16.count
                return word.location < end
            }
        }
    }

    private func watchMoves() {
        self.moves.forEach(NotificationCenter.default.removeObserver)
        self.moves = []
        guard let scroll else { return }
        for name in [NSScrollView.willStartLiveScrollNotification, NSScrollView.didLiveScrollNotification, NSScrollView.didEndLiveScrollNotification] {
            self.moves.append(NotificationCenter.default.addObserver(forName: name, object: scroll, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.moved(stopping: name == NSScrollView.willStartLiveScrollNotification) }
            })
        }
        scroll.contentView.postsBoundsChangedNotifications = true
        self.moves.append(NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: scroll.contentView, queue: .main) { [weak self] _ in
            // The keys that scroll are not announced as the wheel is.
            MainActor.assumeIsolated { if NSApp.currentEvent?.type == .keyDown { self?.moved(stopping: false) } }
        })
    }

    /// Only the hand of the reader decides where the page stays. Also while the sound is paused: what is read then is
    /// not left for the voice later.
    private func moved(stopping: Bool) {
        guard let scroll, let active = self.playback?.activeSegmentID else { return }
        if stopping { Self.move(scroll, to: scroll.contentView.bounds.origin, animated: false) }
        self.isWaiting = false
        let light = self.lights.allObjects.first { $0.window != nil && $0.spoken != nil && $0.paragraph?.segments.contains { $0.id == active } == true }
        self.isFollowing = light?.spokenLine(on: scroll).map { self.isInSight($0, on: scroll) } ?? false
    }

    /// The part of the page between its bars.
    private func sight(of scroll: NSScrollView) -> CGRect {
        let bounds = scroll.contentView.bounds, top = scroll.contentInsets.top + self.headerHeight
        return CGRect(x: bounds.minX, y: bounds.minY + top, width: bounds.width, height: max(0, bounds.height - top - scroll.contentInsets.bottom))
    }

    private func isInSight(_ place: CGRect, on scroll: NSScrollView) -> Bool {
        let sight = self.sight(of: scroll)
        // Of a piece taller than half the page its beginning is enough.
        return sight.minY <= place.minY && place.minY + min(place.height, sight.height / 2) <= sight.maxY
    }

    private func reveal(_ place: CGRect, on scroll: NSScrollView) {
        guard !self.isInSight(place, on: scroll) else { return }
        let sight = self.sight(of: scroll), clip = scroll.contentView
        // Near the top, so what follows can be read for a while before the page moves again.
        let top = place.minY - sight.height / 5 - (sight.minY - clip.bounds.minY)
        let target = clip.constrainBoundsRect(NSRect(origin: NSPoint(x: clip.bounds.minX, y: top), size: clip.bounds.size))
        Self.move(scroll, to: target.origin, animated: !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
    }

    private static func move(_ scroll: NSScrollView, to origin: NSPoint, animated: Bool) {
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animated ? 0.35 : 0
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            scroll.contentView.animator().setBoundsOrigin(origin)
        }
        scroll.reflectScrolledClipView(scroll.contentView)
    }
}

/// Lies behind the text of a paragraph with the light on the word being said.
struct MeetingSpokenLight: NSViewRepresentable {
    let listening: MeetingTranscriptListening
    let paragraph: MeetingTranscriptExporter.DisplayParagraph
    /// Where the text on this page begins in the paragraph.
    let start: () -> Int
    var text: TranscriptTextReference?
    @Environment(\.theme) private var theme

    func behind(_ text: TranscriptTextReference) -> Self {
        var light = self
        light.text = text
        return light
    }

    func makeNSView(context _: Context) -> SpokenLightView { SpokenLightView() }

    func updateNSView(_ view: SpokenLightView, context _: Context) {
        view.color = NSColor(self.theme.palette.accent)
        view.radius = self.theme.metrics.corners.sm
        view.text = self.text
        view.listening = self.listening
        view.set(self.paragraph, from: self.start)
        self.listening.add(view)
    }

    static func dismantleNSView(_ view: SpokenLightView, coordinator _: ()) {
        view.listening?.remove(view)
        view.listening = nil
    }
}

/// The light itself: a few layers that the system moves, so that the text is never drawn again for it.
final class SpokenLightView: NSView {
    weak var text: TranscriptTextReference?
    weak var listening: MeetingTranscriptListening?
    var isMotionReduced = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }
    var color = NSColor.controlAccentColor { didSet { if self.color != oldValue { self.fill() } } }
    var radius: CGFloat = 0 { didSet { self.parts.forEach { $0.cornerRadius = self.radius } } }
    private(set) var paragraph: MeetingTranscriptExporter.DisplayParagraph?
    /// The word being said, counted in the text on this page.
    private(set) var spoken: NSRange?
    /// Where the light is, or is on its way to.
    private(set) var place: CGRect?
    private var start: () -> Int = { 0 }
    private var knownStart: Int?
    private let veil = CALayer()
    private let parts = SpokenLight.parts.map { _ in CALayer() }
    /// For what is said over several lines: a piece whose words have no times, or a word with a hyphen.
    private let lines = CAShapeLayer()

    init() {
        super.init(frame: .zero)
        self.wantsLayer = true
        self.lines.opacity = 0
        self.layer?.addSublayer(self.lines)
        self.layer?.addSublayer(self.veil)
        for part in self.parts.reversed() {
            part.opacity = 0
            part.cornerCurve = .continuous
            self.veil.addSublayer(part)
        }
        // The parts cover each other and become a veil only together, so their edges cannot be seen inside the light.
        self.parts[0].shadowOpacity = 1
        self.parts[0].shadowRadius = SpokenLight.shadowRadius
        self.parts[0].shadowOffset = SpokenLight.shadowOffset
        self.fill()
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override func hitTest(_: NSPoint) -> NSView? { nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        self.fill()
    }

    override func layout() {
        super.layout()
        Self.withoutMotion { self.veil.frame = self.bounds }
        self.place(animated: false)
        self.listening?.placed(self)
    }

    func set(_ paragraph: MeetingTranscriptExporter.DisplayParagraph, from start: @escaping () -> Int) {
        // Only a light that has shown a word needs the offset of a long, split turn.
        if let previous = self.paragraph, previous.id != paragraph.id || self.knownStart.map({ $0 != start() }) == true {
            self.spoken = nil
            self.place = nil
            Self.withoutMotion {
                for layer in self.veil.sublayers ?? [] {
                    layer.removeAllAnimations()
                    if self.parts.contains(layer) { layer.opacity = 0 } else { layer.removeFromSuperlayer() }
                }
                self.lines.removeAllAnimations()
                self.lines.path = nil
                self.lines.opacity = 0
            }
        }
        self.start = start
        self.knownStart = nil
        self.paragraph = paragraph
    }

    /// `word` counts in the whole paragraph, of which this can be a part.
    func show(_ word: NSRange?, animated: Bool) {
        guard let word, let text = self.text?.view, !text.isFieldOpen else {
            self.spoken = nil
            return self.place(animated: animated)
        }
        let start = self.knownStart ?? self.start()
        self.knownStart = start
        let isHere = word.location >= start && NSMaxRange(word) - start <= (text.string as NSString).length
        self.spoken = isHere ? NSRange(location: word.location - start, length: word.length) : nil
        self.place(animated: animated)
    }

    /// The line of the word being said, as it stands on the page.
    func spokenLine(on scroll: NSScrollView) -> CGRect? {
        guard let page = scroll.documentView, !self.bounds.isEmpty else { return nil }
        let boxes = self.boxes
        guard let first = boxes.first else { return nil }
        let place = boxes.reduce(first) { $0.union($1) }
        return self.convert(CGRect(x: 0, y: place.minY, width: self.bounds.width, height: place.height), to: page)
    }

    private var boxes: [CGRect] {
        guard let spoken = self.spoken, let text = self.text?.view else { return [] }
        return text.boxes(of: spoken).map { self.convert($0, from: text) }
    }

    private func place(animated: Bool) {
        let boxes = self.boxes.map(SpokenLight.around)
        self.move(to: boxes.count == 1 ? boxes[0] : nil, animated: animated)
        if boxes.count > 1 {
            let path = CGMutablePath()
            // Filled at once, so pieces of neighbouring lines that touch do not add up.
            boxes.forEach { path.addRoundedRect(in: $0, cornerWidth: min(self.radius, $0.width / 2), cornerHeight: min(self.radius, $0.height / 2)) }
            Self.withoutMotion { self.lines.path = path }
        }
        let opacity: Float = boxes.count > 1 ? 1 : 0
        if self.lines.opacity != opacity { self.fade(self.lines, to: opacity, in: animated ? SpokenLight.leaving : 0) }
    }

    /// Goes to a word. Without a place the light goes out where it is.
    private func move(to place: CGRect?, animated: Bool) {
        guard place != self.place else { return }
        let last = self.place
        self.place = place
        guard let place else { return self.parts.forEach { self.fade($0, to: 0, in: animated ? SpokenLight.fading : 0) } }
        guard animated, self.window != nil, !self.isMotionReduced() else {
            for (layer, part) in zip(self.parts, SpokenLight.parts) {
                Self.withoutMotion {
                    layer.removeAnimation(forKey: "position")
                    layer.removeAnimation(forKey: "bounds")
                    layer.frame = place
                }
                self.fade(layer, to: Float(part.alpha), in: animated ? SpokenLight.appearing : 0)
            }
            return
        }
        let step = SpokenLight.step(from: last, to: place)
        if let step, let last { self.leave(last, by: step) }
        for (layer, part) in zip(self.parts, SpokenLight.parts) {
            let shown = layer.presentation() ?? layer
            let from = step.map { place.offsetBy(dx: -$0, dy: 0) } ?? shown.frame, opacity = step == nil ? shown.opacity : 0
            Self.withoutMotion {
                layer.frame = place
                layer.opacity = Float(part.alpha)
            }
            for (key, value) in [("position", NSValue(point: CGPoint(x: from.midX, y: from.midY))),
                                 ("bounds", NSValue(rect: CGRect(origin: .zero, size: from.size))), ("opacity", opacity as NSNumber)] {
                let spring = CASpringAnimation(perceptualDuration: part.duration, bounce: part.bounce)
                spring.keyPath = key
                spring.fromValue = value
                spring.duration = spring.settlingDuration
                layer.add(spring, forKey: key)
            }
        }
    }

    private func leave(_ last: CGRect, by step: CGFloat) {
        let copy = CALayer()
        Self.withoutMotion {
            copy.frame = last.offsetBy(dx: step, dy: 0)
            copy.opacity = 0
            copy.backgroundColor = self.parts[0].backgroundColor
            copy.cornerRadius = self.radius
            copy.cornerCurve = .continuous
            self.veil.insertSublayer(copy, at: 0)
        }
        CATransaction.begin()
        CATransaction.setCompletionBlock { copy.removeFromSuperlayer() }
        for (key, value) in [("position.x", last.midX as NSNumber), ("opacity", 1 as NSNumber)] {
            let animation = CABasicAnimation(keyPath: key)
            animation.fromValue = value
            animation.duration = SpokenLight.leaving
            animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
            copy.add(animation, forKey: key)
        }
        CATransaction.commit()
    }

    private func fade(_ layer: CALayer, to opacity: Float, in duration: TimeInterval) {
        let shown = layer.presentation()?.opacity ?? layer.opacity
        layer.removeAnimation(forKey: "opacity")
        Self.withoutMotion { layer.opacity = opacity }
        guard duration > 0 else { return }
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = shown
        animation.duration = duration
        layer.add(animation, forKey: "opacity")
    }

    private static func withoutMotion(_ change: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        change()
        CATransaction.commit()
    }

    /// A layer keeps the color it was given, so it is taken for the appearance of this window, not of the whole app.
    private func fill() {
        let isDark = self.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        self.effectiveAppearance.performAsCurrentDrawingAppearance {
            Self.withoutMotion {
                self.veil.opacity = Float(SpokenLight.veil(isDark: isDark))
                self.parts.forEach { $0.backgroundColor = self.color.cgColor }
                self.parts[0].shadowColor = self.color.cgColor
                self.lines.fillColor = self.color.withAlphaComponent(SpokenLight.still(isDark: isDark)).cgColor
            }
        }
    }
}
