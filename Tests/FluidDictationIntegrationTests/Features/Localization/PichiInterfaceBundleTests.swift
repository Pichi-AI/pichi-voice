import AppKit
@testable import FluidVoice_Debug
import SwiftUI
import XCTest

/// SwiftUI asks the main bundle for every literal text and names the interface language.
@MainActor
final class PichiInterfaceBundleTests: XCTestCase {
    private typealias Lookup = @convention(c) (Bundle, Selector, NSString, NSString?, NSString?, NSString?) -> NSObject

    func testTheAppTakesOverInterfaceLookupsAtLaunch() {
        // The application under test starts like the released one, before any test runs.
        XCTAssertTrue(Bundle.main is PichiInterfaceBundle)
        PichiInterfaceBundle.install()
        XCTAssertTrue(Bundle.main is PichiInterfaceBundle, "Installing twice changes nothing")
        XCTAssertEqual(Bundle.main.bundleIdentifier, Bundle(url: Bundle.main.bundleURL)?.bundleIdentifier)
    }

    func testEveryAnswerIsTheSystemsOwn() {
        let texts: [(key: NSString, value: NSString?, table: NSString?)] = [
            ("Rename Meeting", nil, nil), ("%lld words", nil, "Localizable"), ("Error: %@", nil, ""),
            ("There is no such text", nil, nil), ("There is no such text either", "Fallback", nil),
            ("CFBundleName", nil, "InfoPlist"),
        ]
        for language in ["ru", "en", "fr", nil] as [NSString?] {
            for text in texts {
                for lookup in [PichiInterfaceBundle.stringLookup, PichiInterfaceBundle.attributedLookup] {
                    XCTAssertEqual(
                        self.answer(lookup, text.key, value: text.value, table: text.table, language: language),
                        PichiInterfaceBundle.systemAnswer(lookup, key: text.key, value: text.value, table: text.table, localization: language),
                        "\(text.key) in \(language ?? "the process language")")
                }
            }
        }
        // Equal characters do not prove the plural rules, which the system attaches to the object.
        let counted = self.answer(PichiInterfaceBundle.stringLookup, "%lld words", language: "ru") as? NSString
        XCTAssertEqual(counted.map { String(format: $0 as String, locale: Locale(identifier: "ru"), 3) }, "3 слова")
        let title = self.answer(PichiInterfaceBundle.attributedLookup, "Rename Meeting", language: "ru") as? NSAttributedString
        XCTAssertEqual(title?.string, "Переименовать встречу")
        XCTAssertEqual(title?.attribute(.languageIdentifier, at: 0, effectiveRange: nil) as? String, "ru",
                       "Hyphenation and VoiceOver follow the language of the text")
    }

    func testLiteralTextsOfAPageAreDrawnInTheInterfaceLanguage() throws {
        PichiHostedAccessibility.turnOn(for: self)
        for (language, expected) in [("ru", ["Переименовать встречу", "3 слова"]), ("en", ["Rename Meeting", "3 words"])] {
            let host = NSHostingView(rootView: self.page(words: 3, language: language))
            let window = self.window(host)
            defer { window.close() }
            let drawn = self.texts(in: host)
            for text in expected { XCTAssertTrue(drawn.contains(text), "\(text) is not among \(drawn)") }
        }
    }

    /// Compares processor time of this thread only, so a busy Mac cannot fail the test.
    func testPageUpdatesDoNotReadTheCatalogAgain() {
        let updates = 20
        let host = NSHostingView(rootView: self.page(words: 0, language: "ru"))
        let window = self.window(host)
        defer { window.close() }
        let reading = self.processorTime {
            for _ in 0..<updates {
                autoreleasepool {
                    _ = PichiInterfaceBundle.systemAnswer(PichiInterfaceBundle.stringLookup, key: "Rename Meeting",
                                                          value: nil, table: nil, localization: "ru")
                }
            }
        }
        let updating = self.processorTime {
            for words in 1...updates {
                autoreleasepool {
                    host.rootView = self.page(words: words, language: "ru")
                    host.layoutSubtreeIfNeeded()
                }
            }
        }
        XCTAssertLessThan(updating, reading, "Each update looks up two texts and must not pay for one reading of the catalog")
    }

    private func page(words: Int, language: String) -> some View {
        VStack {
            Text("Rename Meeting")
            Text("\(words) words")
        }
        // The binding is new on every pass, as on the meeting page, so SwiftUI looks the title up again.
        .alert("Delete Meeting?", isPresented: Binding(get: { words < 0 }, set: { _ in })) { Button("Cancel") {} }
        .environment(\.locale, Locale(identifier: language))
    }

    private func window(_ content: NSView) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 320, height: 160),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = content
        // An ordered-front window, even off screen, is what makes SwiftUI build its accessibility tree.
        window.orderFrontRegardless()
        content.layoutSubtreeIfNeeded()
        return window
    }

    private func answer(_ lookup: Selector, _ key: NSString, value: NSString? = nil, table: NSString? = nil, language: NSString?) -> NSObject {
        unsafeBitCast(Bundle.main.method(for: lookup), to: Lookup.self)(.main, lookup, key, value, table, language)
    }

    /// SwiftUI exposes its texts to AppKit accessibility as objects under the hosting view.
    private func texts(in root: NSObject) -> [String] {
        func answer(_ node: NSObject, _ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            return node.responds(to: selector) ? node.perform(selector)?.takeUnretainedValue() : nil
        }
        var found: [String] = []
        var pending: [NSObject] = [root]
        while let node = pending.popLast(), found.count < 100 {
            found += ["accessibilityLabel", "accessibilityValue"].compactMap { answer(node, $0) as? String }
            pending += answer(node, "accessibilityChildren") as? [NSObject] ?? []
        }
        return found
    }

    private func processorTime(_ work: () -> Void) -> Double {
        func now() -> Double {
            var time = timespec()
            clock_gettime(CLOCK_THREAD_CPUTIME_ID, &time)
            return Double(time.tv_sec) + Double(time.tv_nsec) / 1_000_000_000
        }
        let start = now()
        work()
        return now() - start
    }
}
