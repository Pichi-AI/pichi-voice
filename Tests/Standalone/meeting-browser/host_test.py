"""Run with python3 -B Tests/Standalone/meeting-browser/host_test.py on macOS."""
import fcntl
import json
from pathlib import Path
import runpy
import socket
import struct
import subprocess
import tempfile
import unittest
from unittest import mock


TOOLS = Path(__file__).resolve().parents[3] / "tools/meeting-browser"
manage = runpy.run_path(str(TOOLS / "install.py"))["manage"]
EXTENSION = "a" * 32
ORIGIN = "chrome-extension://" + EXTENSION + "/"


def framed(value):
    return struct.pack("<I", len(value)) + value


class HostTests(unittest.TestCase):
    def setUp(self):
        scratch = tempfile.TemporaryDirectory(dir="/private/tmp")
        self.addCleanup(scratch.cleanup)
        self.root = Path(scratch.name)
        self.folder = self.root / "PichiMeetingBridge"
        self.host = self.folder / "pichi-meeting-host"
        self.manifest = self.root / "Google/Chrome/NativeMessagingHosts/ai.pichi.voice.meetings.json"

    def test_preexisting_files_and_invalid_id(self):
        with self.assertRaises(ValueError):
            manage("install", "../invalid", self.root)
        self.manifest.parent.mkdir(parents=True)
        self.manifest.write_bytes(b"foreign")
        with self.assertRaises(ValueError):
            manage("install", EXTENSION, self.root)
        self.assertEqual(self.manifest.read_bytes(), b"foreign")
        self.assertFalse(self.folder.exists())

    def test_sign_before_registration_and_leave_no_partial_installation_on_failure(self):
        with self.assertRaises(ValueError):
            manage("install", EXTENSION, self.root, "--unexpected")
        with self.assertRaises(ValueError):
            manage("uninstall", EXTENSION, self.root, "b" * 40)
        compiled = b"fixture"
        identity = "b" * 40

        def invoke(args, check):
            self.assertTrue(check)
            self.assertFalse(self.folder.exists() or self.manifest.exists())
            binary = Path(args[-1])
            if args[0] == "xcrun":
                binary.write_bytes(compiled)
            elif args[1] == "--force":
                self.assertEqual(args[args.index("--sign") + 1], identity)
                self.assertIn("runtime", args)
                binary.write_bytes(compiled + b"-signed")
            else:
                self.assertEqual(args[:3], ["codesign", "--verify", "--strict"])
                self.assertEqual(binary.read_bytes(), compiled + b"-signed")
                raise subprocess.CalledProcessError(1, args)

        with mock.patch.object(subprocess, "run", side_effect=invoke):
            with self.assertRaises(subprocess.CalledProcessError):
                manage("install", EXTENSION, self.root, identity)
        self.assertFalse(self.folder.exists() or self.manifest.exists())

    def test_installation_and_framing(self):
        manage("install", EXTENSION, self.root)
        self.assertEqual(self.host.stat().st_mode & 0o777, 0o700)
        self.assertEqual(self.folder.stat().st_mode & 0o777, 0o700)
        self.assertEqual(json.loads(self.manifest.read_bytes())["allowed_origins"], [ORIGIN])
        self.assertNotEqual(subprocess.run([self.host, ORIGIN], input=b"", timeout=2).returncode, 0)
        with self.assertRaises(ValueError):
            manage("uninstall", "b" * 32, self.root)
        binary = self.host.read_bytes()
        self.host.write_bytes(b"changed")
        with self.assertRaises(ValueError):
            manage("uninstall", EXTENSION, self.root)
        self.host.write_bytes(binary)

        # Exercise actual frame handling and origin validation without needing a signed Chrome parent.
        source = self.root / "main.swift"
        source.write_text((TOOLS / "host.swift").read_text() + """
let args = CommandLine.arguments
guard permits(args[1], manifest: try Data(contentsOf: URL(fileURLWithPath: args[2])), path: args[3]),
      let executable = retainExecutable(at: args[0])
else { exit(1) }
serve { forward($0, to: args[4]) }
close(executable)
""")
        test = self.root / "test"
        subprocess.run(["xcrun", "swiftc", "-DHOST_TEST", source, "-o", test], check=True)
        test.chmod(0o700)
        endpoint = str(self.folder / "events.sock")
        command = [test, ORIGIN, self.manifest, self.host, endpoint]
        self.assertNotEqual(subprocess.run([test, ORIGIN.upper(), *command[2:]], input=b"", timeout=2).returncode, 0)
        with test.open("rb") as updating:
            fcntl.flock(updating, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.assertNotEqual(subprocess.run(command, input=b"", timeout=2).returncode, 0)
        failure = framed(b'{"ok":false}')
        for value in (b"[]", b"{", b"{}", bytes(2049), b""):
            self.assertEqual(subprocess.check_output(command, input=framed(value), timeout=2), failure)
        self.assertEqual(subprocess.check_output(command, input=framed(b"{}")[:-1], timeout=2), failure)
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as listener:
            listener.bind(endpoint)
            Path(endpoint).chmod(0o600)
            listener.listen(1)
            listener.settimeout(2)
            with self.assertRaises(ValueError):
                manage("uninstall", EXTENSION, self.root)
            with subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as process:
                try:
                    value = b"{}" + b" " * 2046
                    process.stdin.write(framed(value))
                    process.stdin.flush()
                    connection, _ = listener.accept()
                    with connection:
                        with test.open("rb") as running:
                            with self.assertRaises(BlockingIOError):
                                fcntl.flock(running, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        connection.settimeout(2)
                        self.assertEqual(connection.makefile("rb").read(), value)
                        connection.sendall(b"\x01")
                    self.assertEqual(process.communicate(timeout=2)[0], framed(b'{"ok":true}'))
                finally:
                    if process.poll() is None:
                        process.kill()
        with test.open("rb") as stopped:
            fcntl.flock(stopped, fcntl.LOCK_EX | fcntl.LOCK_NB)
        Path(endpoint).unlink()
        foreign = self.folder / "unrelated"
        foreign.write_bytes(b"preserve")
        manage("uninstall", EXTENSION, self.root)
        self.assertFalse(self.host.exists() or self.manifest.exists())
        self.assertEqual(foreign.read_bytes(), b"preserve")


if __name__ == "__main__":
    unittest.main()
