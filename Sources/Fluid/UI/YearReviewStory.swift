import Foundation

/// Read the optional stores only when the user opens the recap. Never pass chat or meeting content to a scene.
struct ReviewExtras {
    var dictionary = 0
    var chats = 0
    var meetings = 0
    var meetingSeconds: TimeInterval = 0
    var files = 0
    var fileSeconds: TimeInterval = 0

    static func load(period: ReviewPeriod, meetings: [MeetingSession]) -> Self {
        self.summarize(
            period: period,
            meetings: meetings,
            files: FileTranscriptionHistoryStore.shared.entries,
            chats: ChatHistoryStore.shared.sessions,
            dictionary: SettingsStore.shared.customDictionaryEntries
        )
    }

    static func summarize(
        period: ReviewPeriod,
        meetings: [MeetingSession],
        files: [FileTranscriptionEntry],
        chats: [ChatSession],
        dictionary: [SettingsStore.CustomDictionaryEntry]
    ) -> Self {
        var result = Self()
        result.dictionary = Set(dictionary.map(\.id)).count
        result.chats = chats.filter { session in
            period.contains(session.createdAt) && session.messages.contains { $0.role == .user }
        }.count
        for session in meetings where session.state == .completed && period.contains(session.startedAt) {
            guard let end = session.endedAt, end > session.startedAt, end <= period.now else { continue }
            result.meetings += 1
            result.meetingSeconds += end.timeIntervalSince(session.startedAt)
        }
        for file in files where period.contains(file.timestamp) && file.duration.isFinite && file.duration > 0 {
            result.files += 1
            result.fileSeconds += file.duration
        }
        return result
    }
}

/// Picks one of the three lines written for each slide. The choice comes from a number saved
/// once in the profile's settings, so replays and exports always show the same line.
nonisolated struct ReviewLines {
    static let key = "yearReview.lineSeed"
    let seed: Int
    let year: Int

    static func saved(year: Int, defaults: UserDefaults = PrivateProfileDefaults.shared) -> Self {
        if let seed = defaults.object(forKey: self.key) as? Int { return Self(seed: seed, year: year) }
        let seed = Int.random(in: 0..<1_000_000)
        defaults.set(seed, forKey: self.key)
        return Self(seed: seed, year: year)
    }

    /// Swift's Hasher changes on every launch, so use FNV-1a.
    func index(for kind: ReviewScene.Kind) -> Int {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in "\(self.seed).\(self.year).\(kind.rawValue)".utf8 {
            hash = (hash ^ UInt64(byte)) &* 1_099_511_628_211
        }
        return Int((hash >> 32) % 3)
    }
}

struct ReviewScene: Identifiable {
    enum Kind: String {
        case cover, privacy, words, time, apps, comparison, speech, cleanup, editor, dictionary, command
        case meetings, files, peak, streak, longest, singles, finale

        /// Drawn by `ReviewIllustration` on the larger stage.
        var illustrated: Bool {
            switch self {
            case .privacy, .words, .time, .apps, .cleanup, .dictionary, .meetings, .peak, .streak, .longest, .singles: true
            case .cover, .comparison, .speech, .editor, .command, .files, .finale: false
            }
        }

        enum TitleStyle {
            case text, number
            /// "42 meetings" reads better on two lines beside the wider art.
            case count
        }

        var titleStyle: TitleStyle {
            switch self {
            case .cover, .privacy, .apps, .speech, .editor: .text
            case .words, .time, .comparison, .cleanup, .command, .files, .peak, .finale: .number
            case .dictionary, .meetings, .streak, .longest, .singles: .count
            }
        }
    }

    struct Line {
        let title: String
        let detail: String
        let caption: String

        init(_ title: String, _ detail: String, _ caption: String) {
            self.title = title
            self.detail = detail
            self.caption = caption
        }
    }

    static let mostCandles = 60

    static func daytime(_ hour: Int) -> Bool {
        (6..<18).contains(hour)
    }

    let id: Kind
    let label: String
    let title: String
    let detail: String
    let caption: String
    let bars: [YearReview.App]
    /// The characters the finale brings back from this story, in order.
    var cast: [Kind] = []

    /// Always pass three lines: a slide keeps its position even when its numbers change the wording.
    init(_ id: Kind, _ label: String, _ lines: ReviewLines, _ options: [Line], bars: [YearReview.App] = []) {
        let line = options[lines.index(for: id) % options.count]
        self.id = id
        self.label = label
        self.title = line.title
        self.detail = line.detail
        self.caption = line.caption
        self.bars = bars
    }

    /// For slides where only the caption varies.
    init(_ id: Kind, _ label: String, _ lines: ReviewLines, _ title: String, _ detail: String, _ captions: [String], bars: [YearReview.App] = []) {
        self.init(id, label, lines, captions.map { Line(title, detail, $0) }, bars: bars)
    }
}

extension YearReview {
    /// About 275 words fill a paperback page.
    var pages: Int {
        self.words / 275
    }

    func longestRun(weekdays: Bool) -> Int {
        weekdays ? self.weekdayBest : self.best
    }

    func cover(_ lines: ReviewLines) -> ReviewScene {
        let amount = self.count >= 1000
            ? AppLocalization.format("About %lld dictations, give or take.", self.count / 100 * 100)
            : AppLocalization.format("%lld dictations’ worth.", self.count)
        return ReviewScene(.cover, AppLocalization.format("%@ in review", String(self.period.year)), lines, [
            .init(AppLocalization.text("Your year\nout loud"), "", AppLocalization.text("You talked. Your Mac kept count.")),
            .init(AppLocalization.text("Your year\nout loud"), "", AppLocalization.text("Go on, hear yourself out.")),
            .init(AppLocalization.text("You had\na lot to say"), "", amount),
        ])
    }

    func scenes(typingWPM: Int, weekdays: Bool, extras: ReviewExtras, lines: ReviewLines) -> [ReviewScene] {
        var scenes = [
            ReviewScene(.privacy, AppLocalization.text("Before we start"), lines, [
                .init(
                    AppLocalization.text("This stays\nbetween us."),
                    AppBrand.text("Your recap was made on this Mac, from FluidVoice data saved on this Mac."),
                    AppLocalization.text("The cloud asked to see it. We closed the blinds.")
                ),
                .init(
                    AppLocalization.text("No cloud\nwas consulted."),
                    AppBrand.text("Your recap was made on this Mac, from FluidVoice data saved on this Mac."),
                    AppLocalization.text("It has some feelings about that.")
                ),
                .init(
                    AppLocalization.text("Your Mac did\nthe math."),
                    AppBrand.text("Every stat in this story comes from FluidVoice data saved on this Mac."),
                    AppLocalization.text("It didn’t even ask for a calculator.")
                ),
            ]),
            self.wordsScene(lines),
        ]
        let minutes = StatsSnapshot.savedMinutes(words: self.words, typingWPM: typingWPM)
        if minutes > 0 {
            let saved = StatsSnapshot.formatMinutes(minutes)
            scenes.append(ReviewScene(.time, AppLocalization.text("Estimated time saved"), lines, [
                .init(saved, AppLocalization.text("you didn’t spend typing"), AppLocalization.text("Your keyboard would like a head start next year.")),
                .init(saved, AppLocalization.text("back in your pocket"), AppLocalization.text("Spend it on something with no text fields.")),
                .init(
                    saved,
                    AppLocalization.text("saved by talking"),
                    minutes >= 60
                        ? AppLocalization.format("That’s %lld half-hour meetings. Please don’t.", minutes / 30)
                        : AppLocalization.text("A few minutes here and there add up.")
                ),
            ]))
        }
        scenes += self.appScenes(lines)
        scenes += self.modelScenes(lines)
        scenes += Self.featureScenes(extras, lines)
        scenes += self.recordScenes(weekdays: weekdays, lines)
        var finale = ReviewScene(
            .finale,
            AppLocalization.text("Your year at a glance"),
            lines,
            Self.number(self.words),
            AppLocalization.format("words, out loud, in %@", String(self.period.year)),
            [
                AppLocalization.text("Same time next year? Bring your voice."),
                AppLocalization.text("No keyboards were harmed. One was bored."),
                AppLocalization.text("You’ve been a wonderful speaker."),
            ]
        )
        finale.cast = Array(ReviewCurtainCall.order.filter(scenes.map(\.id).contains).prefix(4))
        scenes.append(finale)
        return scenes
    }

    private func wordsScene(_ lines: ReviewLines) -> ReviewScene {
        let pages = self.pages
        let captions = if pages < 2 {
            [
                AppLocalization.text("Your first chapter is underway, and your hands did none of it."),
                AppLocalization.text("Every book starts somewhere. Yours started out loud."),
                AppLocalization.text("Not a novel yet. The plot could use some work."),
            ]
        } else {
            [
                AppLocalization.format("That’s about %lld paperback pages, and your hands did none of it.", pages),
                pages >= 100
                    ? AppLocalization.text("You wrote a book this year. By accident. Out loud.")
                    : AppLocalization.format("You wrote %lld pages this year. By accident. Out loud.", pages),
                AppLocalization.format("About %lld pages. The plot could use some work.", pages),
            ]
        }
        let detail = AppLocalization.format("words across %lld dictations", self.count)
        return ReviewScene(.words, AppLocalization.text("Your words"), lines, Self.number(self.words), detail, captions)
    }

    private func appScenes(_ lines: ReviewLines) -> [ReviewScene] {
        guard let top = self.apps.first else { return [] }
        let others = self.apps.dropFirst()
        let tied = others.first?.sessions == top.sessions
        let share = top.sessions * 100 < self.count ? AppLocalization.text("under 1%") : Self.percent(top.sessions, of: self.count)
        let label = self.apps.count == 1 ? AppLocalization.text("Your most-used app") : AppLocalization.text("Your top apps")
        let options: [ReviewScene.Line]
        if tied || top.sessions == 1 {
            let names = self.apps.prefix { $0.sessions == top.sessions }.map(\.name).joined(separator: AppLocalization.text(" & "))
            let detail = tied
                ? AppLocalization.format("%@ each", top.dictationCount)
                : AppLocalization.format("%@, %@ of your total", top.dictationCount, share)
            let captions = top.sessions == 1
                ? [
                    AppLocalization.text("A cameo still counts."),
                    AppLocalization.text("One line, well delivered."),
                    AppLocalization.text("Blink and you’d miss it."),
                ]
                : [
                    AppLocalization.text("A photo finish. You split the mic."),
                    AppLocalization.text("Joint headliners. Nobody mention it."),
                    AppLocalization.text("You refuse to pick a favorite."),
                ]
            options = captions.map { .init(names, detail, $0) }
        } else {
            let support = switch others.count {
            case 0: AppLocalization.text("No opening act required.")
            case 1: AppLocalization.format("%@ was the opening act.", self.apps[1].name)
            default: AppLocalization.format("%@ opened. %@ carried the cables.", self.apps[1].name, self.apps[2].name)
            }
            options = [
                .init(
                    top.name,
                    AppLocalization.format("got the most mic time: %@, %@ of your total", top.dictationCount, share),
                    others.isEmpty ? AppLocalization.text("You two had a lot to talk about.") : AppLocalization.text("Everyone else was on backing vocals.")
                ),
                .init(top.name, AppLocalization.format("was your headliner: %@, %@ of your total", top.dictationCount, share), support),
                .init(
                    top.name,
                    AppLocalization.format("heard from you %@, %@ of your total", AppLocalization.format("%lld times", top.sessions), share),
                    top.name == "Slack" ? AppLocalization.text("Your keyboard has muted this channel.") : AppLocalization.text("At this point it finishes your sentences.")
                ),
            ]
        }
        var result = [ReviewScene(.apps, label, lines, options, bars: self.apps)]
        guard top.sessions >= 20, let other = others.filter({ $0.sessions >= 20 }).max(by: {
            abs(log($0.average / top.average)) < abs(log($1.average / top.average))
        }) else { return result }
        let pair = [top, other].sorted { $0.average < $1.average }
        let ratio = pair[1].average / pair[0].average
        guard ratio >= 2 else { return result }
        result.append(ReviewScene(
            .comparison,
            AppLocalization.text("Where you went long"),
            lines,
            ratio.formatted(.number.precision(.fractionLength(0...1)).locale(AppLocalization.locale)) + "×",
            AppLocalization.format("as many words per dictation in %@ as in %@", pair[1].name, pair[0].name),
            [
                AppLocalization.format("%@ got the trailer. %@ got the director’s cut.", pair[0].name, pair[1].name),
                AppLocalization.format("%@ got a postcard. %@ got the podcast.", pair[0].name, pair[1].name),
                AppLocalization.format("%@ got a nod. %@ got the whole story.", pair[0].name, pair[1].name),
            ],
            bars: pair
        ))
        return result
    }

    private func modelScenes(_ lines: ReviewLines) -> [ReviewScene] {
        var scenes: [ReviewScene] = []
        let speechName = self.speech.flatMap { SettingsStore.SpeechModel(rawValue: $0.id)?.displayName }
        if let speech = self.speech, let name = speechName {
            let captions = name.contains("Parakeet")
                ? [
                    AppLocalization.text("Finally, a parakeet that writes things down."),
                    AppLocalization.text("It repeats everything you say. For once, that’s the job."),
                    AppLocalization.text("Will work for crackers."),
                ]
                : [
                    AppLocalization.text("This one had a standing appointment."),
                    AppLocalization.text("It hung on your every word. Literally."),
                    AppLocalization.text("A very good listener. Professionally so."),
                ]
            let detail = AppLocalization.format("%lld of %lld known selections", speech.count, speech.known)
            scenes.append(ReviewScene(.speech, AppLocalization.text("Your speech model"), lines, name, detail, captions))
        }
        guard self.cleanups >= 10 else { return scenes }
        let total = Self.number(self.cleanups)
        let share = AppLocalization.format("%@ of your total", Self.percent(self.cleanups, of: self.count))
        scenes.append(ReviewScene(.cleanup, AppLocalization.text("AI cleanup"), lines, [
            .init(total, AppLocalization.format("dictations got tidied up, %@", share), AppLocalization.text("In loving memory of every “um”.")),
            .init(
                total,
                AppLocalization.format("dictations went in rough and came out clean, %@", share),
                AppLocalization.text("The ums were released back into the wild.")
            ),
            .init(total, AppLocalization.format("dictations cleaned up, %@", share), AppLocalization.text("You said “no wait”. It waited.")),
        ]))
        if let editor = self.editor, let name = Self.editorName(editor.id) {
            let detail = AppLocalization.format("%lld of %lld AI cleanups", editor.count, self.cleanups)
            scenes.append(ReviewScene(.editor, AppLocalization.text("Your top cleanup model"), lines, name, detail, [
                speechName.map { AppLocalization.format("%@ took dictation. %@ had the last word.", $0, name) }
                    ?? AppLocalization.text("Your most frequent second opinion."),
                AppLocalization.text("It has seen all your first drafts. It will take them to the grave."),
                AppLocalization.text("Every writer needs an editor. Yours never sighs."),
            ]))
        }
        return scenes
    }

    private static func featureScenes(_ extras: ReviewExtras, _ lines: ReviewLines) -> [ReviewScene] {
        var scenes: [ReviewScene] = []
        if extras.dictionary >= 3 {
            let title = AppLocalization.format("%lld entries", extras.dictionary)
            scenes.append(ReviewScene(.dictionary, AppLocalization.text("Custom dictionary"), lines, title, AppLocalization.text("in your dictionary today"), [
                AppLocalization.text("You corrected it once. It never brought it up again."),
                AppLocalization.text("Somewhere, a spelling bee is nervous."),
                AppLocalization.text("Your coworkers’ names have never been safer."),
            ]))
        }
        if extras.chats >= 2 {
            let title = AppLocalization.format("%lld chats", extras.chats)
            scenes.append(ReviewScene(.command, AppLocalization.text("Command Mode"), lines, title, AppLocalization.text("you started in Command Mode"), [
                AppLocalization.text("Your Mac got promoted from stenographer to assistant."),
                AppLocalization.text("You talked to your computer. This time it listened."),
                AppLocalization.text("It takes orders now. Be nice to it."),
            ]))
        }
        if extras.meetings >= 2 {
            let title = AppLocalization.format("%lld meetings", extras.meetings)
            let detail = AppBrand.format("spanning %@ in FluidMeet", StatsSnapshot.formatMinutes(Int(extras.meetingSeconds / 60)))
            scenes.append(ReviewScene(.meetings, AppBrand.text("FluidMeet"), lines, title, detail, [
                AppLocalization.text("At least one of them could have been a dictation."),
                AppLocalization.text("A lot of tea went cold for this."),
                AppLocalization.text("“You’re on mute” not included."),
            ]))
        }
        if extras.files >= 2 {
            let title = AppLocalization.format("%lld files", extras.files)
            let detail = AppLocalization.format("%@ of audio turned into text", StatsSnapshot.formatMinutes(Int(extras.fileSeconds / 60)))
            scenes.append(ReviewScene(.files, AppLocalization.text("File transcription"), lines, title, detail, [
                AppLocalization.text("The rewind button finally got a day off."),
                AppLocalization.text("All of it written down. None of it rewound."),
                AppLocalization.text("Nobody had to press pause and type."),
            ]))
        }
        return scenes
    }

    private func recordScenes(weekdays: Bool, _ lines: ReviewLines) -> [ReviewScene] {
        var scenes: [ReviewScene] = []
        if let hour = self.peakHour { scenes.append(self.peakScene(hour, lines)) }
        let run = self.longestRun(weekdays: weekdays)
        if run >= 7 {
            let title = weekdays ? AppLocalization.format("%lld weekdays", run) : AppLocalization.format("%lld days", run)
            let detail = AppLocalization.format("in a row, out of %lld active days", self.days)
            scenes.append(ReviewScene(.streak, AppLocalization.text("Your longest streak"), lines, title, detail, [
                run <= ReviewScene.mostCandles
                    ? AppLocalization.text("One candle for each day. Nobody breathe.")
                    : AppLocalization.text("One candle for each day was a fire hazard."),
                run >= (weekdays ? 15 : 21)
                    ? AppLocalization.text("By week three, the mic knew your order.")
                    : AppLocalization.text("Your mic knew you’d be back."),
                AppLocalization.text("Your voice asked for a tea. It got a cake."),
            ]))
        }
        guard self.longest >= 300 else { return scenes }
        let words = AppLocalization.format("%lld words", self.longest)
        scenes.append(ReviewScene(.longest, AppLocalization.text("Your longest dictation"), lines, [
            .init(words, AppLocalization.text("in a single take"), AppLocalization.text("“Quick note,” you said.")),
            .init(words, AppLocalization.text("in one go"), AppLocalization.text("Somewhere in there, you presumably took a breath.")),
            .init(words, AppLocalization.text("in a single take"), AppLocalization.text("The printer has asked for a break.")),
        ]))
        if self.singles >= 5 {
            let times = AppLocalization.format("%lld times", self.singles)
            scenes.append(ReviewScene(.singles, AppLocalization.text("Meanwhile…"), lines, [
                .init(times, AppLocalization.text("you dictated just one word"), AppLocalization.text("We don’t know which one. We hope it was “no”.")),
                .init(times, AppLocalization.text("you said one word and left the stage"), AppLocalization.text("The critics called it “brief”.")),
                .init(times, AppLocalization.text("you dictated just one word"), AppLocalization.text("A whole microphone. One word. Respect.")),
            ]))
        }
        return scenes
    }

    private func peakScene(_ hour: Int, _ lines: ReviewLines) -> ReviewScene {
        let time = DateFormatter()
        time.locale = AppLocalization.locale
        // Pichi: the interface language decides between "3 PM" and "15:00".
        let hours = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: AppLocalization.locale)
        time.dateFormat = hours?.contains("a") == false ? "H:mm" : "h a"
        // The histogram already uses local wall-clock hours.
        time.timeZone = .gmt
        func label(_ h: Int) -> String {
            time.string(from: Date(timeIntervalSinceReferenceDate: Double(h % 24) * 3600))
        }
        let captions = if hour >= 21 || hour < 5 {
            [AppLocalization.text("Everyone else went to bed. You had notes."), AppLocalization.text("The neighbors know your roadmap."), AppLocalization.text("The moon has started taking minutes.")]
        } else if hour < 10 {
            [AppLocalization.text("The mic was up before the coffee."), AppLocalization.text("The birds had competition."), AppLocalization.text("Good morning to you and your microphone.")]
        } else {
            [AppLocalization.text("Your mic had a regular appointment."), AppLocalization.text("Prime time, by your own schedule."), AppLocalization.text("Some people take a break around now. You took dictation.")]
        }
        let detail = AppLocalization.format("to %@, with %@", label(hour + 1), AppLocalization.format("%lld dictations", self.peakCount))
        return ReviewScene(.peak, AppLocalization.text("Your busiest hour"), lines, label(hour), detail, captions)
    }

    static func percent(_ count: Int, of total: Int) -> String {
        (Double(count) / Double(total)).formatted(.percent.precision(.fractionLength(0)).locale(AppLocalization.locale))
    }

    /// Pichi: grouped the way the interface language writes numbers.
    static func number(_ value: Int) -> String {
        value.formatted(.number.locale(AppLocalization.locale))
    }

    /// Only display recognized names. Custom IDs can contain private endpoint or deployment names.
    private static func editorName(_ id: String) -> String? {
        switch id {
        case "fluid-1.1-splash": return "Splash"
        case "fluid-1.1-ripple": return "Ripple"
        case "fluid-1-pico-96k-dflash": return "Fluid 1 Pico"
        case "fluid-1-mini-96k-dflash": return "Fluid 1 Mini"
        case "fluid-1": return "Fluid 1"
        default:
            // Pichi: the registered on-device model has a public name of its own.
            if let local = PrivateAIProviderFeature.shared.model(id: id) { return local.displayName }
            return ModelRepository.builtInProviderIDs.contains { ModelRepository.shared.defaultModels(for: $0).contains(id) } ? id : nil
        }
    }
}
