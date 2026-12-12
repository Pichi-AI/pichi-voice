@testable import FluidVoice_Debug
import Foundation
import XCTest

/// Parameter expansion in commands that Command Mode may run without asking. A '$' may only start a
/// plain parameter name, and only a character that ends the expansion may follow that name; everything
/// else makes Command Mode ask before running. The standalone probe checks the same classifier outside
/// the app test target with most of these rows and drives the voice confirmation flow with three of them;
/// some twin rows below exist only here.
final class CommandConfirmationDollarExpansionTests: XCTestCase {
    private func assertOutcome(
        _ command: String,
        asks expected: Bool,
        context: String = "",
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let outcome = expected ? "ask before running" : "run without asking"
        XCTAssertEqual(
            CommandModeService.requiresConfirmation(command),
            expected,
            "Command Mode must \(outcome): \(command.debugDescription)\(context)",
            file: file,
            line: line
        )
    }

    private func assertAsks(_ commands: [String], file: StaticString = #filePath, line: UInt = #line) {
        for command in commands {
            self.assertOutcome(command, asks: true, file: file, line: line)
        }
    }

    private func assertRunsWithoutAsking(_ commands: [String], file: StaticString = #filePath, line: UInt = #line) {
        for command in commands {
            self.assertOutcome(command, asks: false, file: file, line: line)
        }
    }

    /// A plain name ended by a slash, dot, hyphen, quote, another '$', a separator or the end stays
    /// read-only; a bracket after a separator or a closing quote is a glob class, not a subscript.
    func testPlainParameterNamesRunWithoutAsking() {
        self.assertRunsWithoutAsking([
            "echo $HOME",
            "ls $PWD",
            "ls $HOME/Documents",
            "echo $LOGNAME",
            "ls $HOME.bak",
            "ls $HOME-old",
            "echo $HOME$USER",
            "ls \"$HOME\"/x",
            "echo $HOME; ls",
            "echo $USER|cat",
            "ls $HOME/[a-z]*.txt",
            "echo $HOME\"[1]\"",
        ])
    }

    /// A '$' before a quote, a space or the end of the command is literal in zsh.
    func testLiteralDollarRunsWithoutAsking() {
        self.assertRunsWithoutAsking([
            "grep -n 'TODO$' a.txt",
            "grep x$ a.txt",
            "grep x$",
        ])
    }

    /// A '$' followed by anything but a name start or a literal position asks: expansion flags,
    /// arithmetic, special and positional parameters.
    func testExpansionFlagsAndSpecialParametersAsk() {
        self.assertAsks([
            "ls -d $~PWD",
            "echo $~HOME",
            "cat $~PWD:t",
            "ls -d $~PWD:h",
            "ls -d \"$~PWD\"",
            "ls $[1]",
            "ls $=PWD",
            "ls $^PWD",
            "echo $#PWD",
            "echo $+PWD",
            "echo $1",
            "echo $$",
            "echo $*",
            "echo $?",
            "echo $-",
            "echo $@",
        ])
    }

    /// A subscript is arithmetic and can assign, so it asks after names with digits, underscores and
    /// non-ASCII letters, inside double quotes and on the second parameter of a pair.
    func testSubscriptAfterAParameterNameAsks() {
        self.assertAsks([
            "ls $HOME[PATH=0]",
            "cat $HOME[PATH=0]",
            "grep -n x $HOME[PATH=0]",
            "echo $HOME[PATH=0]; ls",
            "echo $USER[path=0]; ls",
            "echo \"$HOME[PATH=0]\"",
            "ls \"$HOME[PATH=0]\"",
            "ls $PWD[1,3]",
            "echo $_[PATH=0]; ls",
            "echo $HOME1[PATH=0]; ls",
            "echo $HOME_1[PATH=0]; ls",
            "echo $HOME\u{E9}[PATH=0]; ls",
            "echo $HOME[\"PATH=0\"]; ls",
            "echo $HOME$HOME[PATH=0]; ls",
        ])
    }

    /// A modifier such as F:expr: is arithmetic as well; only a character that ends the expansion may
    /// follow a name.
    func testModifierOrOtherContinuationAfterAParameterNameAsks() {
        self.assertAsks([
            "ls $HOME:F:PATH=0:h",
            "cat $PWD:F:PATH=0:t",
            "echo $HOME:F:PATH=0:h; ls",
            "ls \"$HOME:F:PATH=0:h\"",
            "ls $HOME:F,PATH=0,h",
            "ls $HOME:h:F:PATH=0:h",
            "echo $PWD:F:PATH=0:h\nls",
            "echo $HOME$PWD:F:PATH=0:h; ls",
            "echo $_:F:PATH=0:h; ls",
            "echo $HOME\u{E9}:F:PATH=0:h; ls",
            "ls $HOME:t",
            "ls $HOME*",
            "ls $HOME=x",
            "echo $HOME+1",
        ])
    }

    /// Each pair differs only in the expansion, so the expansion check, not another rule of the
    /// classifier, decides whether Command Mode asks.
    func testOnlyTheExpansionSeparatesAnAskingCommandFromAReadOnlyOne() {
        let pairs: [(asks: String, runs: String)] = [
            ("ls -d $~PWD", "ls -d $PWD"),
            ("echo $HOME[1]", "echo $HOME\"[1]\""),
            ("ls $HOME:t", "ls $HOME/t"),
            ("ls $HOME*.txt", "ls $HOME/*.txt"),
            ("echo $1", "echo $HOME"),
            ("echo $HOME$HOME[PATH=0]; ls", "echo $HOME$HOME; ls"),
        ]
        for pair in pairs {
            self.assertOutcome(pair.asks, asks: true, context: ", twin of \(pair.runs.debugDescription)")
            self.assertOutcome(pair.runs, asks: false, context: ", twin of \(pair.asks.debugDescription)")
        }
    }
}
