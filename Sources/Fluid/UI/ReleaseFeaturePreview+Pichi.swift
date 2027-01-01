import SwiftUI

/// Card illustrations of Pichi releases: static pictures with no live data, like the ones in
/// `ReleaseFeaturePreview`, which draws the shared frame around them.
struct PichiReleaseFeaturePreview: View {
    let kind: ReleaseHighlightsContent.Preview
    @Environment(\.theme) private var theme
    @Environment(\.locale) private var locale

    var body: some View {
        switch self.kind {
        case .meetingList: self.meetingList
        case .transcriptPages: self.transcriptPages
        case .browserCalls: self.browserCalls
        case .meetingSearch: self.meetingSearch
        case .meetingNotes: self.meetingNotes
        case .calendarNames: self.calendarNames
        case .callNames: self.callNames
        case .wordPlayback: self.wordPlayback
        case .savedCorrection: self.savedCorrection
        case .agentAccess: self.agentAccess
        case .newLook: self.newLook
        case .compactRecordings: self.compactRecordings
        case .soundWave: self.soundWave
        default: EmptyView()
        }
    }

    /// One meeting is still being processed while another one can already be renamed.
    private var meetingList: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                self.symbol("waveform")
                VStack(alignment: .leading, spacing: 4) {
                    Text(self.text("Team sync")).font(.fluidSystem(size: 11, weight: .semibold))
                    HStack(spacing: 6) {
                        Text(self.text("Processing…")).font(.fluidSystem(size: 9))
                            .foregroundStyle(self.theme.look.secondaryText)
                        Capsule().fill(self.theme.look.quietFill).frame(height: 4)
                            .overlay(alignment: .leading) {
                                Capsule().fill(self.theme.palette.accent).frame(width: 34, height: 4)
                            }
                    }
                }
            }
            FluidHairline()
            HStack(spacing: 8) {
                self.symbol("person.2")
                Text(self.text("Lecture")).font(.fluidSystem(size: 11, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 0)
                HStack(spacing: 4) {
                    Image(systemName: "pencil")
                    Text(self.text("Rename")).fixedSize()
                }
                .font(.fluidSystem(size: 9, weight: .semibold))
                .foregroundStyle(self.theme.palette.accentText)
                .padding(.vertical, 4).padding(.horizontal, 8)
                .background(self.theme.look.quietFill, in: Capsule())
            }
        }
    }

    /// The reader of a long transcript with its page controls.
    private var transcriptPages: some View {
        VStack(alignment: .leading, spacing: 10) {
            self.line("A", "Let’s go over the plan for the week.")
            self.line("M", "I’ll share the numbers first.")
            FluidHairline()
            HStack(spacing: 8) {
                Label(self.text("Back"), systemImage: "chevron.left")
                Spacer(minLength: 0)
                Text(verbatim: "2 / 14").font(.fluidSystem(size: 9, design: .monospaced))
                    .foregroundStyle(self.theme.look.secondaryText)
                Spacer(minLength: 0)
                HStack(spacing: 4) {
                    Text(self.text("Next"))
                    Image(systemName: "chevron.right")
                }
            }
            .font(.fluidSystem(size: 9, weight: .semibold))
            .foregroundStyle(self.theme.palette.accentText)
        }
    }

    /// A call page in the browser and the setting that decides whether it is noticed.
    private var browserCalls: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 5) {
                ForEach(0..<3, id: \.self) { _ in
                    Circle().fill(self.theme.palette.cardBorder).frame(width: 6, height: 6)
                }
                Label { Text(verbatim: "meet.google.com") } icon: { Image(systemName: "video.fill") }
                    .font(.fluidSystem(size: 9))
                    .foregroundStyle(self.theme.look.secondaryText)
                    .padding(.vertical, 4).padding(.horizontal, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(self.theme.look.quietFill, in: Capsule())
            }
            FluidHairline()
            HStack(spacing: 8) {
                Text(self.text("Include browser meetings")).font(.fluidSystem(size: 10, weight: .medium))
                Spacer(minLength: 0)
                self.toggle(isOn: true)
            }
        }
    }

    /// The meeting list, where a search also finds the words that were said.
    private var meetingSearch: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(self.text("numbers"), systemImage: "magnifyingglass")
                .font(.fluidSystem(size: 10))
                .padding(.vertical, 5).padding(.horizontal, 8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(self.theme.look.quietFill, in: RoundedRectangle(cornerRadius: 6))
            self.found("Team sync", at: "10:00", symbol: "waveform")
            FluidHairline()
            self.found("Interview", at: "14:30", symbol: "person.2")
        }
    }

    /// The notes of a meeting, one tab away from its transcript.
    private var meetingNotes: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(spacing: 6) {
                Text(self.text("Transcript")).foregroundStyle(self.theme.look.secondaryText)
                    .padding(.vertical, 4).padding(.horizontal, 8)
                Label(self.text("Notes"), systemImage: "note.text").foregroundStyle(self.theme.palette.accentText)
                    .padding(.vertical, 4).padding(.horizontal, 8)
                    .background(self.theme.look.quietFill, in: Capsule())
            }
            .font(.fluidSystem(size: 9, weight: .semibold))
            Text(self.text("Plan for the week")).font(.fluidSystem(size: 12, weight: .semibold))
            ForEach(["Send the numbers on Friday", "Pick the next date"], id: \.self) { key in
                HStack(spacing: 7) {
                    Circle().fill(self.theme.palette.accent).frame(width: 4, height: 4)
                    Text(self.text(key)).font(.fluidSystem(size: 10))
                }
            }
        }
    }

    /// The event gives the recording its title, the invite suggests names for the speakers.
    private var calendarNames: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                self.symbol("calendar")
                VStack(alignment: .leading, spacing: 3) {
                    Text(self.text("Team sync")).font(.fluidSystem(size: 11, weight: .semibold))
                    Text(verbatim: "10:00 - 10:30").font(.fluidSystem(size: 9, design: .monospaced))
                        .foregroundStyle(self.theme.look.secondaryText)
                }
            }
            FluidHairline()
            HStack(spacing: 6) {
                self.initial("A")
                self.initial("M")
                Text(self.text("Name from calendar invite")).font(.fluidSystem(size: 10))
            }
        }
    }

    /// The tiles of a call, and the words below them under the same people.
    private var callNames: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                ForEach(["A", "M"], id: \.self) { letter in
                    self.initial(letter)
                        .frame(maxWidth: .infinity, minHeight: 34)
                        .background(self.theme.look.quietFill, in: RoundedRectangle(cornerRadius: 6))
                }
            }
            FluidHairline()
            self.line("A", "Let’s go over the plan for the week.")
            self.line("M", "I’ll share the numbers first.")
        }
    }

    /// The word that was clicked is marked, and the player under the text plays from it.
    private var wordPlayback: some View {
        VStack(alignment: .leading, spacing: 10) {
            self.line("A", "Let’s go over the plan for the week.")
            HStack(alignment: .top, spacing: 8) {
                self.initial("M")
                Text(self.marked("numbers", in: "I’ll share the numbers first.")).font(.fluidSystem(size: 10))
            }
            Divider()
            HStack(spacing: 7) {
                Image(systemName: "pause.fill").font(.fluidSystem(size: 9)).foregroundStyle(self.theme.palette.accentText)
                Capsule().fill(self.theme.palette.cardBackground).frame(height: 4)
                    .overlay(alignment: .leading) {
                        Capsule().fill(self.theme.palette.accent).frame(width: 52, height: 4)
                    }
                Text(verbatim: "0:24").font(.fluidSystem(size: 9, design: .monospaced))
                    .foregroundStyle(self.theme.palette.secondaryText)
            }
        }
    }

    /// The notice after a correction in another app: what was heard, what was saved, and the way back.
    private var savedCorrection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                self.symbol("text.book.closed.fill")
                Text(self.text("Saved to Dictionary")).font(.fluidSystem(size: 11, weight: .semibold))
            }
            HStack(spacing: 7) {
                Text(self.text("peachy")).foregroundStyle(self.theme.palette.secondaryText)
                Image(systemName: "arrow.right").font(.fluidSystem(size: 8)).foregroundStyle(self.theme.palette.secondaryText)
                Text(verbatim: "Pichi").fontWeight(.semibold).foregroundStyle(self.theme.palette.accentText)
                Spacer(minLength: 0)
                Image(systemName: "arrow.uturn.backward")
                Image(systemName: "checkmark")
            }
            .font(.fluidSystem(size: 11))
            .padding(8)
            .background(self.theme.palette.cardBackground, in: RoundedRectangle(cornerRadius: 6))
        }
    }

    /// The page where an agent is connected and what it may read is chosen.
    private var agentAccess: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                self.symbol("point.3.connected.trianglepath.dotted")
                Text(verbatim: "Claude").font(.fluidSystem(size: 11, weight: .semibold))
                Spacer(minLength: 0)
                self.toggle(isOn: true)
            }
            Divider()
            ForEach(["Meetings", "Dictations"], id: \.self) { kind in
                HStack(spacing: 8) {
                    Text(self.text(kind)).font(.fluidSystem(size: 10))
                    Spacer(minLength: 0)
                    self.toggle(isOn: kind == "Meetings")
                }
            }
        }
    }

    /// A dictation with its player: the wave is filled up to the moment that sounds now.
    private var soundWave: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 8) {
                self.symbol("mic")
                Text(self.text("I’ll share the numbers first.")).font(.fluidSystem(size: 10))
            }
            Divider()
            HStack(spacing: 7) {
                Image(systemName: "pause.fill").font(.fluidSystem(size: 9)).foregroundStyle(self.theme.palette.accentText)
                HStack(spacing: 2) {
                    ForEach(Array([5.0, 9, 16, 11, 20, 14, 7, 4, 10, 18, 22, 13, 8, 15, 19, 10, 6, 12, 17, 9, 5, 8, 4].enumerated()), id: \.offset) { index, height in
                        Capsule().fill(index < 10 ? AnyShapeStyle(self.theme.palette.accent) : AnyShapeStyle(self.theme.palette.cardBorder))
                            .frame(width: 3, height: height)
                    }
                }
                .frame(height: 22)
                Spacer(minLength: 0)
                Text(verbatim: "0:07").font(.fluidSystem(size: 9, design: .monospaced))
                    .foregroundStyle(self.theme.look.secondaryText)
            }
        }
    }

    /// The same hour of a call before and after.
    private var compactRecordings: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(self.text("Team sync"), systemImage: "waveform").font(.fluidSystem(size: 11, weight: .medium)).lineLimit(1)
            ForEach([(bytes: Int64(1_800_000_000), width: 190.0, isNow: false), (bytes: 65_000_000, width: 12.0, isNow: true)], id: \.bytes) { size in
                VStack(alignment: .leading, spacing: 4) {
                    Text(size.bytes, format: .byteCount(style: .file)).font(.fluidSystem(size: 10, weight: .medium)).monospacedDigit()
                        .foregroundStyle(size.isNow ? self.theme.look.text : self.theme.look.secondaryText)
                    Capsule().fill(size.isNow ? AnyShapeStyle(self.theme.palette.accent) : AnyShapeStyle(self.theme.look.quietFill))
                        .frame(width: size.width, height: 9)
                }
            }
        }
    }

    /// The window with its short side panel, a search field with the main button beside it, and quiet rows.
    private var newLook: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 9) {
                ForEach(["Meetings", "Speech & AI", "Dictionary"], id: \.self) { page in
                    Text(self.text(page)).font(.fluidSystem(size: 9, weight: .medium)).lineLimit(1)
                        .foregroundStyle(page == "Meetings" ? self.theme.palette.accentForeground : self.theme.look.text)
                        .padding(.vertical, 4).padding(.horizontal, 7)
                        .frame(width: 74, alignment: .leading)
                        .background(page == "Meetings" ? self.theme.palette.accent : .clear, in: RoundedRectangle(cornerRadius: 5))
                }
            }
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").font(.fluidSystem(size: 9))
                        .foregroundStyle(self.theme.look.secondaryText)
                        .padding(.vertical, 5).padding(.horizontal, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(self.theme.look.quietFill, in: Capsule())
                    Image(systemName: "record.circle").font(.fluidSystem(size: 9, weight: .semibold))
                        .foregroundStyle(self.theme.palette.accentForeground)
                        .padding(.vertical, 5).padding(.horizontal, 10)
                        .background(self.theme.palette.accent, in: Capsule())
                }
                ForEach(["Team sync", "Interview"], id: \.self) { title in
                    FluidHairline()
                    Text(self.text(title)).font(.fluidSystem(size: 10, weight: .medium)).lineLimit(1)
                }
            }
        }
    }

    private func toggle(isOn: Bool) -> some View {
        Capsule().fill(isOn ? self.theme.palette.accent : self.theme.palette.cardBorder).frame(width: 26, height: 15)
            .overlay(alignment: isOn ? .trailing : .leading) {
                Circle().fill(self.theme.palette.accentForeground).frame(width: 11, height: 11).padding(2)
            }
    }

    private func marked(_ word: String, in sentence: String) -> AttributedString {
        var text = AttributedString(self.text(sentence))
        if let range = text.range(of: self.text(word)) {
            text[range].backgroundColor = self.theme.palette.accent.opacity(0.18)
            text[range].foregroundColor = self.theme.palette.accentText
        }
        return text
    }

    private func text(_ key: String) -> String {
        AppLocalization.text(key, locale: self.locale)
    }

    private func symbol(_ name: String) -> some View {
        Image(systemName: name)
            .font(.fluidSystem(size: 11)).foregroundStyle(self.theme.palette.accentText)
            .frame(width: 23, height: 23)
            .background(self.theme.look.quietFill, in: RoundedRectangle(cornerRadius: 6))
    }

    private func initial(_ letter: String) -> some View {
        Circle().fill(self.theme.palette.accent.opacity(0.18))
            .frame(width: 19, height: 19)
            .overlay(Text(verbatim: letter).font(.fluidSystem(size: 9, weight: .medium))
                .foregroundStyle(self.theme.palette.accentText))
    }

    private func line(_ initial: String, _ key: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            self.initial(initial)
            Text(self.text(key)).font(.fluidSystem(size: 10))
        }
    }

    private func found(_ title: String, at time: String, symbol: String) -> some View {
        HStack(spacing: 8) {
            self.symbol(symbol)
            Text(self.text(title)).font(.fluidSystem(size: 11, weight: .semibold))
            Spacer(minLength: 0)
            Text(verbatim: time).font(.fluidSystem(size: 9, design: .monospaced))
                .foregroundStyle(self.theme.look.secondaryText)
        }
    }
}
