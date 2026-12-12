import Foundation

/// Pichi: the output of every command that Command Mode runs without asking goes to the model
/// provider. A command that only reads can still send a private key, a cloud credential or a token,
/// so a read-only command asks as well when it may read a secret location or expand an environment
/// variable outside a short list of harmless names. A notice after the run would come too late.
///
/// The check reads the command as zsh would after quote removal, tilde and parameter expansion,
/// without touching the disk. It is a list of names and forms, not a sandbox, and it asks for these:
/// - a word, the working directory or an expanded value names a secret location in any letter
///   case or Unicode form that the file system treats as the same name;
/// - a glob may match a hidden name, the Keychains folder or a name that ends like a listed secret one;
/// - a tilde or parameter form whose value it cannot know, or an expansion it does not model;
/// - a recursive search or listing, which can enter a secret folder the command does not name, and a
///   glob that zsh may expand to an option of grep or ls, recursion included;
/// - any mdfind query other than a name search for one plain word (isPlainNameSearch);
/// - a control character other than tab and newline (C0, DEL or C1) in the command or the working directory.
/// The lists name common secret locations, key formats and credential files; they can never be
/// complete, so a secret kept under a name they do not hold, for example a token file of a tool not
/// listed or a key saved with another extension, or reached by a pattern whose literal parts are
/// harmless, such as cred*.json, runs without a prompt. Symbolic and hard links that already lead
/// into a secret folder under another name stay outside what a text check can see.
/// Known over-asking: ~/.cargo, ~/.gem and ~/.m2 keep one credential file next to package sources
/// and caches, and the whole folder asks, so reads in ~/.cargo/registry or ~/.m2/repository ask too.
/// ~/.codex asks as a whole except for the project checkouts of the Codex app in ~/.codex/worktrees.
nonisolated enum CommandModeSecretReads {
    /// Parameters whose values are paths or names the check substitutes before it looks for secrets.
    static let harmlessParameters: Set<String> = ["HOME", "PWD", "USER", "LOGNAME", "SHELL", "TMPDIR", "LANG"]

    /// Folded name fragments of secret locations, matched on path components (containsSecretFragment),
    /// so an option such as --file=.aws/credentials or -f.ssh/config is caught without parsing options.
    static let secretFragments = [
        ".ssh", ".aws", ".gnupg", ".netrc", ".config", "keychain", ".env", ".git-credentials", ".docker", ".kube",
        ".azure", ".pgpass", ".npmrc", ".pypirc", ".password-store", "_history", ".pem", ".key", ".p12", ".pfx",
        "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519", ".vol",
        // Per-session history of the default macOS Terminal setup, history files of zsh frameworks (.zhistory)
        // and zsh-newuser-install (.histfile), and shell startup files, which often export tokens.
        ".zsh_sessions", ".bash_sessions", ".history", ".zhistory", ".histfile", ".zsh-history", ".zshrc", ".zshenv", ".zprofile",
        ".zlogin", ".bashrc", ".bash_profile", ".bash_login", ".profile",
        // Key formats and credential files of common developer tools.
        ".p8", ".ppk", ".jks", ".keystore", ".kdbx", ".ovpn", ".codex", ".vault-token", ".terraform.d", ".cargo", ".gem", ".m2",
        ".boto", ".my.cnf", ".lesshst", ".viminfo", "credentials",
        // Secret names that continue a fragment above with letters, which the component rule lets run.
        ".keytab", ".keyring", ".keyfile", ".keypair", ".keys", "kubeconfig", ".dockerconfigjson", ".envrc", ".sshkey",
    ]

    /// Endings of secret file names that a glob without a leading dot can still match.
    static let secretNameEndings = [
        ".keychain", ".keychain-db", ".env", ".pem", ".key", ".p12", ".pfx", "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519",
        ".history", "_history", ".p8", ".ppk", ".jks", ".keystore", ".kdbx", ".ovpn", ".keytab", ".keyring", ".keyfile",
        ".keypair", ".keys", "kubeconfig", ".dockerconfigjson", ".envrc", ".sshkey", "credentials", ".zhistory", ".histfile",
        ".zsh-history",
    ]

    /// A word after quote removal and expansion. A scalar counts as a pattern scalar only when zsh
    /// would glob it: unquoted and not produced by an expansion.
    struct Word {
        var scalars: [Unicode.Scalar] = []
        var isPattern: [Bool] = []
        var started = false

        var text: String {
            String(String.UnicodeScalarView(self.scalars))
        }

        mutating func append(_ scalar: Unicode.Scalar, isPattern: Bool = false) {
            self.scalars.append(scalar)
            self.isPattern.append(isPattern)
            self.started = true
        }

        mutating func append(literal text: String) {
            for scalar in text.unicodeScalars {
                self.append(scalar)
            }
            self.started = true
        }

        init() {}

        init(literal text: String) {
            self.append(literal: text)
        }
    }

    /// True when the command may read a secret or expand a variable that may hold one.
    /// `workingDirectory` is the one the command will run in; TerminalService uses the home folder when it is empty.
    /// The environment and the home folder default to those of the process, which the shell that runs the command inherits.
    static func mayReveal(
        _ command: String,
        workingDirectory: String?,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = FileManager.default.homeDirectoryForCurrentUser.path
    ) -> Bool {
        // TerminalService passes the command and the working directory as C strings, which end at a
        // NUL, so zsh could run less than this check reads. The other C0 controls, DEL and the C1
        // controls ask as well: the check does not model them.
        let isControl: (Unicode.Scalar) -> Bool = { ($0.value < 0x20 || (0x7F...0x9F).contains($0.value)) && $0 != "\t" && $0 != "\n" }
        if command.unicodeScalars.contains(where: isControl) || (workingDirectory ?? "").unicodeScalars.contains(where: isControl) {
            return true
        }
        let directory = workingDirectory.flatMap { $0.isEmpty ? nil : $0 } ?? homeDirectory
        let home = environment["HOME"] ?? homeDirectory
        if self.containsSecretFragment(Word(literal: directory), home: home) { return true }
        var values = environment.filter { self.harmlessParameters.contains($0.key) }
        values["HOME"] = home
        values["PWD"] = directory
        guard let segments = try? self.segments(of: command, values: values) else { return true }
        for segment in segments {
            if segment.contains(where: { self.mayNameSecret($0, in: directory, home: home) }) { return true }
            if let name = segment.first?.text, self.mayRecurse(name, arguments: segment.dropFirst()) { return true }
            if segment.first?.text == "mdfind", !self.isPlainNameSearch(segment.dropFirst()) { return true }
        }
        return false
    }

    /// Folds case, compatibility forms, width and diacritics: APFS opens .ſsh, .SSH and .conﬁg as
    /// .ssh and .config (checked on macOS 26), and folding more than the file system only asks more.
    static func folded(_ text: String) -> String {
        text.precomposedStringWithCompatibilityMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    /// Fragments that name a folder: they ask only at the start or the end of a component (.config/gh,
    /// -f.config, app.config), so the config file of a web project such as vite.config.ts runs.
    static let folderFragments: Set<String> = [".config"]

    /// Fragments that ask only when no letter follows them (credentials.json, aws-credentials), so a
    /// name such as CredentialsStore.swift runs.
    static let wordFragments: Set<String> = ["credentials"]

    /// Fragments match path components. One that starts with a dot names a hidden file or folder or
    /// an extension: it asks when a component starts with it (.env.local, .ssh2) or holds it followed
    /// by the end or a character that is not a letter (prod.env, server.pem.bak, -f.ssh). A home
    /// folder such as d.volkov or j.pemberton therefore does not make every command ask. The other
    /// fragments (keychain, _history, id_rsa) ask anywhere in a component, except folderFragments and
    /// wordFragments.
    static func containsSecretFragment(_ text: String) -> Bool {
        let folded = self.folded(text)
        return folded.split(separator: "/").contains { component in
            self.secretFragments.contains { fragment in
                if self.folderFragments.contains(fragment) { return component.hasPrefix(fragment) || component.hasSuffix(fragment) }
                let isWord = self.wordFragments.contains(fragment)
                guard fragment.hasPrefix(".") || isWord else { return component.contains(fragment) }
                if !isWord, component.hasPrefix(fragment) { return true }
                var rest = component[...]
                while let range = rest.range(of: fragment) {
                    if range.upperBound == component.endIndex || !component[range.upperBound].isLetter { return true }
                    rest = component[component.index(after: range.lowerBound)...]
                }
                return false
            }
        }
    }

    /// The Codex app checks projects out in <home>/.codex/worktrees/<name>, so the .codex fragment, which
    /// stands for the token in ~/.codex/auth.json, skips the .codex of the home folder in a path that
    /// continues with the literal component worktrees and at least one more component, and holds no '..'
    /// (nor a component ending in it, such as -f..). The home folder and the components after worktrees
    /// still go through every fragment, a later .codex included. Any other path, a pattern in place of
    /// a literal character of the prefix included, is checked as a whole.
    static func containsSecretFragment(_ path: Word, home: String) -> Bool {
        let prefix = Array((home + "/.codex/worktrees/").unicodeScalars)
        guard path.scalars.starts(with: prefix), !path.isPattern.prefix(prefix.count).contains(true) else {
            return self.containsSecretFragment(path.text)
        }
        let rest = String(String.UnicodeScalarView(path.scalars.dropFirst(prefix.count)))
        let leaves = [path.text, self.folded(path.text)].contains { $0.split(separator: "/").contains { $0.hasSuffix("..") } }
        guard !leaves, rest.split(separator: "/").contains(where: { $0 != "." }) else { return self.containsSecretFragment(path.text) }
        return self.containsSecretFragment(home) || self.containsSecretFragment(rest)
    }

    /// Thrown for a form whose result the check does not model.
    struct UnmodeledForm: Error {}

    /// Splits the command into segments of words with quotes removed and harmless parameters and
    /// tildes expanded. Throws for any form whose result the check does not model.
    static func segments(of command: String, values: [String: String]) throws -> [[Word]] {
        let scalars = Array(command.unicodeScalars)
        var segments: [[Word]] = [[]]
        var word = Word()
        var quote: Unicode.Scalar?
        var index = 0
        func finishWord() {
            if word.started { segments[segments.count - 1].append(word) }
            word = Word()
        }
        while index < scalars.count {
            let scalar = scalars[index]
            if quote == "'" {
                if scalar == "'" { quote = nil } else { word.append(scalar) }
                index += 1
                continue
            }
            if scalar == "$" {
                guard let next = self.expandParameter(scalars, at: index, inDoubleQuotes: quote != nil, values: values, into: &word)
                else { throw UnmodeledForm() }
                index = next
                continue
            }
            if quote == "\"" {
                if scalar == "\"" {
                    quote = nil
                } else if scalar == "\\" || scalar == "`" {
                    throw UnmodeledForm()
                } else {
                    word.append(scalar)
                }
                index += 1
                continue
            }
            switch scalar {
            case " ", "\t":
                finishWord()
            case ";", "|", "&", "\n", "\r":
                finishWord()
                segments.append([])
            case "'", "\"":
                quote = scalar
                word.started = true
            case "~" where !word.started:
                guard let next = self.expandTilde(scalars, at: index, values: values, into: &word) else { throw UnmodeledForm() }
                index = next
                continue
            case "*", "?", "[", "]":
                word.append(scalar, isPattern: true)
            // Brace expansion, EQUALS (=cmd), extended glob operators, a tilde inside a word and the
            // characters the read-only classifier already refuses.
            case "{", "}", "^", "#", "~", "\\", "`", "<", ">", "(", ")", "!":
                throw UnmodeledForm()
            case "=" where !word.started:
                throw UnmodeledForm()
            default:
                word.append(scalar)
            }
            index += 1
        }
        guard quote == nil else { throw UnmodeledForm() }
        finishWord()
        return segments.filter { !$0.isEmpty }
    }

    /// Expands the '$' at `index` into `word` and returns the index after it, or nil when the value is unknown.
    private static func expandParameter(
        _ scalars: [Unicode.Scalar],
        at index: Int,
        inDoubleQuotes: Bool,
        values: [String: String],
        into word: inout Word
    ) -> Int? {
        let start = index + 1
        guard start < scalars.count else {
            word.append("$")
            return start
        }
        let next = scalars[start]
        if next == "'", !inDoubleQuotes {
            // $'...' quotes like single quotes; without a backslash its text stays literal.
            guard let close = scalars[(start + 1)...].firstIndex(of: "'"),
                  !scalars[(start + 1)..<close].contains("\\") else { return nil }
            for scalar in scalars[(start + 1)..<close] {
                word.append(scalar)
            }
            word.started = true
            return close + 1
        }
        if next == "_" || (next.isASCII && next.properties.isAlphabetic) {
            var end = start
            while end < scalars.count, self.continuesName(scalars[end]) {
                end += 1
            }
            let name = String(String.UnicodeScalarView(scalars[start..<end]))
            guard self.harmlessParameters.contains(name) else { return nil }
            word.append(literal: values[name] ?? "")
            return end
        }
        // Before a quote or a space zsh keeps the '$' itself; anything else selects an expansion.
        guard next == "\"" || next == "'" || CharacterSet.whitespacesAndNewlines.contains(next) else { return nil }
        word.append("$")
        return start
    }

    /// The same name rule as the read-only classifier: in a UTF-8 locale non-ASCII letters continue a name.
    private static func continuesName(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "_" || !scalar.isASCII || scalar.properties.isAlphabetic || ("0"..."9").contains(scalar)
    }

    /// Expands a leading '~' or '~+'. Other forms (~user, ~-, ~1, named directories) ask.
    private static func expandTilde(
        _ scalars: [Unicode.Scalar],
        at index: Int,
        values: [String: String],
        into word: inout Word
    ) -> Int? {
        func endsPrefix(_ position: Int) -> Bool {
            position >= scalars.count || "/ \t;|&\n\r".unicodeScalars.contains(scalars[position])
        }
        if endsPrefix(index + 1) {
            word.append(literal: values["HOME"] ?? "")
            return index + 1
        }
        if scalars[index + 1] == "+", endsPrefix(index + 2) {
            word.append(literal: values["PWD"] ?? "")
            return index + 2
        }
        return nil
    }

    /// True when the word names a secret location or is a glob that may match one. zsh does not let a
    /// glob match a leading dot unless the pattern starts with one (checked with zsh 5.9). A relative
    /// word is read below the working directory, so '..' cannot leave a Codex worktree unseen; the
    /// working directory itself has already been checked, so this adds no other match.
    static func mayNameSecret(_ word: Word, in directory: String, home: String) -> Bool {
        var path = word
        if word.scalars.first != "/" {
            path = Word(literal: directory + "/")
            path.scalars += word.scalars
            path.isPattern += word.isPattern
        }
        if self.containsSecretFragment(path, home: home) { return true }
        guard word.isPattern.contains(true) else { return false }
        var components: [(text: String, trailingLiteral: String, isPattern: Bool, matchPattern: String?)] = []
        var current = Word()
        for (scalar, isPattern) in zip(word.scalars + ["/"], word.isPattern + [false]) {
            guard scalar == "/", !isPattern else {
                current.append(scalar, isPattern: isPattern)
                continue
            }
            let tail = current.isPattern.lastIndex(of: true).map { Array(current.scalars[($0 + 1)...]) } ?? current.scalars
            components.append((current.text, String(String.UnicodeScalarView(tail)), current.isPattern.contains(true), self.matchPattern(current)))
            current = Word()
        }
        for component in components where component.isPattern {
            // A bracket form the check does not model may match any name, the Keychains folder included.
            guard let matchPattern = component.matchPattern else { return true }
            let pattern = self.folded(matchPattern)
            if pattern.hasPrefix(".") || fnmatch(pattern, "keychains", FNM_CASEFOLD) == 0 { return true }
        }
        guard let last = components.last, last.isPattern else { return false }
        let ending = self.folded(last.trailingLiteral)
        return self.secretNameEndings.contains { $0.hasSuffix(ending) || ending.hasSuffix($0) }
    }

    /// The path component as an fnmatch pattern in which every bracket expression becomes '?': in zsh
    /// it matches exactly one character whatever its ranges, classes or quoted members, which fnmatch
    /// on folded text reads differently. Nil when zsh may read the extent of a bracket differently
    /// from a plain scan to the first unquoted ']' (a leading ']', a nested '[' such as a character
    /// class, no closing ']'), so the caller asks. Unquoted '!' and '^' never get here: the lexer
    /// refuses them, and zsh 5.9 reads them quoted as ordinary members.
    static func matchPattern(_ component: Word) -> String? {
        var result = String.UnicodeScalarView()
        var index = 0
        while index < component.scalars.count {
            guard component.isPattern[index], component.scalars[index] == "[" else {
                result.append(component.scalars[index])
                index += 1
                continue
            }
            var close = index + 1
            while close < component.scalars.count, !(component.isPattern[close] && component.scalars[close] == "]") {
                if component.isPattern[close], component.scalars[close] == "[" { return nil }
                close += 1
            }
            guard close < component.scalars.count, close > index + 1 else { return nil }
            result.append("?")
            index = close + 1
        }
        return String(result)
    }

    /// grep -r and ls -R enter folders the command does not name, including hidden ones. For grep any
    /// short option cluster with r, R or d and any long option starting with --r or --d may recurse
    /// (long options may be abbreviated); for ls a cluster with R or a long option starting with --r.
    /// zsh expands globs before grep or ls parse options, so a glob that may expand to an option asks.
    static func mayRecurse(_ name: String, arguments: ArraySlice<Word>) -> Bool {
        guard name == "grep" || name == "ls" else { return false }
        if arguments.contains(where: self.mayExpandToOption) { return true }
        let options = arguments.map(\.text).filter { $0.hasPrefix("-") }
        switch name {
        case "grep":
            return options.contains { option in
                option.hasPrefix("--") ? option.hasPrefix("--r") || option.hasPrefix("--d") : option.contains { "rRd".contains($0) }
            }
        case "ls":
            return options.contains { $0.hasPrefix("--") ? $0.hasPrefix("--r") : $0.contains("R") }
        default:
            return false
        }
    }

    /// mdfind searches the names, contents and attributes of the whole Spotlight index, which a text
    /// check cannot bound: a content query answers whether some file holds a given text, -attr prints
    /// values such as download URLs, and a name query that is part of a secret name (pem, id_ed,
    /// eychain) lists where key and keychain files are. Only mdfind -name with one word of letters,
    /// digits, spaces, dots, dashes and underscores that is no part of a listed secret name runs. It
    /// still reveals the paths of the files whose names contain that word.
    static func isPlainNameSearch(_ arguments: ArraySlice<Word>) -> Bool {
        guard arguments.count == 2, arguments.first?.text == "-name", let word = arguments.last, !word.isPattern.contains(true),
              let first = word.scalars.first, first.properties.isAlphabetic || ("0"..."9").contains(first),
              word.scalars.allSatisfy({ $0.properties.isAlphabetic || ("0"..."9").contains($0) || " .-_".unicodeScalars.contains($0) })
        else { return false }
        let query = self.folded(word.text)
        return !(self.secretFragments + self.secretNameEndings).contains { self.folded($0).contains(query) }
    }

    /// True when zsh may expand the word to a name that starts with a dash: its first character is a
    /// glob character, or it starts with a dash and holds one. A file named -r in the working directory
    /// turns *r into grep -r, one named -rf.md turns *.md into grep -r -f .md, and one named -RDx.swift
    /// turns *.swift into ls -R -D x.swift (checked with zsh 5.9), so a literal dot does not make the
    /// word safe. A literal first character other than a dash, as in ./*.md or src/*.swift, does.
    static func mayExpandToOption(_ word: Word) -> Bool {
        guard let first = word.isPattern.first else { return false }
        return first || (word.scalars.first == "-" && word.isPattern.contains(true))
    }
}
