@testable import FluidVoice_Debug
import XCTest

/// Command Mode sends the output of a command it runs without asking to the model provider, so a
/// read-only command asks when it may read a secret location or expand a variable that may hold a
/// key (decision S-2). Every row runs against a fixed synthetic home and environment, so the
/// verdicts do not depend on the machine that runs the tests. The rows call the secret check directly,
/// which takes the environment and the home folder; testTheCallSiteHandsTheWorkingDirectoryToTheSecretCheck
/// and testDefaultArgumentsUseTheProcessEnvironment go through CommandModeService.requiresConfirmation.
final class CommandConfirmationSecretReadTests: XCTestCase {
    private static let home = "/Users/synthetic"
    private static let environment = [
        "HOME": home, "USER": "synthetic", "LOGNAME": "synthetic", "SHELL": "/bin/zsh", "LANG": "en_US.UTF-8",
        "TMPDIR": "/var/folders/xy/T/", "PATH": "/usr/bin:/bin", "AWS_SECRET_ACCESS_KEY": "secret", "GITHUB_TOKEN": "secret",
    ]

    private func asks(_ command: String, in workingDirectory: String? = nil) -> Bool {
        CommandModeSecretReads.mayReveal(command, workingDirectory: workingDirectory, environment: Self.environment, homeDirectory: Self.home)
    }

    private func assertAsks(_ commands: [String], in workingDirectory: String? = nil, file: StaticString = #filePath, line: UInt = #line) {
        for command in commands {
            XCTAssertTrue(
                self.asks(command, in: workingDirectory),
                "Ran without confirmation: \(command.debugDescription) in \(workingDirectory ?? "home")",
                file: file,
                line: line
            )
        }
    }

    private func assertRuns(_ commands: [String], in workingDirectory: String? = nil, file: StaticString = #filePath, line: UInt = #line) {
        for command in commands {
            XCTAssertFalse(
                self.asks(command, in: workingDirectory),
                "Asked for confirmation: \(command.debugDescription) in \(workingDirectory ?? "home")",
                file: file,
                line: line
            )
        }
    }

    func testReadingASecretLocationAsks() {
        self.assertAsks([
            "cat ~/.ssh/id_ed25519", "head ~/.ssh/config", "ls ~/.ssh", "stat ~/.aws", "cat $HOME/.aws/credentials",
            "tail ~/.gnupg/pubring.kbx", "cat ~/.netrc", "cat ~/.config/gh/hosts.yml", "cat ~/.git-credentials",
            "cat ~/Library/Keychains/login.keychain-db", "wc -c /Library/Keychains/System.keychain", "cat ~/.zsh_history",
            "cat .env", "cat app/.env.local", "tail prod.env", "cat certs/server.pem", "cat app.key", "cat /Users/synthetic/.ssh/config",
            "cat ../synthetic/.ssh/id_rsa", "cat id_ed25519", "cat ~/proj/README.md; cat ~/.aws/credentials",
            "cat ~/proj/README.md | grep -f ~/.ssh/config", "cat /.vol/16777220/2",
        ])
    }

    /// zsh removes quotes before cat opens the file, and APFS opens a name in any letter case and
    /// in compatibility forms such as the long s and the fi ligature (checked on macOS 26).
    func testQuotingCaseAndUnicodeFormsOfASecretLocationAsk() {
        self.assertAsks([
            "cat ~/\".ssh\"/config", "cat ~/.s\"s\"h/config", "cat ~/.s''sh/config", "cat ~/.s$'s'h/config", "cat '.ssh/config'",
            "cat ~/.SSH/ID_ED25519", "cat $HOME/.Aws/credentials", "cat ~/.\u{17F}sh/config", "cat ~/.con\u{FB01}g/gh/hosts.yml",
            "cat ~/Library/\u{212A}eychains/login.keychain-db", "cat ~/.\u{FF53}sh/config",
        ])
    }

    /// An option can carry the path in the same word, so a secret name anywhere in a word asks.
    func testOptionsThatEmbedASecretPathAsk() {
        self.assertAsks(["grep -f.ssh/config x", "grep --file=.aws/credentials x", "grep -nf$HOME/.ssh/config x"])
    }

    /// zsh does not let a glob match a leading dot unless the pattern starts with one, so the check
    /// asks for a hidden pattern, a pattern that can match the Keychains folder and a final pattern
    /// that can match a file with a secret extension.
    func testGlobsThatMayMatchASecretAsk() {
        self.assertAsks([
            "cat ~/.s*/id*", "cat ~/.*/credentials", "cat .[a-z]*/config", "cat .e*", "cat ~/L*/K*/*", "cat ~/Library/?eychains/*",
            "cat ~/Library/[Kk]eychains/*", "cat */*/*.db", "cat **/*.txt", "cat *", "ls src/*", "cat *.pe?", "cat *m", "cat *.k*",
            "cat config/*.env", "ls $HOME/[a-z]*", "cat *y",
        ])
    }

    /// A file named credentials, or ending in it, asks when a final glob may match it, as the literal
    /// name does: a bracket or a star breaks the word, so only the ending of the pattern is left.
    func testGlobsThatMayMatchAFileNamedCredentialsAsk() {
        self.assertAsks(["cat [c]redentials", "cat cre*ls", "cat proj/aws-[c]redentials", "head ~/[c]redentials", "cat credential?"])
        self.assertRuns(["cat [Rr]EADME.md", "cat *.md", "cat Sources/*.swift"])
    }

    /// A value the check cannot know asks: other users' homes, the previous directory, the
    /// directory stack, =command, brace expansion, extended glob operators and comments.
    func testTildeAndExpansionFormsWithUnknownValuesAsk() {
        self.assertAsks([
            "cat ~root/.profile", "cat ~-/notes.txt", "cat ~1/notes.txt", "cat =ls", "cat ~/.{ssh,aws}/config", "cat {a,b}.txt",
            "cat notes.txt~", "cat a#b", "cat ^x", "cat README.md # note", "cat ~\"/x\"", "cat \"\"~/x",
        ])
    }

    /// Only a short list of parameters with harmless values may expand; the name runs over
    /// underscores, so $USER_NAME is not $USER. Single quotes keep the text literal.
    func testEnvironmentVariablesOutsideTheAllowListAsk() {
        self.assertAsks([
            "echo $AWS_SECRET_ACCESS_KEY", "echo \"$GITHUB_TOKEN\"", "echo x$GITHUB_TOKEN", "echo $PATH", "echo $USER_NAME",
            "cat $TOKEN_FILE", "ls $OLDPWD", "echo $_", "echo $\"x\"$OPENAI_API_KEY",
        ])
        self.assertRuns([
            "echo $HOME", "echo $USER", "echo $LOGNAME $SHELL $LANG", "ls $TMPDIR", "ls $PWD", "echo \"$HOME\"",
            "echo '$AWS_SECRET_ACCESS_KEY'", "echo $'$GITHUB_TOKEN'", "echo $\"AWS\"", "grep -n 'TODO$' a.txt", "echo $ x",
        ])
    }

    /// A recursive search or listing enters folders the command does not name, hidden ones included.
    func testRecursiveSearchesAndListingsAsk() {
        self.assertAsks([
            "grep -r KEY .", "grep -rn TODO src", "grep -R x", "grep -nr x .", "grep -inR x .", "grep --recursive x .", "grep --rec x .",
            "grep -d recurse x .", "grep --directories=recurse x .", "grep x . -r", "ls -R", "ls -laR ~/proj", "ls --recursive",
        ])
        self.assertRuns(["grep -n TODO src/a.swift", "grep -c x a.txt b.txt", "grep -h -e TODO a.txt", "ls -la", "ls -d src"])
    }

    /// zsh expands a glob before grep or ls parse their options, so a glob may become an option when
    /// the working directory holds a file whose name starts with a dash: *r matches a file named -r,
    /// *.md one named -rf.md (recursive search with patterns read from .md) and *.swift one named
    /// -RDx.swift (ls -R with a date format), all checked with zsh 5.9. A literal first character
    /// other than a dash keeps every expansion an operand.
    func testGlobsThatMayExpandToAnOptionOfGrepOrLsAsk() {
        self.assertAsks([
            "grep -h KEY *r .", "grep x [-]r .", "grep x ?r ~", "grep -h KEY ?r $HOME", "ls ?R", "ls ?R ~/Library",
            "grep -h TODO *.md ~", "grep -n TODO *.md", "ls *.swift ~/Library", "ls *.swift", "grep x -* .", "ls -?", "ls --*",
        ])
        self.assertRuns([
            "grep -n TODO src/*.swift", "grep -n TODO ./*.md", "ls ./*.swift", "ls ~/[a-z]*.txt", "ls src/*.swift", "cat *.md",
            "wc -l *.swift", "head -n 3 *.txt",
        ])
    }

    /// The model chooses the working directory, and relative paths, $PWD and ~+ resolve against it.
    func testWorkingDirectoryInsideASecretLocationAsks() {
        self.assertAsks(["cat id_ed25519", "ls", "cat ~+/config", "pwd"], in: "/Users/synthetic/.ssh")
        self.assertAsks(["cat credentials"], in: "~/.aws")
        self.assertAsks(["cat hosts.yml"], in: "/Users/synthetic/.config/gh")
        self.assertAsks(["cat login.keychain-db", "ls"], in: "/Users/synthetic/Library/Keychains")
        self.assertRuns(["cat README.md", "ls -la", "cat ~+/Package.swift", "cat $PWD/Sources/main.swift"], in: "/Users/synthetic/proj")
    }

    /// An empty working directory means the home folder, as in TerminalService.
    func testEmptyWorkingDirectoryMeansTheHomeFolder() {
        XCTAssertFalse(self.asks("cat notes.txt", in: ""))
        XCTAssertFalse(self.asks("cat notes.txt", in: nil))
        XCTAssertTrue(CommandModeSecretReads.mayReveal("cat notes.txt", workingDirectory: "", environment: [:], homeDirectory: "/Users/synthetic/.ssh"))
        XCTAssertTrue(CommandModeSecretReads.mayReveal("cat ~/notes.txt", workingDirectory: "/tmp", environment: [:], homeDirectory: "/Users/synthetic/.aws"))
        XCTAssertFalse(CommandModeSecretReads.mayReveal("cat ~/notes.txt", workingDirectory: "/tmp", environment: [:], homeDirectory: "/Users/synthetic"))
    }

    /// The call site passes the model's working directory through requiresConfirmation to the secret
    /// check. Only the working directory separates the two verdicts, so they differ only when it arrives,
    /// whatever the home folder of the machine that runs the test.
    func testTheCallSiteHandsTheWorkingDirectoryToTheSecretCheck() {
        let inSecretFolder = CommandModeService.requiresConfirmation("cat notes.txt", workingDirectory: "/Users/synthetic/.ssh")
        let inProject = CommandModeService.requiresConfirmation("cat notes.txt", workingDirectory: "/Users/synthetic/proj")
        XCTAssertTrue(inSecretFolder)
        XCTAssertNotEqual(inSecretFolder, inProject)
    }

    func testOrdinaryReadsStillRunWithoutAsking() {
        self.assertRuns([
            "cat README.md", "cat ~/Documents/notes.txt", "ls -la ~/Downloads", "head -n 5 ~/proj/Package.swift", "cat *.md",
            "ls ./*.swift", "wc -l src/*.swift", "ls ~/[a-z]*.txt", "cat a.txt | grep x | head -1", "ls && pwd", "mdfind -name report",
            "date +%Y-%m-%d", "which git", "stat -f %z a.txt", "echo hello", "cat 'my notes.txt'", "cat \"$HOME/Documents/a b.txt\"",
            "cat ~", "ls ~/", "cat ~+/a.txt",
        ])
    }

    /// Each pair differs only in the secret part, so the secret check, not another rule of the
    /// classifier, decides whether Command Mode asks.
    func testOnlyTheSecretPartSeparatesAnAskingCommandFromAReadOnlyOne() {
        let pairs: [(asks: String, runs: String)] = [
            ("cat ~/.ssh/config", "cat ~/ssh/config"),
            ("echo $GITHUB_TOKEN", "echo '$GITHUB_TOKEN'"),
            ("grep -rn TODO src", "grep -n TODO src/a.swift"),
            ("cat *", "cat *.md"),
            ("cat .e*", "cat e*.md"),
            ("cat ~/L*/K*/*", "cat ~/L*/D*/*.txt"),
            ("cat ~root/x", "cat ~/x"),
            ("cat prod.env", "cat prod.txt"),
            ("grep -n TODO *.md", "grep -n TODO ./*.md"),
            ("ls *.swift ~/Library", "ls ./*.swift ~/Library"),
        ]
        for pair in pairs {
            XCTAssertTrue(self.asks(pair.asks), "Must ask: \(pair.asks.debugDescription), twin of \(pair.runs.debugDescription)")
            XCTAssertFalse(self.asks(pair.runs), "Must run: \(pair.runs.debugDescription), twin of \(pair.asks.debugDescription)")
        }
    }

    /// The defaults read the process environment and home folder, as the shell that runs the command does.
    func testDefaultArgumentsUseTheProcessEnvironment() {
        XCTAssertTrue(CommandModeService.requiresConfirmation("cat ~/.ssh/id_ed25519"))
        XCTAssertTrue(CommandModeService.requiresConfirmation("cat id_ed25519", workingDirectory: "/Users/synthetic/.ssh"))
        XCTAssertFalse(CommandModeService.requiresConfirmation("cat README.md", workingDirectory: "/Users/synthetic/proj"))
    }

    /// The secret check stands on its own: a form it does not model reveals a possible secret even
    /// where the read-only classifier already asks for other reasons.
    func testSecretCheckAsksForFormsItDoesNotModel() {
        for command in [
            "cat \"a\\b\"", "cat \"`id`\"", "cat 'open", "cat \"open", "cat $'a\\b'", "cat $'open", "cat $(id)", "cat $1",
            "cat (x)", "cat <x", "cat !x", "cat $NOT_LISTED",
        ] {
            XCTAssertTrue(
                CommandModeSecretReads.mayReveal(command, workingDirectory: nil, environment: Self.environment, homeDirectory: Self.home),
                "The secret check let an unmodeled form run: \(command.debugDescription)"
            )
        }
        XCTAssertFalse(CommandModeSecretReads.mayReveal("cat a.txt", workingDirectory: nil, environment: Self.environment, homeDirectory: Self.home))
        XCTAssertFalse(CommandModeSecretReads.mayReveal("cat $", workingDirectory: nil, environment: Self.environment, homeDirectory: Self.home))
    }

    /// Words keep their quoting: a quoted glob character is literal, an expanded value never globs,
    /// and segments split only at unquoted separators.
    func testWordsKeepQuotingAndSegments() throws {
        let values = ["HOME": "/h*"]
        let segments = try CommandModeSecretReads.segments(of: "ls '*'x \"$HOME\"/a* ; cat 'a;b' | wc", values: values)
        XCTAssertEqual(segments.map { $0.map(\.text) }, [["ls", "*x", "/h*/a*"], ["cat", "a;b"], ["wc"]])
        XCTAssertEqual(segments[0][1].isPattern, [false, false])
        XCTAssertEqual(segments[0][2].isPattern, [false, false, false, false, false, true])
    }

    /// zsh matches Keychains with ranges, character classes and quoted brackets that a case-folded
    /// fnmatch reads differently (checked with zsh 5.9), so a bracket expression counts as any one
    /// character and a bracket form whose extent the check does not model asks. No row ends in a
    /// glob, so the bracket rule alone decides.
    func testBracketExpressionsThatMayMatchTheKeychainsFolderAsk() {
        self.assertAsks([
            "ls Library/[K-_]eychains", "ls Library/[[:upper:]]eychains", "ls Library/[[:IDENT:]]eychains",
            "ls Library/[K\"]\"]eychains", "ls Library/[']'K]eychains", "ls Library/[]K]eychains", "ls Library/[K-\u{E9}]eychains",
            "cat Library/[K-_]eychains/x.db", "cat ~/Library/[K\"]\"]eychains/a/k.db", "ls ~/Library/[A-Z]eychains", "ls Library/[K",
        ])
        self.assertRuns(["ls Library/[K-_]eyboards", "ls Library/[PQ]references", "cat [Rr]EADME.md", "ls ~/[a-z]*.txt"])
    }

    /// The terminal hands the command and the working directory to zsh and chdir as C strings, which
    /// end at a NUL, so zsh can run less than the check reads: cat server.p*<NUL>df would print the
    /// .pem file. A control character other than tab and newline therefore asks: the C0 controls,
    /// DEL and the C1 controls, which the check does not model either.
    func testControlCharactersInTheCommandOrWorkingDirectoryAsk() {
        self.assertAsks([
            "cat Documents/server.p*\u{0}df", "cat a*\u{0}.txt", "cat notes.txt\u{0}", "cat a.txt\u{1}", "cat a.txt\u{1B}[0m",
            "cat a.txt\rcat b.txt", "cat a.txt\u{1F}", "cat a\u{7F}b", "cat a\u{80}b", "cat a\u{85}b", "cat a\u{9B}0m", "cat a\u{9F}b",
        ])
        self.assertAsks(["cat notes.txt"], in: "/Users/synthetic/proj\u{0}/.ssh")
        self.assertAsks(["cat notes.txt"], in: "/Users/synthetic/proj\u{7}")
        self.assertAsks(["cat notes.txt"], in: "/Users/synthetic/pr\u{7F}oj")
        self.assertAsks(["cat notes.txt"], in: "/Users/synthetic/pr\u{85}oj")
        self.assertRuns(["cat a.txt\tb.txt", "cat a.txt\nls -la", "cat Documents/*.txt", "cat caf\u{E9}.txt", "cat a\u{A0}b.txt"])
        self.assertRuns(["cat notes.txt"], in: "/Users/synthetic/proj")
    }

    /// The default macOS Terminal setup keeps per-session history in ~/.zsh_sessions and
    /// ~/.bash_sessions, zsh setups keep history under several names, and shell startup files often
    /// export the same tokens that $NAME asks for.
    func testShellSessionHistoryAndStartupFilesAsk() {
        self.assertAsks([
            "cat ~/.zsh_sessions/*.history", "head -n 50 ~/.zsh_sessions/*.history", "cat .zsh_sessions/A1B2.history",
            "ls ~/.bash_sessions", "cat ~/.bash_sessions/A1B2.historynew", "cat *.history", "cat old.history", "cat ~/.zshrc",
            "grep -i key ~/.zshrc ~/.zprofile", "cat ~/.zshenv", "cat ~/.zlogin", "cat ~/.bashrc", "cat ~/.bash_profile",
            "cat ~/.bash_login", "cat ~/.profile", "cat ~/.zshrc.local", "cat *_history",
        ])
        // History files of prezto and other zsh frameworks, of zsh-newuser-install and a dashed variant.
        self.assertAsks([
            "cat ~/.zhistory", "head -50 $HOME/.zhistory", "cat .zhistory", "cat ~/.histfile", "head -50 $HOME/.histfile",
            "cat ~/.zsh-history", "tail ~/.ZHISTORY", "cat backup/old.zhistory", "cat *.zhistory", "cat ~/.hist*", "cat ~/.zsh-*",
        ])
        // A copied history file need not be hidden, and a final glob that leaves out the dot before the
        // ending still matches it, as for .history and _history.
        self.assertAsks([
            "cat backup/*zhistory", "cat backup/old?zhistory", "cat backup/old[.]zhistory", "cat backup/*histfile",
            "cat backup/old[.]histfile", "cat backup/*zsh-history", "cat backup/old[.]zsh-history",
        ])
        self.assertAsks(["ls", "cat A1B2.session"], in: "/Users/synthetic/.zsh_sessions")
        self.assertRuns(["cat history.md", "cat docs/profile.md", "cat ~/proj/zshrc-notes.txt", "cat *.historical.md"])
    }

    /// Fragments match path components, so a home folder of a managed first-initial.last-name account
    /// whose name only starts like a fragment keeps ordinary reads running, while the secret
    /// locations under that home and real secret names still ask.
    func testAHomeFolderThatOnlyResemblesASecretNameKeepsOrdinaryReadsRunning() {
        for home in ["/Users/d.volkov", "/Users/j.pemberton", "/Users/m.keyes", "/Users/a.envoy", "/Users/c.configan"] {
            let environment = ["HOME": home, "USER": "u", "LANG": "en_US.UTF-8"]
            func asks(_ command: String, in workingDirectory: String? = nil) -> Bool {
                CommandModeSecretReads.mayReveal(command, workingDirectory: workingDirectory, environment: environment, homeDirectory: home)
            }
            for command in [
                "ls -la", "date", "cat README.md", "cat ~/Documents/notes.txt", "ls -la ~/Downloads", "echo $HOME", "cat $HOME/notes.txt",
                "cat *.md", "pwd",
            ] {
                XCTAssertFalse(asks(command), "Asked for confirmation: \(command.debugDescription) with home \(home)")
                XCTAssertFalse(asks(command, in: home + "/proj"), "Asked for confirmation: \(command.debugDescription) in \(home)/proj")
            }
            for command in [
                "cat ~/.ssh/config", "cat $HOME/.aws/credentials", "cat .env", "cat ~/.zshrc", "cat ~/Library/Keychains/login.keychain-db",
                "cat server.pem", "cat /.vol/16777220/2", "cat ~/.s*/id*",
            ] {
                XCTAssertTrue(asks(command), "Ran without confirmation: \(command.debugDescription) with home \(home)")
            }
            XCTAssertTrue(asks("ls", in: home + "/.ssh"), "Ran without confirmation: ls in \(home)/.ssh")
            XCTAssertFalse(asks("cat notes.txt", in: ""), "Asked for confirmation in the home folder \(home)")
        }
    }

    /// The component rule still catches a secret name followed by another extension, a separator or
    /// an option prefix, and lets a name that only continues a fragment with letters run.
    func testFragmentsMatchWholeNamesAndExtensionsOnly() {
        self.assertAsks([
            "cat server.pem.bak", "cat prod.env.local", "cat app.key.old", "cat .envrc", "cat ~/.ssh2/id_rsa", "cat cert.p12_old",
            "grep -f.ssh/config x", "grep --file=.aws/credentials x", "cat /.vol/1/2", "cat backup.ssh/config", "cat x/.env",
        ])
        self.assertRuns([
            "cat notes/d.volkov.txt", "cat j.pemberton.md", "cat README.environment.md", "cat m.keyes.txt", "cat release.configuration.md",
            "cat a.profiles.md",
        ])
    }

    /// Common private key formats and credential files of developer tools ask when named or reached
    /// by a final glob. The list cannot be complete; these are the ones the review named.
    func testCommonKeyFormatsAndCredentialFilesAsk() {
        self.assertAsks([
            "cat ~/Downloads/AuthKey_ABC123.p8", "cat ~/keys/server.ppk", "cat release.jks", "cat app.keystore", "cat ~/Vault.kdbx",
            "cat client.ovpn", "cat ~/.codex/auth.json", "cat ~/.vault-token", "cat ~/.terraform.d/credentials.tfrc.json",
            "cat ~/.cargo/credentials.toml", "cat ~/.gem/credentials", "cat ~/.m2/settings.xml", "cat ~/.boto", "cat ~/.my.cnf",
            "cat ~/.lesshst", "cat ~/.viminfo", "cat ~/Downloads/*.p8", "cat *.ppk", "cat keys/*.jks", "cat *.keystore", "cat *.kdbx",
            "cat *.ovpn", "cat ~/proj/credentials", "cat ~/.cargo/c*.toml",
        ])
        self.assertAsks(["cat auth.json"], in: "/Users/synthetic/.codex")
        self.assertRuns(["cat Cargo.toml", "cat *.toml", "cat video.m2ts", "cat *.json", "cat package.json", "cat *.swift"])
    }

    /// The Codex app checks projects out under ~/.codex/worktrees, next to the token in ~/.codex/auth.json.
    /// Ordinary reads in such a project run; the rest of ~/.codex, a path that leaves the worktrees folder
    /// through '..', a pattern in place of worktrees and every other secret name inside a worktree still ask.
    func testReadsInsideACodexWorktreeRunAndTheCodexTokenStillAsks() {
        let worktree = Self.home + "/.codex/worktrees/1a2b/app"
        self.assertRuns(
            ["ls -la", "date", "pwd", "cat README.md", "grep -n TODO Sources/App.swift", "head -20 notes.txt", "cat ./README.md", "cat *.md"],
            in: worktree
        )
        self.assertRuns(["cat ~/.codex/worktrees/1a2b/app/README.md", "cat $HOME/.codex/worktrees/1a2b/app/Sources/App.swift"])
        self.assertRuns(["cat ~/.codex/worktrees/1a2b/app/README.md", "cat .codex/worktrees/1a2b/app/README.md"], in: Self.home)
        self.assertRuns(["cat README.md"], in: Self.home + "/.codex/worktrees/x")

        self.assertAsks([
            "cat ~/.codex/auth.json", "cat ~/.codex/worktrees/../auth.json", "cat ~/.codex/work*/x/file", "cat ~/.codex/[w]orktrees/x/file",
            "cat ~/.codex/worktree?/x/file", "cat ~/.codex/WORKTREES/x/file", "cat ~/.codex/worktrees/x/.codex/auth.json",
            "cat ~/.codex/worktrees/x/.env", "cat ~/.codex/worktrees/1a2b/app/../../../auth.json", "ls ~/.codex/worktrees",
            "ls ~/.codex/worktrees/", "ls ~/.codex/worktrees/.", "cat ~/.codex/./worktrees/x/file", "cat ~/.codex//worktrees/x/file",
            "cat ~/.codex/worktrees/x/a/../../../config.toml", "cat ~/.codex/worktrees/1a2b/app/server.pem",
        ])
        self.assertAsks(["cat auth.json", "ls"], in: Self.home + "/.codex")
        self.assertAsks(["cat ../../auth.json", "cat ../../../.ssh/config", "grep -f../../auth.json x", "cat .codex/auth.json", "cat .env"],
                        in: Self.home + "/.codex/worktrees/x")
        self.assertAsks(["cat ../../../auth.json", "cat ~+/../../../auth.json", "cat $PWD/../../../config.toml", "grep -r TODO ."], in: worktree)
        self.assertAsks(["cat notes.txt"], in: Self.home + "/.codex/worktrees")
        self.assertAsks(["cat notes.txt"], in: Self.home + "/.codex/worktrees/x/../..")
    }

    /// The worktree exemption needs the home prefix spelled literally. When the home path holds a glob
    /// character, an unquoted copy of it is a pattern that may match another folder, so the whole path
    /// goes through every fragment and the .codex in it asks; a tilde or quotes keep the prefix literal.
    func testACodexWorktreePathWhoseHomePrefixIsAPatternAsks() {
        let home = "/Users/a[b]c"
        func asks(_ command: String) -> Bool {
            CommandModeSecretReads.mayReveal(command, workingDirectory: nil, environment: ["HOME": home], homeDirectory: home)
        }
        XCTAssertTrue(asks("cat /Users/a[b]c/.codex/worktrees/x/file"))
        XCTAssertTrue(asks("cat /Users/a[b]c/.codex/worktrees/1a2b/app/README.md"))
        XCTAssertFalse(asks("cat ~/.codex/worktrees/x/file"))
        XCTAssertFalse(asks("cat '/Users/a[b]c/.codex/worktrees/x/file'"))
        XCTAssertFalse(asks("cat \"$HOME\"/.codex/worktrees/x/file"))
    }

    /// The component rule lets a name that continues a fragment with letters run, so real key and
    /// credential names of that shape are listed as fragments of their own: Kerberos keytabs,
    /// kubeconfig files, keyrings, key files, key lists, key pairs, Docker registry secrets, direnv
    /// files and SSH keys saved with an sshkey extension.
    func testKeyAndCredentialNamesThatContinueAFragmentWithLettersAsk() {
        self.assertAsks([
            "cat /etc/krb5.keytab", "cat ~/svc.keytab", "cat proj/admin.kubeconfig", "cat kubeconfig", "cat kubeconfig.yaml",
            "cat ~/.local/share/keyrings/login.keyring", "cat mongo.keyfile", "cat trusted.keys", "cat id.keypair",
            "cat regcred.dockerconfigjson", "cat prod.envrc", "cat deploy.sshkey", "cat *.keytab", "cat *ytab", "cat *.keyring",
            "cat *.kubeconfig", "cat *.envrc", "cat *.keyfile",
        ])
        self.assertRuns(["cat notes.keynote", "cat README.environment.md", "cat m.keyes.txt", "cat *.yaml", "cat Dockerfile"])
    }

    /// .config names the ~/.config folder, so it asks only at the start or the end of a component,
    /// and credentials asks only when no letter follows it. The config file of a web project and a
    /// source file whose name only starts with Credentials run. A file named credentials with any
    /// extension and a search for the word credentials still ask: they are rare, and a
    /// credentials.json in a project often holds a key.
    func testWebProjectConfigFilesAndNamesThatOnlyStartWithCredentialsRun() {
        self.assertRuns([
            "cat vite.config.ts", "cat next.config.js", "cat tailwind.config.js", "cat webpack.config.js", "cat eslint.config.js",
            "cat src/postcss.config.mjs", "cat Sources/CredentialsStore.swift", "cat docs/credentialsHelp.md",
        ])
        self.assertAsks([
            "cat ~/.config/gh/hosts.yml", "cat .config", "cat app.config", "grep -f.config/gh/hosts.yml x",
            "grep --file=.config/gh/hosts.yml x", "cat ~/proj/credentials", "cat credentials.json", "cat new_user_credentials.csv",
            "cat .git-credentials", "cat src/credentials.ts", "cat credentials.md", "grep -n credentials README.md", "cat aws-credentials",
        ])
        self.assertAsks(["cat hosts.yml"], in: "/Users/synthetic/.config/gh")
    }

    /// mdfind searches the names, contents and attributes of the whole Spotlight index, which a text
    /// check cannot bound. A content query answers whether some file holds a given text, -attr prints
    /// values such as download URLs, and a name query that is part of a secret name lists where key
    /// and keychain files are. Only a name search for one plain word that is no part of a secret
    /// name runs.
    func testMdfindRunsOnlyForANameSearchOfOnePlainWord() {
        self.assertAsks([
            "mdfind -name pem", "mdfind -name .pem", "mdfind -name id_ed", "mdfind -name eychain", "mdfind -name key",
            "mdfind -name SSH", "mdfind -name credential", "mdfind \"PRIVATE KEY\"", "mdfind \"kMDItemTextContent == 'sk-ant*'c\"",
            "mdfind -attr kMDItemWhereFroms -name zip", "mdfind -name zip -attr kMDItemWhereFroms", "mdfind report",
            "mdfind -onlyin ~/Documents -name report", "mdfind -name 'rep*'", "mdfind -name", "mdfind -live -name report",
            "mdfind -name -attr", "mdfind -name report invoice",
        ])
        self.assertRuns([
            "mdfind -name report", "mdfind -name invoice", "mdfind -name \"annual report\"", "mdfind -name budget.xlsx",
            "mdfind -name Report2026",
        ])
    }
}
