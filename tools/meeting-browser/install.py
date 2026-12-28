"""Install or remove the experimental native host for a single Chrome extension."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import tempfile


NAME = "ai.pichi.voice.meetings"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def create(path, content, mode, created):
    with path.open("xb") as output:
        created.append(path)
        os.fchmod(output.fileno(), mode)
        output.write(content)


def manage(action, extension_id, support, signing_identity=None):
    require(action in ("install", "uninstall"), "Invalid action")
    require(re.fullmatch("[a-p]{32}", extension_id), "Expected the 32-letter Chrome extension ID")
    if signing_identity is not None:
        require(action == "install" and re.fullmatch("[A-Fa-f0-9]{40}", signing_identity),
                "Expected the signing identity fingerprint for installation")
    folder = support / "PichiMeetingBridge"
    host = folder / "pichi-meeting-host"
    receipt = folder / "installed.sha256"
    manifest = support / "Google/Chrome/NativeMessagingHosts" / (NAME + ".json")
    require(len(os.fsencode(folder / "events.sock")) < 104, "Socket path too long")
    config = json.dumps({
        "name": NAME,
        "type": "stdio",
        "description": "Pichi Voice meeting observations",
        "path": str(host),
        "allowed_origins": ["chrome-extension://" + extension_id + "/"],
    }, indent=2).encode() + b"\n"

    if action == "install":
        require(not os.path.lexists(manifest), "Manifest already exists")
        require(not os.path.lexists(folder), "Bridge folder already exists")
        with tempfile.TemporaryDirectory() as scratch:
            built = Path(scratch) / host.name
            subprocess.run(["xcrun", "swiftc", "-O", str(Path(__file__).with_name("host.swift")),
                            "-o", str(built)], check=True)
            if signing_identity is not None:
                subprocess.run(["codesign", "--force", "--sign", signing_identity, "--options", "runtime",
                                "--identifier", NAME, "--timestamp", str(built)], check=True)
                subprocess.run(["codesign", "--verify", "--strict", str(built)], check=True)
            binary = built.read_bytes()
        manifest.parent.mkdir(parents=True, exist_ok=True)
        folder.mkdir(mode=0o700)
        created = []
        try:
            create(host, binary, 0o700, created)
            create(receipt, hashlib.sha256(binary + config).hexdigest().encode(), 0o600, created)
            create(manifest, config, 0o600, created)
        except BaseException:
            for path in reversed(created):
                path.unlink()
            if not any(folder.iterdir()):
                folder.rmdir()
            raise
        return

    info = folder.lstat()
    require(info.st_uid == os.geteuid() and info.st_mode == stat.S_IFDIR | 0o700, "Unexpected bridge folder")
    for path in (host, receipt, manifest):
        info = path.lstat()
        require(info.st_uid == os.geteuid() and stat.S_ISREG(info.st_mode), "Unexpected installer file")
    require(not os.path.lexists(folder / "events.sock"), "Stop the Pichi listener before uninstalling")
    require(manifest.read_bytes() == config, "Different extension ID or modified Chrome manifest")
    digest = hashlib.sha256(host.read_bytes() + config).hexdigest().encode()
    require(receipt.read_bytes() == digest, "Modified host or installation receipt")
    for path in (manifest, host, receipt):
        path.unlink()
    if not any(folder.iterdir()):
        folder.rmdir()


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["install", "uninstall"])
    parser.add_argument("extension_id")
    parser.add_argument("--signing-identity", help="Optional Developer ID Application signing identity fingerprint")
    args = parser.parse_args()
    try:
        manage(args.action, args.extension_id, Path.home() / "Library/Application Support", args.signing_identity)
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        parser.error(str(error))
