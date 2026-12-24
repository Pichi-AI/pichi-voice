import Foundation

/// Pichi: the sample words that the year story draws. They come from the String Catalog, so every interface language
/// brings its own sentence, its own misheard name and its own alphabet. "/" separates lines, "_" joins words said as one.
enum ReviewExample {
    /// The letter board of the dictionary slide has room for exactly this many letters.
    static let columns = 10
    private static let boardRows = 3

    static var spoken: [[String]] {
        self.lines(AppLocalization.text("yearReview.example.spoken", defaultValue: "um can we uh / move lunch like / to no_wait Friday"))
    }

    static var cleaned: [[String]] {
        self.lines(AppLocalization.text("yearReview.example.cleaned", defaultValue: "Can we move / lunch to Friday?"))
    }

    /// Two ways to mishear a name, then the name itself.
    static var names: [String] {
        self.lines(AppLocalization.text("yearReview.example.names", defaultValue: "cooper nets / kuba nettes / KUBERNETES"))
            .map { $0.joined(separator: " ") }
    }

    static var board: [[Character]] {
        self.board(of: self.names)
    }

    /// The names as the board shows them, always complete rows, whatever a translation contains.
    static func board(of names: [String]) -> [[Character]] {
        (0..<self.boardRows).map { row in
            let letters = Array((names.indices.contains(row) ? names[row] : "").uppercased().filter(\.isLetter).prefix(self.columns))
            return letters + Array(repeating: " ", count: self.columns - letters.count)
        }
    }

    static var alphabet: [Character] {
        Array(AppLocalization.text("yearReview.example.alphabet", defaultValue: "ABCDEFGHIJKLMNOPQRSTUVWXYZ"))
    }

    /// The first thing said in the example, which also stands on the stage of the last slide.
    static var filler: String {
        self.spoken.first?.first ?? "um"
    }

    /// A word without its case and punctuation, to find it again in the cleaned sentence.
    static func letters(_ word: String) -> String {
        word.lowercased().filter { $0.isLetter || $0 == " " }
    }

    private static func lines(_ text: String) -> [[String]] {
        text.split(separator: "/").map { line in
            line.split(separator: " ").map { $0.replacingOccurrences(of: "_", with: " ") }
        }
    }
}
