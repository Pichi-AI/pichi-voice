import AppKit
import Combine
import SwiftUI

/// The sound of a text and the player its page shows for it. A click on a word plays from it.
struct TranscriptSound {
    /// Opens the player and plays from the word at this place of the text.
    let play: (NSRange) -> Void
    /// Pauses or goes on, and answers whether it did.
    let setPaused: (Bool) -> Bool
    let isPlayerOpen: () -> Bool
    let closePlayer: () -> Void
    /// A dictation or a meeting recording would hear it. A click and the space bar start nothing then, as without a
    /// sound. The buttons of the page still do: nobody presses them by accident.
    var isHeard: () -> Bool = { MicrophoneUse.shared.isActive }
    /// The page shows which word is being said, so the clicked one is not highlighted as well.
    var marksWords = false
}

/// Leads what is drawn behind a text to the places of its words.
@MainActor final class TranscriptTextReference: ObservableObject {
    fileprivate(set) weak var view: DictionarySelectableTextView?
}

extension EnvironmentValues {
    @Entry var transcriptTextReference: TranscriptTextReference?
}

/// A transcript can opt into a temporary word editor. The owner of the text checks
/// and persists the exact occurrence without changing the original model bytes.
struct DictionarySelectableTranscript: NSViewRepresentable {
    let text: NSAttributedString
    var inlineEditingEnabled = false
    /// Only saving waits while the owner is busy; an open field keeps its draft.
    var savingEnabled = true
    /// The owner's context menu opens instead of the text's own one. A new `editRequest` from it
    /// opens the word that menu was asked for, or hands the words to the keyboard.
    var usesOwnerMenu = false
    var editRequest = 0
    var fragmentRanges: [NSRange] = []
    var interactionIdentity = ""
    var accentColor: NSColor = .controlAccentColor
    var editorBackgroundColor: NSColor = .textBackgroundColor
    var editorTextColor: NSColor = .textColor
    var onBeginEdit: ((NSRange) -> Bool)?
    var onEndEdit: (() -> Void)?
    var onEdit: ((NSRange, String) -> Bool)?
    /// Stores a correction that takes time and answers nil, or tells why it was refused. The typed words stand in the
    /// text at once. A refused correction opens the field again with its draft, where a refused `onEdit` closes it.
    var onSave: ((DictionaryInlineTextEdit, String) async -> String?)?
    /// Hears why. The typed words come along when their field is gone by then and nothing else has them any more.
    var onRefuse: ((_ reason: String, _ lostWords: String?) -> Void)?
    var onConfirmFragment: ((NSRange) -> Void)?
    /// Nil where the sound was not kept: a click only chooses its word then.
    var sound: TranscriptSound?
    /// Teaches the dictionary a word without changing the text. Nil leaves it out of the menu.
    let onCorrect: ((NSRange) -> Void)?

    func makeNSView(context: Context) -> DictionarySelectableTextView {
        let view = DictionarySelectableTextView(frame: .zero)
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = true
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        // SwiftUI gives the frame. Telling the whole application about each one slows a page of paragraphs down.
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = false
        view.postsFrameChangedNotifications = false
        view.setAccessibilityIdentifier("transcript.words")
        view.editRequest = self.editRequest
        return view
    }

    func updateNSView(_ view: DictionarySelectableTextView, context: Context) {
        view.pageEnds = context.environment.transcriptPageEnds
        context.environment.transcriptTextReference?.view = view
        self.configure(view)
        view.updateDisplayedText(self.text, fragments: self.fragmentRanges)
        view.show(context.environment.transcriptSearch)
        view.answer(editRequest: self.editRequest)
    }

    func configure(_ view: DictionarySelectableTextView) {
        view.onCorrect = self.onCorrect
        view.onBeginEdit = self.onBeginEdit
        view.onEndEdit = self.onEndEdit
        view.onEdit = self.onEdit
        view.onSave = self.onSave
        view.onRefuse = self.onRefuse
        view.onConfirmFragment = self.onConfirmFragment
        view.sound = self.sound
        view.savingEnabled = self.savingEnabled
        view.usesOwnerMenu = self.usesOwnerMenu
        view.configureInlineEditing(
            enabled: self.inlineEditingEnabled,
            identity: self.interactionIdentity,
            accentColor: self.accentColor,
            backgroundColor: self.editorBackgroundColor,
            textColor: self.editorTextColor
        )
        view.updateToolTip()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: DictionarySelectableTextView, context: Context) -> CGSize? {
        guard let width = proposal.width, width.isFinite, width > 0 else { return nil }
        return CGSize(width: width, height: view.measuredHeight(for: width))
    }

    static func dismantleNSView(_ view: DictionarySelectableTextView, coordinator: ()) {
        view.closeDuringUpdate()
        view.onCorrect = nil
        view.onEdit = nil
        view.onSave = nil
        view.onRefuse = nil
        view.onConfirmFragment = nil
        view.sound = nil
        view.onBeginEdit = nil
        view.onEndEdit = nil
    }
}

/// The way to the ends of a page that builds its rows only when they come into view. SwiftUI alone knows it: AppKit has
/// a guess of how tall such a page is, so it can stop short of an end or leave the page empty.
@MainActor final class TranscriptPageEnds: ObservableObject {
    @Published fileprivate var presses = 0
    fileprivate var edge = Edge.top
    fileprivate var pageHeight: CGFloat = 0

    func lead(to edge: Edge) {
        self.edge = edge
        self.presses += 1
    }
}

private struct TranscriptPageEndsKey: EnvironmentKey {
    static let defaultValue: TranscriptPageEnds? = nil
}

extension EnvironmentValues {
    @Entry var transcriptEndRequested = false

    var transcriptPageEnds: TranscriptPageEnds? {
        get { self[TranscriptPageEndsKey.self] }
        set { self[TranscriptPageEndsKey.self] = newValue }
    }
}

extension View {
    /// Belongs on a scroll view with lazy rows of text: Home, End and Command with an arrow reach its ends from each of them.
    /// Without some padding around the rows SwiftUI can take its guess for the end and stop there.
    func pageKeysReachItsEnds(lastRow: (some Hashable)?) -> some View { self.modifier(LazyPageEnds(lastRow: lastRow)) }
}

private struct LazyPageEnds<Row: Hashable>: ViewModifier {
    let lastRow: Row?
    @StateObject private var ends = TranscriptPageEnds()
    @State private var position = ScrollPosition()

    func body(content: Content) -> some View {
        ScrollViewReader { proxy in
            content.scrollPosition(self.$position).environment(\.transcriptPageEnds, self.ends)
                // Only a page that is laid out whole waits for this. Lazy rows are not built anew while the way to the end is found.
                .environment(\.transcriptEndRequested, self.lastRow == nil && self.ends.presses > 0 && self.ends.edge == .bottom)
                .onScrollGeometryChange(for: CGFloat.self, of: \.contentSize.height) { self.ends.pageHeight = $1 }
                .task(id: self.ends.presses) {
                    guard self.ends.presses > 0 else { return }
                    if self.ends.edge == .bottom, let lastRow = self.lastRow {
                        // SwiftUI guesses too, but it knows the last row by its name. Each try builds rows nearer to it,
                        // and the page has another height then.
                        var height: CGFloat?, tries = 0
                        while height != self.ends.pageHeight, tries < 10 {
                            (height, tries) = (self.ends.pageHeight, tries + 1)
                            proxy.scrollTo(lastRow, anchor: .bottom)
                            try? await Task.sleep(for: .milliseconds(30))
                            if Task.isCancelled { return }
                        }
                    }
                    self.position.scrollTo(edge: self.ends.edge)
                }
        }
    }
}

final class DictionarySelectableTextView: NSTextView, NSTextFieldDelegate {
    var onCorrect: ((NSRange) -> Void)?
    var onBeginEdit: ((NSRange) -> Bool)?
    var onEndEdit: (() -> Void)?
    var onEdit: ((NSRange, String) -> Bool)?
    var onSave: ((DictionaryInlineTextEdit, String) async -> String?)?
    var onRefuse: ((String, String?) -> Void)?
    var onConfirmFragment: ((NSRange) -> Void)?
    var sound: TranscriptSound?
    var savingEnabled = true { didSet { self.updateEditorButtons() } }
    var usesOwnerMenu = false
    var editRequest = 0
    /// Nil on a page whose height is known, so AppKit finds its ends.
    var pageEnds: TranscriptPageEnds?
    var pasteboard = NSPasteboard.general
    private(set) var inlineEdit: DictionaryInlineTextEdit?
    private(set) var inlineEditor: NSTextField?
    /// A clicked word, words chosen with the keyboard, or a dragged piece too long for the field. They stay
    /// highlighted, Command-C copies them and Return opens them.
    private(set) var chosenRange: NSRange?
    private var choiceAnchor: NSRange?
    private var choiceEnd: NSRange?
    private var menuRange: NSRange?
    private var opensFromKeyboard = false
    private var saveState = SaveState.draft {
        didSet { if (oldValue == .draft) != (self.saveState == .draft) { self.foundWords = nil } }
    }
    /// What the owner has shown since the field opened, when that is another text.
    private var replacedText: (text: NSAttributedString, fragments: [NSRange])?
    /// The owner has shown the typed words. From then on its text alone counts, also when it takes them back.
    private var isTakenOver = false
    private var measuredHeights: [CGFloat: CGFloat] = [:]
    /// What `show` put on the screen last. The text storage adds attributes of its own to it.
    private var shownText = NSAttributedString()
    private var editorContainer: NSView?
    private var sourceText = NSAttributedString(string: "")
    private var groupedRanges: [NSRange] = []
    private var dismissMouseMonitor: Any?
    private var resignKeyObserver: NSObjectProtocol?
    private var isUpdatingEditorLayout = false
    private var tracking: NSTrackingArea?
    /// Found when the pointer or the keyboard first needs them: most paragraphs of a page are only read.
    private var foundWords: [NSRange]? { didSet { if self.foundWords == nil { self.searchedPlaces = nil } } }
    private var search: TranscriptSearch?
    private var searchedPlaces: [NSRange]?
    private var hoveredRange: NSRange?
    private var dragAnchor: NSRange?
    private var draggedRange: NSRange?
    private var lastDrag: NSEvent?
    private var gestureGeneration: UInt64 = 0
    private var secondClickMonitor: Any?
    /// The words whose sound began last. The space bar goes on with it until other words are chosen.
    private var playedRange: NSRange?
    /// What the first click of a double click did. The reader did not want that.
    private enum FirstClick { case nothing, played, openedPlayer }
    private var firstClick = FirstClick.nothing
    /// The character it was made at.
    private var clickedPlace: Int?
    private var inlineEditingEnabled = false
    private(set) var interactionIdentity = ""
    private var accentColor = NSColor.controlAccentColor
    private var editorBackgroundColor = NSColor.textBackgroundColor
    private var editorTextColor = NSColor.textColor

    /// What was typed stands in the text from Return on. The field waits unseen until the corrected text arrives,
    /// so the old word never returns to the screen, and a refusal finds the draft untouched. Meanwhile words are
    /// pointed at as usual, and the next field opens as soon as that text is here.
    private enum SaveState { case draft, saving, stored }

    private var keepsDraft: Bool { self.onSave != nil }
    var isFieldOpen: Bool { self.inlineEdit != nil && self.saveState == .draft }
    /// The words on the screen. Typed ones count from Return on.
    private var readableText: NSAttributedString { self.saveState == .draft ? self.sourceText : self.shownText }
    private var isUntouched: Bool { self.saveState == .draft && self.inlineEditor?.stringValue == self.inlineEdit?.heardText }
    /// What a word may start now.
    private var startableSound: TranscriptSound? { self.sound?.isHeard() == false ? self.sound : nil }

    func configureInlineEditing(
        enabled: Bool, identity: String, accentColor: NSColor,
        backgroundColor: NSColor, textColor: NSColor
    ) {
        // SwiftUI also updates a text for reasons of the page around it, many times a second while audio plays.
        guard enabled != self.inlineEditingEnabled || identity != self.interactionIdentity || accentColor != self.accentColor
            || backgroundColor != self.editorBackgroundColor || textColor != self.editorTextColor else { return }
        if !enabled || identity != self.interactionIdentity {
            // What is being stored finds its field again if it is refused, although nothing may be corrected meanwhile.
            if identity != self.interactionIdentity || self.saveState == .draft { self.closeDuringUpdate() }
            self.forgetPointing()
        }
        self.inlineEditingEnabled = enabled
        self.isSelectable = !enabled
        if enabled || identity != self.interactionIdentity { self.setSelectedRange(NSRange(location: 0, length: 0)) }
        self.interactionIdentity = identity
        self.accentColor = accentColor
        self.editorBackgroundColor = backgroundColor
        self.editorTextColor = textColor
        self.inlineEditor?.backgroundColor = backgroundColor
        self.inlineEditor?.textColor = textColor
        self.fillEditorContainer()
        self.window?.invalidateCursorRects(for: self)
        self.needsDisplay = true
    }

    /// A layer keeps the color it was given, so it is taken for the appearance of this window, not of the whole app.
    private func fillEditorContainer() {
        self.effectiveAppearance.performAsCurrentDrawingAppearance {
            self.editorContainer?.layer?.backgroundColor = self.editorBackgroundColor.cgColor
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        self.fillEditorContainer()
    }

    func updateDisplayedText(_ text: NSAttributedString, fragments: [NSRange] = []) {
        let groups = fragments.filter { DictionaryInlineTextEdit(sourceText: text.string, range: $0) != nil }
        let wasReplaced = self.replacedText != nil
        self.replacedText = nil
        guard wasReplaced || !self.sourceText.isEqual(to: text) || groups != self.groupedRanges else { return }
        // Words typed here and stored since are on the screen already, with whatever is pointed at among them.
        let isShown = self.shownText.string == text.string && groups == self.groupedRanges
        if wasReplaced || self.sourceText.string != text.string || groups != self.groupedRanges {
            if self.inlineEdit != nil, self.keepsDraft {
                // The draft outlives the text under it. The owner refuses to save it over other words.
                self.replacedText = (text, fragments)
                switch self.saveState {
                case .draft: break
                case .saving:
                    // Another paragraph can have joined the corrected one meanwhile, so it need not be equal.
                    self.isTakenOver = self.isTakenOver || self.typedText.isEmpty || text.string.contains(self.typedText)
                    if !isShown { self.keepPlace { self.updateEditorLayout() } }
                case .stored: self.closeDuringUpdate()
                }
                return
            }
            if self.inlineEdit != nil { self.cancelInlineEdit(notify: false) }
        }
        let selection = self.selectedRange()
        self.sourceText = NSAttributedString(attributedString: text)
        self.groupedRanges = groups
        self.foundWords = nil
        if !isShown { self.keepPlace() }
        if self.inlineEdit != nil {
            self.updateEditorLayout()
        } else {
            self.show(text)
            if !self.inlineEditingEnabled, selection.location <= text.length, selection.length <= text.length - selection.location {
                self.setSelectedRange(selection)
            }
        }
        self.invalidateIntrinsicContentSize()
    }

    /// The keyboard stays at its place when the words there change.
    private func keepPlace(whileChanging change: () -> Void = {}) {
        let place = self.chosenRange?.location
        self.forgetPointing()
        change()
        self.foundWords = nil
        if let place { self.choose(self.word(upTo: place)) }
    }

    /// Replaces only the part that differs: a transcript of several hours keeps its layout and the reader's place.
    private func show(_ text: NSAttributedString) {
        self.measuredHeights.removeAll()
        let shown = self.shownText
        self.shownText = text
        guard let storage = self.textStorage else { return }
        guard storage.length == shown.length, let change = Self.change(from: shown, to: text) else {
            storage.setAttributedString(text)
            return
        }
        guard change.old.length > 0 || change.new.length > 0 else { return }
        storage.replaceCharacters(in: change.old, with: text.attributedSubstring(from: change.new))
    }

    /// The one range two texts differ in, or nil when their attributes differ outside it too.
    static func change(from old: NSAttributedString, to new: NSAttributedString) -> (old: NSRange, new: NSRange)? {
        let oldText = old.string as NSString, newText = new.string as NSString
        let limit = min(oldText.length, newText.length)
        var start = 0
        while start < limit, oldText.character(at: start) == newText.character(at: start) { start += 1 }
        // A change begins and ends between whole characters, never inside an emoji.
        if start < oldText.length { start = min(start, oldText.rangeOfComposedCharacterSequence(at: start).location) }
        if start < newText.length { start = min(start, newText.rangeOfComposedCharacterSequence(at: start).location) }
        var tail = 0
        while tail < limit - start,
              oldText.character(at: oldText.length - tail - 1) == newText.character(at: newText.length - tail - 1) { tail += 1 }
        for text in [oldText, newText] where tail > 0 {
            let first = text.rangeOfComposedCharacterSequence(at: text.length - tail)
            if first.location < text.length - tail { tail = text.length - NSMaxRange(first) }
        }
        let head = NSRange(location: 0, length: start)
        guard old.attributedSubstring(from: head).isEqual(to: new.attributedSubstring(from: head)),
              old.attributedSubstring(from: NSRange(location: oldText.length - tail, length: tail))
                  .isEqual(to: new.attributedSubstring(from: NSRange(location: newText.length - tail, length: tail))) else { return nil }
        return (NSRange(location: start, length: oldText.length - tail - start),
                NSRange(location: start, length: newText.length - tail - start))
    }

    /// SwiftUI can measure several proposals after assigning the final frame.
    /// Measuring the live container would leave it wrapped at the last probe's
    /// width even though the displayed text view has a different width.
    func measuredHeight(for width: CGFloat) -> CGFloat {
        if let height = self.measuredHeights[width] { return height }
        let height = max(22, ceil(self.usedHeight(for: width)))
        self.measuredHeights[width] = height
        return height
    }

    private func usedHeight(for width: CGFloat) -> CGFloat {
        // A new text takes the first width it is measured for, so a page of paragraphs is laid out only once.
        if self.frame.width == 0 { self.setFrameSize(NSSize(width: width, height: self.frame.height)) }
        if self.frame.width == width, let manager = self.layoutManager, let container = self.textContainer {
            manager.ensureLayout(for: container)
            return manager.usedRect(for: container).height
        }
        let storage = NSTextStorage(attributedString: self.attributedString())
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
        manager.ensureLayout(for: container)
        return manager.usedRect(for: container).height
    }

    override func layout() {
        super.layout()
        self.positionEditor()
    }

    override func setFrameSize(_ newSize: NSSize) {
        let widthChanged = abs(newSize.width - self.bounds.width) > 0.5
        super.setFrameSize(newSize)
        // The words follow the width through the notification that `makeNSView` turns off.
        if !self.postsFrameChangedNotifications, let container = self.textContainer, container.size.width != newSize.width {
            container.size.width = newSize.width
        }
        if widthChanged, self.inlineEdit != nil { self.updateEditorLayout() }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { self.removeTrackingArea(tracking) }
        let tracking = NSTrackingArea(
            rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self, userInfo: nil
        )
        self.addTrackingArea(tracking)
        self.tracking = tracking
    }

    override var acceptsFirstResponder: Bool { self.inlineEditingEnabled || super.acceptsFirstResponder }

    override func resetCursorRects() {
        if self.inlineEditingEnabled {
            // The transcript is a set of clickable fragments. Its child field
            // editor still owns the normal insertion cursor while editing.
            self.addHandCursor()
        } else {
            super.resetCursorRects()
        }
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        // A recording can have begun or ended meanwhile.
        self.updateToolTip()
    }

    override func mouseMoved(with event: NSEvent) {
        guard self.inlineEditingEnabled, !self.isFieldOpen else { return }
        let range = self.wordRange(at: self.convert(event.locationInWindow, from: nil))
        guard range != self.hoveredRange else { return }
        self.hoveredRange = range
        self.updateToolTip()
        self.needsDisplay = true
    }

    override func mouseExited(with event: NSEvent) {
        self.hoveredRange = nil
        self.updateToolTip()
        self.needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        // NSTextView skips drawBackground when drawsBackground is false.
        // Paint the decoration before native glyphs, without changing source attributes.
        if !self.isFieldOpen, let manager = self.layoutManager, let container = self.textContainer {
            let searched = self.searchedRanges(in: dirtyRect)
            for (index, range) in (searched + self.highlightedRanges).enumerated() {
                // What was searched for only stands out. What a click would take has an outline too.
                let isSearched = index < searched.count
                let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                self.accentColor.withAlphaComponent(isSearched ? 0.16 : 0.26).setFill()
                manager.enumerateEnclosingRects(forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0),
                                               in: container) { box, _ in
                    let highlight = box.offsetBy(dx: self.textContainerOrigin.x, dy: self.textContainerOrigin.y)
                        .insetBy(dx: -2, dy: -1)
                    let path = NSBezierPath(roundedRect: highlight, xRadius: 3, yRadius: 3)
                    path.fill()
                    guard !isSearched else { return }
                    self.accentColor.withAlphaComponent(0.55).setStroke()
                    path.lineWidth = 0.75
                    path.stroke()
                }
            }
        }
        super.draw(dirtyRect)
    }

    /// The chosen words, and the word under the pointer that the next click would take instead.
    var highlightedRanges: [NSRange] {
        if let draggedRange { return [draggedRange] }
        guard let chosenRange, self.sound?.marksWords != true || chosenRange != self.playedRange else { return [self.hoveredRange].compactMap { $0 } }
        guard let hoveredRange, NSIntersectionRange(chosenRange, hoveredRange).length == 0 else { return [chosenRange] }
        return [chosenRange, hoveredRange]
    }

    /// Nil when this text was not opened from a search.
    func show(_ search: TranscriptSearch?) {
        if self.search !== search {
            self.search = search
            self.searchedPlaces = nil
            self.needsDisplay = true
        }
        if let search, !self.searchedRanges.isEmpty { search.lead(to: self) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        self.show(self.search)
    }

    /// Every place of the words that the reader searched for.
    var searchedRanges: [NSRange] {
        guard let search = self.search else { return [] }
        if let places = self.searchedPlaces { return places }
        let places = search.places(in: self.readableText.string)?.ranges ?? []
        self.searchedPlaces = places
        return places
    }

    /// A transcript of several hours can hold thousands of them. Only its visible part is laid out.
    private func searchedRanges(in rect: NSRect) -> [NSRange] {
        guard !self.searchedRanges.isEmpty, let manager = self.layoutManager, let container = self.textContainer else { return [] }
        let origin = self.textContainerOrigin
        let glyphs = manager.glyphRange(forBoundingRect: rect.offsetBy(dx: -origin.x, dy: -origin.y), in: container)
        let shown = manager.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        return self.searchedRanges.filter { NSIntersectionRange($0, shown).length > 0 }
    }

    /// They come to the middle of the page, with what was said around them.
    func scrollToSearchedWords() {
        guard let range = self.searchedRanges.first else { return }
        // Where the end of a long text is stays an estimate until it is laid out that far.
        self.layoutManager?.ensureLayout(forCharacterRange: NSRange(location: 0, length: NSMaxRange(range)))
        guard let box = self.boundingBox(of: range) else { return }
        self.scrollToVisible(box.insetBy(dx: 0, dy: -(self.enclosingScrollView?.contentView.bounds.height ?? 0) / 3))
    }

    override func mouseDown(with event: NSEvent) {
        let point = self.convert(event.locationInWindow, from: nil)
        if event.clickCount < 2 { self.clickedPlace = self.characterIndex(at: point) }
        guard self.inlineEditingEnabled else {
            // The text has moved since the first click, so AppKit would take another paragraph.
            if event.clickCount > 2, let paragraph = self.clickedParagraph(at: point), paragraph != self.paragraph(at: self.characterIndex(at: point)) {
                self.setSelectedRange(paragraph)
                return
            }
            // Returns when the button is up again and the text has selected what was dragged over.
            super.mouseDown(with: event)
            if event.clickCount > 1 { self.takeBackPlaying() } else { self.firstClick = .nothing }
            if event.clickCount == 1, self.selectedRange().length == 0, !event.modifierFlags.contains(.control), let clicked = self.wordRange(at: point) {
                self.playClicked(clicked)
                self.awaitSecondClick(on: clicked)
            }
            return
        }
        // AppKit offers a Control-click to this text alone. As a right click it reaches the owner's menu too.
        if self.usesOwnerMenu, event.modifierFlags.contains(.control) { self.rightMouseDown(with: event); return }
        let wasOpen = self.isFieldOpen
        if wasOpen { self.cancelInlineWord() }
        // The third click takes the paragraph as in any other text. The field of a double click gives way to it.
        if event.clickCount > 2 {
            self.clearFragmentDrag()
            self.choose(self.clickedParagraph(at: point))
            return
        }
        if wasOpen { return }
        if event.clickCount > 1 { self.takeBackPlaying() } else { self.firstClick = .nothing }
        let anchor = event.modifierFlags.contains(.shift) ? self.choiceAnchor : nil
        self.clearFragmentDrag()
        self.choose(nil)
        // A click with Shift takes everything up to it.
        if let anchor, let end = self.dragEndpoint(at: point) { self.choose(NSUnionRange(anchor, end), from: anchor); return }
        guard let clicked = self.wordRange(at: point) else { return }
        self.window?.makeFirstResponder(self)
        self.dragAnchor = clicked
        self.draggedRange = clicked
        self.needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard self.inlineEditingEnabled else { super.mouseDragged(with: event); return }
        let point = self.convert(event.locationInWindow, from: nil)
        guard let anchor = self.dragAnchor, let end = self.dragEndpoint(at: point) else { return }
        self.draggedRange = NSUnionRange(anchor, end)
        self.needsDisplay = true
        self.lastDrag = event
        // The page around a paragraph stays as soon as the end of the paragraph is in view.
        let sight = self.visibleRect
        guard point.y > sight.midY ? self.bounds.maxY > sight.maxY : self.bounds.minY < sight.minY + self.headerRoom else { return }
        // A pointer that rests beyond the edge tells nothing more, and the text scrolls on all the same.
        guard self.autoscroll(with: event) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            if let self, self.lastDrag === event { self.mouseDragged(with: event) }
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard self.inlineEditingEnabled else { super.mouseUp(with: event); return }
        guard let range = self.draggedRange else { return }
        let anchor = self.dragAnchor, isClick = event.clickCount < 2 && range == anchor
        self.clearFragmentDrag()
        if isClick {
            self.choose(range)
            self.playClicked(range)
            self.awaitSecondClick(on: range)
            return
        }
        self.correct(range, from: anchor)
    }

    private func correct(_ range: NSRange, from anchor: NSRange? = nil) {
        let source = self.readableText.string
        guard DictionaryInlineTextEdit(sourceText: source, range: range) != nil else {
            // More than one field takes: keep it highlighted, ready to be copied.
            self.choose(range, from: anchor)
            return
        }
        // Finish this gesture before handing focus to the actual text field.
        let identity = self.interactionIdentity
        let generation = self.gestureGeneration
        DispatchQueue.main.async { [weak self] in
            guard let self, self.gestureGeneration == generation,
                  self.readableText.string == source, self.interactionIdentity == identity else { return }
            self.open(range)
        }
    }

    private func play(_ range: NSRange) {
        guard let sound = self.startableSound else { return }
        self.playedRange = range
        sound.play(range)
        // The player opens under the text and can cover its last lines.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            guard let self, self.playedRange == range, let box = self.boundingBox(of: range) else { return }
            self.scrollToVisible(box)
        }
    }

    private func playClicked(_ range: NSRange) {
        guard let sound = self.startableSound else { return }
        self.firstClick = sound.isPlayerOpen() ? .played : .openedPlayer
        self.play(range)
    }

    /// The second click wants the word, not its sound.
    private func takeBackPlaying() {
        switch self.firstClick {
        case .nothing: break
        case .played: _ = self.sound?.setPaused(true)
        case .openedPlayer: self.sound?.closePlayer()
        }
        self.firstClick = .nothing
    }

    /// The first click plays at once instead of waiting whether a second one follows. The player that opens for it can
    /// cover or move the word by then, and the second click still means the word of the first.
    private func awaitSecondClick(on range: NSRange) {
        self.stopAwaitingSecondClick()
        guard self.startableSound != nil else { return }
        self.secondClickMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            guard let self else { return event }
            self.stopAwaitingSecondClick()
            let point = self.convert(event.locationInWindow, from: nil)
            guard event.clickCount == 2, event.window === self.window, self.playedRange == range,
                  !self.visibleRect.contains(point) || self.wordRange(at: point) != range else { return event }
            self.takeBackPlaying()
            // A text that is only read has no field, so there the word is selected.
            if self.inlineEditingEnabled { self.correct(range) } else { self.setSelectedRange(range) }
            return nil
        }
        let generation = self.gestureGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + NSEvent.doubleClickInterval) { [weak self] in
            if self?.gestureGeneration == generation { self?.stopAwaitingSecondClick() }
        }
    }

    private func stopAwaitingSecondClick() {
        if let monitor = self.secondClickMonitor { NSEvent.removeMonitor(monitor) }
        self.secondClickMonitor = nil
    }

    override func rightMouseDown(with event: NSEvent) {
        super.rightMouseDown(with: event)
        // The menu is closed now. What it asked for comes with the owner's next update, then its word is forgotten.
        let range = self.menuRange
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            if self?.menuRange == range { self?.menuRange = nil }
        }
    }

    private func clearFragmentDrag() {
        self.gestureGeneration &+= 1
        self.dragAnchor = nil
        self.draggedRange = nil
        self.lastDrag = nil
        self.needsDisplay = true
    }

    /// Ranges of one text mean nothing in another.
    private func forgetPointing() {
        self.clearFragmentDrag()
        self.playedRange = nil
        self.clickedPlace = nil
        self.hoveredRange = nil
        self.choose(nil)
    }

    private func dragEndpoint(at point: NSPoint) -> NSRange? {
        if let hit = self.wordRange(at: point) { return hit }
        guard let character = self.characterIndex(at: point) else { return nil }
        return self.wordRanges.first { NSMaxRange($0) > character } ?? self.wordRanges.last
    }

    /// The nearest one. Beyond the end of a line that is its last.
    private func characterIndex(at point: NSPoint) -> Int? {
        guard let manager = self.layoutManager, let container = self.textContainer, manager.numberOfGlyphs > 0 else { return nil }
        let position = NSPoint(x: point.x - self.textContainerOrigin.x, y: point.y - self.textContainerOrigin.y)
        return manager.characterIndexForGlyph(at: min(manager.glyphIndex(for: position, in: container), manager.numberOfGlyphs - 1))
    }

    /// A header can stay at the upper edge of a page and cover what scrolls under it. A text that scrolls by itself has none.
    private var headerRoom: CGFloat { self.enclosingScrollView?.documentView === self ? 0 : 100 }

    override func keyDown(with event: NSEvent) {
        // A held key would pause and go on many times a second.
        if event.keyCode == 49, self.sound != nil { if !event.isARepeat { self.playOrPause() }; return }
        // Home, page up, end, page down and an arrow with Command scroll as in any other text.
        let scrolls = [115, 116, 119, 121].contains(event.keyCode) || (123...126).contains(event.keyCode) && event.modifierFlags.contains(.command)
        guard self.inlineEditingEnabled, !scrolls else {
            // Where a long text ends is only guessed until all of it is laid out.
            if [119, 125].contains(event.keyCode), let container = self.textContainer { self.layoutManager?.ensureLayout(for: container) }
            // A paragraph is not the document of its page, and AppKit would lead only to the ends of the paragraph.
            if scrolls, [115, 119, 125, 126].contains(event.keyCode), !self.isSelectable || !event.modifierFlags.contains(.shift),
               let page = self.enclosingScrollView?.documentView, page !== self {
                let isEnd = [119, 125].contains(event.keyCode)
                if let ends = self.pageEnds {
                    ends.lead(to: isEnd ? .bottom : .top)
                } else {
                    page.scrollToVisible(NSRect(x: 0, y: isEnd == page.isFlipped ? page.bounds.maxY - 1 : page.bounds.minY, width: 1, height: 1))
                }
            } else {
                super.keyDown(with: event)
            }
            return
        }
        switch event.keyCode {
        case 36, 76: // Return and Enter
            guard let range = self.chosenRange ?? self.hoveredRange else { return }
            self.open(range, fromKeyboard: true)
        case 123, 124, 125, 126: // Left, right, down, up
            self.moveChoice(with: event)
        case 48: // Tab
            if event.modifierFlags.contains(.shift) { self.window?.selectKeyView(preceding: self) } else { self.window?.selectKeyView(following: self) }
        case 53: // Escape first lets go of the chosen words. Without them it is meant for the page.
            if self.chosenRange != nil { self.choose(nil) } else { self.nextResponder?.keyDown(with: event) }
        default:
            return // The text is read-only outside its field.
        }
    }

    /// A paused sound goes on, unless other words were chosen meanwhile.
    private func playOrPause() {
        guard let sound = self.sound, !sound.setPaused(true), !sound.isHeard() else { return }
        let range = self.chosenRange ?? self.hoveredRange ?? self.wordAtCaret
        if range == nil || range == self.playedRange, sound.setPaused(false) { return }
        if let range { self.play(range) }
    }

    /// A text that is only read has a caret instead of a chosen word.
    private var wordAtCaret: NSRange? { self.isSelectable ? self.word(upTo: self.selectedRange().location) : nil }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        // Tab leads here. A click has its own word, and a closing field returns to the one it had.
        if self.inlineEditingEnabled, self.inlineEdit == nil, NSApp.currentEvent?.type == .keyDown { self.chooseFirstWord() }
        return true
    }

    override func resignFirstResponder() -> Bool {
        if !self.isFieldOpen { self.choose(nil) }
        // The player can belong to another paragraph by the time the reader comes back.
        self.playedRange = nil
        return super.resignFirstResponder()
    }

    private var wordRanges: [NSRange] {
        if let found = self.foundWords { return found }
        let words = DictionaryInlineTextEdit.editingRanges(in: self.readableText.string, fragments: self.groupedRanges)
        self.foundWords = words
        return words
    }

    /// The one of the first click: the player that opened for it can have moved the text from under the pointer.
    private func clickedParagraph(at point: NSPoint) -> NSRange? {
        self.paragraph(at: self.clickedPlace ?? self.characterIndex(at: point))
    }

    private func paragraph(at place: Int?) -> NSRange? {
        guard let place, place < self.readableText.length else { return nil }
        var start = 0, end = 0
        (self.readableText.string as NSString).getParagraphStart(&start, end: nil, contentsEnd: &end, for: NSRange(location: place, length: 0))
        return end > start ? NSRange(location: start, length: end - start) : nil
    }

    private func word(upTo location: Int) -> NSRange? {
        self.wordRanges.last { $0.location <= location } ?? self.wordRanges.first
    }

    private func choose(_ range: NSRange?, from anchor: NSRange? = nil) {
        self.chosenRange = range
        // Only a pointer that moves again points at something else.
        if range != nil { self.hoveredRange = nil }
        // Shift and the arrows go on from a word, also when a whole piece was taken at once.
        let words = range.map { range in self.wordRanges.filter { NSIntersectionRange($0, range).length > 0 } } ?? []
        self.choiceAnchor = anchor ?? words.first
        self.choiceEnd = self.choiceAnchor == words.first ? words.last : words.first
        self.needsDisplay = true
    }

    private func chooseFirstWord() {
        let searched = self.searchedRanges.first.flatMap { self.word(upTo: $0.location) }
        guard !self.isFieldOpen, self.chosenRange == nil, let first = searched ?? self.wordRanges.first else { return }
        self.choose(first)
        self.announceChoice()
    }

    /// Arrows walk over the words and Shift extends the choice, as the pointer does by dragging.
    private func moveChoice(with event: NSEvent) {
        let extends = event.modifierFlags.contains(.shift), goesBack = [123, 126].contains(event.keyCode)
        // Without Shift an arrow leaves several chosen words at the side it points to.
        let ends = [self.choiceAnchor, self.choiceEnd].compactMap { $0 }.sorted { $0.location < $1.location }
        guard let end = (extends ? self.choiceEnd : goesBack ? ends.first : ends.last) ?? self.hoveredRange,
              let index = self.wordRanges.firstIndex(of: end) else {
            self.choose(nil)
            self.chooseFirstWord()
            return
        }
        let next: NSRange?
        switch event.keyCode {
        case 123: next = self.wordRanges[max(0, index - 1)]
        case 124: next = self.wordRanges[min(self.wordRanges.count - 1, index + 1)]
        default:
            guard let box = self.boundingBox(of: end) else { return }
            next = self.dragEndpoint(at: NSPoint(x: box.midX, y: event.keyCode == 125 ? box.maxY + 2 : box.minY - 2))
        }
        guard let next else { return }
        if extends, let anchor = self.choiceAnchor ?? self.hoveredRange {
            self.choose(NSUnionRange(anchor, next), from: anchor)
        } else {
            self.choose(next)
        }
        if let box = self.boundingBox(of: next) {
            self.scrollToVisible(NSRect(x: box.minX, y: box.minY - self.headerRoom, width: box.width, height: box.height + self.headerRoom))
        }
        self.announceChoice()
    }

    private func boundingBox(of range: NSRange) -> NSRect? {
        guard let manager = self.layoutManager, let container = self.textContainer else { return nil }
        let glyphs = manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        return manager.boundingRect(forGlyphRange: glyphs, in: container)
            .offsetBy(dx: self.textContainerOrigin.x, dy: self.textContainerOrigin.y)
    }

    /// Where words stand, for each of their lines.
    func boxes(of range: NSRange) -> [NSRect] {
        guard range.length > 0, NSMaxRange(range) <= self.readableText.length, let manager = self.layoutManager, let container = self.textContainer else { return [] }
        var boxes: [NSRect] = []
        manager.enumerateEnclosingRects(forGlyphRange: manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil),
                                       withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container) { box, _ in
            boxes.append(box.offsetBy(dx: self.textContainerOrigin.x, dy: self.textContainerOrigin.y))
        }
        return boxes
    }

    /// VoiceOver does not read a highlight that is only drawn.
    private func announceChoice() {
        guard let range = self.chosenRange, let window = self.window else { return }
        NSAccessibility.post(element: window, notification: .announcementRequested, userInfo: [
            .announcement: (self.readableText.string as NSString).substring(with: range),
            .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        var actions = super.accessibilityCustomActions() ?? []
        if self.inlineEditingEnabled, !self.isFieldOpen {
            actions.append(NSAccessibilityCustomAction(name: AppLocalization.text("Edit text")) { [weak self] in
                guard let self, self.window?.makeFirstResponder(self) == true else { return false }
                self.chooseFirstWord()
                return true
            })
        }
        if self.startableSound != nil, !self.isFieldOpen {
            actions.append(NSAccessibilityCustomAction(name: AppLocalization.text("Listen from this word")) { [weak self] in
                guard let self, let range = self.chosenRange ?? self.wordAtCaret ?? self.word(upTo: 0) else { return false }
                self.play(range)
                return true
            })
        }
        return actions.isEmpty ? nil : actions
    }

    override func accessibilityHelp() -> String? {
        guard self.inlineEditingEnabled else { return super.accessibilityHelp() }
        return AppLocalization.text(self.startableSound == nil ? "Choose a word with the arrow keys and press Return to correct it."
            : "Choose a word with the arrow keys. Press Space to listen from it or Return to correct it.")
    }

    /// One for the whole text: a tip for every word would follow the pointer over the lines. A word that the dictionary
    /// replaced tells of that instead.
    func updateToolTip() {
        let listening = self.sound.map { $0.isHeard() ? "While a recording is running, a click plays no sound." : "Click a word to listen from it." }
        let correcting = self.inlineEditingEnabled ? "Double-click a word or drag across a phrase to correct it." : nil
        let tip = [listening, correcting].compactMap { $0.map { AppLocalization.text($0) } }.joined(separator: " ")
        let word = self.hoveredRange.flatMap { range in
            NSMaxRange(range) <= self.readableText.length ? self.readableText.attribute(.toolTip, at: range.location, effectiveRange: nil) as? String : nil
        }
        let text = word ?? (tip.isEmpty ? nil : tip)
        if self.toolTip != text { self.toolTip = text }
    }

    override func copy(_ sender: Any?) {
        guard self.inlineEditingEnabled else { super.copy(sender); return }
        guard let range = self.chosenRange else { return }
        self.pasteboard.clearContents()
        self.pasteboard.setString((self.readableText.string as NSString).substring(with: range), forType: .string)
    }

    override func selectAll(_ sender: Any?) {
        guard self.inlineEditingEnabled else { super.selectAll(sender); return }
        self.choose(NSRange(location: 0, length: self.readableText.length))
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        guard self.inlineEditingEnabled else { return super.validateUserInterfaceItem(item) }
        switch item.action {
        case #selector(self.copy(_:)): return self.chosenRange != nil
        case #selector(self.selectAll(_:)): return !self.isFieldOpen && self.readableText.length > 0
        default: return super.validateUserInterfaceItem(item)
        }
    }

    /// The owner's menu and its accessibility action ask for a word here. Without one under the pointer the keyboard chooses.
    func answer(editRequest: Int) {
        guard editRequest != self.editRequest else { return }
        self.editRequest = editRequest
        DispatchQueue.main.async { [weak self] in
            guard let self, self.inlineEditingEnabled, !self.isFieldOpen else { return }
            if let range = self.menuRange {
                self.menuRange = nil
                self.open(range)
            } else if self.window?.makeFirstResponder(self) == true {
                self.chooseFirstWord()
            }
        }
    }

    private func wordRange(at point: NSPoint) -> NSRange? {
        guard self.inlineEditingEnabled || self.sound != nil, let manager = self.layoutManager,
              let container = self.textContainer, manager.numberOfGlyphs > 0 else { return nil }
        let position = NSPoint(x: point.x - self.textContainerOrigin.x, y: point.y - self.textContainerOrigin.y)
        let glyph = manager.glyphIndex(for: position, in: container)
        guard glyph < manager.numberOfGlyphs,
              let range = DictionaryInlineTextEdit.wordRange(at: manager.characterIndexForGlyph(at: glyph), in: self.wordRanges),
              manager.boundingRect(forGlyphRange: manager.glyphRange(forCharacterRange: range, actualCharacterRange: nil), in: container)
                .contains(position) else { return nil }
        return range
    }

    /// Words asked for before the text of the last correction arrives stay highlighted and open right after it.
    private func open(_ range: NSRange, fromKeyboard: Bool = false, until deadline: Date = Date(timeIntervalSinceNow: 5)) {
        guard !self.isFieldOpen else { return }
        if self.beginInlineEdit(range: range) { self.opensFromKeyboard = fromKeyboard; return }
        guard self.keepsDraft, Date() < deadline else { return }
        // They wait with the focus, so a reader who goes back to another field has forgotten them.
        if self.window?.firstResponder !== self { self.window?.makeFirstResponder(self) }
        if self.chosenRange != range { self.choose(range) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, self.chosenRange == range else { return }
            self.open(range, fromKeyboard: fromKeyboard, until: deadline)
        }
    }

    @discardableResult
    func beginInlineEdit(range requestedRange: NSRange) -> Bool {
        // Once the corrected text has arrived only its save goes on, and the next field does not wait for that.
        if self.saveState != .draft, self.replacedText?.text.string == self.shownText.string { self.cancelInlineEdit() }
        let range = DictionaryInlineTextEdit.phraseRange(for: requestedRange, in: self.wordRanges) ?? requestedRange
        guard self.inlineEditingEnabled, self.onEdit != nil || self.keepsDraft, self.saveState == .draft,
              let edit = DictionaryInlineTextEdit(sourceText: self.sourceText.string, range: range),
              self.bounds.width >= 90 else { return false }
        self.cancelInlineEdit()
        guard self.onBeginEdit?(range) != false else { return false }
        self.inlineEdit = edit
        self.saveState = .draft
        self.opensFromKeyboard = false
        // The field takes dictation too, and whoever types does not listen.
        _ = self.sound?.setPaused(true)
        self.clearFragmentDrag()
        self.choose(nil)
        self.hoveredRange = nil
        let field = NSTextField(string: edit.heardText)
        field.font = self.sourceText.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont ?? self.font
        field.textColor = self.editorTextColor
        field.backgroundColor = self.editorBackgroundColor
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.focusRingType = .exterior
        field.delegate = self
        field.setAccessibilityLabel(AppLocalization.text("Edit selected word"))
        field.toolTip = AppLocalization.text("Press Return to save or Escape to cancel.")
        field.identifier = NSUserInterfaceItemIdentifier("transcript.words.field")
        field.cell?.isScrollable = true
        field.usesSingleLineMode = true
        let holder = NSView()
        holder.wantsLayer = true
        holder.layer?.cornerRadius = 5
        holder.addSubview(field)
        let save = self.inlineButton(symbol: "checkmark", label: "Save correction", action: #selector(self.commitInlineWord))
        let cancel = self.inlineButton(symbol: "xmark", label: "Cancel", action: #selector(self.cancelInlineWord))
        holder.addSubview(save)
        holder.addSubview(cancel)
        self.editorContainer = holder
        self.inlineEditor = field
        self.fillEditorContainer()
        self.addSubview(holder)
        self.updateEditorButtons()
        self.updateEditorLayout()
        self.installDismissMonitor()
        self.window?.makeFirstResponder(field)
        field.selectText(nil)
        // onBeginEdit can schedule a SwiftUI update in the same event cycle.
        // Restore focus only for this still-current editor after that update.
        DispatchQueue.main.async { [weak self, weak field] in
            // AppKit selects all again when an already editing field becomes first
            // responder. A first keystroke or marked text may already be there.
            guard let self, let field, self.inlineEditor === field, self.isFieldOpen,
                  let window = self.window, field.currentEditor() == nil,
                  window.firstResponder === self || window.firstResponder === window else { return }
            window.makeFirstResponder(field)
        }
        self.needsDisplay = true
        return true
    }

    private func inlineButton(symbol: String, label: String, action: Selector) -> NSButton {
        let size = max(9, (self.font?.pointSize ?? NSFont.systemFontSize) * 0.72)
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: .semibold)) ?? NSImage()
        let button = DictionaryInlineActionButton(image: image, target: self, action: action)
        button.bezelStyle = .inline
        button.isBordered = false
        button.contentTintColor = self.accentColor
        button.setAccessibilityLabel(AppLocalization.text(label))
        button.toolTip = AppLocalization.text(label)
        return button
    }

    private func updateEditorButtons() {
        self.editorContainer?.subviews.lazy.compactMap { $0 as? NSButton }.first?.isEnabled = self.savingEnabled
    }

    /// Only the display replaces the selected term with an attachment. TextKit
    /// reserves the control's width and moves following text around it.
    private func updateEditorLayout() {
        guard !self.isUpdatingEditorLayout, let edit = self.inlineEdit, let field = self.inlineEditor,
              let holder = self.editorContainer, self.bounds.width >= 90 else { return }
        self.isUpdatingEditorLayout = true
        defer { self.isUpdatingEditorLayout = false }
        let display = NSMutableAttributedString(attributedString: self.sourceText)
        holder.isHidden = self.saveState != .draft
        if holder.isHidden {
            if self.isTakenOver, let text = self.replacedText?.text {
                self.show(text)
            } else {
                display.replaceCharacters(in: edit.range, with: self.typedText)
                self.show(display)
            }
            self.invalidateIntrinsicContentSize()
            return
        }
        let font = field.font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let textWidth = (edit.heardText as NSString).size(withAttributes: [.font: font]).width
        let width = min(max(150, textWidth + 64), min(400, self.bounds.width))
        let height = max(24, ceil(font.ascender - font.descender + 6))
        // The place of the field is no higher than a letter, so the line keeps its height and no word moves.
        // The field itself is taller and reaches into the space around the line.
        let bounds = NSRect(x: 0, y: ceil(font.descender), width: width, height: floor(font.ascender) - ceil(font.descender))
        let attachment = NSTextAttachment(data: nil, ofType: nil)
        attachment.allowsTextAttachmentView = false
        attachment.bounds = bounds
        attachment.attachmentCell = InlineEditorAttachmentCell(bounds: bounds)
        let placeholder = NSMutableAttributedString(attachment: attachment)
        if self.sourceText.length > edit.range.location {
            placeholder.addAttributes(self.sourceText.attributes(at: edit.range.location, effectiveRange: nil), range: NSRange(location: 0, length: 1))
        }
        display.replaceCharacters(in: edit.range, with: placeholder)
        self.show(display)
        holder.setFrameSize(NSSize(width: width, height: height))
        field.frame = NSRect(x: 0, y: 0, width: width - 48, height: height)
        if holder.subviews.count >= 3 {
            holder.subviews[1].frame = NSRect(x: width - 46, y: 0, width: 22, height: height)
            holder.subviews[2].frame = NSRect(x: width - 22, y: 0, width: 22, height: height)
        }
        self.invalidateIntrinsicContentSize()
        self.positionEditor()
        self.needsLayout = true
    }

    private func positionEditor() {
        guard let edit = self.inlineEdit, let holder = self.editorContainer, let field = self.inlineEditor,
              let manager = self.layoutManager, let container = self.textContainer,
              let storage = self.textStorage, edit.range.location < storage.length,
              let place = storage.attribute(.attachment, at: edit.range.location, effectiveRange: nil) as? NSTextAttachment else { return }
        manager.ensureLayout(forCharacterRange: NSRange(location: edit.range.location, length: 1))
        let glyphs = manager.glyphRange(forCharacterRange: NSRange(location: edit.range.location, length: 1), actualCharacterRange: nil)
        let box = manager.boundingRect(forGlyphRange: glyphs, in: container)
        // The typed words stand on the baseline of the line. TextKit tells the lower edge of the place kept for them.
        let baseline = manager.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil).minY
            + manager.location(forGlyphAt: glyphs.location).y + place.bounds.minY
        holder.setFrameOrigin(NSPoint(x: box.minX + self.textContainerOrigin.x,
                                      y: (baseline - field.firstBaselineOffsetFromTop).rounded() + self.textContainerOrigin.y))
    }

    private func installDismissMonitor() {
        self.dismissMouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let self, self.isFieldOpen, event.window === self.window, let holder = self.editorContainer else { return event }
            let point = holder.convert(event.locationInWindow, from: nil)
            guard !holder.bounds.contains(point) else { return event }
            let place = self.convert(event.locationInWindow, from: nil), inParagraph = self.bounds.contains(place)
            if !self.keepsDraft || self.isUntouched { self.cancelInlineEdit() }
            if inParagraph, event.clickCount < 2 { self.clickedPlace = self.characterIndex(at: place) }
            // A paragraph click cancels, without opening another word. A third one goes on and takes the paragraph.
            return inParagraph && (self.isFieldOpen || event.clickCount < 3) ? nil : event
        }
        if let window = self.window, !self.keepsDraft {
            self.resignKeyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.cancelInlineEdit() }
            }
        }
    }

    @objc private func commitInlineWord() { _ = self.commitInlineEdit() }
    @objc private func cancelInlineWord() { if self.saveState == .draft { self.cancelInlineEdit() } }

    /// Answers whether the correction was stored, or for an owner that needs time whether storing it has begun.
    @discardableResult
    func commitInlineEdit() -> Bool {
        if self.keepsDraft { return self.saveInlineEdit() }
        guard let edit = self.inlineEdit, let field = self.inlineEditor,
              self.sourceText.string == edit.sourceText,
              edit.replacing(with: field.stringValue) != nil else { self.cancelInlineEdit(); return false }
        let replacement = field.stringValue
        if replacement == edit.heardText,
           DictionaryInlineTextEdit.wordRanges(in: replacement).count < 2 || self.groupedRanges.contains(edit.range) {
            if self.groupedRanges.contains(edit.range) { self.onConfirmFragment?(edit.range) }
            self.cancelInlineEdit(); return true
        }
        guard self.onEdit?(edit.range, replacement) == true else {
            self.cancelInlineEdit()
            return false
        }
        self.cancelInlineEdit()
        return true
    }

    /// One space between words, whatever was typed or pasted.
    private var typedText: String {
        self.inlineEditor?.stringValue.split(whereSeparator: \.isWhitespace).joined(separator: " ") ?? ""
    }

    private func saveInlineEdit() -> Bool {
        guard self.savingEnabled, self.saveState == .draft, let onSave = self.onSave,
              let edit = self.inlineEdit, let field = self.inlineEditor else { return false }
        let replacement = self.typedText
        guard !self.isUntouched, replacement != edit.heardText else { self.cancelInlineEdit(); return true }
        self.saveState = .saving
        self.isTakenOver = false
        if field.currentEditor() != nil { self.window?.makeFirstResponder(self) }
        self.updateEditorLayout()
        if self.opensFromKeyboard { self.choose(self.word(upTo: edit.range.location)) }
        let onEnd = self.onEndEdit, onRefuse = self.onRefuse
        Task { [weak self, weak field] in
            let refusal = await onSave(edit, replacement)
            // Another section of the app has taken the page out of the window and builds it anew for the reader who comes back.
            if refusal != nil, let self, self.window == nil, self.inlineEditor === field { self.cancelInlineEdit(notify: false) }
            if let self, let field, self.inlineEditor === field {
                self.finishSaving(in: field, isStored: refusal == nil)
                if let refusal { onRefuse?(refusal, nil) }
            } else if let refusal {
                // The reader has left or opened the next words: no field opens for these, and the owner must not wait for one.
                if self?.inlineEdit == nil { onEnd?() }
                onRefuse?(refusal, replacement)
            }
        }
        return true
    }

    private func finishSaving(in field: NSTextField, isStored: Bool) {
        self.saveState = isStored ? .stored : .draft
        guard isStored else {
            self.forgetPointing()
            self.updateEditorLayout()
            if self.window?.firstResponder === self { self.window?.makeFirstResponder(field) }
            // The reader can have scrolled on, and no other word opens before this one is settled.
            if let holder = self.editorContainer { self.scrollToVisible(holder.frame) }
            return
        }
        guard self.replacedText == nil else { self.cancelInlineEdit(); return }
        // An owner that stored the same words again sends no new text.
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self, weak field] in
            guard let self, let field, self.inlineEditor === field else { return }
            self.cancelInlineEdit()
        }
    }

    /// SwiftUI is updating or removing the view here. An owner that waits for the end of the edit hears of it
    /// afterwards, unless the next field is open here by then.
    func closeDuringUpdate() {
        let onEnd = self.keepsDraft && self.inlineEdit != nil ? self.onEndEdit : nil
        self.cancelInlineEdit(notify: false)
        if let onEnd { DispatchQueue.main.async { [weak self] in if self?.inlineEdit == nil { onEnd() } } }
    }

    func cancelInlineEdit(notify: Bool = true) {
        let wasEditing = self.inlineEdit != nil
        let wasStoring = self.saveState != .draft
        if !wasStoring { self.clearFragmentDrag() }
        let place = self.opensFromKeyboard && !wasStoring ? self.inlineEdit?.range.location : nil
        if let monitor = self.dismissMouseMonitor { NSEvent.removeMonitor(monitor) }
        self.dismissMouseMonitor = nil
        if let observer = self.resignKeyObserver { NotificationCenter.default.removeObserver(observer) }
        self.resignKeyObserver = nil
        self.inlineEditor?.delegate = nil
        if self.window?.firstResponder === self.inlineEditor?.currentEditor() {
            self.window?.makeFirstResponder(self)
        }
        self.inlineEditor = nil
        self.inlineEdit = nil
        self.saveState = .draft
        self.opensFromKeyboard = false
        self.editorContainer?.removeFromSuperview()
        self.editorContainer = nil
        if let replaced = self.replacedText {
            self.updateDisplayedText(replaced.text, fragments: replaced.fragments)
        } else if wasEditing {
            if wasStoring { self.forgetPointing() }
            self.show(self.sourceText)
            self.invalidateIntrinsicContentSize()
        }
        if let place { self.choose(self.word(upTo: place)) }
        self.needsDisplay = true
        if wasEditing, notify { self.onEndEdit?() }
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            _ = self.commitInlineEdit()
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            self.cancelInlineWord()
            return true
        }
        return false
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        // A Save button action may follow the field's end-editing notification.
        DispatchQueue.main.async { [weak self, weak field] in
            guard let self, let field, self.inlineEditor === field else { return }
            if let responder = self.window?.firstResponder,
               responder === field || responder === field.currentEditor() { return }
            if let responder = self.window?.firstResponder as? NSView, let holder = self.editorContainer,
               responder.isDescendant(of: holder) { return }
            if !self.keepsDraft || self.isUntouched { self.cancelInlineEdit() }
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = self.convert(event.locationInWindow, from: nil), word = self.wordRange(at: point)
        // Beside the chosen words a right click lets go of them, as in any other text.
        if let chosen = self.chosenRange, self.characterIndex(at: point).map({ NSLocationInRange($0, chosen) }) != true { self.choose(nil) }
        self.menuRange = self.chosenRange ?? word
        // The owner's menu is for one word. A longer piece is there to be copied.
        let ownerAnswers = self.usesOwnerMenu && self.inlineEditingEnabled
        if ownerAnswers, self.menuRange == word { return nil }
        // AppKit has one only for a text with a selection of its own.
        let menu = super.menu(for: event) ?? NSMenu()
        if self.inlineEditingEnabled, let range = self.menuRange {
            if self.chosenRange == nil, self.window?.makeFirstResponder(self) == true { self.choose(range) }
            menu.addItem(withTitle: AppLocalization.text("Copy"), action: #selector(self.copy(_:)), keyEquivalent: "").target = self
        }
        if ownerAnswers { return menu }
        let range = self.menuTarget
        if self.inlineEditingEnabled, DictionaryInlineTextEdit(sourceText: self.string, range: range) != nil {
            menu.addItem(.separator())
            let item = NSMenuItem(title: AppLocalization.text("Edit selected word"), action: #selector(self.editSelectedWord), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        if self.onCorrect != nil, range.location != NSNotFound, range.length > 0, NSMaxRange(range) <= (self.string as NSString).length,
           DictionaryCorrectionEditPolicy.isTerm((self.string as NSString).substring(with: range)) {
            menu.addItem(.separator())
            let item = NSMenuItem(title: AppLocalization.text("Correct word in dictionary…"), action: #selector(self.correctSelectedWord), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        }
        return menu
    }

    /// A selection in read-only text, otherwise the words the menu was opened on.
    private var menuTarget: NSRange {
        let selection = self.selectedRange()
        return DictionaryInlineTextEdit.phraseRange(for: selection, in: self.wordRanges) ?? self.menuRange ?? selection
    }

    @objc private func editSelectedWord() { self.beginInlineEdit(range: self.menuTarget) }

    @objc private func correctSelectedWord() {
        let range = self.menuTarget
        guard range.location != NSNotFound, range.length > 0,
              NSMaxRange(range) <= (self.string as NSString).length,
              DictionaryCorrectionEditPolicy.isTerm((self.string as NSString).substring(with: range)) else { return }
        self.onCorrect?(range)
    }

    isolated deinit {
        if let monitor = self.dismissMouseMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = self.secondClickMonitor { NSEvent.removeMonitor(monitor) }
        if let observer = self.resignKeyObserver { NotificationCenter.default.removeObserver(observer) }
    }
}

/// Native buttons need their own cursor region above the transcript's region.
private final class DictionaryInlineActionButton: NSButton {
    override func resetCursorRects() {
        self.addHandCursor()
    }
}

private extension NSView {
    /// What is visible of the page around a view is more than the view, and AppKit does not cut the region to it.
    func addHandCursor() {
        let region = self.visibleRect.intersection(self.bounds)
        // Without anything in view the intersection has no place, which AppKit answers with an exception.
        if !region.isEmpty { self.addCursorRect(region, cursor: .pointingHand) }
    }
}

/// TextKit 1 asks the attachment cell for geometry, including during independent
/// SwiftUI measurement. Immutable metrics also support background measurement.
private final class InlineEditorAttachmentCell: NSTextAttachmentCell {
    nonisolated let reservedBounds: NSRect
    init(bounds: NSRect) { self.reservedBounds = bounds; super.init(textCell: "") }
    required init(coder: NSCoder) { self.reservedBounds = .zero; super.init(coder: coder) }
    nonisolated override func cellSize() -> NSSize { self.reservedBounds.size }
    nonisolated override func cellBaselineOffset() -> NSPoint { self.reservedBounds.origin }
    override func draw(withFrame frame: NSRect, in controlView: NSView?) {}
}

/// A minimized stale window must not consume a handoff opened in a new window.
final class DictionaryTrainingWindowReference: ObservableObject {
    weak var window: NSWindow?

    func update(_ window: NSWindow?) {
        guard self.window !== window else { return }
        self.window = window
        self.objectWillChange.send()
    }
}

struct DictionaryTrainingWindowReader: NSViewRepresentable {
    let reference: DictionaryTrainingWindowReference

    func makeNSView(context: Context) -> WindowView {
        let view = WindowView()
        view.reference = self.reference
        return view
    }

    func updateNSView(_ view: WindowView, context: Context) {
        view.reference = self.reference
    }

    final class WindowView: NSView {
        weak var reference: DictionaryTrainingWindowReference?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.reference?.update(self.window)
            }
        }
    }
}
