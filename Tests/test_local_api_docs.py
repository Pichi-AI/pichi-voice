"""Keeps the Local API guide (docs/local-api/) and its reference page in step with the code."""
import contextlib
import importlib.util
import io
import os
from pathlib import Path
import re
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True
ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location("local_api_docs", ROOT / "scripts/dev/local-api-docs.py")
DOCS = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(DOCS)


def read(path):
    return (ROOT / path).read_text(encoding="utf-8")


def between(text, start, end):
    begin = text.index(start) + len(start)
    return text[begin:text.index(end, begin)]


def swift_number(text, pattern):
    """A Swift integer literal or product, for example `16 * 1024` or `47_733`."""
    value = 1
    for factor in re.search(pattern, text).group(1).split("*"):
        value *= int(factor.strip().replace("_", ""))
    return value


def schema_keys(openapi, name):
    """The `required` list of one schema: every key is always sent, so it is the whole object."""
    body = between(openapi, f"\n    {name}:\n", "\n      properties:")
    return set(re.findall(r"\w+", between(body, "required: [", "]")))


class ContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        page = read("docs/local-api/index.html")
        cls.openapi = read("docs/local-api/openapi.yaml")
        # The page without its OpenAPI copy: the copy must not stand in for the guide's own text.
        cls.guide = page.replace(DOCS.embedded(page), "")
        cls.page = page
        cls.reference = read("docs/development/local-api-ios.md")
        cls.links = read("Sources/Mobile/MobileLocalAPI.swift")
        cls.bridge = read("Sources/Mobile/MobileLocalAPIBridge.swift")
        cls.router = read("Sources/Mobile/MobileLocalAPIRouter.swift")
        cls.sessions = read("Sources/Mobile/MobileLocalAPISessions.swift")
        cls.views = read("Sources/Mobile/MobileLocalAPIViews.swift")
        cls.server = read("Sources/Mobile/MobileLocalAPIServer.swift")

    def section(self, identifier):
        return between(self.guide, f'<section id="{identifier}"', "</section>")

    def test_the_page_carries_the_current_openapi_text(self):
        self.assertEqual(DOCS.embedded(self.page), self.openapi, "run python3 scripts/dev/local-api-docs.py")

    def test_no_description_ends_at_its_first_comma(self):
        # Between braces YAML reads a comma as the end of the value, unless the value is quoted.
        self.assertEqual(re.findall(r"\{[^}\n]*description: [^\"}\n]*,[^}\n]*\}", self.openapi), [])

    def test_every_link_parameter_is_documented(self):
        parameters = set(re.findall(r'items\["(\w+)"\]', self.links))
        self.assertEqual(parameters, {"return_url", "token", "title", "location", "external_id", "keepalive_s", "session_id"})
        start, stop = self.section("start"), self.section("stop")
        for name in parameters - {"session_id"}:
            self.assertIn(f"<dt><code>{name}</code>", start)
        for name in ("token", "return_url", "session_id"):
            self.assertIn(f"<dt><code>{name}</code>", stop)
        for name in parameters:
            self.assertIn(f"`{name}`", self.reference)

    def test_every_error_reason_is_documented_and_exists(self):
        reasons = set(re.findall(r'fail\(request\.returnURL, "(\w+)"\)', self.bridge))
        reasons |= set(re.findall(r'reason = "(\w+)"', self.bridge))
        reasons |= set(re.findall(r'return failure\("(\w+)"\)', self.links))
        reasons |= set(re.findall(r'return "(\w+)"', between(self.views, "refusal: {", "confirm:")))
        checked = re.search(r"for \(name, value\) in \[(.+)\] \{", self.links).group(1)
        reasons |= {"invalid_" + name for name in re.findall(r'\("(\w+)", details', checked)}
        reasons.discard("invalid_")
        self.assertGreaterEqual(len(reasons), 14)

        table = between(self.section("errors"), "<tbody>", "</tbody>")
        first_cells = re.findall(r"<tr><td>(.*?)</td>", table)
        self.assertEqual({name for cell in first_cells for name in re.findall(r"<code>(\w+)</code>", cell)}, reasons)
        rows = re.findall(r"^\| (`.+?) \|", between(self.reference, "### Link errors", "\n## "), re.MULTILINE)
        self.assertEqual({name for row in rows for name in re.findall(r"`(\w+)`", row)}, reasons)

    def test_http_errors_match(self):
        codes = {(status, code) for code, status in
                 re.findall(r'\bfailure\("(\w+)", "[^"]+", status: (\d+)\)', self.router + self.server)}
        self.assertEqual(codes, {("400", "bad_request"), ("401", "unauthorized"), ("403", "forbidden"), ("404", "not_found"),
                                 ("405", "method_not_allowed"), ("409", "keepalive_off"), ("409", "not_all_received"),
                                 ("413", "request_too_large"), ("503", "unavailable")})
        listed = re.search(r"code: \{ type: string, enum: \[(.+?)\]", self.openapi).group(1).split(", ")
        self.assertEqual(set(listed), {code for _, code in codes})
        for status, code in codes:
            self.assertIn(f"{status} <code>{code}</code>", self.section("errors"))
            self.assertIn(f"{status} `{code}`", self.reference)
            self.assertIn(f"code: {code}, error:", self.openapi)

    def test_every_route_is_documented_with_its_method(self):
        routes = {"status"} | set(re.findall(r'segments\[2\] == "(\w+)"', self.router))
        self.assertEqual(self.router.count('return "POST"'), 1)
        self.assertIn('case .keepAlive, .received: return "POST"', self.router)
        methods = {name: "post" if name in ("keepalive", "received") else "get" for name in routes}
        documented = re.findall(r"^  (/v1/\S+):\n    (\w+):$", self.openapi, re.MULTILINE)
        self.assertEqual({path.rpartition("/")[2]: method for path, method in documented}, methods)
        for path, method in documented:
            self.assertIn(f">{method.upper()}</span>{path}</div>", self.section(path.rpartition("/")[2]))
            self.assertIn(f"### `{method.upper()} {path}", self.reference)

    def test_answer_states_match(self):
        answers = set(re.findall(r'"status": "(\w+)"', self.bridge)) | set(re.findall(r'\? "(stopped)" : "(stopping)"', self.bridge)[0])
        self.assertEqual(answers, {"recording", "denied", "error", "stopped", "stopping"})
        for state in answers:
            self.assertIn(f"<code>{state}</code>", self.section("start") + self.section("stop"))
        recording = re.search(r"case (starting, .+)", self.sessions).group(1).split(", ")
        self.assertIn(f"enum: [{', '.join(recording)}]", self.openapi)
        for state in recording:
            self.assertIn(f"<tr><td><code>{state}</code></td>", self.section("text"))

    def test_json_keys_match(self):
        event_keys = {}
        for body in ("UtteranceBody", "StateBody", "StoppedBody", "PartialBody"):
            source = between(self.sessions, f"struct {body}: Encodable {{", "\n    }")
            renamed = dict(re.findall(r'(\w+) = "(\w+)"', source))
            event_keys[body] = {renamed.get(name, name) for name in re.findall(r"let (\w+):", source)}
        self.assertEqual(schema_keys(self.openapi, "Utterance"), event_keys["UtteranceBody"])
        self.assertEqual(schema_keys(self.openapi, "StateEvent"), event_keys["StateBody"])
        self.assertEqual(schema_keys(self.openapi, "StoppedEvent"), event_keys["StoppedBody"])
        self.assertEqual(schema_keys(self.openapi, "Partial"), event_keys["PartialBody"])

        status = between(self.router, "struct StatusBody: Encodable {", "func encode")
        renamed = dict(re.findall(r'(\w+) = "(\w+)"', status))
        status_keys = {renamed.get(name, name) for name in re.findall(r"let (\w+):", status)}
        self.assertEqual(schema_keys(self.openapi, "Status"), status_keys)
        transcript_keys = set(re.findall(r'\\"(\w+)\\":', between(self.router, "func transcript(", "private func notFound")))
        self.assertEqual(schema_keys(self.openapi, "Transcript"), transcript_keys)
        signal = between(self.router, "struct KeepAliveBody: Encodable {", "\n    }")
        renamed = dict(re.findall(r'(\w+) = "(\w+)"', signal))
        signal_keys = {renamed.get(name, name) for name in re.findall(r"let (\w+):", signal)}
        self.assertEqual(schema_keys(self.openapi, "KeepAlive"), signal_keys)

        receipt = between(self.router, "struct ReceivedBody: Encodable {", "\n    }")
        renamed = dict(re.findall(r'(\w+) = "(\w+)"', receipt))
        receipt_keys = {renamed.get(name, name) for name in re.findall(r"let (\w+):", receipt)}
        self.assertEqual(schema_keys(self.openapi, "Received"), receipt_keys)

        for key in receipt_keys:
            self.assertIn(f"<dt><code>{key}</code>", self.section("received"))
        for key in status_keys:
            self.assertIn(key, self.section("status"))
        for key in transcript_keys:
            self.assertIn(key, self.section("transcript"))
        for key in signal_keys:
            self.assertIn(f"<dt><code>{key}</code>", self.section("keepalive"))
        for key in set().union(*event_keys.values()):
            self.assertIn(key, self.section("events"))

    def test_ports_and_limits_match(self):
        device = between(self.links, "#else", "#endif")
        first = swift_number(device, r"ports: \[UInt16\] = Array\(([\d_]+)\.\.\.")
        last = swift_number(device, r"ports: \[UInt16\] = Array\([\d_]+\.\.\.([\d_]+)\)")
        simulator = swift_number(self.links, r"ports: \[UInt16\] = Array\(([\d_]+)\.\.\.")
        self.assertGreater(simulator, first, "47733 is the Mac's on a simulator")
        self.assertIn(f"сборки для симулятора начинают с {simulator}", self.section("checklist"))
        self.assertIn("enum: [" + ", ".join(f'"{port}"' for port in range(first, last + 1)) + "]", self.openapi)
        self.assertIn(f"const PORT = {first};", self.guide)
        self.assertIn(f"от {first} до {last}", self.section("start"))
        self.assertIn(f"port {first} to {last}", self.reference)

        seconds = {name: swift_number(self.links, name + r": Duration = \.seconds\((\d+)\)")
                   for name in ("heartbeat", "stopAnswerLimit", "startWaitLimit", "endedRecordingGrace")}
        poll = swift_number(self.links, r"longPollLimitSeconds = (\d+)")
        kilobytes = swift_number(self.links, r"requestBytes: ([\d *]+)") // 1024
        connections = swift_number(self.links, r"connections: (\d+)")
        request_time = swift_number(self.links, r"requestTime: \.seconds\((\d+)\)")
        characters = swift_number(self.links, r"value\.count <= (\d+)")
        limits = self.section("limits")
        self.assertIn(f"<td>{connections}. Если заняты все, место уступает то, которое дольше всех не прислало запрос</td>", limits)
        self.assertIn(f"<td>{kilobytes} КБ</td>", limits)
        self.assertIn(f"<td>{request_time} секунд, потом соединение закрывается</td>", limits)
        self.assertIn(f"<td>{poll} секунд</td>", limits)
        self.assertIn(f"<td>по {characters} символов</td>", limits)
        self.assertIn(f"Каждые {seconds['heartbeat']} секунд", self.section("events"))
        self.assertIn(f"больше {seconds['stopAnswerLimit']} секунд", self.section("stop"))
        self.assertIn(f"дольше {seconds['startWaitLimit']} секунд", self.section("stop"))
        self.assertIn(f"up to {seconds['startWaitLimit']} seconds, then it answers `busy`", self.reference)
        self.assertIn(f"ещё {seconds['endedRecordingGrace']} секунд", self.section("lifetime"))
        self.assertIn(f"maximum: {poll}", self.openapi)
        shortest, longest = (number.replace("_", "") for number in
                             re.search(r"keepAliveRange = ([\d_]+)\.\.\.([\d_]+)", self.links).groups())
        self.assertIn(f"<td>от {shortest} до {longest} секунд</td>", limits)
        self.assertIn(f"от {shortest} до {longest}</span>", self.section("start"))
        self.assertIn(f"v.keepalive_s >= {shortest} && v.keepalive_s <= {longest}", self.guide)
        self.assertEqual(len(re.findall(rf"minimum: {shortest},?\s+maximum: {longest}\b", self.openapi)), 2, "status and signal")
        self.assertIn(f"A whole number from {shortest} to {longest}.", self.reference)
        for text in (f"{connections} connections", f"within {request_time} seconds is closed", f"{kilobytes} KB", f"(at most {poll})", f"up to {characters} characters",
                     f"every {seconds['heartbeat']} seconds", f"{seconds['endedRecordingGrace']} seconds after it ends"):
            self.assertIn(text, self.reference)

    def test_the_key_of_a_recording_is_documented_and_the_token_stays_in_links(self):
        self.assertIn('"session_token":', self.bridge)
        self.assertIn("<dt><code>session_token</code>", self.section("start"))
        self.assertIn("Bearer {session_token}", self.section("http"))
        self.assertIn("Bearer <session_token>", self.reference)
        self.assertIn("  - session_token: []", self.openapi)
        for text in (self.page, self.reference):
            self.assertNotRegex(text, r"Bearer [^\n]{0,4}(token|TOKEN)\b")

    def test_no_sample_sends_the_key_to_a_guessed_port(self):
        self.assertNotRegex(self.guide, r"47733\s*\.\.|\bports\b")
        samples = self.guide[self.guide.index("const curl = "):self.guide.index("const sim = ")]
        self.assertIn("http://127.0.0.1:$PORT", samples)
        self.assertNotRegex(samples, r"127\.0\.0\.1:(\d|' \+ PORT)")

    def test_the_guide_refuses_the_same_return_schemes(self):
        refused = re.compile(re.search(r"const refused = /(.+)/;", self.guide).group(1))
        exact = set(re.findall(r'"([\w-]+)"', between(self.links, "refusedReturnSchemes: Set<String> = [", "]"))) | {"pichivoice"}
        prefixes = re.findall(r'"([\w-]+)"', between(self.links, "refusedReturnPrefixes = [", "]"))
        for scheme in exact | {prefix + "s" for prefix in prefixes} | {"http", "https", "x-safari-https", "somehttp"}:
            self.assertTrue(refused.match(scheme), scheme)
        for scheme in ("myapp", "com.example.app", "filer", "tele"):
            self.assertFalse(refused.match(scheme), scheme)

    def test_the_api_carries_nothing_about_the_caller(self):
        for name in ("client_id", "client_name", "clientID", "clientName", "speaker"):
            for text in (self.page, self.openapi, self.reference, self.links, self.bridge, self.router):
                self.assertNotIn(name, text)


class ToolTests(unittest.TestCase):
    PAGE = "<html>\n" + DOCS.OPEN_TAG + "old: 1\n" + DOCS.CLOSE_TAG + "\n<script>keep()</script></html>\n"

    def guide(self, folder):
        (folder / "index.html").write_text(self.PAGE, encoding="utf-8")
        (folder / "openapi.yaml").write_text("new: 2", encoding="utf-8")

    def run_tool(self, folder, *arguments):
        original, DOCS.GUIDE = DOCS.GUIDE, folder
        output = io.StringIO()
        try:
            with contextlib.redirect_stdout(output), contextlib.redirect_stderr(output):
                return DOCS.main(list(arguments)), output.getvalue()
        finally:
            DOCS.GUIDE = original

    def browser(self, folder, script):
        """Stands in for Chrome: a shell script that sees the same arguments."""
        path = folder / "chrome"
        path.write_text("#!/bin/sh\n" + script, encoding="utf-8")
        os.chmod(path, 0o755)
        return str(path)

    def test_only_the_copy_is_replaced(self):
        page = DOCS.embed(self.PAGE, "new: 2")
        self.assertEqual(DOCS.embedded(page), "new: 2\n")
        self.assertEqual(page.replace("new: 2\n", "old: 1\n"), self.PAGE)
        self.assertEqual(DOCS.embed(page, "new: 2\n"), page)

    def test_text_that_would_end_the_script_element_is_refused(self):
        with self.assertRaises(ValueError):
            DOCS.embed(self.PAGE, "a: </script>\n")

    def test_the_page_is_written_only_when_it_changes(self):
        with tempfile.TemporaryDirectory() as name:
            folder = Path(name)
            self.guide(folder)
            self.assertEqual(self.run_tool(folder), (0, "index.html: updated\n"))
            self.assertEqual(DOCS.embedded((folder / "index.html").read_text(encoding="utf-8")), "new: 2\n")
            self.assertEqual(self.run_tool(folder), (0, "index.html: current\n"))

    def test_the_pdf_comes_from_the_page_with_a_temporary_profile(self):
        with tempfile.TemporaryDirectory() as name:
            folder = Path(name).resolve()
            self.guide(folder)
            chrome = self.browser(folder, 'printf "%s\\n" "$@" > "' + str(folder / "arguments") + '"\n'
                                  'for a in "$@"; do case "$a" in --print-to-pdf=*) printf "%%PDF-1.7" > "${a#--print-to-pdf=}";; esac; done\n')
            code, output = self.run_tool(folder, "--pdf", str(folder / "guide.pdf"), "--chrome", chrome)
            self.assertEqual(code, 0, output)
            arguments = (folder / "arguments").read_text(encoding="utf-8").splitlines()
            self.assertEqual(arguments[-1], (folder / "index.html").as_uri())
            profile = next(a for a in arguments if a.startswith("--user-data-dir=")).partition("=")[2]
            self.assertFalse(Path(profile).exists(), "the profile is removed afterwards")

    def test_a_browser_that_prints_nothing_is_an_error(self):
        with tempfile.TemporaryDirectory() as name:
            folder = Path(name).resolve()
            self.guide(folder)
            (folder / "guide.pdf").write_bytes(b"%PDF-old")
            chrome = self.browser(folder, "echo broken >&2\nexit 3\n")
            code, output = self.run_tool(folder, "--pdf", str(folder / "guide.pdf"), "--chrome", chrome)
            self.assertEqual(code, 1)
            self.assertIn("broken", output)
            self.assertFalse((folder / "guide.pdf").exists(), "an old file must not pass for a new one")


if __name__ == "__main__":
    unittest.main()
