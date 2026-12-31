import Combine
import UIKit

/// Keeps the word being said in sight while the recording plays. A person who moves the page away reads on
/// undisturbed, until the word is in sight again or they choose another moment of the recording.
@MainActor
final class MobileTranscriptFollowing {
    /// Brings a paragraph that is too far away to have a text on the page yet.
    var bring: (MeetingTranscriptSegmentID) -> Void = { _ in }
    private(set) var isFollowing = true
    /// Something on the page is being typed into, so the page stays with it.
    var isHeld = false
    private let texts = NSHashTable<MobileTranscriptTextView>.weakObjects()
    private weak var playback: MeetingSegmentPlayback?
    private weak var page: UIScrollView? {
        didSet {
            guard self.page !== oldValue else { return }
            // Also while the sound is paused: what is read then is not left for the voice later.
            self.moves = self.page?.publisher(for: \.contentOffset).sink { [weak self] _ in
                MainActor.assumeIsolated { self?.moved() }
            }
        }
    }
    private var moves: AnyCancellable?
    private var changes: AnyCancellable?
    private var seenJumps = 0
    private var shown: Spoken?
    /// The text of the word was not there yet when it had to be shown.
    private var isWaiting = false

    /// The page moves by lines, so it can come to rest while the words go on.
    private struct Spoken: Equatable {
        let segment: MeetingTranscriptSegmentID
        let line: CGFloat?
    }

    func follow(_ playback: MeetingSegmentPlayback) {
        guard playback !== self.playback else { return }
        self.playback = playback
        self.seenJumps = playback.seekRevision
        // The values arrive before they are set, so they are read a moment later.
        self.changes = Publishers.Merge(playback.$activeSegmentID.map { _ in }, playback.progress.$elapsed.map { _ in })
            .receive(on: DispatchQueue.main).sink { [weak self] in self?.update() }
    }

    /// The page rests at the last words, give or take a line.
    var isAtEnd: Bool {
        guard let page = self.texts.allObjects.lazy.compactMap({ $0.window == nil ? nil : $0.page }).first else { return false }
        return page.contentOffset.y + page.bounds.height - page.adjustedContentInset.bottom >= page.contentSize.height - 40
    }

    /// Texts come and go while a long page moves.
    func add(_ text: MobileTranscriptTextView) { self.texts.add(text) }

    /// A text that has just come has a place only now.
    func placed(_ text: MobileTranscriptTextView) {
        if self.isWaiting, !text.bounds.isEmpty { DispatchQueue.main.async { [weak self] in self?.update() } }
    }

    private func update() {
        guard let playback, let active = playback.activeSegmentID else {
            (self.shown, self.isWaiting, self.isFollowing) = (nil, false, true)
            return
        }
        let text = self.text(of: active)
        text?.follow()
        if let page = text?.page { self.page = page }
        let place = self.page.flatMap { page in text?.spokenLine(on: page).map { (page, $0) } }
        let spoken = Spoken(segment: active, line: place?.1.minY), isJump = playback.seekRevision != self.seenJumps
        self.seenJumps = playback.seekRevision
        if isJump { self.isFollowing = true }
        if isJump || self.isWaiting || spoken != self.shown {
            self.shown = spoken
            // Someone who moves through the page with VoiceOver is not carried away by the sound.
            guard self.isFollowing, isJump || self.isWaiting || !(self.isHeld || UIAccessibility.isVoiceOverRunning) else { return }
            guard let place else {
                // At its end nothing is being said, so a text on the page can be without a word.
                let isMissing = text?.bounds.isEmpty ?? true
                if isMissing, !self.isWaiting { self.bring(active) }
                self.isWaiting = isMissing
                return
            }
            self.isWaiting = false
            Self.reveal(place.1, on: place.0)
        } else if let place, Self.isInSight(place.1, on: place.0) {
            self.isFollowing = true
        }
    }

    private func text(of active: MeetingTranscriptSegmentID) -> MobileTranscriptTextView? {
        self.texts.allObjects.first { $0.window != nil && $0.holds(active) }
    }

    /// Only a hand on the page decides where it stays.
    private func moved() {
        guard let page, page.isTracking || page.isDecelerating, let active = self.playback?.activeSegmentID else { return }
        self.isWaiting = false
        self.isFollowing = self.text(of: active)?.spokenLine(on: page).map { Self.isInSight($0, on: page) } ?? false
    }

    /// The part of the page between its bars.
    private static func sight(of page: UIScrollView) -> CGRect { page.bounds.inset(by: page.adjustedContentInset) }

    private static func isInSight(_ place: CGRect, on page: UIScrollView) -> Bool {
        let sight = self.sight(of: page)
        // Of a piece taller than half the page its beginning is enough.
        return sight.contains(CGRect(x: sight.minX, y: place.minY, width: 1, height: min(place.height, sight.height / 2)))
    }

    private static func reveal(_ place: CGRect, on page: UIScrollView) {
        guard !page.isTracking else { return }
        // A movement still under way leads to an earlier place, and away from this one even if it is in sight now.
        if !page.isDecelerating { page.setContentOffset(page.contentOffset, animated: false) }
        guard !self.isInSight(place, on: page) else { return }
        let inset = page.adjustedContentInset, sight = self.sight(of: page)
        // Near the top, so what follows can be read for a while before the page moves again.
        let top = place.minY - sight.height / 5 - inset.top
        let end = max(-inset.top, page.contentSize.height + inset.bottom - page.bounds.height)
        page.setContentOffset(CGPoint(x: page.contentOffset.x, y: min(max(top, -inset.top), end)),
                              animated: !UIAccessibility.isReduceMotionEnabled)
    }
}
