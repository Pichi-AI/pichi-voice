@testable import FluidVoice_Debug
import AppKit
import SwiftUI
import XCTest

/// Pichi: Year in Review of the parent, in the language of the interface and in the private profile that is open.
/// The parent's YearReviewTests cover its numbers, its season and its playback, in English.
@MainActor
final class PichiYearReviewTests: XCTestCase {
    /// Every slide picks one of three lines, so each story is told often enough to show all of them.
    func testEveryLineOfEverySlideIsRussian() {
        var years = [PichiYearReviewFixture.review()]
        var sparse = PichiYearReviewFixture.review(words: 400, count: 20, days: 5, best: 3)
        sparse.apps = [.init(name: "Mail", sessions: 1, words: 20)]
        var tied = PichiYearReviewFixture.review(peakHour: 7)
        tied.apps = [.init(name: "Mail", sessions: 5, words: 90), .init(name: "Notes", sessions: 5, words: 40)]
        var alone = PichiYearReviewFixture.review(words: 9000, best: 70, peakHour: 14)
        alone.apps = [.init(name: "Slack", sessions: 30, words: 900)]
        alone.speech = YearReview.Model([SettingsStore.SpeechModel.gigaam.rawValue: 100])
        years += [sparse, tied, alone]

        PichiInterfaceLanguageOverride.run(.russian) {
            let names = Set(PichiYearReviewFixture.names.flatMap(Self.latinWords))
            var captions: [ReviewScene.Kind: Set<String>] = [:]
            for seed in 0..<60 {
                for (index, year) in years.enumerated() {
                    for scene in PichiYearReviewFixture.story(year, weekdays: index == 3, seed: seed) {
                        for text in [scene.label, scene.title, scene.detail, scene.caption] {
                            XCTAssertEqual(Self.latinWords(text).filter { !names.contains($0) }, [], "\(scene.id.rawValue): \(text)")
                            XCTAssertFalse(text.contains("%l") || text.contains("%@"), "\(scene.id.rawValue): \(text)")
                        }
                        if index == 0 { captions[scene.id, default: []].insert(scene.caption) }
                    }
                }
            }
            XCTAssertEqual(captions.count, 18)
            for (kind, lines) in captions {
                XCTAssertEqual(lines.count, 3, "\(kind.rawValue) keeps its three different lines")
            }
        }
    }

    func testCountsAgreeWithTheirNouns() {
        PichiInterfaceLanguageOverride.run(.russian) {
            for (count, noun) in [1: "диктовку", 2: "диктовки", 5: "диктовок", 21: "диктовку", 112: "диктовок"] {
                let scene = PichiYearReviewFixture.story(PichiYearReviewFixture.review(count: count)).first { $0.id == .words }
                XCTAssertEqual(scene?.detail, "столько слов за \(count) \(noun)")
            }
            // The share card draws the number apart from its unit.
            let totals = ReviewTotals(review: PichiYearReviewFixture.review(count: 21, days: 3), typingWPM: 40).metrics
            XCTAssertEqual(totals.map(\.0), ["диктовка", "активных дня", "примерно сэкономлено"])
            XCTAssertEqual(totals.prefix(2).map(\.1), ["21", "3"])
        }
    }

    func testTheBusiestHourIsWrittenLikeOtherTimesOfTheInterface() throws {
        func scene(_ language: PichiInterfaceLanguage) throws -> ReviewScene {
            try PichiInterfaceLanguageOverride.run(language) {
                try XCTUnwrap(PichiYearReviewFixture.story().first { $0.id == .peak })
            }
        }
        XCTAssertEqual(try scene(.russian).title, "23:00")
        XCTAssertEqual(try scene(.russian).detail, "до 0:00, 312 диктовок")
        XCTAssertEqual(try scene(.english).title, "11 PM")
        XCTAssertEqual(try scene(.english).detail, "to 12 AM, with 312 dictations")
    }

    func testTheProductAndTheCleanupModelKeepTheirOwnNames() throws {
        let privacy = try XCTUnwrap(PichiYearReviewFixture.story().first { $0.id == .privacy })
        XCTAssertTrue(privacy.detail.contains(AppBrand.appName), privacy.detail)
        let local = try XCTUnwrap(PrivateAIModelRegistry.modelIDs().compactMap { PrivateAIModelRegistry.model(id: $0) }.first)
        var review = PichiYearReviewFixture.review()
        review.editor = YearReview.Model([local.id: 900])
        XCTAssertEqual(PichiYearReviewFixture.story(review).first { $0.id == .editor }?.title, local.displayName)
        // An unknown model can be somebody's private deployment, so its slide stays away.
        review.editor = YearReview.Model(["private-deployment": 900])
        XCTAssertNil(PichiYearReviewFixture.story(review).first { $0.id == .editor })
    }

    /// The drawings place these words at fixed spots, so every language needs the same number of them.
    func testTheDrawnExamplesFitTheirPlacesInEveryLanguage() {
        for language in PichiInterfaceLanguage.allCases {
            PichiInterfaceLanguageOverride.run(language) {
                let spoken = ReviewExample.spoken.joined().map(ReviewExample.letters)
                let cleaned = ReviewExample.cleaned.joined().map(ReviewExample.letters)
                XCTAssertEqual(ReviewExample.spoken.count, 3, language.rawValue)
                XCTAssertEqual(ReviewExample.cleaned.count, 2, language.rawValue)
                XCTAssertEqual(Set(spoken).count, spoken.count, "\(language.rawValue): a word that is said twice could not be found again")
                XCTAssertEqual(spoken.filter(cleaned.contains), cleaned, "\(language.rawValue): the kept words stay in their order")
                XCTAssertEqual(spoken.count - cleaned.count, 4, "\(language.rawValue): four words fall out")
                XCTAssertEqual(ReviewExample.names.count, 3, language.rawValue)
                XCTAssertTrue(ReviewExample.names.allSatisfy { $0.filter(\.isLetter).count == ReviewExample.columns }, language.rawValue)
                XCTAssertTrue(ReviewExample.alphabet.allSatisfy(\.isUppercase), language.rawValue)
                XCTAssertGreaterThan(ReviewExample.alphabet.count, 20, language.rawValue)
            }
        }
        // A translation with other lengths leaves gaps on the board. It must not read past a row.
        let board = ReviewExample.board(of: ["ab", "far too many letters"])
        XCTAssertEqual(board.map(\.count), [10, 10, 10])
        XCTAssertEqual(board.map { String($0) }, ["AB        ", "FARTOOMANY", "          "])
    }

    func testDrawnWordsFollowTheInterfaceLanguage() throws {
        for scene in PichiYearReviewFixture.story() where [.time, .cleanup, .dictionary].contains(scene.id) {
            // The same slide each time: only what the drawing itself writes can differ.
            let slide = PichiYearReviewFixture.slide(scene)
            func picture(_ language: PichiInterfaceLanguage) throws -> CGImage {
                try PichiInterfaceLanguageOverride.run(language) {
                    let art = YearReviewArt(slide: slide, motion: ReviewMotion(time: ReviewPlayback.duration)).frame(width: 400, height: 330)
                    return try XCTUnwrap(ImageRenderer(content: art.appTheme(.dark)).cgImage)
                }
            }
            let english = try picture(.english)
            let repeated = try Self.changedPixels(from: english, to: picture(.english))
            let translated = try Self.changedPixels(from: english, to: picture(.russian))
            XCTAssertGreaterThan(translated, 100, "\(scene.id.rawValue) says the same in both languages")
            XCTAssertLessThan(repeated * 20, translated, "\(scene.id.rawValue): \(repeated) pixels changed without another language")
        }
    }

    /// How many pixels look different. Smooth edges come out a shade apart now and then, and nobody sees that.
    private static func changedPixels(from first: CGImage, to second: CGImage) throws -> Int {
        func bytes(_ image: CGImage) throws -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
            let isDrawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = CGContext(
                    data: buffer.baseAddress, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) else { return false }
                context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
                return true
            }
            XCTAssertTrue(isDrawn)
            return bytes
        }
        let (one, other) = (try bytes(first), try bytes(second))
        guard one.count == other.count else { return max(one.count, other.count) / 4 }
        return stride(from: 0, to: one.count, by: 4).count { pixel in
            (0..<4).contains { abs(Int(one[pixel + $0]) - Int(other[pixel + $0])) > 48 }
        }
    }

    /// All slides as people share them, one sheet for each format. The sheets stay with the test's result to be looked at.
    func testSharedSlidesAreRussian() async throws {
        try await PichiInterfaceLanguageOverride.run(.russian) {
            XCTAssertEqual(ReviewExportFormat.allCases.map(\.title), ["Пост в X", "Сторис"])
            let story = PichiYearReviewFixture.story().dropFirst()
            let finale = try PichiYearReviewFixture.slide(XCTUnwrap(story.last))
            XCTAssertEqual(finale.disclosure, "Персонажи на картинке намекают на ваши встречи и самое разговорчивое время дня.")
            for format in ReviewExportFormat.allCases {
                var pictures: [NSBitmapImageRep] = []
                for scene in story {
                    let picture = await PichiYearReviewFixture.slide(scene).rendered(format: format)
                    pictures.append(try XCTUnwrap(picture, scene.id.rawValue))
                }
                XCTAssertEqual(pictures.count, 17)
                try self.keepSheet(of: pictures, size: format.size, named: "Year in Review, \(format.rawValue)")
            }
        }
    }

    func testAnswersStayWithTheProfileThatGaveThem() throws {
        let year = 2026
        let key = YearReviewCampaign(defaults: .standard, year: year).key
        let original = PrivateProfileStorage.current
        let own = (answer: UserDefaults.standard.string(forKey: key), seed: UserDefaults.standard.object(forKey: ReviewLines.key) as? Int)
        let invitation = YearReviewInvitation.shared
        let account = try PrivateProfileStorage.proposed(
            context: .init(identity: .init(issuer: "https://synthetic.invalid", subject: "review", internalUserID: "review"),
                           organizationID: nil, workspaceID: nil, generation: UUID()),
            generation: UUID()
        )
        let domain = AppBrand.storageNamespace + ".private-profile." + account.id
        PrivateProfileStorage.select(account)
        defer {
            PrivateProfileStorage.select(original)
            UserDefaults.standard.removePersistentDomain(forName: domain)
        }
        XCTAssertFalse(YearReviewInvitation.shared === invitation, "Another profile has an invitation of its own")

        YearReviewInvitation.shared.consume(year: year)
        let lines = ReviewLines.saved(year: year)
        let saved = UserDefaults.standard.persistentDomain(forName: domain)
        XCTAssertEqual(saved?[key] as? String, "finished")
        XCTAssertEqual(saved?[ReviewLines.key] as? Int, lines.seed)
        XCTAssertEqual(UserDefaults.standard.string(forKey: key), own.answer)
        XCTAssertEqual(UserDefaults.standard.object(forKey: ReviewLines.key) as? Int, own.seed)
    }

    func testLeavingAProfileTakesItsInvitationAway() throws {
        let guest = try PichiMeetingGuestProfile()
        defer { guest.restore() }
        let year = 2026
        let key = YearReviewCampaign(defaults: PrivateProfileDefaults.shared, year: year).key
        let answer = PrivateProfileDefaults.shared.string(forKey: key)
        let invitation = YearReviewInvitation.shared
        invitation.bannerYear = year
        invitation.request = YearReviewRequest(year: year, source: .popup)

        invitation.prepareForPrivateProfileTransition()
        // A cleanup that failed is asked for again.
        invitation.prepareForPrivateProfileTransition()

        XCTAssertNil(invitation.bannerYear)
        XCTAssertNil(invitation.request)
        XCTAssertNil(invitation.permissionYear)
        XCTAssertEqual(PrivateProfileDefaults.shared.string(forKey: key), answer, "Nobody declined the invitation")
    }

    /// The history of the open profile has nothing for this year, as after a profile was left or its history deleted.
    func testTheStoryClosesWithoutItsYear() async throws {
        let guest = try PichiMeetingGuestProfile()
        defer { guest.restore() }
        var closed = false
        let content = ReviewWindowContent(year: 1999, meetingHistory: MeetingHistorySnapshot { [] }, close: { closed = true })
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 1000, height: 700),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: content.appTheme(.dark))
        window.orderFrontRegardless()
        defer {
            window.contentView = nil
            window.close()
        }
        let deadline = Date().addingTimeInterval(5)
        while !closed, Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(closed)
    }

    private static func latinWords(_ text: String) -> [String] {
        text.split { !($0.isLetter && $0.isASCII) }.filter { $0.count > 1 }.map(String.init)
    }

    private func keepSheet(of pictures: [NSBitmapImageRep], size: CGSize, named name: String) throws {
        let columns = size.width > size.height ? 4 : 6
        let cell = CGSize(width: size.width * 0.75, height: size.height * 0.75)
        let sheet = VStack(alignment: .leading, spacing: 6) {
            ForEach(0..<((pictures.count + columns - 1) / columns), id: \.self) { row in
                HStack(spacing: 6) {
                    ForEach(row * columns..<min(pictures.count, (row + 1) * columns), id: \.self) { index in
                        if let image = pictures[index].cgImage {
                            Image(decorative: image, scale: 2).resizable().frame(width: cell.width, height: cell.height)
                        }
                    }
                }
            }
        }
        let image = try XCTUnwrap(ImageRenderer(content: sheet).cgImage)
        let picture = XCTAttachment(
            data: try XCTUnwrap(NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.85])),
            uniformTypeIdentifier: "public.jpeg"
        )
        picture.name = name
        picture.lifetime = .keepAlways
        self.add(picture)
    }
}

/// A synthetic year with enough in it for every slide.
@MainActor
enum PichiYearReviewFixture {
    static let extras = ReviewExtras(dictionary: 42, chats: 18, meetings: 42, meetingSeconds: 94_500, files: 14, fileSeconds: 23_456)

    static func review(words: Int = 118_800, count: Int = 2148, days: Int = 186, best: Int = 21, peakHour: Int = 23) -> YearReview {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let now = calendar.date(from: DateComponents(year: 2026, month: 12, day: 20)) ?? .distantPast
        var review = YearReview(period: ReviewPeriod(now: now, calendar: calendar), words: words, count: count, days: days, best: best)
        review.weekdayBest = best
        review.longest = 842
        review.singles = 7
        review.cleanups = count / 2 + 10
        review.apps = [
            .init(name: "Mail", sessions: 408, words: 16_320), .init(name: "Notes", sessions: 350, words: 4200),
            .init(name: "Safari", sessions: 57, words: 1140),
        ]
        review.speech = YearReview.Model([SettingsStore.SpeechModel.parakeetTDT.rawValue: 1800, "other": 348])
        review.editor = YearReview.Model(["fluid-1.1-splash": 902])
        review.peakHour = peakHour
        review.peakCount = 312
        return review
    }

    /// The cover and all slides that follow it.
    static func story(_ year: YearReview? = nil, weekdays: Bool = false, seed: Int = 0) -> [ReviewScene] {
        let review = year ?? self.review()
        let lines = ReviewLines(seed: seed, year: review.period.year)
        return [review.cover(lines)] + review.scenes(typingWPM: 40, weekdays: weekdays, extras: self.extras, lines: lines)
    }

    static func slide(_ scene: ReviewScene) -> ReviewSlide {
        ReviewSlide(scene: scene, review: self.review(), typingWPM: 40, weekdays: false)
    }

    /// Names in the story that are the same in every language.
    static var names: [String] {
        ["Mail", "Notes", "Safari", "Slack", "Mac", "Splash", AppBrand.appName, AppBrand.meetingName,
         SettingsStore.SpeechModel.parakeetTDT.displayName, SettingsStore.SpeechModel.gigaam.displayName]
    }
}
