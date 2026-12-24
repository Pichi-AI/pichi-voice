import Foundation

/// What one recording looked like to the Local API: its state history and the live transcript
/// it published while capture ran. In memory only, and forgotten soon after the recording ends.
@MainActor
final class MobileLocalAPISessionLog {
    enum State: String, Sendable {
        case starting, recording, stopping, stopped, interrupted, failed

        var isEnded: Bool { self == .stopped || self == .interrupted || self == .failed }
    }

    enum Kind: String { case state, utterance, stopped }

    struct Event {
        let seq: UInt64
        let kind: Kind
        /// Utterance events are upserts: a later event with the same id replaces earlier text.
        let utteranceID: UUID?
        var start: Double
        var payload: Data
    }

    struct Partial: Equatable {
        let id: UUID
        var rev: Int
        var text: String
        let source: MeetingLiveSpeaker
        let start: Double
        /// Nil when the recognizer does not say where the visible words end.
        let end: Double?
    }

    private struct Rendered: Equatable {
        let text: String
        /// The capture source. Rows of two sources never share a phrase.
        let source: MeetingLiveSpeaker
        let start: Double
        let end: Double
    }

    private struct UtteranceBody: Encodable {
        let seq: UInt64
        let id: UUID
        let text: String
        let start: Double
        let end: Double
    }

    private struct StateBody: Encodable {
        let seq: UInt64
        let sessionID: UUID
        let state: String
        let degraded: Bool
        enum CodingKeys: String, CodingKey { case seq, sessionID = "session_id", state, degraded }
    }

    private struct StoppedBody: Encodable {
        let seq: UInt64
        let sessionID: UUID
        let state: String
        let durationSeconds: Double
        enum CodingKeys: String, CodingKey { case seq, sessionID = "session_id", state, durationSeconds = "duration_s" }
    }

    struct PartialBody: Encodable {
        let id: UUID
        let rev: Int
        let text: String
    }

    let id: UUID
    let startedAt: Date
    /// The caller's own reference from its start link, and the access it belongs to.
    private var externalID: String?
    private var externalIDOwner: MobileLocalAPI.Grant.ID?
    /// The app that reads this recording and the key it does so with. The key is only here, so it ends with this log.
    private var access: (app: MobileLocalAPI.Grant.ID, key: String)?
    private(set) var state: State = .starting
    private(set) var isDegraded = false
    private(set) var events: [Event] = []
    /// Never reused, also when an earlier event leaves the list.
    private(set) var lastSeq: UInt64 = 0
    private(set) var partial: Partial?
    /// Increments on every partial change, including its removal.
    private(set) var partialStamp: UInt64 = 0
    private var clearedPartial: Partial?
    /// What clients last saw of each phrase, by phrase id.
    private var rendered: [UUID: Rendered] = [:]
    private var finalDuration: TimeInterval?

    // Pichi finalizes speech as timed word-sized rows; its own captions join them into
    // paragraphs (`MeetingLiveCaptionParagraphs`). Clients get phrases instead: rows of one
    // source up to a sentence end, a pause or a length cap. A phrase takes its first row's id,
    // and a row that is taken back and shown again returns to its phrase.
    nonisolated static let phrasePause: Double = 1.0
    nonisolated static let phraseLengthLimit = 240
    private var rows: [UUID: Rendered] = [:]
    private var phraseOfRow: [UUID: UUID] = [:]
    private var phraseRows: [UUID: [UUID]] = [:]
    private var openPhrase: OpenPhrase?
    /// Most snapshots change only the partial; their rows need no second look.
    private var ingestedUtterances: [MeetingLiveUtterance] = []
    private var ingestedRevision: UInt64 = 0

    private struct OpenPhrase {
        let id: UUID
        let source: MeetingLiveSpeaker
        var lastStart: Double
        var end: Double
        var length: Int
        var isComplete: Bool
    }

    init(id: UUID, startedAt: Date) {
        self.id = id
        self.startedAt = startedAt
    }

    func setExternalID(_ value: String, owner: MobileLocalAPI.Grant.ID) {
        externalID = value
        externalIDOwner = owner
    }

    /// The key for this recording alone: made for the first app that starts or, after its end, asks for it; the same for
    /// that app again, and none for any other.
    func openAccess(to app: MobileLocalAPI.Grant.ID) -> String? {
        if let access { return access.app == app ? access.key : nil }
        let key = MobileLocalAPI.makeToken()
        access = (app, key)
        return key
    }

    func closeAccess(of app: MobileLocalAPI.Grant.ID) { if access?.app == app { access = nil } }

    func reader(withKey key: String) -> MobileLocalAPI.Grant.ID? {
        access.flatMap { MobileLocalAPI.isSame($0.key, key) ? $0.app : nil }
    }

    /// Another app's reference is nobody else's business: only its owner reads it back.
    func externalID(for reader: MobileLocalAPI.Grant.ID) -> String? {
        externalIDOwner == reader ? externalID : nil
    }

    func duration(liveElapsed: TimeInterval?) -> TimeInterval {
        if let finalDuration { return finalDuration }
        return liveElapsed ?? max(0, Date().timeIntervalSince(startedAt))
    }

    func events(after seq: UInt64) -> ArraySlice<Event> {
        let index = events.firstIndex { $0.seq > seq } ?? events.endIndex
        return events[index...]
    }

    /// Records a transition. Returns false when nothing changed. An ended session stays ended.
    @discardableResult
    func transition(to state: State, degraded: Bool = false, duration: TimeInterval? = nil) -> Bool {
        guard !self.state.isEnded, state != self.state || degraded != isDegraded else { return false }
        if state.isEnded {
            finalDuration = duration ?? max(0, Date().timeIntervalSince(startedAt))
            finishPartial()
        }
        self.state = state
        isDegraded = degraded
        append(.state) { StateBody(seq: $0, sessionID: self.id, state: state.rawValue, degraded: degraded) }
        if state.isEnded {
            append(.stopped) { StoppedBody(seq: $0, sessionID: self.id, state: state.rawValue,
                                           durationSeconds: MobileLocalAPI.seconds(self.finalDuration ?? 0)) }
        }
        return true
    }

    /// Diffs one live snapshot into events. Returns true when anything changed.
    @discardableResult
    func ingest(_ snapshot: MeetingLiveTranscriptSnapshot) -> Bool {
        // The recorder resets its snapshot once capture has ended; what clients have seen stays.
        guard !state.isEnded, snapshot != .empty else { return false }
        var changed = false
        var touched: [UUID] = []
        let hasNewRows = snapshot.utterances != ingestedUtterances
        ingestedUtterances = snapshot.utterances
        // A cleared text counts its revisions anew: what it lacks was not taken back.
        let startsOver = snapshot.revision < ingestedRevision
        ingestedRevision = max(ingestedRevision, snapshot.revision)
        for utterance in hasNewRows ? snapshot.utterances : [] {
            let row = Rendered(text: utterance.text.trimmingCharacters(in: .whitespacesAndNewlines),
                source: utterance.speaker,
                start: MobileLocalAPI.seconds(utterance.start), end: MobileLocalAPI.seconds(utterance.end))
            if let phrase = phraseOfRow[utterance.id] {
                guard rows[utterance.id] != row else { continue }
                rows[utterance.id] = row
                if !touched.contains(phrase) { touched.append(phrase) }
                continue
            }
            guard !row.text.isEmpty else { continue }
            let phrase = place(row, id: utterance.id)
            if !touched.contains(phrase) { touched.append(phrase) }
        }
        if hasNewRows, !startsOver {
            for phrase in withdrawRows(missingFrom: snapshot.utterances) where !touched.contains(phrase) { touched.append(phrase) }
        }
        for phrase in touched where publish(phrase) { changed = true }

        // In-room capture has one source; with two, the one heard last is current.
        let current = snapshot.partials
            .filter { !$0.value.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && phraseOfRow[$0.value.id] == nil && rendered[$0.value.id] == nil }
            .max { $0.value.start < $1.value.start }
        if let (source, live) = current {
            let text = live.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if partial?.id != live.id || partial?.text != text {
                // Some recognizers keep one preview id for the next phrase: its `rev` only grows.
                let earlier = [partial, clearedPartial].compactMap { $0 }.first { $0.id == live.id }
                partial = Partial(id: live.id, rev: (earlier?.rev ?? 0) + 1, text: text, source: source,
                                  start: MobileLocalAPI.seconds(live.start), end: live.end.map(MobileLocalAPI.seconds))
                partialStamp += 1
                changed = true
            }
        } else if partial != nil {
            clearPartial()
            changed = true
        }
        return changed
    }

    /// Privacy cleanup can take back a row it has already shown; clients must lose it too. A snapshot
    /// holds everything Pichi shows of the recording, so a row it lacks was taken back, the first as well.
    private func withdrawRows(missingFrom utterances: [MeetingLiveUtterance]) -> [UUID] {
        let present = Set(utterances.map(\.id))
        var phrases: [UUID] = []
        for (id, row) in rows where !row.text.isEmpty && !present.contains(id) {
            rows[id] = Rendered(text: "", source: row.source, start: row.start, end: row.end)
            if let phrase = phraseOfRow[id], !phrases.contains(phrase) { phrases.append(phrase) }
        }
        return phrases
    }

    /// Adds a new row to the open phrase when it continues it, otherwise starts a phrase.
    private func place(_ row: Rendered, id: UUID) -> UUID {
        if var open = openPhrase, open.source == row.source, !open.isComplete, row.start >= open.lastStart,
           row.start - open.end < Self.phrasePause, open.length < Self.phraseLengthLimit {
            phraseOfRow[id] = open.id
            phraseRows[open.id, default: []].append(id)
            rows[id] = row
            open.lastStart = row.start
            open.end = max(open.end, row.end)
            open.length += row.text.count + 1
            open.isComplete = Self.endsPhrase(row.text)
            openPhrase = open
            return open.id
        }
        phraseOfRow[id] = id
        phraseRows[id] = [id]
        rows[id] = row
        // A row heard out of order stands alone and leaves the open phrase as it was.
        if openPhrase.map({ row.start >= $0.lastStart }) ?? true {
            openPhrase = OpenPhrase(id: id, source: row.source, lastStart: row.start, end: row.end,
                                    length: row.text.count, isComplete: Self.endsPhrase(row.text))
        }
        return id
    }

    /// The phrase as clients see it: its rows joined the way Pichi joins words for reading.
    private func render(_ phrase: UUID) -> Rendered? {
        let members = (phraseRows[phrase] ?? []).compactMap { rows[$0] }
        guard let first = members.first else { return nil }
        var text = ""
        var previous: String?
        for member in members where !member.text.isEmpty {
            text += MeetingTranscriptExporter.DisplayParagraph.separator(after: previous, before: member.text) + member.text
            previous = member.text
        }
        return Rendered(text: text, source: first.source, start: members.map(\.start).min() ?? first.start,
                        end: members.map(\.end).max() ?? first.end)
    }

    nonisolated static func endsPhrase(_ text: String) -> Bool {
        if text.contains("\n") { return true }
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: "»”\"')] "))
        return trimmed.last.map { ".!?…".contains($0) } ?? false
    }

    /// Appends the phrase's current text as an event. Returns false when clients already have it.
    @discardableResult
    private func publish(_ phrase: UUID) -> Bool {
        guard let value = render(phrase), rendered[phrase] != value else { return false }
        rendered[phrase] = value
        func body(_ seq: UInt64) -> UtteranceBody {
            UtteranceBody(seq: seq, id: phrase, text: value.text, start: value.start, end: value.end)
        }
        // A replay carries only current text: an earlier version can hold words Pichi has taken
        // back. The phrase keeps its first place, so clients that list phrases as they arrive
        // see them in the same order.
        let earlier = events.indices.filter { events[$0].utteranceID == phrase }
        if let first = earlier.first {
            events[first].start = value.start
            events[first].payload = MobileLocalAPI.encode(body(events[first].seq))
            for index in earlier.dropFirst().reversed() { events.remove(at: index) }
        }
        append(.utterance, utteranceID: phrase, start: value.start, body)
        return true
    }

    /// Live text ends together with capture, so the last words can still be a draft. Clients
    /// keep them as a phrase.
    private func finishPartial() {
        guard let draft = partial else { return }
        clearPartial()
        let end = draft.end ?? MobileLocalAPI.seconds(finalDuration ?? 0)
        publish(place(Rendered(text: draft.text, source: draft.source, start: draft.start,
                               end: max(draft.start, end)), id: draft.id))
    }

    /// The current partial, or an empty one replacing the last when it ended.
    var partialFrame: Data? {
        let body: PartialBody
        if let partial {
            body = PartialBody(id: partial.id, rev: partial.rev, text: partial.text)
        } else if let clearedPartial {
            body = PartialBody(id: clearedPartial.id, rev: clearedPartial.rev, text: "")
        } else { return nil }
        return MobileLocalAPI.sseFrame(event: "partial", data: MobileLocalAPI.encode(body))
    }

    /// The latest version of every utterance changed after `seq`, in time order.
    func utterancePayloads(after seq: UInt64) -> [Data] {
        var latest: [UUID: Event] = [:]
        for event in events(after: seq) where event.kind == .utterance {
            if let id = event.utteranceID { latest[id] = event }
        }
        return latest.values.sorted { ($0.start, $0.seq) < ($1.start, $1.seq) }.map(\.payload)
    }

    private func clearPartial() {
        guard var ended = partial else { return }
        ended.rev += 1
        clearedPartial = ended
        partial = nil
        partialStamp += 1
    }

    private func append<Body: Encodable>(_ kind: Kind, utteranceID: UUID? = nil, start: Double = 0,
                                         _ body: (UInt64) -> Body) {
        lastSeq += 1
        events.append(Event(seq: lastSeq, kind: kind, utteranceID: utteranceID, start: start,
                            payload: MobileLocalAPI.encode(body(lastSeq))))
    }

    func frame(for event: Event) -> Data {
        MobileLocalAPI.sseFrame(event: event.kind.rawValue, id: event.seq, data: event.payload)
    }
}

/// The recording in progress, or the one that has just ended, and a change signal for streams
/// and long polls. An ended recording keeps only its id, so a late stop link is answered.
@MainActor
final class MobileLocalAPISessionHub {
    static let retainedEndedIDs = 8
    private(set) var logs: [MobileLocalAPISessionLog] = []
    private var endedIDs: [UUID] = []
    private(set) var version: UInt64 = 0
    private var waiters: [UUID: (continuation: CheckedContinuation<Bool, Never>, timeout: Task<Void, Never>)] = [:]

    func log(_ id: UUID) -> MobileLocalAPISessionLog? { logs.last { $0.id == id } }

    func contains(_ log: MobileLocalAPISessionLog) -> Bool { logs.contains { $0 === log } }

    func hasEnded(_ id: UUID) -> Bool { log(id)?.state.isEnded ?? endedIDs.contains(id) }

    @discardableResult
    func ensureLog(id: UUID, startedAt: Date) -> MobileLocalAPISessionLog {
        if let existing = log(id) { return existing }
        let created = MobileLocalAPISessionLog(id: id, startedAt: startedAt)
        logs.append(created)
        didChange()
        return created
    }

    /// A late stop link is still answered, the text is gone.
    func forget(_ id: UUID) {
        logs.removeAll { $0.id == id }
        rememberEnded(id)
        didChange()
    }

    /// Forgets the text of ended recordings: it may be deleted in Pichi at any time.
    func forgetEnded() {
        let ended = logs.filter(\.state.isEnded).map(\.id)
        guard !ended.isEmpty else { return }
        endedIDs = (endedIDs + ended).suffix(Self.retainedEndedIDs)
        logs.removeAll(where: \.state.isEnded)
        didChange()
    }

    /// A recording without a text for apps can be stopped by a link too, and the link may repeat.
    func rememberEnded(_ id: UUID) {
        guard log(id) == nil, !endedIDs.contains(id) else { return }
        endedIDs = (endedIDs + [id]).suffix(Self.retainedEndedIDs)
    }

    /// Ends every stream and forgets every recording, for a profile change.
    func removeAll() {
        logs.removeAll()
        endedIDs.removeAll()
        didChange()
    }

    func didChange() {
        version &+= 1
        let pending = waiters
        waiters.removeAll()
        for waiter in pending.values {
            waiter.timeout.cancel()
            waiter.continuation.resume(returning: true)
        }
    }

    /// True after a change following `version`; false after `timeout` or cancellation.
    func waitForChange(since version: UInt64, timeout: Duration) async -> Bool {
        if self.version != version { return true }
        if Task.isCancelled { return false }
        let id = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let timer = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: timeout)
                    self?.resume(id, changed: false)
                }
                waiters[id] = (continuation, timer)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resume(id, changed: false) }
        }
    }

    private func resume(_ id: UUID, changed: Bool) {
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.timeout.cancel()
        waiter.continuation.resume(returning: changed)
    }
}

/// One `/events` stream. Pull-based: the transport asks for the next chunk only after the
/// previous one was handed to the network, so a slow reader holds no growing buffer.
@MainActor
final class MobileLocalAPIEventStream {
    private let hub: MobileLocalAPISessionHub
    private let log: MobileLocalAPISessionLog
    private let heartbeat: Duration
    private var cursor: UInt64
    private var sentPartialStamp: UInt64 = 0
    private var sentPreamble = false
    private var finished = false

    init(hub: MobileLocalAPISessionHub, log: MobileLocalAPISessionLog, after cursor: UInt64,
         heartbeat: Duration = MobileLocalAPI.heartbeat) {
        self.hub = hub
        self.log = log
        self.cursor = cursor
        self.heartbeat = heartbeat
    }

    var asyncStream: AsyncStream<Data> {
        AsyncStream(unfolding: { [self] in await self.next() })
    }

    func next() async -> Data? {
        if finished || Task.isCancelled { return nil }
        if !sentPreamble {
            sentPreamble = true
            return MobileLocalAPI.ssePreamble
        }
        while !Task.isCancelled {
            guard hub.contains(log) else { break }
            MeetingLiveTextAudience.shared.isReading()
            let seen = hub.version
            var chunk = Data()
            for event in log.events(after: cursor) {
                // As while recording, a draft closes after its phrase; `stopped` is the last frame.
                if event.kind == .stopped { appendPartial(to: &chunk) }
                chunk.append(log.frame(for: event))
                cursor = event.seq
            }
            if !log.state.isEnded { appendPartial(to: &chunk) }
            if !chunk.isEmpty { return chunk }
            if log.state.isEnded { break }
            let changed = await hub.waitForChange(since: seen, timeout: heartbeat)
            if Task.isCancelled { break }
            if !changed { return MobileLocalAPI.sseFrame(event: "ping", data: Data("{}".utf8)) }
        }
        finished = true
        return nil
    }

    private func appendPartial(to chunk: inout Data) {
        guard log.partialStamp != sentPartialStamp else { return }
        sentPartialStamp = log.partialStamp
        if let frame = log.partialFrame { chunk.append(frame) }
    }
}
